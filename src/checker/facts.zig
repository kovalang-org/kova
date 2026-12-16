//! Export checked semantic modes and the occurrence index before body scratch is reset.

const std = @import("std");
const builtin = @import("builtin");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const V = @import("../checked.zig").value_types;
const O = @import("../facts_obligations.zig");
const Checker = @import("../checker.zig").Checker;
const views = @import("views.zig");
const helpers = @import("helpers.zig");
const Index = @import("fact_index.zig").Index;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Mode = V.ValueTypeId.Mode;

pub const Intents = std.AutoHashMapUnmanaged(*const C.Expr, Mode);

pub fn note(c: *Checker, expr: *const C.Expr, written: *const ast.Expr) !void {
    if (!c.table.export_facts or expr.type == .err) return;
    if (views.viewIn(c, written, expr.type) != null) {
        const entry = try c.fact_intents.getOrPut(c.scratchAlloc(), expr);
        if (!entry.found_existing) entry.value_ptr.* = .read_view;
    }
}

pub fn noteWritableItems(c: *Checker, expr: *const C.Expr, scratch: Allocator) !void {
    try c.fact_intents.put(scratch, expr, .write_view);
}

/// Export only after checking and capture discovery have finalized this body's locals.
pub fn seal(c: *const Checker, body: *C.Body, params: u32) !void {
    const timer = @import("../facts_census.zig").cpuNow;
    const profile = c.table.facts_census;
    const start = if (profile != null) timer() else 0;
    defer if (profile) |counts| {
        counts.profile.seal_cpu_ns += timer() - start;
    };
    const first: u32 = if (c.anon) c.statement.first_param else 0;
    const sig = c.iter.sig orelse c.sig;
    const signature: F.Signature = .{
        .formals = .{ .start = first, .len = params },
        .result = if (sig) |s| resultType(s.*) else .{ .source = .void },
        .result_role = if (c.iter.sig != null) .yielded else .returned,
        .in_formal = if (sig) |s| s.view else null,
    };
    var b: Builder = .{
        .c = c,
        .anons = body.anons,
        .arena = c.arena,
        .scratch = c.scratchAlloc(),
        .signature = signature,
        .inventory = if (profile != null) .{ .a = c.scratchAlloc() } else null,
    };
    if (c.facts_rows) |rows| {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(b, field) = @field(rows, field);
        b.rows_a = Rows.a;
    }
    defer if (c.facts_rows) |rows| {
        if (b.inventory) |*i| i.deinit();
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(rows, field) = @field(b, field);
        rows.clear();
    } else b.deinit();
    _ = try b.open(.root, null);
    try b.bindings.ensureTotalCapacityPrecise(b.rowAlloc(), c.locals.items.len);
    for (c.locals.items, 0..) |l, i| {
        const local: u32 = @intCast(i);
        const mode = localMode(c, l, local);
        const selected = selectsPlace(l);
        const id = try b.open(.binding, .{ .source = l.type, .mode = if (selected) .read_view else mode });
        const drops = bindingDrops(c, l.type, mode);
        if (drops) try b.owners.append(b.rowAlloc(), .{ .binding = local, .mode = mode });
        const place = if (selected) try b.addPlace(.{ .selection = @fromBackingInt(local) }) else @as(F.PlaceId, @fromBackingInt(local));
        b.bindings.appendAssumeCapacity(.{ .place = place, .mode = mode, .drops = drops });
        b.valueRow(id).setPlace(place);
        if (l.parts.len != 0) try b.parts.append(b.rowAlloc(), .{ .root = @fromBackingInt(local), .paths = l.parts });
        b.close(id);
    }
    for (first..first + params) |i| {
        const local: u32 = @intCast(i);
        const formal = b.c.locals.items[local];
        try b.beginStorage(.root, .entry, local, if (formal.own_param) .scope else .caller);
        if (!formal.own_param or !b.drops(local)) continue;
        try b.install(.root, .entry, @intCast(i), local, true);
        try b.own(local);
    }
    try b.finishBody(body);
}

/// Dispatch declarations have no checked body or binding rows. Export their
/// boundary types directly from the checked signature, before ABI lowering.
pub fn dispatchSignature(a: Allocator, types: *const @import("types.zig").Types, sig: @import("tables.zig").Signature) !C.Function.DispatchSignature {
    const formals = try a.alloc(V.ValueTypeId, sig.params.len);
    for (formals, sig.params, 0..) |*ty, p, i| {
        ty.* = .{ .source = p.type, .mode = if (p.borrowedCallback(types))
            .callback
        else if (p.own and types.isSlice(p.type))
            .item_run
        else if (p.mut)
            (if (types.isSlice(p.type)) .write_view else .write_place)
        else if (sig.view == @as(u32, @intCast(i)))
            V.ValueTypeId.readOriginMode(p.type)
        else if (!p.own and views.viewTypeIn(types, p.type))
            .read_view
        else
            .value };
    }
    return .{ .formals = formals, .result = resultType(sig) };
}

fn resultType(sig: @import("tables.zig").Signature) V.ValueTypeId {
    const t = sig.ret orelse .void;
    return .{ .source = t, .mode = if (sig.view == null) .value else switch (sig.place) {
        .none => .read_view,
        .whole => if (t.isUnion()) .write_place_success else .write_place,
        .maybe => .write_place_leaf,
    } };
}

fn localMode(c: *const Checker, l: Checker.LocalDecl, id: u32) Mode {
    if (l.tasks.group != null) return .group_handle;
    if (l.anon.callback) return .callback;
    if (l.own_param and c.table.list.isSlice(l.type)) return .item_run;
    if (l.anon.capture) return if (c.isPlain(l.type)) .copy else .read_view;
    if (l.mut_param) return if (Checker.isRun(l) or (l.param and c.table.list.isSlice(l.type))) .write_view else .write_place;
    if (l.binding) |binding| {
        // A writable slice names a run of items, not a stored slice cell.
        if (c.table.list.isSlice(l.type)) return .write_view;
        return if (binding.maybe) .write_place_leaf else .write_place;
    }
    if (l.param) {
        if (c.sig) |sig| if (sig.view == id) return .read_place;
        if (!l.own_param and c.viewType(l.type)) return .read_view;
    }
    if (l.views.within.len != 0 and l.views.owned_at == null) return .read_view;
    if (l.loop.item != null and l.loop.role != .yielded and c.viewType(l.type)) return .read_view;
    return .value;
}

/// Whether local `id` is a read view of a struct or enum whose views are copies
/// (`viewCopiesIn`): the name holds a copy, so no part of it lies in the place it views.
pub fn heldAsCopy(c: *Checker, id: u32) bool {
    const l = c.locals.items[id];
    const mode = if (selectsPlace(l)) Mode.read_view else localMode(c, l, id);
    if (mode != .read_view) return false;
    var t = l.type.base();
    if (t.isUnion()) t = t.unionValue().base();
    return helpers.viewCopiesIn(c.table.types(), t);
}

fn selectsPlace(l: Checker.LocalDecl) bool {
    return l.once and l.views.within.len != 0;
}

fn bindingDrops(c: *const Checker, t: C.Type, mode: Mode) bool {
    return switch (mode) {
        .item_run => true,
        .value => !c.isPlain(t) and !c.table.list.isSlice(t),
        .read_view, .write_view, .write_place_success => t.isUnion() and !c.isPlain(t.unionError()),
        else => false,
    };
}

// Sealing is serial even for nested functions: their checked bodies are already complete.
// The published facts packet copies its rows before the next seal.
pub const Rows = struct {
    const a = @import("../arena_backing.zig").allocator;
    const row_limit = 128 * 1024;

    run_effects: @FieldType(Builder, "run_effects") = .empty,
    occurrences: @FieldType(Builder, "occurrences") = .empty,
    values: @FieldType(Builder, "values") = .empty,
    places: @FieldType(Builder, "places") = .empty,
    bindings: @FieldType(Builder, "bindings") = .empty,
    owners: @FieldType(Builder, "owners") = .empty,
    temporary_homes: @FieldType(Builder, "temporary_homes") = .empty,
    boundaries: @FieldType(Builder, "boundaries") = .empty,
    storage: @FieldType(Builder, "storage") = .empty,
    components: @FieldType(Builder, "components") = .empty,
    captures: @FieldType(Builder, "captures") = .empty,
    capture_sites: @FieldType(Builder, "capture_sites") = .empty,
    task_records: @FieldType(Builder, "task_records") = .empty,
    iterator_passes: @FieldType(Builder, "iterator_passes") = .empty,
    points: @FieldType(Builder, "points") = .empty,
    tails: @FieldType(Builder, "tails") = .empty,
    expression_tails: @FieldType(Builder, "expression_tails") = .empty,
    actions: @FieldType(Builder, "actions") = .empty,
    parts: @FieldType(Builder, "parts") = .empty,
    replacements: @FieldType(Builder, "replacements") = .empty,
    replacement_parts: @FieldType(Builder, "replacement_parts") = .empty,
    fresh: @FieldType(Builder, "fresh") = .empty,
    handed: @FieldType(Builder, "handed") = .empty,

    pub fn deinit(r: *Rows) void {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);
    }

    fn clear(r: *Rows) void {
        inline for (@typeInfo(Rows).@"struct".field_names) |field| {
            const list = &@field(r, field);
            if (comptime @hasField(@TypeOf(list.*), "items")) {
                @import("../scratch_arena.zig").clearRows(list, a, row_limit);
            } else {
                // These sets hold only occurrence/tail indices.
                if (list.capacity() > row_limit / 8) {
                    list.deinit(a);
                    list.* = .empty;
                } else list.clearRetainingCapacity();
            }
        }
    }
};

const Builder = struct {
    c: *const Checker,
    signature: F.Signature,
    anons: []const C.Anon,
    arena: Allocator,
    scratch: Allocator,
    current: F.OccId = .root,
    tail: Path = .empty,
    loop_base: Path = .empty,
    rows_a: ?Allocator = null,
    inventory: ?O.Inventory = null,

    join: ?F.OccId = null,
    /// The operand of a `return` or `yield` that borrows the result: it denotes the
    /// result itself, so it takes the result's mode, not an owned value's.
    result_operand: ?F.OccId = null,
    /// The immediate operand of a read-only result-origin argument.
    origin_argument: ?F.OccId = null,
    /// A task operand the record takes: it denotes the owner the record
    /// holds, even where its evaluation is a copy (a static String literal,
    /// which a `mut` worker may replace with heap text).
    taken_operand: ?F.OccId = null,
    join_arm: u32 = 0,
    task_call: ?struct { site: F.OccId, spawn: *const C.Spawn } = null,
    run_effects: std.ArrayList(F.RunEffect) = .empty,
    prefix: ?struct { site: F.OccId, run: u32, index: u32, seen: bool = false } = null,
    /// Source evaluation of the most recently completed item adaptation.
    item_source: ?ItemSource = null,
    occurrences: std.ArrayList(F.Occurrence) = .empty,
    values: std.ArrayList(F.ValueRow) = .empty,
    places: std.ArrayList(F.Place) = .empty,
    /// Finalized local classifications, reused throughout the body walk.
    bindings: std.ArrayList(Binding) = .empty,
    owners: std.ArrayList(F.BindingOwner) = .empty,
    temporary_homes: std.ArrayList(F.TemporaryHome) = .empty,
    boundaries: std.ArrayList(F.Boundary) = .empty,
    storage: std.ArrayList(F.Storage) = .empty,
    components: std.ArrayList(F.Component) = .empty,
    captures: std.ArrayList(F.Capture) = .empty,
    capture_sites: std.ArrayList(F.CaptureSite) = .empty,
    task_records: std.ArrayList(F.TaskRecord) = .empty,
    iterator_passes: std.ArrayList(F.IteratorPass) = .empty,
    points: std.ArrayList(F.Cleanup) = .empty,
    tails: std.ArrayList(F.Tail) = .empty,
    expression_tails: std.AutoHashMapUnmanaged(F.TailId, void) = .empty,
    actions: std.ArrayList(F.Action) = .empty,
    parts: std.ArrayList(F.Parts) = .empty,
    replacements: std.ArrayList(F.PartialReplacement) = .empty,
    replacement_parts: std.ArrayList(u32) = .empty,
    /// Qualification only: every evaluation that yields a new owner, and the
    /// operands an owning construction or `try` hands on without a row.
    fresh: std.ArrayList(Fresh) = .empty,
    handed: std.AutoHashMapUnmanaged(F.OccId, void) = .empty,

    const Binding = struct {
        /// Reads can select a place distinct from the binding's owner home.
        place: F.PlaceId,
        /// Binding mode before selection and per-use narrowing.
        mode: Mode,
        drops: bool,
    };
    const ItemSource = struct { site: F.OccId, owns: bool };
    const Fresh = O.Fresh;

    const Path = struct {
        plan: F.TailId = .empty,
        debt: O.Cursor = .empty,
        const empty: Path = .{};
    };

    const Walk = @import("../checked.zig").walk.Walk(*Builder, false);

    fn rowAlloc(b: *const Builder) Allocator {
        return b.rows_a orelse b.scratch;
    }

    fn deinit(b: *Builder) void {
        if (b.inventory) |*i| i.deinit();
        inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(b, field).deinit(b.rowAlloc());
    }

    fn finishBody(b: *Builder, body: *C.Body) !void {
        const w: Walk = .{ .hooks = b };
        // Capture operands belong to construction in this frame, not the nested frame.
        for (body.anons) |anon| try w.of(anon.captures);
        for (body.stmts) |stmt_value| try w.of(stmt_value);
        try b.point(.root, .scope_end, 0, &.{}, Path.empty);
        b.close(.root);
        if (builtin.mode == .debug or builtin.mode == .safe or b.inventory != null)
            try b.verifyIndex(body);
        std.mem.sort(F.Boundary, b.boundaries.items, {}, struct {
            fn less(_: void, lhs: F.Boundary, rhs: F.Boundary) bool {
                if (lhs.site != rhs.site) return @backingInt(lhs.site) < @backingInt(rhs.site);
                return lhs.ordinal < rhs.ordinal;
            }
        }.less);
        std.mem.sort(F.TemporaryHome, b.temporary_homes.items, {}, struct {
            fn less(_: void, lhs: F.TemporaryHome, rhs: F.TemporaryHome) bool {
                return lhs.site < rhs.site;
            }
        }.less);
        body.facts = try F.store(b.arena, .{
            .occurrences = b.occurrences.items,
            .values = b.values.items,
            .binding_count = @intCast(body.locals.len),
            .signature = b.signature,
            .tracked_parts = b.parts.items,
            .replacements = b.replacements.items,
            .replacement_parts = b.replacement_parts.items,
            .places = b.places.items,
            .owners = b.owners.items,
            .temporary_homes = b.temporary_homes.items,
            .boundaries = b.boundaries.items,
            .storage = b.storage.items,
            .run_effects = b.run_effects.items,
            .components = b.components.items,
            .capture_sites = b.capture_sites.items,
            .task_records = b.task_records.items,
            .iterator_passes = b.iterator_passes.items,
            .captures = b.captures.items,
            .points = b.points.items,
            .tails = b.tails.items,
            .actions = b.actions.items,
        }, b.c.facts_key);
        if (b.inventory) |*i| {
            const facts = body.facts.?.*;
            if ((try i.includeAdaptations(facts)) orelse i.verify(facts)) |f| {
                std.debug.print("invalid facts: {s}:{s}: edge {d}:{s}:{d}, value {any}: {s}\n", .{
                    b.c.src.name,              if (b.c.sig) |sig| sig.name else "anonymous or test body",
                    @backingInt(f.point.site), @tagName(f.point.role),
                    f.point.ordinal,           f.target,
                    @tagName(f.reason),
                });
                @panic("invalid ownership obligations");
            }
            if (try O.unclaimed(b.scratch, b.fresh.items, &b.handed, b.storage.items, b.boundaries.items)) |lost| {
                const body_name = if (b.c.sig) |sig| sig.name else "anonymous or test body";
                switch (lost.reason) {
                    .unclaimed => |kind| std.debug.print("invalid facts: {s}:{s}: value {d} ({s}): an owned value with no acquisition or hand-off\n", .{
                        b.c.src.name, body_name, @backingInt(lost.value), @tagName(kind),
                    }),
                    .shared => std.debug.print("invalid facts: {s}:{s}: value {d}: an unwrap and its operand both own it\n", .{
                        b.c.src.name, body_name, @backingInt(lost.value),
                    }),
                }
                @panic("invalid ownership obligations");
            }
            const profile = &b.c.table.facts_census.?.profile;
            profile.obligation_bodies += 1;
            profile.obligation_edges += i.edges.items.len;
            profile.obligation_transitions += i.direct.items.len;
        }
    }

    /// Compare semantic traversal against the walk that follows only checked
    /// owning edges, including types and subtree ends used by replay.
    fn verifyIndex(b: *const Builder, body: *const C.Body) Error!void {
        var index = try Index.build(b.scratch, body);
        defer index.deinit();
        if (index.types.items.len != b.values.items.len or index.rows.items.len != b.occurrences.items.len)
            @panic("facts occurrence index shape mismatch");
        for (index.types.items, b.values.items) |expected, row| {
            if (expected != row.source) @panic("facts occurrence index type mismatch");
        }
        for (index.rows.items, b.occurrences.items) |expected, actual| {
            if (!std.meta.eql(expected, actual)) @panic("facts occurrence index row mismatch");
        }
    }

    fn next(b: *const Builder) F.OccId {
        return @fromBackingInt(@as(u32, @intCast(b.occurrences.items.len)));
    }

    fn open(b: *Builder, role: F.Role, value_type: ?V.ValueTypeId) !F.OccId {
        const id = b.next();
        const value: ?u32 = if (value_type) |v| blk: {
            const n: u32 = @intCast(b.values.items.len);
            try b.values.append(b.rowAlloc(), .{ .source = v.source, .mode = v.mode });
            break :blk n;
        } else null;
        try b.occurrences.append(b.rowAlloc(), F.Occurrence.init(b.current, undefined, role, value));
        b.current = id;
        return id;
    }

    fn close(b: *Builder, id: F.OccId) void {
        std.debug.assert(b.current == id);
        const row = &b.occurrences.items[@backingInt(id)];
        row.end = @intCast(b.occurrences.items.len);
        b.current = row.parent;
    }

    // The occurrence reserves the index before walking operands. Look up the
    // row once its backing is known; walking can grow the values list.
    fn valueRow(b: *Builder, id: F.OccId) *F.ValueRow {
        return &b.values.items[b.occurrences.items[@backingInt(id)].valueIndex().?];
    }

    fn operandBase(b: *Builder, site: F.OccId) @FieldType(F.Projection, "base") {
        return if (b.valueRow(site).place()) |place| .{ .place = place } else .{ .operand = site };
    }

    fn addPlace(b: *Builder, p: F.Place) Error!F.PlaceId {
        const id = b.c.locals.items.len + b.places.items.len;
        try b.places.append(b.rowAlloc(), p);
        return @fromBackingInt(@as(u32, @intCast(id)));
    }

    fn projection(b: *Builder, p: F.Projection) Error!F.PlaceId {
        return b.addPlace(.{ .projected = p });
    }

    fn temporary(b: *Builder, value: F.OccId, role: @FieldType(F.Synthetic, "role"), begin: F.Point, extent: F.Extent, acquire: F.Storage.Acquisition) Error!F.PlaceId {
        const place = try b.addPlace(.{ .synthetic = .{ .value = value, .role = role } });
        if (role == .pending_owner or role == .match_subject or role == .argument_home) try b.temporary_homes.append(b.rowAlloc(), .{ .site = @backingInt(value), .place = place });
        try b.storage.append(b.rowAlloc(), .{ .place = place, .begin = begin, .extent = extent, .acquisition = acquire });
        return place;
    }

    fn acquireDuty(b: *Builder, duty: O.Duty) Error!void {
        if (b.inventory) |*i| b.tail.debt = try i.acquire(b.tail.debt, duty);
    }

    fn expectAt(b: *Builder, site: F.OccId, role: F.Point.Role, a: F.Action) Error!void {
        try b.expectOrdinal(site, role, 0, a);
    }

    fn expectOrdinal(b: *Builder, site: F.OccId, role: F.Point.Role, ordinal: u32, a: F.Action) Error!void {
        if (b.inventory) |*i| try i.require(.{ .site = site, .role = role, .ordinal = ordinal }, a);
    }

    const Pending = enum { operand, borrowed, immediate };

    fn pendingOwner(b: *Builder, value: F.OccId, extent: F.Extent, pending: Pending) Error!F.PlaceId {
        if (pending != .immediate) try b.acquireDuty(.{
            .target = .{ .temporary = value },
            .resource = .value,
            .conditional = pending == .borrowed,
            .survives_operand_commit = pending == .borrowed,
        });
        return b.temporary(value, .pending_owner, .{ .site = value, .role = .acquisition }, extent, .{ .owned_value = value });
    }

    fn projectPath(b: *Builder, w: Walk, base: F.PlaceId, steps: []const C.Step, site: F.OccId) Error!F.PlaceId {
        var place = base;
        for (steps, 1..) |step, i| {
            const index = b.next();
            try w.of(step);
            const kind: F.Projection.Step = switch (step) {
                .field => |f| .{ .field = f },
                .variant_field => |f| .{ .variant_field = .{ .variant = f.arm.index, .field = f.index } },
                .payload => .payload,
                .error_of => .error_arm,
                .index => .{ .item = index },
            };
            place = try b.projection(.{ .base = .{ .place = place }, .step = kind, .result = if (i == steps.len) site else null });
        }
        return place;
    }

    fn implicitMode(b: *Builder, e: C.Expr, origin_argument: bool) Mode {
        return switch (e.kind) {
            .local => |i| blk: {
                const mode = b.bindings.items[i].mode;
                break :blk switch (mode) {
                    .value, .item_run, .write_place, .write_place_leaf => if (b.c.isPlain(e.type)) .value else .read_view,
                    else => mode,
                };
            },
            .call => |c| if (c.through == null and c.func < b.c.table.sigCount()) blk: {
                const sig = b.c.table.sigAt(c.func).*;
                break :blk resultType(sig).mode;
            } else .value,
            .ref => .write_place,
            .place_bound => |binding| b.exprMode(binding.then),
            .string => .copy,
            // A folded constant array already has read-only storage with
            // program extent; reading it creates neither a copy nor an owner.
            .array_lit => if (e.constant_array) .read_place else .value,
            // Literal absence has neither an owner nor an origin cell.
            .null => if (origin_argument and e.type.isOptional()) .read_place_leaf else .copy,
            .own_items => .item_run,
            .anon => .callback,
            .str_slice, .str_bytes, .bytes_str, .list_slice, .as_slice, .array_slice, .borrowed_items => .read_view,
            // A field or item that isn't taken (checking rewrites a take to
            // `taken`/`taken_from`) reads its place: a view unless plain data.
            .field, .list_index, .ptr_at => if (b.c.isPlain(e.type)) .value else .read_view,
            .borrowed_slice => .write_view,
            .struct_lit => |s| if (s.view or s.borrowed) .read_view else .value,
            .variant => |s| if (s.borrowed) .read_view else .value,
            .dyn => |d| if (d.borrowed) .write_view else .read_view,
            .upcast => |d| if (d.borrowed) .write_view else .read_view,
            .wrap => |x| wrapped(b.exprMode(x)),
            .ok => |x| if (x) |v| wrapped(b.exprMode(v)) else .value,
            .@"try" => |x| b.exprMode(x.operand),
            .error_of => if (!e.intent.take and !b.c.isPlain(e.type)) .read_view else .value,
            .payload => |x| blk: {
                var inner = b.exprMode(x);
                if (inner == .value and !e.intent.take and !b.c.isPlain(e.type)) inner = .read_view;
                break :blk inner;
            },
            else => .value,
        };
    }

    /// Wrapping the original storage of a value makes a nullable place (or a
    /// success place) of it, not the place of a stored optional or result.
    fn wrapped(inner: Mode) Mode {
        return switch (inner) {
            .read_place => .read_place_leaf,
            .write_place => .write_place_leaf,
            else => inner,
        };
    }

    /// The original storage a writable result projects from. A `?mut` name
    /// holds a nullable place of its payload, not a stored optional: its
    /// narrowed payload is the place it holds.
    fn originalPlace(b: *Builder, e: C.Expr) Mode {
        return switch (e.kind) {
            .local => |i| if (b.bindings.items[i].mode == .write_place_leaf) .write_place_leaf else .write_place,
            else => .write_place,
        };
    }

    fn exprMode(b: *Builder, ptr: *const C.Expr) Mode {
        return b.exprModeFor(ptr, false);
    }

    fn exprModeFor(b: *Builder, ptr: *const C.Expr, origin_argument: bool) Mode {
        const mode = b.implicitMode(ptr.*, origin_argument);
        const checked = b.c.fact_intents.get(ptr) orelse return mode;
        return if (checked == .write_view or mode == .value or mode == .copy) checked else mode;
    }

    pub fn expression(b: *Builder, w: Walk, ptr: *C.Expr) Error!void {
        const stack = @import("../host/fresh_stack.zig");
        if (stack.low()) return stack.call(expression, .{ b, w, ptr });
        const origin_argument = b.origin_argument == b.next();
        if (origin_argument) b.origin_argument = null;
        var mode = b.exprModeFor(ptr, origin_argument);
        if (b.taken_operand == b.next()) {
            b.taken_operand = null;
            if (mode == .copy) mode = .value;
        }
        const output = b.result_operand == b.next();
        if (output) {
            b.result_operand = null;
            // A success injection builds the result itself, so it has the declared
            // mode, whatever its operand reads as (an `in` formal reads as its place).
            if ((mode == .value or mode == .copy or ptr.intent.output == .borrow_success) and ptr.type == b.signature.result.source) mode = b.signature.result.mode;
            if (b.writableResult() and ptr.type != b.signature.result.source) mode = b.originalPlace(ptr.*);
        }
        const id = try b.open(.expression, .{ .source = ptr.type, .mode = mode });
        // An unwrap is a projection: what it owns is its operand's (checked there).
        const unwrap = ptr.kind == .payload or ptr.kind == .error_of;
        if (b.inventory != null and !unwrap and b.ownsValue(ptr) and !b.c.isPlain(ptr.type) and !b.c.table.list.isSlice(ptr.type) and !staticArray(b, ptr))
            try b.fresh.append(b.rowAlloc(), .{ .value = id, .kind = ptr.kind });
        if (ptr.kind == .local) b.valueRow(id).setPlace(b.bindings.items[ptr.kind.local].place);
        const first = b.next();
        // A writable result and each base it projects from denote original
        // storage, never a snapshot of it. Follow the first owning edge only.
        if (output and b.writableResult()) switch (ptr.kind) {
            .field, .list_index, .payload => b.result_operand = first,
            else => {},
        };
        var item_source: ?ItemSource = null;
        switch (ptr.kind) {
            .@"if" => {
                const previous = b.join;
                const arm = b.join_arm;
                b.join = id;
                b.join_arm = 0;
                defer {
                    b.join = previous;
                    b.join_arm = arm;
                }
                try b.ifOperands(w, ptr.kind.@"if");
            },
            .c_call => |x| try b.foreignArgs(w, id, x.args, null),
            .ptr_copy_items => |x| try b.foreignArgs(w, id, x.args, null),
            .c_pointer_call => |x| {
                try w.of(x.through);
                try b.foreignArgs(w, id, x.args, if (x.target == .export_fn) x.target.export_fn else null);
            },
            .hash => |x| {
                const before = b.tail;
                try b.borrowOperand(w, x.operand);
                try b.point(id, .expression_end, 0, &.{}, before);
                b.tail = before;
            },
            .array_lit => |items| try b.aggregate(w, items, true, null),
            .borrowed_items => |items| try b.aggregate(w, items, false, null),
            .binary => |e| {
                try b.borrowOperand(w, e.lhs);
                // The bypass acquires nothing on the RHS. When the RHS
                // runs, its guarded drops belong to the full expression.
                if (e.op == .@"and" or e.op == .@"or")
                    try b.point(id, .bypass, 0, &.{}, b.tail);
                try b.borrowOperand(w, e.rhs);
            },
            // Reading a member of a new owner borrows it to the end of the
            // full expression. Only a checked take transfers the wrapper.
            .field => |e| try b.borrowOperand(w, e.object),
            // A read witness borrows its concrete receiver through the same
            // full expression as the interface argument.
            .dyn => |e| if (e.borrowed) try w.of(e.operand) else try b.borrowOperand(w, e.operand),
            .own_items => |source| {
                try w.of(source);
                item_source = .{ .site = first, .owns = b.ownsValue(source) };
            },
            .payload, .error_of => |x| if (ptr.intent.take) try w.of(x) else try b.borrowOperand(w, x),
            .format => |e| {
                try b.borrowOperand(w, e.value);
                try w.of(e.out);
            },
            .clone => |e| try b.borrowOperand(w, e.operand),
            .array_filled => |e| try b.borrowOperand(w, e.value),
            .ptr_try_fill_bytes => |e| {
                try w.of(e.ptr);
                try w.of(e.count);
                try b.borrowOperand(w, e.seed);
            },
            .str_len, .str_bytes, .bytes_str, .as_slice, .array_slice => |e| try b.borrowOperand(w, e),
            .parse => |text| try b.borrowOperand(w, text),
            .list_index => |e| {
                try b.borrowOperand(w, e.object);
                try w.of(e.at);
            },
            inline .str_slice, .list_slice => |e| {
                try b.borrowOperand(w, e.object);
                try w.of(e.start);
                try w.of(e.end);
            },
            .interp => |text| try b.interpolation(w, id, text),
            .struct_lit => |x| try b.aggregate(w, x.fields, !(x.view or x.borrowed), .{ .object = id }),
            .variant => |x| try b.aggregate(w, x.fields, !x.borrowed, .{ .object = id, .variant = x.index }),
            .ref => |x| {
                const place = try b.projectPath(w, b.bindings.items[x.local].place, x.path, id);
                b.valueRow(id).setPlace(place);
            },
            .default => |x| {
                try w.of(x.optional);
                const alt = b.next();
                try w.of(x.alt);
                try b.joinInput(id, 0, first, .unwrap);
                try b.joinInput(id, 1, alt, .pass);
            },
            else => try w.parts(ptr.kind),
        }
        switch (ptr.kind) {
            .place_bound => {
                const then_site: F.OccId = @fromBackingInt(b.occurrences.items[@backingInt(first)].end);
                if (b.valueRow(then_site).place()) |place| b.valueRow(id).setPlace(place);
            },
            .field, .payload, .error_of, .list_index, .ptr_read, .ptr_at => {
                const next_operand: F.OccId = @fromBackingInt(b.occurrences.items[@backingInt(first)].end);
                const step: F.Projection.Step = switch (ptr.kind) {
                    .field => |f| if (f.arm) |arm| .{ .variant_field = .{ .variant = arm.index, .field = f.index } } else .{ .field = f.index },
                    .payload => .payload,
                    .error_of => .error_arm,
                    .list_index => .{ .item = next_operand },
                    .ptr_read => .indirection,
                    .ptr_at => .{ .raw_item = next_operand },
                    else => unreachable,
                };
                const through_pointer = step == .indirection or step == .raw_item;
                const raw_base = if (through_pointer) null else b.valueRow(first).rawSource();
                // An index that runs code can write the pointee. Unless it is
                // a literal or a local, snapshot the array before evaluating it.
                const raw_projection = raw_base != null and (step != .item or switch (ptr.kind.list_index.at.index.kind) {
                    .int, .local => true,
                    else => false,
                });
                const base: @FieldType(F.Projection, "base") = if (through_pointer)
                    .{ .operand = first }
                else if (raw_projection)
                    .{ .place = raw_base.? }
                else
                    b.operandBase(first);
                if (step == .field and !ptr.intent.run_base) b.checkRunField(id, base, step.field);
                const place = try b.projection(.{ .base = base, .step = step, .result = id });
                if (raw_projection or (step == .indirection and b.c.isPlain(ptr.type))) {
                    b.valueRow(id).setRawSource(place);
                } else b.valueRow(id).setPlace(place);
            },
            else => {},
        }
        switch (ptr.kind) {
            .wrap => try b.conversion(id, first, .inject_optional),
            .ok => |x| if (x != null) try b.conversion(id, first, .inject_success),
            .fail => try b.conversion(id, first, .inject_error),
            .dyn, .upcast => try b.conversion(id, first, .erase_interface),
            .payload => try b.conversion(id, first, if (ptr.intent.take) .take else .unwrap),
            // A whole writable reservation can replace an initially
            // non-owning descriptor (such as a String literal). From this
            // point the cell, not the callee's argument, owes the drop.
            .ref => |r| if (!r.copied and r.path.len == 0 and b.drops(r.local)) {
                try b.expectAt(id, .acquisition, .{ .target = .{ .binding = @fromBackingInt(r.local) }, .kind = .set_live });
                try b.point(id, .acquisition, 0, &.{.{ .target = .{ .binding = @fromBackingInt(r.local) }, .kind = .set_live }}, b.tail);
            },
            .moved => |i| if (b.drops(i)) {
                const binding: F.Target = .{ .binding = @fromBackingInt(i) };
                try b.expectAt(id, .take, .{ .target = binding, .kind = .clear_live });
                try b.point(id, .take, 0, &.{.{ .target = binding, .kind = .clear_live }}, b.tail);
            },
            .taken => |taken| {
                const l = b.c.locals.items[taken.local];
                for (l.parts, 0..) |path, i| if (C.Part.eqlPath(path, taken.path)) {
                    const target: F.Target = .{ .part = .{ .root = @fromBackingInt(taken.local), .ordinal = @intCast(i) } };
                    const steps = [_]F.Action{
                        .{ .target = target, .kind = .release_storage },
                        .{ .target = target, .kind = .clear_live },
                    };
                    const release = b.indirectPart(l.type, path);
                    if (release) try b.expectAt(id, .take, .{ .target = target, .kind = .release_storage });
                    try b.expectAt(id, .take, .{ .target = target, .kind = .clear_live });
                    try b.point(id, .take, 0, steps[@intFromBool(!release)..], b.tail);
                    break;
                };
            },
            .taken_from => |taken| {
                const root = try b.pendingOwner(first, .expression, .borrowed);
                try b.parts.append(b.rowAlloc(), .{ .root = root, .paths = try b.arena.dupe([]const C.Part, &.{taken.path}) });
                const owner: F.Target = .{ .temporary = first };
                const member: F.Target = .{ .part = .{ .root = root, .ordinal = 0 } };
                try b.point(first, .acquisition, 0, &.{
                    .{ .target = owner, .kind = .set_live },
                    .{ .target = member, .kind = .set_live },
                }, b.tail);
                const indirect = b.indirectPart(taken.object.type, taken.path);
                try b.expectAt(first, .acquisition, .{ .target = owner, .kind = .set_live });
                try b.expectAt(first, .acquisition, .{ .target = member, .kind = .set_live });
                if (indirect) try b.expectAt(id, .take, .{ .target = member, .kind = .release_storage });
                try b.expectAt(id, .take, .{ .target = member, .kind = .clear_live });
                const steps = [_]F.Action{
                    .{ .target = member, .kind = .release_storage },
                    .{ .target = member, .kind = .clear_live },
                };
                try b.point(id, .take, 0, steps[@intFromBool(!indirect)..], b.tail);
                try b.keepExpressionOwner(owner);
            },
            // The new String takes over the List's bytes.
            .list_str => if (b.inventory != null) try b.handed.put(b.rowAlloc(), first, {}),
            .@"try" => |tr| {
                // The success value is the `try`'s own; its error has a row below.
                if (b.inventory != null) try b.handed.put(b.rowAlloc(), first, {});
                // The failure edge acquires only the error arm. A failed
                // test consumes it for its diagnostic; a function returns it.
                if (tr.operand.type.isUnion() and !b.c.isPlain(tr.operand.type.unionError())) {
                    const begin: F.Point = .{ .site = id, .role = .failed_try };
                    const error_place = try b.projection(.{ .base = .{ .operand = first }, .step = .error_arm });
                    const target: F.Target = .{ .projection = error_place };
                    const flow: F.Action = .{ .target = target, .kind = if (tr.ret == null) .drop else .transfer };
                    try b.storage.append(b.rowAlloc(), .{ .place = error_place, .begin = begin, .extent = .expression, .acquisition = .{ .error_payload = first } });
                    try b.expectAt(id, .failed_try, flow);
                    try b.point(id, .failed_try, 0, &.{flow}, Path.empty);
                } else try b.point(id, .failed_try, 0, &.{}, Path.empty);
            },
            // Taking `.error` consumes the whole result. When it holds a
            // value, the error is absent and the owned success drops here.
            .error_of => |x| {
                try b.conversion(id, first, if (ptr.intent.take) .take else .unwrap);
                try b.point(id, .present, 0, &.{}, b.tail);
                if (ptr.intent.take and b.exprMode(x) == .value and !b.c.isPlain(x.type.unionValue())) {
                    const success = try b.projection(.{ .base = .{ .operand = first }, .step = .payload });
                    const drop: F.Action = .{ .target = .{ .projection = success }, .kind = .drop };
                    try b.expectAt(id, .absent, drop);
                    try b.point(id, .absent, 0, &.{drop}, b.tail);
                } else try b.point(id, .absent, 0, &.{}, b.tail);
            },
            .anon => |i| try b.lexical(id, b.anons[i]),
            .binary => |bin| if (bin.op == .@"and" or bin.op == .@"or") {
                const rhs: F.OccId = @fromBackingInt(b.occurrences.items[@backingInt(first)].end);
                try b.joinInput(id, 0, first, .pass);
                try b.joinInput(id, 1, rhs, .pass);
            } else if ((bin.op == .eq or bin.op == .ne) and (bin.lhs.kind == .null or bin.rhs.kind == .null)) {
                // The input is the value whose presence is tested, not the absent literal.
                const input: F.OccId = if (bin.lhs.kind == .null) @fromBackingInt(b.occurrences.items[@backingInt(first)].end) else first;
                try b.boundaries.append(b.rowAlloc(), .{ .site = id, .role = .null_test, .input = input, .destination = .{ .join = id } });
            },
            .default => {
                try b.point(id, .present, 0, &.{}, b.tail);
                try b.point(id, .absent, 0, &.{}, b.tail);
            },
            else => {},
        }
        if (ptr.run_item) |take| {
            const prefix = if (b.prefix) |*p| p else b.badRun(id, take.run, "take has no forward traversal");
            if (prefix.run != take.run or prefix.index != take.index or prefix.seen)
                b.badRun(id, take.run, "take does not execute once at the start of a forward pass");
            prefix.seen = true;
            try b.recordRun(id, take.run, .{ .take_prefix = .{ .traversal = prefix.site, .index = @fromBackingInt(take.index) } });
        }
        b.item_source = item_source;
        b.close(id);
    }

    fn checkRunField(b: *Builder, site: F.OccId, base: @FieldType(F.Projection, "base"), field: u32) void {
        if (base != .place) return;
        const local = @backingInt(base.place);
        if (local >= b.c.locals.items.len) return;
        const decl = b.c.locals.items[local];
        if (!decl.own_param or !b.c.table.list.isSlice(decl.type)) return;
        if (b.c.table.list.listOf(decl.type)) |shape| {
            if (field == shape.items) b.badRun(site, local, "raw pointer escapes the item run");
        }
    }

    fn badRun(b: *const Builder, site: F.OccId, run: u32, why: []const u8) noreturn {
        std.debug.print("invalid facts: {s}:{s}: item run {d}, edge {d}: {s}\n", .{
            b.c.src.name, if (b.c.sig) |sig| sig.name else "anonymous body", run, @backingInt(site), why,
        });
        @panic("invalid item run effect");
    }

    fn recordRun(b: *Builder, site: F.OccId, run: u32, effect: @FieldType(F.RunEffect, "effect")) Error!void {
        const binding: F.BindingId = @fromBackingInt(run);
        const role: F.Point.Role = switch (effect) {
            .adopt => .call_invoke,
            .take_prefix => .take,
        };
        try b.run_effects.append(b.rowAlloc(), .{ .point = .{ .site = site, .role = role }, .run = binding, .effect = effect });
        const prefix = F.Action{ .target = .{ .binding = binding }, .kind = .advance_cursor };
        const adopt = [_]F.Action{
            .{ .target = .{ .binding = binding }, .kind = .transfer },
            .{ .target = .{ .binding = binding }, .kind = .clear_live },
        };
        if (effect == .adopt) {
            try b.expectAt(site, role, .{ .target = .{ .binding = binding }, .kind = .transfer });
            try b.expectAt(site, role, .{ .target = .{ .binding = binding }, .kind = .clear_live });
        } else try b.expectAt(site, role, .{ .target = .{ .binding = binding }, .kind = .advance_cursor });
        try b.point(site, role, 0, if (effect == .adopt) &adopt else &.{prefix}, b.tail);
    }

    fn foreignArgs(b: *Builder, w: Walk, site: F.OccId, args: []const C.CArg, export_sig: ?*const C.ExportFn) Error!void {
        for (args, 0..) |arg, i| {
            const input = if (arg == .null) F.OccId.root else b.next();
            try w.of(arg);
            switch (arg) {
                .string => |v| try b.borrowOwner(input, v),
                .counted => |v| if (v.value.type == .string and !v.by_ref) try b.borrowOwner(input, v.value),
                else => {},
            }
            const how: F.Boundary.ForeignOperand = switch (arg) {
                .value => if (export_sig) |sig| switch (sig.kinds[i].kind) {
                    .pointer, .handle => .place_address,
                    else => .value,
                } else .value,
                .null => .null_pointer,
                .pointer => .pointer,
                .read => .snapshot_address,
                .borrowed => .place_address,
                .context => .callback_context,
                .items => .items,
                .string => .string,
                .counted => |x| if (x.by_ref) .counted_address else .counted,
            };
            const mode: Mode = switch (how) {
                .value => .copy,
                .null_pointer, .pointer => .value,
                .snapshot_address, .callback_context => .read_place,
                .place_address, .counted_address => .write_place,
                .items => if (b.c.fact_intents.get(arg.items) == .write_view) .write_view else .read_view,
                .string, .counted => .read_view,
            };
            try b.boundaries.append(b.rowAlloc(), .{
                .site = site,
                .ordinal = @intCast(i),
                .role = .foreign_argument,
                .input = input,
                .destination = .{ .mode = mode },
                .foreign = how,
                .adjustment = switch (how) {
                    .value, .snapshot_address => .copy,
                    .null_pointer, .pointer => .pass,
                    else => .borrow,
                },
                .write_back = switch (arg) {
                    .borrowed => |value| value.intent.write_back,
                    .value => |value| how == .place_address and value.intent.write_back,
                    .counted => |counted| counted.by_ref and counted.value.intent.write_back,
                    else => false,
                },
            });
        }
    }

    fn condition(b: *Builder, w: Walk, test_value: *C.Expr) Error!void {
        const before = b.tail;
        const site = b.next();
        try w.of(test_value);
        if (b.tail.plan != before.plan or b.tail.debt != before.debt)
            try b.point(site, .expression_end, 0, &.{}, before);
        b.tail = before;
    }

    fn ifOperands(b: *Builder, w: Walk, branch: C.If) Error!void {
        // Occurrences still follow checked field order; each condition is a
        // full expression, ending before the next condition or any arm runs.
        for (branch.conds) |test_value| try b.condition(w, test_value);
        try w.of(branch.blocks);
    }

    fn borrowOperand(b: *Builder, w: Walk, operand: *C.Expr) Error!void {
        const input = b.next();
        try w.of(operand);
        try b.borrowOwner(input, operand);
    }

    fn borrowOwner(b: *Builder, input: F.OccId, operand: *const C.Expr) Error!void {
        if (!b.ownsValue(operand)) return;
        _ = try b.pendingOwner(input, .expression, .borrowed);
        const target: F.Target = .{ .temporary = input };
        try b.expectAt(input, .acquisition, .{ .target = target, .kind = .set_live });
        try b.point(input, .acquisition, 0, &.{.{ .target = target, .kind = .set_live }}, b.tail);
        try b.keepExpressionOwner(target);
    }

    fn interpolation(b: *Builder, w: Walk, id: F.OccId, text: @FieldType(C.Expr.Kind, "interp")) Error!void {
        const before = b.tail;
        const builder = if (text.out) |out| none: {
            try w.of(out);
            break :none null;
        } else fresh: {
            const storage = try b.temporary(id, .text_builder, .{ .site = id, .role = .begin_expression }, .expression, .{ .text_builder = id });
            try b.acquireDuty(.{ .target = .{ .storage = storage }, .resource = .allocation });
            try b.keep(.{ .target = .{ .storage = storage }, .kind = .release_storage });
            break :fresh storage;
        };
        for (text.pieces) |piece| switch (piece) {
            .bytes => {},
            .value => |e| {
                try b.borrowOperand(w, e.expr);
                try w.of(e.width);
                try w.of(e.places);
            },
        };
        try b.keepOnlyExpressionTails(before);
        if (builder) |storage| {
            const transfer: F.Action = .{ .target = .{ .storage = storage }, .kind = .transfer };
            try b.expectAt(id, .expression_finish, transfer);
            try b.point(id, .expression_finish, 0, &.{transfer}, b.tail);
        }
    }

    const Components = struct { object: F.OccId, variant: ?u32 = null };

    fn aggregate(b: *Builder, w: Walk, fields: []*C.Expr, owned: bool, members: ?Components) Error!void {
        const before = b.tail;
        for (fields, 0..) |field, i| {
            const operand = b.next();
            if (owned) try w.of(field) else try b.borrowOperand(w, field);
            if (members) |m| if (b.c.viewType(field.type)) try b.components.append(b.rowAlloc(), .{
                .object = m.object,
                .input = operand,
                .step = if (m.variant) |v| .{ .variant_field = .{ .variant = v, .field = @intCast(i) } } else .{ .field = @intCast(i) },
            });
            if (owned and b.inventory != null) try b.handed.put(b.rowAlloc(), operand, {});
            if (owned and i + 1 < fields.len and b.ownsValue(field)) {
                _ = try b.pendingOwner(operand, .expression, .operand);
                try b.keep(.{ .target = .{ .temporary = operand }, .kind = .drop });
            }
        }
        try b.keepOnlyExpressionTails(before);
    }

    fn indirectPart(b: *const Builder, root: C.Type, fields: []const C.Part) bool {
        var t = root;
        var indirect = false;
        for (fields) |p| {
            while (t.isOptional() or t.isUnion()) t = if (t.isOptional()) t.item() else t.unionValue();
            const ty = b.c.table.typeAt(t.namedIndex() orelse return false).*;
            const members = if (p.variant) |arm| ty.variantRecord(arm).fields else ty.fields;
            t = members[p.field].type;
            indirect = members[p.field].indirect;
        }
        return indirect;
    }

    const Signature = @import("tables.zig").Signature;

    fn formalAt(sig: ?*const Signature, indirect: ?@import("types.zig").Types.FuncType, i: usize) ?Signature.Param {
        if (sig) |s| return if (i < s.params.len) s.params[i] else null;
        if (indirect) |f| if (i < f.params.len) return .{ .name = "", .type = f.params[i], .own = f.modes[i] == .own, .mut = f.modes[i] == .mut };
        return null;
    }

    fn prepareItems(b: *Builder, items: @FieldType(C.Expr.Intent, "items"), source: ?ItemSource, input: F.OccId, call_site: F.OccId, extent: F.Extent, enqueue: ?F.Point, invoke: *std.ArrayList(F.Action), buffers: *std.ArrayList(F.Action)) Error!F.Boundary.ItemAdaptation {
        switch (items) {
            .array, .list => {
                const item_source = source orelse @panic("missing checked item source");
                const source_site = item_source.site;
                const owner = if (item_source.owns) try b.pendingOwner(source_site, extent, .operand) else null;
                if (owner != null) try b.keep(.{ .target = .{ .temporary = source_site }, .kind = .drop });
                // A task-held List lives whole in its record until the worker
                // is invoked; only then is it split into items and backing.
                if (items == .list) if (enqueue) |enq| {
                    const record = try b.temporary(source_site, .task_argument, enq, .task_group, .{ .task_argument = owner.? });
                    var start = enq;
                    start.role = .task_invoked;
                    const record_backing = try b.temporary(input, .item_backing, start, .task_group, .{ .list_backing = record });
                    return .{ .list = .{ .owner = owner.?, .backing = record_backing, .record = record } };
                };
                // A spawned call is invoked by the worker: the record's own
                // outcomes hand the items on.
                if (owner != null and enqueue == null) try invoke.append(b.scratch, .{ .target = .{ .temporary = source_site }, .kind = .transfer });
                if (items == .array)
                    return .{ .array = .{ .source = source_site, .owner = owner } };
                const backing_home = try b.temporary(input, .item_backing, .{ .site = call_site, .role = .call_invoke }, extent, .{ .list_backing = owner.? });
                try buffers.append(b.scratch, .{ .target = .{ .storage = backing_home }, .kind = .release_storage });
                return .{ .list = .{ .owner = owner.?, .backing = backing_home } };
            },
            .forward => {
                const owner = try b.temporary(input, .pending_owner, .{ .site = input, .role = .acquisition }, extent, .{ .item_run = input });
                const target: F.Target = .{ .temporary = input };
                try b.acquireDuty(.{ .target = target, .resource = .run });
                try b.keep(.{ .target = target, .kind = .drop_remainder });
                if (enqueue == null) try invoke.append(b.scratch, .{ .target = target, .kind = .transfer });
                return .{ .forward = owner };
            },
            .snapshot => {
                const backing_home = try b.temporary(input, .item_backing, .{ .site = input, .role = .acquisition }, extent, .{ .snapshot_backing = input });
                const release: F.Action = .{ .target = .{ .storage = backing_home }, .kind = .release_storage };
                try b.acquireDuty(.{ .target = .{ .storage = backing_home }, .resource = .allocation });
                try b.keep(release);
                try buffers.append(b.scratch, release);
                return .{ .snapshot = backing_home };
            },
        }
    }

    pub fn call(b: *Builder, w: Walk, c: C.Call) Error!void {
        const task_record = b.task_call;
        const task = if (task_record) |r| r.spawn else null;
        b.task_call = null;
        const before_operands = b.tail;
        const result_id = if (b.occurrences.items[@backingInt(b.current)].meta.role == .expression) b.current else null;
        const id = try b.open(.call, if (c.facts_result) |t| .{ .source = t } else null);
        const sig = if (c.through == null and c.func < b.c.table.sigCount()) b.c.table.sigAt(c.func) else null;
        const indirect = if (c.through) |callee| b.c.table.list.funcOf(callee.type) else null;
        var buffers: std.ArrayList(F.Action) = .empty;
        defer buffers.deinit(b.scratch);
        var invoke: std.ArrayList(F.Action) = .empty;
        defer invoke.deinit(b.scratch);
        for (c.args, 0..) |arg, i| {
            const input = b.next();
            const param = formalAt(sig, indirect, c.formal(@intCast(i)));
            const result_borrows_input = sig != null and sig.?.view == @as(u32, @intCast(i));
            if (result_borrows_input and param != null and !param.?.mut)
                b.origin_argument = input;
            if (task) |spawn| {
                if ((i < spawn.given.len and spawn.given[i]) or (param != null and param.?.own)) b.taken_operand = input;
            }
            try w.of(arg);
            // A task's record holds every owner its operands make, even one
            // the worker only borrows.
            const pending = task != null or i + 1 < c.args.len;
            const borrow_temporary = task == null and param != null and !param.?.own;
            const extent: F.Extent = if (task != null) .task_group else if (sig != null and sig.?.iterator) .call else .expression;
            const items: ?F.Boundary.ItemAdaptation = if (param != null and param.?.own and b.c.table.list.isSlice(arg.type))
                try b.prepareItems(arg.intent.items, b.item_source, input, id, extent, if (task_record) |r| F.TaskRecord.argumentPoint(r.site, .task_enqueue, @intCast(i)) else null, &invoke, &buffers)
            else
                null;
            const owner_home = items == null and (pending or borrow_temporary or (param != null and param.?.own)) and b.ownsValue(arg);
            if (owner_home) {
                _ = try b.pendingOwner(input, extent, if (borrow_temporary) .borrowed else .operand);
                const drop: F.Action = .{ .target = .{ .temporary = input }, .kind = .drop };
                if (borrow_temporary) {
                    try b.expectAt(input, .acquisition, .{ .target = .{ .temporary = input }, .kind = .set_live });
                    try b.point(input, .acquisition, 0, &.{.{ .target = drop.target, .kind = .set_live }}, b.tail);
                    try b.keepExpressionOwner(drop.target);
                } else {
                    try b.keep(drop);
                    if (task == null) {
                        try b.expectAt(id, .call_invoke, .{ .target = .{ .temporary = input }, .kind = .transfer });
                        try invoke.append(b.scratch, .{ .target = drop.target, .kind = .transfer });
                    }
                }
            }
            if (param) |formal| {
                // A read-only formal is a view or a copy by its declared type,
                // as the callee's binding is, even where an instance's
                // argument type is plain data.
                const mode: Mode = if (formal.borrowedCallback(b.c.table.list)) .callback else if (formal.mut and !b.c.table.list.isSlice(arg.type)) .write_place else if (formal.mut) .write_view else if (formal.own and b.c.table.list.isSlice(arg.type)) .item_run else if (formal.own) .value else if (result_borrows_input) .read_place else if (b.c.viewType(formal.type)) .read_view else .copy;
                // A result view can still reach the original items or bytes
                // after the copy of their descriptor is gone; a lane's view
                // reaches nothing.
                const can_materialize = if (result_borrows_input)
                    mode == .read_place and (V.descriptorLayout(arg.type, b.c.table.list.sliceItem(arg.type), .copy) != null or V.laneView(arg.type))
                else
                    mode == .read_view;
                // An injection of a projected static place has no place ID of
                // its own. Its tag does not give the payload a new extent.
                const needs_copy = task == null and (can_materialize or mode == .read_place) and
                    b.operandBase(input) == .operand and !staticBorrow(arg);
                try b.boundaries.append(b.rowAlloc(), .{
                    .site = id,
                    .ordinal = @intCast(i),
                    .role = .argument,
                    .input = input,
                    .destination = .{ .mode = mode },
                    .write_back = arg.intent.write_back,
                    .copied_at_turn = arg.intent.copied_at_turn,
                    .borrow_group = if (task) |spawn| @fromBackingInt(spawn.group) else null,
                    .materialize_argument = can_materialize and needs_copy,
                    .borrow_result = if (result_borrows_input) result_id else null,
                    .items = items,
                    .adjustment = if (mode == .callback) .adapt_callback else if (formal.own) .take else if (mode == .copy) .copy else .borrow,
                });
                // A place-less operand that owns nothing has no home of its
                // own, and the result can address the copy the callee borrows
                // (a descriptor's copy keeps only the original's pointer). The
                // copy is held as long as an owner would be: to the end of the
                // expression, or through every pass of an iterator. It owes
                // no cleanup. Literal absence, a nullable place, has nothing
                // to hold.
                if (mode == .read_place and needs_copy and !can_materialize and !owner_home and b.exprModeFor(arg, true) != .read_place_leaf)
                    _ = try b.temporary(input, .argument_home, .{ .site = input, .role = .acquisition }, extent, .cell);
            }
        }
        const after_operands = b.tail;
        // Indirect callees are evaluated before arguments, even though the
        // specialization walk numbers their owning edge last.
        b.tail = before_operands;
        try w.of(c.through);
        b.tail = after_operands;
        if (task == null) try b.keepOnlyExpressionTails(before_operands);
        if (invoke.items.len != 0) try b.point(id, .call_invoke, 0, invoke.items, b.tail);
        // Once invoked, the callee owns the items, but not their allocation.
        // This edge runs for either result tag, before a surrounding `try`.
        if (buffers.items.len != 0) {
            std.mem.reverse(F.Action, buffers.items);
            try b.point(id, .call_return, 0, buffers.items, b.tail);
        }
        b.close(id);
    }

    pub fn block(b: *Builder, w: Walk, stmts: []C.Stmt) Error!void {
        const before = b.tail;
        const id = try b.open(.block, null);
        for (stmts) |s| try w.of(s);
        try b.point(id, .scope_end, 0, &.{}, before);
        b.tail = before;
        b.close(id);
    }

    fn joinInput(b: *Builder, site: F.OccId, arm: u32, input: F.OccId, adjustment: @FieldType(F.Boundary, "adjustment")) !void {
        try b.boundaries.append(b.rowAlloc(), .{ .site = site, .ordinal = arm, .role = .join_input, .input = input, .destination = .{ .join = site }, .adjustment = adjustment });
    }

    fn conversion(b: *Builder, site: F.OccId, input: F.OccId, adjustment: @FieldType(F.Boundary, "adjustment")) !void {
        try b.boundaries.append(b.rowAlloc(), .{ .site = site, .role = .projection, .input = input, .destination = .{ .join = site }, .adjustment = adjustment });
    }

    pub fn branchBlock(b: *Builder, w: Walk, input: C.Block) Error!void {
        const parent = b.current;
        const arm = b.join_arm;
        const joins_here = b.join == parent;
        if (joins_here) b.join_arm += 1;
        const before = b.tail;
        const id = try b.open(.block, null);
        for (input.stmts) |s| try w.of(s);
        const value = b.next();
        try w.of(input.value);
        if (joins_here and input.value != null) try b.joinInput(parent, arm, value, .pass);
        try b.point(id, .scope_end, 0, &.{}, before);
        b.tail = before;
        b.close(id);
    }

    fn iterateBody(b: *Builder, w: Walk, id: F.OccId, loop: C.Iterate) Error!void {
        const before_call = b.tail;
        const call_site = b.next();
        try w.of(loop.call);
        const scope = try b.open(.block, null);
        const before = b.tail;
        const sig = if (loop.call.through == null and loop.call.func < b.c.table.sigCount()) b.c.table.sigAt(loop.call.func) else null;
        const mode: Mode = if (sig) |s| resultType(s.*).mode else .value;
        try b.iterator_passes.append(b.rowAlloc(), .{
            .site = id,
            .call = call_site,
            .scope = scope,
            .item = if (loop.item) |item| @fromBackingInt(item) else null,
            .index = if (loop.index) |index| @fromBackingInt(index) else null,
            .item_mode = mode,
            .caller = before.plan,
        });
        if (loop.index) |index| try b.beginStorage(scope, .install, index, .iterator_pass);
        b.loop_base = before;
        if (loop.item) |item| {
            try b.beginStorage(scope, .install, item, .iterator_pass);
            if (mode == .value and b.drops(item)) {
                try b.install(scope, .install, 0, item, true);
                try b.own(item);
            } else if (mode == .write_place) {
                try b.keep(.{ .target = .{ .binding = @fromBackingInt(item) }, .kind = .end_borrow });
            }
        } else if (mode == .value) {
            if (loop.call.facts_result) |t| if (!b.c.isPlain(t) and !b.c.table.list.isSlice(t)) {
                _ = try b.temporary(call_site, .pending_owner, .{ .site = scope, .role = .install }, .iterator_pass, .{ .owned_value = call_site });
                const target: F.Target = .{ .temporary = call_site };
                try b.expectAt(scope, .install, .{ .target = .{ .temporary = call_site }, .kind = .drop });
                try b.point(scope, .install, 0, &.{.{ .target = target, .kind = .drop }}, b.tail);
            };
        }
        for (loop.body) |s| try w.of(s);
        try b.point(scope, .scope_end, 0, &.{}, before);
        try b.point(id, .loop_backedge, 0, &.{}, before);
        b.tail = before;
        b.close(scope);
        // The pass sees the argument holds as part of its retained caller
        // prefix. Only the call's return edge unwinds them, before handling
        // either an ordinary loop exit or a return from the enclosing body.
        try b.point(call_site, .call_return, 0, &.{}, before_call);
        b.tail = before_call;
        try b.point(id, .loop_exhausted, 0, &.{}, before_call);
        try b.point(id, .iterator_returned, 0, &.{}, Path.empty);
    }

    fn builtinPass(b: *Builder, w: Walk, site: F.OccId, body: []C.Stmt, bindings: [2]?u32) Error!void {
        const caller = b.tail;
        b.loop_base = caller;
        const scope = try b.open(.block, null);
        for (bindings) |binding| if (binding) |local|
            try b.beginStorage(scope, .install, local, .iterator_pass);
        for (body) |s| try w.of(s);
        try b.point(scope, .scope_end, 0, &.{}, caller);
        try b.point(site, .loop_backedge, 0, &.{}, caller);
        b.tail = caller;
        b.close(scope);
        try b.point(site, .loop_exhausted, 0, &.{}, caller);
    }

    fn groupBody(b: *Builder, w: Walk, id: F.OccId, group: C.Group) Error!void {
        try w.of(group.cap);
        try w.of(group.limit);
        const target: F.Target = .{ .binding = @fromBackingInt(group.local) };
        const before = b.tail;
        const closing = [_]F.Action{ .{ .target = target, .kind = .close }, .{ .target = target, .kind = .end_borrow } };
        try b.acquireDuty(.{ .target = target, .resource = .group });
        try b.keepActions(&.{ .{ .target = target, .kind = .cancel }, .{ .target = target, .kind = .wait }, closing[0], closing[1] });
        const opened = b.tail;
        const scope = try b.open(.block, null);
        for (group.body) |s| try w.of(s);
        b.close(scope);
        const after = try b.appendActions(&closing);
        try b.expectAt(id, .group_success, .{ .target = target, .kind = .publish });
        try b.expectAt(id, .group_success, .{ .target = target, .kind = .close });
        try b.point(id, .group_success, 0, &.{ .{ .target = target, .kind = .wait }, .{ .target = target, .kind = .publish } }, opened);
        b.points.items[b.points.items.len - 1].after = after;
        if (group.fail != null) {
            try b.expectAt(id, .group_failure, .{ .target = target, .kind = .take_error });
            try b.expectAt(id, .group_failure, .{ .target = target, .kind = .close });
            try b.point(id, .group_failure, 0, &.{ .{ .target = target, .kind = .wait }, .{ .target = target, .kind = .take_error } }, opened);
            b.points.items[b.points.items.len - 1].after = after;
        }
        b.tail = before;
        try w.of(group.fail);
    }

    fn matchBody(b: *Builder, w: Walk, site: F.OccId, m: C.Match) Error!void {
        const subject = b.next();
        try w.of(m.subject);
        const before = b.tail;
        if (b.operandBase(subject) == .operand and !b.c.isPlain(m.subject.type)) {
            const home = try b.temporary(subject, .match_subject, .{ .site = subject, .role = .acquisition }, .match_, if (b.ownsValue(m.subject)) .{ .owned_value = subject } else .cell);
            const target: F.Target = .{ .temporary = subject };
            try b.keep(.{ .target = target, .kind = .end_storage });
            if (b.ownsValue(m.subject)) {
                try b.acquireDuty(.{ .target = target, .resource = .value });
                try b.keep(.{ .target = target, .kind = .drop });
            }
            b.valueRow(subject).setPlace(home);
        }
        try w.of(m.blocks);
        try w.of(m.null_block);
        try b.point(site, .scope_end, 0, &.{}, before);
        b.tail = before;
    }

    pub fn stmt(b: *Builder, w: Walk, s: C.Stmt) Error!void {
        const id = try b.open(.statement, null);
        const before = b.tail;
        const loop_base = b.loop_base;
        const is_loop = switch (s) {
            .loop, .range, .each, .iterate => true,
            else => false,
        };
        if (is_loop) b.loop_base = b.tail;
        defer b.loop_base = loop_base;
        const input = b.next();
        // A panic runs no cleanup: its message is never dropped or handed on.
        if (s == .panic and s.panic.message != null and b.inventory != null) try b.handed.put(b.rowAlloc(), input, {});
        switch (s) {
            .assign => |a| try b.assignment(w, a),
            .copy_run => |copy| {
                try b.borrowOperand(w, copy.src);
                const dest = try b.open(.destination, .{ .source = copy.type, .mode = .write_place });
                const base = b.bindings.items[copy.local].place;
                const place = try b.projectPath(w, base, copy.path, dest);
                b.valueRow(dest).setPlace(place);
                b.close(dest);
                try w.of(copy.start);
                try w.of(copy.end);
            },
            .iterate => |loop| try b.iterateBody(w, id, loop),
            .adopt_run => |transfer| try b.recordRun(id, transfer.run, .{ .adopt = @fromBackingInt(transfer.destination) }),
            .range => |loop| {
                const prev = b.prefix;
                defer b.prefix = prev;
                b.prefix = if (loop.prefix_run) |run| .{ .site = id, .run = run, .index = loop.counter.? } else null;
                try w.of(loop.start);
                try w.of(loop.end);
                try b.builtinPass(w, id, loop.body, .{ loop.counter, null });
            },
            .each => |loop| {
                try b.borrowOperand(w, loop.list);
                try b.builtinPass(w, id, loop.body, .{ loop.item, loop.index });
                try w.of(loop.chunk);
            },
            .@"if" => |branch| try b.ifOperands(w, branch),
            .loop => |loop| {
                if (loop.cond) |test_value| try b.condition(w, test_value);
                try b.builtinPass(w, id, loop.body, .{ null, null });
            },
            .ptr_write => |store| {
                try w.of(store.ptr);
                const operand = b.next();
                try w.of(store.value);
                if (b.ownsValue(store.value)) {
                    _ = try b.pendingOwner(operand, .expression, .immediate);
                    const target: F.Target = .{ .temporary = operand };
                    try b.expectAt(id, .install, .{ .target = target, .kind = .transfer });
                    try b.point(id, .install, 0, &.{.{ .target = target, .kind = .transfer }}, b.tail);
                }
            },
            .spawn => |spawn| try b.spawnRecord(w, id, spawn),
            .group => |g| try b.groupBody(w, id, g),
            .match => |m| try b.matchBody(w, id, m),
            .lock => |lock| {
                try w.of(lock.mutex);
                const unlocked = b.tail;
                try b.keep(.{ .target = .{ .binding = @fromBackingInt(lock.hold) }, .kind = .unlock });
                try w.of(lock.body);
                try b.point(id, .scope_end, 0, &.{}, unlocked);
                b.tail = unlocked;
            },
            .ret, .yield => {
                const operand: ?*C.Expr = switch (s) {
                    .ret => |r| r.value,
                    .yield => |y| y.value,
                    else => unreachable,
                };
                if (operand) |v| if (b.signature.result.mode != .value and b.resultAdjustment(v) == .borrow) {
                    b.result_operand = input;
                };
                defer b.result_operand = null;
                try w.parts(s);
            },
            else => try w.parts(s),
        }
        switch (s) {
            .local => |l| if (l.value) |v| try b.bind(id, input, l.local, v, .binding),
            .ret => |r| if (r.value != null) try b.boundaries.append(b.rowAlloc(), .{
                .site = id,
                .role = .returned,
                .input = input,
                .destination = .{ .mode = b.signature.result.mode },
                .adjustment = b.resultAdjustment(r.value.?),
            }),
            .yield => |y| try b.boundaries.append(b.rowAlloc(), .{
                .site = id,
                .role = .yielded,
                .input = input,
                .destination = .{ .mode = b.signature.result.mode },
                .adjustment = b.resultAdjustment(y.value),
            }),
            else => {},
        }
        if (s == .local) {
            try b.point(id, .expression_end, 0, &.{}, before);
            b.tail = before;
        }
        switch (s) {
            .local => |l| {
                const owns = b.drops(l.local);
                if (owns or !selectsPlace(b.c.locals.items[l.local])) try b.beginStorage(id, .install, l.local, .scope);
                if (owns) {
                    try b.install(id, .install, 0, l.local, if (l.value) |v| b.ownsValue(v) else false);
                    try b.own(l.local);
                }
                if (l.value != null and b.c.locals.items[l.local].binding != null) {
                    const mode = b.bindings.items[l.local].mode;
                    switch (mode) {
                        .read_place, .write_place, .write_place_leaf, .write_view => try b.keep(.{
                            .target = .{ .binding = @fromBackingInt(l.local) },
                            .kind = .end_borrow,
                        }),
                        else => {},
                    }
                }
            },
            .iterate => |loop| try b.iterator(id, loop),
            .ret => try b.point(id, .returned, 0, &.{}, Path.empty),
            .yield => {
                const borrow = b.signature.result.mode != .value;
                const end = [_]F.Action{.{ .target = .{ .temporary = input }, .kind = .end_borrow }};
                try b.point(id, .yielded, 0, &.{}, b.tail);
                try b.point(id, .resumed, 0, if (borrow) &end else &.{}, b.tail);
                try b.point(id, .stopped, 0, if (borrow) &end else &.{}, Path.empty);
            },
            .@"break" => try b.point(id, .break_, 0, &.{}, b.loop_base),
            .@"continue" => try b.point(id, .continue_, 0, &.{}, b.loop_base),
            .panic => try b.points.append(b.rowAlloc(), .{ .point = .{ .site = id, .role = .fatal } }),
            else => {},
        }
        const discard = switch (s) {
            .eval, .debug_print => |e| b.ownsValue(e),
            .call => |call_| call_.facts_result != null,
            else => false,
        };
        if (discard) {
            _ = try b.pendingOwner(input, .expression, .immediate);
            try b.expectAt(id, .expression_end, .{ .target = .{ .temporary = input }, .kind = .drop });
        }
        if (s != .local) {
            try b.point(id, .expression_end, 0, if (discard) &.{.{ .target = .{ .temporary = input }, .kind = .drop }} else &.{}, before);
            b.tail = before;
        }
        b.close(id);
    }

    pub fn assignment(b: *Builder, w: Walk, a: C.Assign) Error!void {
        const decl = b.c.locals.items[a.local];
        if (decl.own_param and b.c.table.list.isSlice(decl.type))
            if (rawRunWriteViolation(a)) |why| b.badRun(b.current, a.local, why);
        const before = b.tail;
        const statement = b.current;
        var input: F.OccId = undefined;
        if (a.rhsFirst()) {
            input = b.next();
            try w.of(a.value);
            if ((a.path.len != 0 or a.bind != null) and b.ownsValue(a.value)) {
                _ = try b.pendingOwner(input, .expression, .operand);
                try b.keep(.{ .target = .{ .temporary = input }, .kind = .drop });
            }
        }
        const id = try b.open(.destination, .{ .source = a.type, .mode = .write_place });
        const selected = selectsPlace(b.c.locals.items[a.local]);
        const defines_selection = selected and a.path.len == 0 and a.bind == null;
        const base = b.bindings.items[a.local].place;
        try w.of(a.bind);
        const place = try b.projectPath(w, base, a.path, id);
        if (!defines_selection) b.valueRow(id).setPlace(place);
        b.close(id);
        if (!a.rhsFirst()) {
            input = b.next();
            try w.of(a.value);
        }
        // The installed value passes to the destination; borrowed operands
        // still owe their ordinary full-expression cleanup.
        try b.keepOnlyExpressionTails(before);
        if (defines_selection) {
            try b.bind(statement, input, a.local, a.value, .store);
        } else {
            try b.boundaries.append(b.rowAlloc(), .{ .site = statement, .role = .store, .input = input, .destination = .{ .place = id }, .adjustment = if (b.ownsValue(a.value)) .take else .pass });
        }
        try b.replace(statement, a, place);
    }

    fn bind(b: *Builder, site: F.OccId, input: F.OccId, local: u32, value: *const C.Expr, role: @FieldType(F.Boundary, "role")) !void {
        var edge: F.Boundary = .{ .site = site, .input = input, .role = role, .destination = .{ .binding = @fromBackingInt(local) } };
        if (selectsPlace(b.c.locals.items[local])) {
            const own_value = b.ownsValue(value);
            edge.select = if (own_value) .home else .operand;
            edge.adjustment = if (own_value) .take else .pass;
        }
        try b.boundaries.append(b.rowAlloc(), edge);
    }

    fn writableResult(b: *const Builder) bool {
        return switch (b.signature.result.mode) {
            .write_place, .write_place_leaf, .write_place_success => true,
            else => false,
        };
    }

    fn resultAdjustment(b: *Builder, value: *const C.Expr) @FieldType(F.Boundary, "adjustment") {
        const output = if (b.signature.result.mode == .value) .by_value else value.intent.output;
        return switch (output) {
            .borrow, .borrow_success => .borrow,
            .forward => .pass,
            .by_value => if (b.ownsValue(value)) .take else .pass,
        };
    }

    /// An injected tag does not change the origin, and indexing an inline
    /// array or projecting one of its items' fields stays in that storage.
    fn staticBorrow(value: *const C.Expr) bool {
        var operand = value;
        while (!operand.constant_array) operand = switch (operand.kind) {
            .wrap => |payload| payload,
            .list_index => |item| item.object,
            .field => |field| field.object,
            else => return false,
        };
        return true;
    }

    /// An array of constants (a `const` array of String literals) owns nothing.
    fn staticArray(b: *Builder, value: *const C.Expr) bool {
        if (value.kind != .array_lit) return false;
        for (value.kind.array_lit) |item| if (b.ownsValue(item)) return false;
        return true;
    }

    fn ownsValue(b: *Builder, value: *const C.Expr) bool {
        if (value.kind == .array_lit and (value.constant_array or value.kind.array_lit.len == 0)) return false;
        if (b.c.isPlain(value.type) or b.c.table.list.isSlice(value.type)) return false;
        // A wrapper by itself doesn't create an owner. The active arm
        // carries the payload's obligation (or no obligation for a literal).
        const stack = @import("../host/fresh_stack.zig");
        if (stack.low()) return stack.call(ownsValue, .{ b, value });
        return switch (value.kind) {
            .wrap, .fail => |x| b.ownsValue(x),
            .ok => |x| if (x) |v| b.ownsValue(v) else false,
            // The success of an `in` call can borrow, but its error is still
            // delivered by value. The actual tag selects the drop at runtime.
            .call => if (value.type.isUnion() and !b.c.isPlain(value.type.unionError())) true else !b.c.fact_intents.contains(value) and b.exprMode(value) == .value,
            .taken_from => true,
            .payload, .error_of => value.intent.take,
            .string, .null, .field, .local, .ptr_at, .list_index => false,
            else => !b.c.fact_intents.contains(value) and b.exprMode(value) == .value,
        };
    }

    fn replace(b: *Builder, site: F.OccId, a: C.Assign, place: F.PlaceId) Error!void {
        const binding: F.BindingId = @fromBackingInt(a.local);
        if (a.path.len == 0 and a.bind == null and b.drops(a.local)) {
            try b.expectAt(site, .before_replace, .{ .target = .{ .binding = binding }, .kind = .drop, .guard = .live });
            try b.point(site, .before_replace, 0, &.{.{ .target = .{ .binding = binding }, .kind = .drop, .guard = .live }}, b.tail);
            try b.install(site, .install, 0, a.local, b.ownsValue(a.value));
            return;
        }
        if (a.path.len == 0 and a.bind == null and b.bindings.items[a.local].mode != .write_place) return;
        const tracked = b.c.locals.items[a.local].parts;
        var steps = a.path;
        while (steps.len != 0 and steps[0] == .payload) steps = steps[1..];
        const start = b.replacement_parts.items.len;
        var exact: ?u32 = null;
        for (tracked, 0..) |part, i| {
            if (part.len < steps.len) continue;
            for (steps, part[0..steps.len]) |step, member| {
                const match = switch (step) {
                    .field => |f| member.variant == null and member.field == f,
                    .variant_field => |f| member.variant == f.arm.index and member.field == f.index,
                    else => false,
                };
                if (!match) break;
            } else {
                if (part.len == steps.len) exact = @intCast(i) else try b.replacement_parts.append(b.rowAlloc(), @intCast(i));
            }
        }
        const end = b.replacement_parts.items.len;
        const needs_drop = !b.c.isPlain(a.type) and !b.c.table.list.isSlice(a.type);
        if (!needs_drop and exact == null and start == end) return;
        const target: F.Target = if (exact) |i| .{ .part = .{ .root = @fromBackingInt(@backingInt(binding)), .ordinal = i } } else .{ .projection = place };
        if (a.path.len != 0) try b.replacements.append(b.rowAlloc(), .{
            .site = site,
            .target = place,
            .root = @fromBackingInt(a.local),
            .exact = exact,
            .descendants = span(start, end),
            .rebuild_indirect = if (exact) |i| b.indirectPart(b.c.locals.items[a.local].type, tracked[i]) else false,
        });
        if (needs_drop) {
            try b.expectAt(site, .before_replace, .{ .target = target, .kind = .drop, .guard = if (exact != null) .live else .always });
            try b.point(site, .before_replace, 0, &.{.{ .target = target, .kind = .drop, .guard = if (exact != null) .live else .always }}, b.tail);
        }
        const install_start = b.actions.items.len;
        if (exact != null) {
            try b.expectAt(site, .install, .{ .target = target, .kind = .set_live });
            try b.actions.append(b.rowAlloc(), .{ .target = target, .kind = .set_live });
        }
        for (b.replacement_parts.items[start..end]) |i| {
            const descendant: F.Target = .{ .part = .{ .root = @fromBackingInt(a.local), .ordinal = i } };
            try b.expectAt(site, .install, .{ .target = descendant, .kind = .set_live });
            try b.actions.append(b.rowAlloc(), .{ .target = descendant, .kind = .set_live });
        }
        if (b.actions.items.len != install_start) try b.points.append(b.rowAlloc(), .{
            .point = .{ .site = site, .role = .install },
            .actions = span(install_start, b.actions.items.len),
        });
    }

    fn drops(b: *const Builder, id: u32) bool {
        return b.bindings.items[id].drops;
    }

    fn point(b: *Builder, site: F.OccId, role: F.Point.Role, ordinal: u32, actions: []const F.Action, stop: Path) !void {
        const checkpoint: F.Point = .{ .site = site, .role = role, .ordinal = ordinal };
        if (b.inventory) |*i| try i.edge(checkpoint, b.tail.debt, stop.debt);
        if (actions.len == 0 and b.tail.plan == stop.plan) switch (role) {
            .expression_end => return,
            .scope_end => switch (b.occurrences.items[@backingInt(site)].meta.role) {
                .root, .block => return,
                else => {},
            },
            else => {},
        };
        const rows = try b.appendActions(actions);
        try b.points.append(b.rowAlloc(), .{
            .point = checkpoint,
            .actions = rows,
            .head = b.tail.plan,
            .stop = stop.plan,
        });
    }

    fn install(b: *Builder, site: F.OccId, role: F.Point.Role, ordinal: u32, local: u32, live: bool) !void {
        const start = b.actions.items.len;
        const binding: F.BindingId = @fromBackingInt(local);
        const kind: @FieldType(F.Action, "kind") = if (live) .set_live else .clear_live;
        try b.expectOrdinal(site, role, ordinal, .{ .target = .{ .binding = binding }, .kind = kind });
        try b.actions.append(b.rowAlloc(), .{ .target = .{ .binding = binding }, .kind = kind });
        for (b.c.locals.items[local].parts, 0..) |_, i| {
            // The whole flag guards all parts until the first install. A new
            // cell starts with no individually moved parts.
            const part: F.Target = .{ .part = .{ .root = @fromBackingInt(local), .ordinal = @intCast(i) } };
            try b.expectOrdinal(site, role, ordinal, .{ .target = part, .kind = .set_live });
            try b.actions.append(b.rowAlloc(), .{ .target = part, .kind = .set_live });
        }
        try b.points.append(b.rowAlloc(), .{ .point = .{ .site = site, .role = role, .ordinal = ordinal }, .actions = span(start, b.actions.items.len) });
    }

    fn appendActions(b: *Builder, actions: []const F.Action) !F.Range {
        const begin = b.actions.items.len;
        try b.actions.appendSlice(b.rowAlloc(), actions);
        return span(begin, b.actions.items.len);
    }

    fn keepActions(b: *Builder, actions: []const F.Action) !void {
        const rows = try b.appendActions(actions);
        try b.tails.append(b.rowAlloc(), .{ .parent = b.tail.plan, .actions = rows });
        b.tail.plan = @fromBackingInt(@intCast(b.tails.items.len));
    }

    fn keep(b: *Builder, action: F.Action) !void {
        try b.keepActions(&.{action});
    }

    fn keepExpressionOwner(b: *Builder, target: F.Target) !void {
        try b.keepActions(&.{
            .{ .target = target, .kind = .drop, .guard = .live },
            .{ .target = target, .kind = .clear_live },
        });
        try b.expression_tails.put(b.rowAlloc(), b.tail.plan, {});
    }

    // Pending operands handed on by calls and aggregates no longer need an
    // unwind action. Keep the other temporaries through the full expression.
    fn keepOnlyExpressionTails(b: *Builder, before: Path) !void {
        if (b.inventory) |*i| b.tail.debt = try i.commit(b.tail.debt, before.debt);
        var cursor = b.tail.plan;
        while (cursor != before.plan and b.expression_tails.contains(cursor))
            cursor = b.tails.items[@backingInt(cursor) - 1].parent;
        if (cursor == before.plan) return;
        var kept: std.ArrayList(F.Range) = .empty;
        defer kept.deinit(b.scratch);
        cursor = b.tail.plan;
        while (cursor != before.plan) {
            const entry = b.tails.items[@backingInt(cursor) - 1];
            if (b.expression_tails.contains(cursor)) try kept.append(b.scratch, entry.actions);
            cursor = entry.parent;
        }
        b.tail.plan = before.plan;
        while (kept.pop()) |actions| {
            try b.tails.append(b.rowAlloc(), .{ .parent = b.tail.plan, .actions = actions });
            b.tail.plan = @fromBackingInt(@intCast(b.tails.items.len));
            try b.expression_tails.put(b.rowAlloc(), b.tail.plan, {});
        }
    }

    fn beginStorage(b: *Builder, site: F.OccId, role: F.Point.Role, local: u32, extent: F.Extent) !void {
        try b.storage.append(b.rowAlloc(), .{ .place = @fromBackingInt(local), .begin = .{ .site = site, .role = role, .ordinal = local }, .extent = extent });
        if (extent != .caller) try b.keep(.{ .target = .{ .binding = @fromBackingInt(local) }, .kind = .end_storage });
    }

    fn own(b: *Builder, local: u32) !void {
        const mode = b.bindings.items[local].mode;
        const root: F.Target = .{ .binding = @fromBackingInt(local) };
        try b.acquireDuty(.{ .target = root, .resource = if (mode == .item_run) .run else .value, .conditional = true });
        try b.keep(.{ .target = root, .kind = if (mode == .item_run) .drop_remainder else .drop, .guard = .live });
    }

    fn taskArgumentAction(b: *Builder, site: F.OccId, ordinal: u32, role: F.Point.Role, action: F.Action) !void {
        const actions = try b.appendActions(&.{action});
        try b.points.append(b.rowAlloc(), .{ .point = F.TaskRecord.argumentPoint(site, role, ordinal), .actions = actions });
    }

    fn withoutPending(b: *Builder, head: Path, stop: Path, targets: []const F.Target) !Path {
        if (targets.len == 0) return head;
        var kept: std.ArrayList(F.Range) = .empty;
        defer kept.deinit(b.scratch);
        var cursor = head.plan;
        while (cursor != stop.plan) {
            const row = b.tails.items[@backingInt(cursor) - 1];
            cursor = row.parent;
            const actions = row.actions.slice(b.actions.items);
            // A borrowed pending owner's row also clears its live flag.
            for (actions) |action| {
                if (!O.hasTarget(targets, action.target)) break;
            } else if (actions.len != 0) continue;
            try kept.append(b.scratch, row.actions);
        }
        var result = stop;
        while (kept.pop()) |actions| {
            try b.tails.append(b.rowAlloc(), .{ .parent = result.plan, .actions = actions });
            result.plan = @fromBackingInt(@intCast(b.tails.items.len));
        }
        if (b.inventory) |*i| result.debt = try i.without(head.debt, stop.debt, targets);
        return result;
    }

    fn hasTemporaryHome(b: *const Builder, site: F.OccId) bool {
        for (b.temporary_homes.items) |home| {
            if (home.site == @backingInt(site)) return true;
        }
        return false;
    }

    fn spawnRecord(b: *Builder, w: Walk, id: F.OccId, spawn: C.Spawn) Error!void {
        // Keep the copier's owning-edge order: call, publication, saved inputs.
        const before = b.tail;
        const call_site = b.next();
        const boundary_start = b.boundaries.items.len;
        b.task_call = .{ .site = id, .spawn = &spawn };
        try w.of(spawn.call);
        const record = b.tail;
        b.tail = before;
        const publication = b.next();
        try w.of(spawn.write);
        var slot_site = @backingInt(b.next());
        b.tail = record;
        try w.of(spawn.slots);
        b.tail = before;
        const sig = if (spawn.call.through == null and spawn.call.func < b.c.table.sigCount()) b.c.table.sigAt(spawn.call.func) else null;
        const indirect = if (spawn.call.through) |callee| b.c.table.list.funcOf(callee.type) else null;
        var operand = @backingInt(call_site) + 1;
        const start = b.captures.items.len;
        // Each owner a take moves into the record, in argument order.
        var owners: std.ArrayList(struct { target: F.Target, retained: bool, release: F.Action }) = .empty;
        defer owners.deinit(b.scratch);
        for (spawn.call.args, 0..) |arg, i| {
            const formal = formalAt(sig, indirect, i);
            const transferred = if (formal) |f| f.own else false;
            const cap = i < spawn.caps.len and spawn.caps[i];
            const value: F.OccId = @fromBackingInt(operand);
            const mode = b.exprMode(arg);
            const mutable = if (formal) |f| f.mut else false;
            const snapshot = !mutable and (b.c.isPlain(arg.type) or mode == .callback or arg.intent.static_string);
            // A worker that borrows a view of a pending owner, or of plain
            // data given with `own` (a copy): the record keeps the value the
            // view was made from (the operand's first child), and the worker
            // views it there.
            const inner: F.OccId = @fromBackingInt(operand + 1);
            const inner_value = if (@backingInt(inner) < b.occurrences.items.len and b.occurrences.items[@backingInt(inner)].parent == value)
                b.occurrences.items[@backingInt(inner)].valueIndex()
            else
                null;
            const given_copy = !transferred and i < spawn.given.len and spawn.given[i] and b.c.table.list.isSlice(arg.type) and
                inner_value != null and b.c.isPlain(b.values.items[inner_value.?].source);
            const views_owner = !b.hasTemporaryHome(value) and inner_value != null and (b.hasTemporaryHome(inner) or given_copy);
            // An owner made on the spawn line that the worker only borrows
            // must outlive the task. Each spawn of a loop makes its own: the
            // record keeps it, as for `own x`.
            const borrowed_temporary = !transferred and !snapshot and !cap and (b.hasTemporaryHome(value) or views_owner);
            const given = (i < spawn.given.len and spawn.given[i]) or borrowed_temporary;
            const take = given or transferred;
            const viewed = given and !transferred and views_owner;
            const owner: struct { site: F.OccId, type: C.Type } = if (viewed)
                .{ .site = inner, .type = b.valueRow(inner).source }
            else
                .{ .site = value, .type = arg.type };
            try b.captures.append(b.rowAlloc(), .{
                .source = .{ .operand = owner.site },
                .role = .{ .worker = @intCast(i) },
                .type = .{ .source = owner.type, .mode = if (take) .value else if (snapshot and mode != .callback) .copy else mode },
                .action = if (take) .take else if (cap) .narrow else if (snapshot) .snapshot else .forward,
                .uses = .{ .read = true, .move = take, .borrow = !take and !snapshot and !cap, .write = mutable },
                .delivery = if (transferred) .passed_to_worker else if (given) .retained_by_task else .direct,
            });
            if (take and !b.c.isPlain(owner.type) and !b.c.table.list.isSlice(owner.type))
                try owners.append(b.scratch, .{ .target = .{ .temporary = owner.site }, .retained = !transferred, .release = .{ .target = .{ .temporary = owner.site }, .kind = .drop } });
            // An owned array's items and a forwarded run's remaining items
            // reach the worker as a run; a List keeps its own record home.
            if (take) for (b.boundaries.items[boundary_start..]) |boundary| {
                if (boundary.site != call_site or boundary.ordinal != i) continue;
                const items = boundary.items orelse break;
                switch (items) {
                    .array => |array| if (array.owner != null)
                        try owners.append(b.scratch, .{ .target = .{ .temporary = array.source }, .retained = false, .release = .{ .target = .{ .temporary = array.source }, .kind = .drop } }),
                    .forward => try owners.append(b.scratch, .{ .target = .{ .temporary = value }, .retained = false, .release = .{ .target = .{ .temporary = value }, .kind = .drop_remainder } }),
                    .list, .snapshot => {},
                }
                break;
            };
            operand = b.occurrences.items[operand].end;
        }
        if (spawn.call.through) |callee| try b.captures.append(b.rowAlloc(), .{
            .source = .{ .operand = @fromBackingInt(operand) },
            .role = .callee,
            .type = .{ .source = callee.type, .mode = b.exprMode(callee) },
            .action = .snapshot,
            .uses = .{ .read = true },
        });
        for (spawn.slots, 0..) |slot, i| {
            const value: F.OccId = @fromBackingInt(slot_site);
            slot_site = b.occurrences.items[slot_site].end;
            try b.captures.append(b.rowAlloc(), .{
                .source = .{ .operand = value },
                .role = .{ .saved_operand = @intCast(i) },
                .type = .{ .source = slot.type, .mode = .copy },
                .action = .snapshot,
                .uses = .{ .read = true },
            });
        }
        const entries = span(start, b.captures.items.len);
        try b.capture_sites.append(b.rowAlloc(), .{ .site = id, .entries = entries });
        const result_home = if (spawn.call.facts_result) |t|
            if (!b.c.isPlain(t) and !b.c.table.list.isSlice(t))
                try b.temporary(call_site, .task_result, .{ .site = id, .role = .task_completed }, .task_group, .{ .task_result = call_site })
            else
                null
        else
            null;
        try b.task_records.append(b.rowAlloc(), .{
            .site = id,
            .call = call_site,
            .result_home = result_home,
            .publication = if (spawn.write != null) publication else null,
            .group = @fromBackingInt(spawn.group),
            .propagates_error = spawn.fails,
        });
        // Keep pending operand homes on parent exits during evaluation of
        // the saved inputs, but not on outcomes of the enqueued record.
        var handed: std.ArrayList(F.Target) = .empty;
        defer handed.deinit(b.scratch);
        for (b.boundaries.items[boundary_start..]) |boundary| {
            if (boundary.site != call_site) continue;
            const items = boundary.items orelse continue;
            if (items != .list) continue;
            const home = items.list.record orelse continue;
            const value = b.places.items[@backingInt(items.list.owner) - b.c.locals.items.len].synthetic.value;
            const parent: F.Target = .{ .temporary = value };
            try handed.append(b.scratch, parent);
            try b.taskArgumentAction(id, boundary.ordinal, .task_enqueue, .{ .target = parent, .kind = .transfer });
            try b.taskArgumentAction(id, boundary.ordinal, .task_unstarted, .{ .target = .{ .storage = home }, .kind = .drop });
            try b.taskArgumentAction(id, boundary.ordinal, .task_invoked, .{ .target = .{ .storage = home }, .kind = .transfer });
            try b.taskArgumentAction(id, boundary.ordinal, .task_completed, .{ .target = .{ .storage = items.list.backing }, .kind = .release_storage });
        }
        // The record owns each taken value from enqueue, whether it was a
        // pending owner or moved from a place: an unstarted record drops them
        // all in reverse argument order. The record-wide unwind keeps only
        // pending owners without a record home of their own. A value moved
        // from a place gets a home naming it, but no duty on the parent's
        // exits: the place still owns it until the record takes it.
        for (owners.items) |owner| {
            const site = owner.target.temporary;
            if (!b.hasTemporaryHome(site)) _ = try b.temporary(site, .pending_owner, .{ .site = site, .role = .acquisition }, .task_group, .{ .owned_value = site });
        }
        var dropped: std.ArrayList(F.Action) = .empty;
        defer dropped.deinit(b.scratch);
        var i = owners.items.len;
        while (i != 0) {
            i -= 1;
            const owner = owners.items[i];
            try handed.append(b.scratch, owner.target);
            try dropped.append(b.scratch, owner.release);
            try b.expectAt(id, .task_unstarted, owner.release);
        }
        // Temporaries the record doesn't hold (a call's operand on the spawn
        // line) are the parent's, dropped at the statement's end.
        const parent = try b.withoutPending(record, before, handed.items);
        try b.point(id, .task_unstarted, 0, dropped.items, before);
        // A worker that takes its argument owns it once invoked; the record
        // drops a value it lends to the worker once the worker returns.
        const invoke_actions = b.actions.items.len;
        for (owners.items) |owner| if (!owner.retained) {
            try b.expectAt(id, .task_invoked, .{ .target = owner.target, .kind = .transfer });
            try b.actions.append(b.rowAlloc(), .{ .target = owner.target, .kind = .transfer });
        };
        try b.points.append(b.rowAlloc(), .{ .point = .{ .site = id, .role = .task_invoked }, .actions = span(invoke_actions, b.actions.items.len) });
        const complete_actions = b.actions.items.len;
        i = owners.items.len;
        while (i != 0) {
            i -= 1;
            const owner = owners.items[i];
            if (!owner.retained) continue;
            try b.expectAt(id, .task_completed, .{ .target = owner.target, .kind = .drop });
            try b.actions.append(b.rowAlloc(), .{ .target = owner.target, .kind = .drop });
        }
        try b.points.append(b.rowAlloc(), .{ .point = .{ .site = id, .role = .task_completed }, .actions = span(complete_actions, b.actions.items.len) });
        b.tail = parent;
    }

    fn iterator(b: *Builder, id: F.OccId, loop: C.Iterate) !void {
        const start = b.captures.items.len;
        for (loop.captures) |entry| try b.addCapture(entry.local, .iterator, entry.uses);
        try b.capture_sites.append(b.rowAlloc(), .{ .site = id, .entries = span(start, b.captures.items.len) });
    }

    fn lexical(b: *Builder, id: F.OccId, anon: C.Anon) !void {
        const start = b.captures.items.len;
        for (anon.captures) |entry| try b.addCapture(entry.local, .{ .lexical = @fromBackingInt(entry.local) }, .{ .read = true });
        try b.capture_sites.append(b.rowAlloc(), .{ .site = id, .entries = span(start, b.captures.items.len) });
    }

    fn addCapture(b: *Builder, local: u32, role: @FieldType(F.Capture, "role"), uses: C.Iterate.Uses) !void {
        const l = b.c.locals.items[local];
        const mode = if (selectsPlace(l)) Mode.read_view else b.bindings.items[local].mode;
        const captured: F.Capture = .{
            .source = .{ .binding = @fromBackingInt(local) },
            .role = role,
            .type = .{ .source = l.type, .mode = mode },
            .action = switch (mode) {
                .callback, .group_handle => .snapshot,
                .read_view, .write_view, .read_place, .write_place, .read_place_leaf, .write_place_leaf, .write_place_success => .forward,
                .item_run => .share_cell,
                .value, .copy => if (role == .iterator and (l.mutable or l.once or uses.write or uses.move or uses.borrow or (!l.param and b.drops(local)) or l.own_param)) .share_cell else if (b.c.isPlain(l.type)) .snapshot else .forward,
            },
            .uses = uses,
        };
        var entry = captured;
        if (entry.action == .share_cell) entry.type.mode = if (uses.write or uses.move) .write_place else .read_place;
        if (entry.action == .forward and (mode == .value or mode == .copy)) entry.type.mode = .read_view;
        try b.captures.append(b.rowAlloc(), entry);
    }
};

fn rawRunWriteViolation(a: C.Assign) ?[]const u8 {
    if (a.path.len == 0) return "an ordinary store cannot replace an item run";
    return "raw metadata store cannot retire an item run";
}

test "zeroing the descriptor without adoption is not a run transfer" {
    // What is left of a raw append when its copy has been deleted.
    var zero: C.Expr = .{ .type = .usize, .kind = .{ .int = 0 } };
    const s: C.Stmt = .{ .assign = .{
        .local = 1,
        .path = &.{.{ .field = 1 }},
        .type = .usize,
        .op = null,
        .value = &zero,
        .loc = .{ .file = "list.kova", .line = 1, .col = 1 },
    } };
    try std.testing.expect(rawRunWriteViolation(s.assign) != null);
}

fn span(start: usize, end: usize) F.Range {
    return .{ .start = @intCast(start), .len = @intCast(end - start) };
}

test "a String literal has a non-owning descriptor" {
    const literal: C.Expr = .{ .type = .string, .kind = .{ .string = "static" } };
    var b: Builder = .{ .c = undefined, .signature = undefined, .anons = &.{}, .arena = undefined, .scratch = undefined };
    const t: V.ValueTypeId = .{ .source = literal.type, .mode = b.implicitMode(literal, false) };
    try std.testing.expectEqual(.non_owning, V.layout(.{}, t).string);
}

test "an export function pointer's mutable scalar uses a place address" {
    const a = std.testing.allocator;
    const at: C.Loc = .{ .file = "caller.kova", .line = 1, .col = 1 };
    const sig: C.ExportFn = .{
        .func = .ofNamed(0),
        .params = &.{.{ .type = .u32, .mode = .mut }},
        .kinds = &.{.{ .at = at, .kind = .pointer }},
        .ret = null,
        .ret_kind = .value,
        .header = "",
    };
    var callee: C.Expr = .{ .type = .ofNamed(1), .kind = .{ .c_function = "set" } };
    var cell: C.Expr = .{ .type = .u32, .kind = .{ .ref = .{ .local = 0, .path = &.{}, .copied = true } }, .intent = .{ .write_back = true } };
    var call: C.Expr = .{ .type = .void, .kind = .{ .c_pointer_call = .{
        .through = &callee,
        .target = .{ .export_fn = &sig },
        .args = &.{.{ .value = &cell }},
    } } };
    var c: Checker = undefined;
    c.fact_intents = .empty;
    var b: Builder = .{ .c = &c, .signature = undefined, .anons = &.{}, .arena = a, .scratch = a };
    defer b.deinit();
    const walk: Builder.Walk = .{ .hooks = &b };
    _ = try b.open(.root, null);
    try b.bindings.append(a, .{ .place = @fromBackingInt(0), .mode = .value, .drops = false });
    try walk.of(&call);
    const row = b.boundaries.items[0];
    try std.testing.expectEqual(.place_address, row.foreign.?);
    try std.testing.expectEqual(Mode.write_place, row.destination.mode);
    try std.testing.expectEqual(.borrow, row.adjustment);
    try std.testing.expect(row.write_back);
}

fn checkFactSource(a: Allocator, src: *const @import("../diag.zig").Source, diags: *@import("../diag.zig").List) !C.Module {
    return checkFactSourceCounted(a, src, diags, null);
}

fn checkFactSourceCounted(a: Allocator, src: *const @import("../diag.zig").Source, diags: *@import("../diag.zig").List, census: ?*@import("../facts_census.zig").Census) !C.Module {
    const parser = @import("../parser.zig");
    const file = try parser.parse(a, src, diags);
    // The fixture's String field stands in for List's cleanup implementation.
    var slices = try @import("../diag.zig").Source.init(a, "slice.kova",
        \\pub interface Error {}
        \\pub struct Cpu implements Capability { stub: Ptr<u8> }
        \\pub interface Capability {
        \\    fn (capability: Self).start(job: Ptr<u8>)
        \\    fn (capability: Self).world() Ptr<u8>
        \\}
        \\fn (cpu: Cpu).start(job: Ptr<u8>) {}
        \\fn (cpu: Cpu).world() Ptr<u8> { return cpu.stub }
        \\pub struct Slice<T> { items: Ptr<T>, count: usize }
        \\pub struct List<T> { items: Ptr<T>, count: usize, capacity: usize, gap: usize, witness: String }
        \\
    );
    slices.in_std = true;
    slices.root = false;
    slices.module = "std";
    const std_file = try parser.parseStd(a, &slices, diags);
    const module = try @import("../checker.zig").check(a, &.{ .{ .src = src, .file = file }, .{ .src = &slices, .file = std_file } }, &.{"std"}, diags, .{ .purpose = .complete, .every = true, .emit = true, .export_facts = true, .facts_census = census }, "");
    if (diags.items.items.len != 0) {
        var output: std.Io.Writer.Allocating = .init(a);
        try @import("../diag.zig").render(&output.writer, diags.items.items);
        std.debug.print("{s}", .{output.written()});
    }
    try std.testing.expect(!@import("../checker.zig").hasError(diags.items.items));
    return module.?;
}

test "a comparison drops converted bytes before either arm" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    var src = try @import("../diag.zig").Source.init(a, "converted_bytes.kova",
        \\import std::ptr
        \\fn compare() {
        \\    let empty: List<u8> = List<u8>{ items: ptr::nowhere(), count: 0, capacity: 0, gap: 0, witness: "" }
        \\    if String.from(own empty) != "" { panic("empty") }
        \\}
        \\
    );
    src.in_std = true;
    const m = try checkFactSource(a, &src, &diags);
    const body = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "compare")) break f.body.facts.?.*;
    } else return error.TestExpectedEqual;
    const condition = for (body.template.occurrences, 0..) |row, idx| {
        const occ: F.OccId = @fromBackingInt(@as(u32, @intCast(idx)));
        if (row.meta.role == .expression and body.value(occ).?.type.source == .bool) break occ;
    } else return error.TestExpectedEqual;
    const owner: F.OccId = @fromBackingInt(@backingInt(condition) + 1);
    _ = body.temporaryHome(owner) orelse return error.TestExpectedEqual;
    var actions = body.actionsAt(.{ .site = condition, .role = .expression_end }) orelse return error.TestExpectedEqual;
    const drop = (actions.next(m.typeDecls()) orelse return error.TestExpectedEqual)[1];
    try std.testing.expectEqual(.drop, drop.kind);
    try std.testing.expectEqual(owner, drop.target.temporary);
    try std.testing.expectEqual(.clear_live, actions.next(m.typeDecls()).?[1].kind);
    try std.testing.expect(actions.next(m.typeDecls()) == null);
}

test "a borrowed last call operand is dropped at expression end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "borrow.kova",
        \\fn size(s: String) usize {
        \\    return s.len()
        \\}
        \\fn main() {
        \\    size("temporary".clone())
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    const call_site: F.OccId = @fromBackingInt(2);
    const operand = body.boundaryAt(call_site, 0).?.input;
    var actions = body.actionsAt(.{ .site = @fromBackingInt(1), .role = .expression_end }) orelse return error.TestExpectedEqual;
    const action = (actions.next(m.typeDecls()) orelse return error.TestExpectedEqual)[1];
    try std.testing.expectEqual(.drop, action.kind);
    try std.testing.expectEqual(operand, action.target.temporary);
    try std.testing.expectEqual(.clear_live, actions.next(m.typeDecls()).?[1].kind);
    try std.testing.expect(actions.next(m.typeDecls()) == null);
}

test "reading a field of an owned temporary drops the temporary" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "field_of_temporary.kova",
        \\struct Crate { text: String, n: u64 }
        \\fn make() Crate {
        \\    return Crate{ text: "an owned field".clone(), n: 3 }
        \\}
        \\fn read() u64 {
        \\    return make().n
        \\}
        \\fn main() { read() }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "read")) break f.body.facts.?.*;
    } else return error.TestExpectedEqual;
    // root, return statement, field, its object.
    const object: F.OccId = @fromBackingInt(3);
    try std.testing.expect(body.value(object).?.type.source != .u64);
    _ = body.temporaryHome(object) orelse return error.TestExpectedEqual;
    var dropped = false;
    for (body.template.actions) |action| {
        if (action.kind == .drop and action.target == .temporary and action.target.temporary == object) dropped = true;
    }
    try std.testing.expect(dropped);
}

test "a failed call drops its borrowed last operand" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "failed_try.kova",
        \\import std
        \\enum Bad implements std::Error { No }
        \\fn refuse(s: String) !Bad {
        \\    if s.len() != 0 { return Bad.No }
        \\}
        \\fn attempt() !Bad {
        \\    try refuse("temporary".clone())
        \\}
        \\fn main() {
        \\    let result = attempt()
        \\    if result.error == null { panic("expected an error") }
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    for (m.localFunctions()) |f| if (std.mem.eql(u8, f.name, "attempt")) {
        const body = f.body.facts.?.*;
        const call_site: F.OccId = @fromBackingInt(4);
        const operand = body.boundaryAt(call_site, 0).?.input;
        const failed: F.Point = .{ .site = @fromBackingInt(2), .role = .failed_try };
        var actions = body.actionsAt(failed) orelse return error.TestExpectedEqual;
        const step = (actions.next(m.typeDecls()) orelse return error.TestExpectedEqual)[1];
        try std.testing.expectEqual(.drop, step.kind);
        try std.testing.expectEqual(operand, step.target.temporary);
        return;
    };
    return error.TestExpectedEqual;
}

test "a take from an owned temporary drops the rest at statement end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "take_temporary.kova",
        \\struct Pair { picked: String, rest: String }
        \\fn make_pair() Pair {
        \\    return Pair{ picked: "picked".clone(), rest: "rest".clone() }
        \\}
        \\fn consume(s: own String) String {
        \\    return s
        \\}
        \\fn main() {
        \\    consume(make_pair().picked)
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    const call_site: F.OccId = @fromBackingInt(2);
    const operand = body.boundaryAt(call_site, 0).?.input;
    const object: F.OccId = @fromBackingInt(@backingInt(operand) + 1);
    const root = body.temporaryHome(object) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), body.template.tracked_parts.len);
    const parts = body.template.tracked_parts[0];
    try std.testing.expectEqual(root, parts.root);
    try std.testing.expect(C.Part.eqlPath(&.{.{ .field = 0 }}, parts.paths[0]));
    var take = body.actionsAt(.{ .site = operand, .role = .take }) orelse return error.TestExpectedEqual;
    const clear = take.next(m.typeDecls()).?[1];
    try std.testing.expectEqual(.clear_live, clear.kind);
    try std.testing.expectEqual(F.PartId{ .root = root, .ordinal = 0 }, clear.target.part);
    var end = body.actionsAt(.{ .site = @fromBackingInt(1), .role = .expression_end }) orelse return error.TestExpectedEqual;
    const result_drop = end.next(m.typeDecls()).?[1];
    try std.testing.expectEqual(.drop, result_drop.kind);
    try std.testing.expectEqual(call_site, result_drop.target.temporary);
    const remainder = end.next(m.typeDecls()).?[1];
    try std.testing.expectEqual(.drop, remainder.kind);
    try std.testing.expectEqual(object, remainder.target.temporary);
}

test "a view success does not borrow the error of a fresh result" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "owned_error.kova",
        \\import std
        \\enum Bad implements std::Error { Why { text: String } }
        \\fn view(s: String, ok: bool) String!Bad in s {
        \\    if ok {
        \\        return s
        \\    }
        \\    return Bad.Why{ text: "owned failure".clone() }
        \\}
        \\fn main() {
        \\    let r = view("borrowed", false)
        \\    if r.error == null {
        \\        panic("expected an error")
        \\    }
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    const home = body.ownerHome(@fromBackingInt(0)) orelse return error.TestExpectedEqual;
    const arms = home.type.unpack(m.typeDecls()).result;
    try std.testing.expect(!arms.ok.needsDrop(m.typeDecls()));
    try std.testing.expect(arms.err.needsDrop(m.typeDecls()));
    for (body.template.points) |point| {
        if (point.point.role != .install) continue;
        var actions = body.actionsOf(point);
        const action = actions.next(m.typeDecls()).?[1];
        try std.testing.expectEqual(.set_live, action.kind);
        return;
    }
    return error.TestExpectedEqual;
}

test "item transfer from a list releases its backing after the call" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "item_backing.kova",
        \\fn consume(items: own []String) {
        \\    for item in items { if item.len() == 0 { return } }
        \\}
        \\fn transfer(list: own List<String>) {
        \\    consume(own list)
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    for (m.localFunctions()) |f| if (std.mem.eql(u8, f.name, "transfer")) {
        const body = f.body.facts.?.*;
        const call_site: F.OccId = @fromBackingInt(3);
        const operand = body.boundaryAt(call_site, 0).?.input;
        const source: F.OccId = @fromBackingInt(@backingInt(operand) + 1);
        _ = body.temporaryHome(source) orelse return error.TestExpectedEqual;
        var actions = body.actionsAt(.{ .site = call_site, .role = .call_return }) orelse return error.TestExpectedEqual;
        const release = (actions.next(m.typeDecls()) orelse return error.TestExpectedEqual)[1];
        try std.testing.expectEqual(.release_storage, release.kind);
        const items = body.boundaryAt(call_site, 0).?.items.?.list;
        try std.testing.expectEqual(body.temporaryHome(source).?, items.owner);
        try std.testing.expectEqual(items.backing, release.target.storage);
        try std.testing.expectEqual(items.owner, body.storageAt(items.backing).?.acquisition.list_backing);
        try std.testing.expect(actions.next(m.typeDecls()) == null);
        return;
    };
    return error.TestExpectedEqual;
}

test "a queued List still owns its elements if the worker never starts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "task_list.kova",
        \\import std
        \\fn consume(items: own []String) {
        \\    for item in items { if item.len() == 0 { return } }
        \\}
        \\fn queue(list: own List<String>, cpu: std::Cpu) {
        \\    taskgroup (cpu) { spawn consume(own list) }
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "queue")) break f.body.facts.?.*;
    } else return error.TestExpectedEqual;
    const record = body.template.task_records[0];
    const row = body.boundaryAt(record.call, 0).?;
    const list = row.items.?.list;
    try std.testing.expect(body.cleanupAt(.{ .site = record.call, .role = .call_invoke }) == null);
    try std.testing.expect(body.cleanupAt(.{ .site = record.call, .role = .call_return }) == null);
    const home = list.record orelse return error.TestExpectedEqual;
    try std.testing.expect(home != list.owner and home != list.backing);
    try std.testing.expectEqual(list.owner, body.storageAt(home).?.acquisition.task_argument);
    try std.testing.expectEqual(home, body.storageAt(list.backing).?.acquisition.list_backing);

    // Isolate the argument's four explicit transitions from lexical
    // and result-publication duties. Read actual actions from the producer.
    var points: [4]F.Cleanup = undefined;
    const phases = [_]F.Point.Role{ .task_enqueue, .task_unstarted, .task_invoked, .task_completed };
    for (phases, &points) |phase, *point|
        point.* = body.cleanupAt(F.TaskRecord.argumentPoint(record.site, phase, 0)) orelse return error.TestExpectedEqual;
    var tpl = body.template.*;
    tpl.boundaries = &.{row};
    tpl.storage = &.{ body.storageAt(home).?, body.storageAt(list.backing).? };
    tpl.points = &points;
    tpl.point_starts = &.{};
    var inventory: O.Inventory = .{ .a = a };
    const plan: F.Body = .{ .template = &tpl };
    try std.testing.expect((try inventory.includeAdaptations(plan)) == null);
    try std.testing.expect(inventory.verify(plan) == null);
    for (0..points.len) |i| {
        const saved = points[i].actions;
        points[i].actions.len = 0;
        const failure = inventory.verify(plan) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(.missing_discharge, failure.reason);
        try std.testing.expectEqual(points[i].point, failure.point);
        points[i].actions = saved;
    }

    // The enqueue alone is not sufficient: the plan must open a new
    // owner in the record and account for it on both worker outcomes.
    var enqueue_only = row;
    enqueue_only.items.?.list.record = null;
    tpl.boundaries = &.{enqueue_only};
    tpl.storage = &.{};
    tpl.points = points[0..1];
    var incomplete: O.Inventory = .{ .a = a };
    const rejected = (try incomplete.includeAdaptations(plan)) orelse incomplete.verify(plan) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(.missing_task_home, rejected.reason);
    try std.testing.expectEqual(points[0].point, rejected.point);
}

test "a whole install resets every moved part" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "parts.kova",
        \\struct Part { text: String }
        \\struct Pair { first: Part, last: Part }
        \\fn run(x: own String, y: own String, z: own String, take: bool) {
        \\    var pair = Pair{ first: Part{ text: own x }, last: Part{ text: own y } }
        \\    if take {
        \\        let moved: Part = own pair.first
        \\        if moved.text.len() == 0 { return }
        \\    }
        \\    pair = Pair{ first: Part{ text: own z }, last: Part{ text: "e" } }
        \\    if pair.last.text.len() == 0 { return }
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "run")) break f.body.facts.?.*;
    } else return error.TestExpectedEqual;
    const pair: F.BindingId = @fromBackingInt(4);
    const parts = for (body.template.tracked_parts) |row| {
        if (row.root == @as(F.PlaceId, @fromBackingInt(4))) break row.paths.len;
    } else return error.TestExpectedEqual;
    try std.testing.expect(parts > 0);
    var installs: usize = 0;
    for (body.template.points) |row| {
        var actions = body.actionsAt(row.point) orelse continue;
        var whole = false;
        var reset: usize = 0;
        while (actions.next(m.typeDecls())) |entry| {
            const action = entry[1];
            if (action.kind != .set_live) continue;
            switch (action.target) {
                .binding => |id| whole = whole or id == pair,
                .part => |part| if (@backingInt(part.root) == 4) {
                    reset += 1;
                },
                else => {},
            }
        }
        if (!whole) continue;
        installs += 1;
        try std.testing.expectEqual(parts, reset);
    }
    try std.testing.expectEqual(@as(usize, 2), installs);
}

test "plain slice snapshots have backing before a later operand can fail" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "snapshot.kova",
        \\import std
        \\enum Bad implements std::Error { No }
        \\fn deny(fail: bool) u32!Bad {
        \\    if fail { return Bad.No }
        \\    return u32(1)
        \\}
        \\fn consume<T>(left: own []T, right: own []T, count: u32) usize {
        \\    if count == 0 { return 0 }
        \\    for item in left { return usize(1) }
        \\    for item in right { return usize(2) }
        \\    return 0
        \\}
        \\fn attempt(xs: []u32, ys: []u32, fail: bool) usize!Bad {
        \\    return consume(xs, ys, try deny(fail))
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    for (m.localFunctions()) |function| if (std.mem.eql(u8, function.name, "attempt")) {
        const body = function.body.facts.?.*;
        const call = for (body.template.boundaries) |edge| {
            if (edge.items != null) break edge.site;
        } else return error.TestExpectedEqual;
        const releases: [2]F.PlaceId = .{
            body.boundaryAt(call, 1).?.items.?.snapshot,
            body.boundaryAt(call, 0).?.items.?.snapshot,
        };
        try std.testing.expect(releases[0] != releases[1]);
        for (releases, 0..) |home, i| {
            const store = body.storageAt(home).?;
            const input = body.boundaryAt(call, @intCast(1 - i)).?.input;
            try std.testing.expectEqual(input, store.acquisition.snapshot_backing);
            try std.testing.expectEqual(F.Point{ .site = input, .role = .acquisition }, store.begin);
            try std.testing.expect(!body.value(input).?.type.needsDrop(m.typeDecls()));
        }
        const failed = for (body.template.points) |point| {
            if (point.point.role == .failed_try) break point.point;
        } else return error.TestExpectedEqual;
        for ([_]F.Point{ failed, .{ .site = call, .role = .call_return } }) |edge| {
            var actions = body.actionsAt(edge).?;
            for (releases) |home| {
                const release = actions.next(m.typeDecls()).?[1];
                try std.testing.expectEqual(.release_storage, release.kind);
                try std.testing.expectEqual(home, release.target.storage);
            }
            while (actions.next(m.typeDecls())) |pair| try std.testing.expect(pair[1].kind != .release_storage);
        }
        return;
    };
    return error.TestExpectedEqual;
}

test "C item addresses preserve the checked access mode" {
    const a = std.testing.allocator;
    var c: Checker = undefined;
    c.fact_intents = .empty;
    defer c.fact_intents.deinit(a);
    var b: Builder = .{ .c = &c, .signature = undefined, .anons = &.{}, .arena = a, .scratch = a };
    defer b.deinit();
    const walk: Builder.Walk = .{ .hooks = &b };
    const slice: C.Type = .ofNamed(0);
    var array: C.Expr = .{ .type = .ofNamed(1), .kind = .{ .array_lit = &.{} } };
    var read: C.Expr = .{ .type = slice, .kind = .{ .as_slice = &array } };
    var write = read;
    try noteWritableItems(&c, &write, a);
    var call: C.Expr = .{ .type = .void, .kind = .{ .c_call = .{ .name = "take_items", .args = &.{ .{ .items = &read }, .{ .items = &write } } } } };
    _ = try b.open(.root, null);
    try walk.of(&call);
    try std.testing.expectEqual(Mode.read_view, b.boundaries.items[0].destination.mode);
    try std.testing.expectEqual(Mode.write_view, b.boundaries.items[1].destination.mode);
    try std.testing.expectEqual(Mode.write_view, b.valueRow(b.boundaries.items[1].input).mode);
}

test "a mixed binding selects a place without changing its owner layout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    var src = try @import("../diag.zig").Source.init(a, "select.kova",
        \\struct Crate { text: String, items: [1]u32 }
        \\fn (b: Crate).view_box() Crate in b { return b }
        \\fn make_box() Crate {
        \\    return Crate{ text: "owner".clone(), items: [u32(7)] }
        \\}
        \\fn choose(flag: bool) u32 {
        \\    let source = make_box()
        \\    let name: Crate
        \\    if flag {
        \\        name = source.view_box()
        \\    } else {
        \\        name = make_box()
        \\    }
        \\    return name.items[0]
        \\}
        \\fn main() { choose(true) }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const function = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "choose")) break f;
    } else return error.TestExpectedEqual;
    const body = function.body.facts.?.*;
    const binding: F.BindingId = @fromBackingInt(2);
    const read = body.binding(binding);
    const home = body.ownerHome(binding).?;
    try std.testing.expectEqual(binding, body.place(read.place.?).selection);
    try std.testing.expectEqual(binding, body.place(home.place).binding);
    try std.testing.expectEqual(.address, std.meta.activeTag(F.layout(m.typeDecls(), read.type)));
    try std.testing.expectEqual(.object, std.meta.activeTag(F.layout(m.typeDecls(), home.type)));
    var installs: usize = 0;
    var selects: usize = 0;
    for (body.template.boundaries) |edge| {
        switch (edge.select orelse continue) {
            .home => {
                try std.testing.expectEqual(home.type, body.destinationType(edge));
                installs += 1;
            },
            .operand => {
                try std.testing.expectEqual(read.type, body.destinationType(edge));
                selects += 1;
            },
        }
        var actions = body.actionsAt(.{ .site = edge.site, .role = .install }).?;
        const step = actions.next(m.typeDecls()).?[1];
        try std.testing.expectEqual(binding, step.target.binding);
        const kind: @FieldType(F.Action, "kind") = if (edge.select == .home) .set_live else .clear_live;
        try std.testing.expectEqual(kind, step.kind);
    }
    try std.testing.expectEqual(@as(usize, 1), installs);
    try std.testing.expectEqual(@as(usize, 1), selects);
    for (body.template.points) |point| {
        if (point.point.role != .returned) continue;
        var actions = body.actionsOf(point);
        while (actions.next(m.typeDecls())) |pair| {
            const step = pair[1];
            if (step.kind == .drop and step.target == .binding and step.target.binding == binding) {
                try std.testing.expectEqual(.live, step.guard);
                return;
            }
        }
    }
    return error.TestExpectedEqual;
}

test "an owned match subject has a home through the chosen arm" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    var src = try @import("../diag.zig").Source.init(a, "match_subject.kova",
        \\fn main() {
        \\    let name = "SET".clone()
        \\    match name.clone() {
        \\        "SET" => return
        \\        _ => {}
        \\    }
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    var exits: usize = 0;
    for (body.template.temporary_homes) |home| {
        const root = body.place(home.place).synthetic;
        if (root.role != .match_subject) continue;
        try std.testing.expectEqual(home.place, body.value(root.value).?.place.?);
        try std.testing.expectEqual(.match_, body.storageAt(home.place).?.extent);
        for (body.template.points) |point| {
            if (point.point.role != .scope_end and point.point.role != .returned) continue;
            var actions = body.actionsOf(point);
            while (actions.next(m.typeDecls())) |pair| {
                const step = pair[1];
                if (step.kind != .drop or step.target != .temporary or step.target.temporary != root.value) continue;
                const after = actions.next(m.typeDecls()).?[1];
                try std.testing.expectEqual(.end_storage, after.kind);
                try std.testing.expectEqual(root.value, after.target.temporary);
                exits += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 2), exits);
}

test "two incoming views select their own backing without an owner home" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "two_views.kova",
        \\struct Crate { text: String, items: [1]u32 }
        \\fn (xs: Crate).items_view() Crate in xs { return xs }
        \\fn (xs: Crate).first() u32 { return xs.items[0] }
        \\pub fn (xs: Crate).choose(zs: Crate, side: u32) u32 {
        \\    let ys: Crate
        \\    match side {
        \\        0 => ys = xs.items_view()
        \\        _ => ys = zs.items_view()
        \\    }
        \\    return ys.first()
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const function = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "choose")) break f;
    } else return error.TestExpectedEqual;
    const body = function.body.facts.?.*;
    const binding: F.BindingId = @fromBackingInt(3);
    const read = body.binding(binding);
    try std.testing.expectEqual(.selection, std.meta.activeTag(body.place(read.place.?)));
    try std.testing.expectEqual(@as(?F.OwnerHome, null), body.ownerHome(binding));
    const direct: F.PlaceId = @fromBackingInt(3);
    try std.testing.expectEqual(@as(?F.Storage, null), body.storageAt(direct));
    var count: usize = 0;
    for (body.template.boundaries) |edge| {
        if (edge.role != .store) continue;
        try std.testing.expectEqual(.operand, edge.select.?);
        try std.testing.expectEqual(binding, edge.destination.binding);
        try std.testing.expectEqual(read.type, body.destinationType(edge));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    for (body.template.actions) |action| {
        try std.testing.expect(action.target != .binding or action.target.binding != binding);
    }
}

test "discarded iterator owners start at pass install, not call evaluation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "discard_items.kova",
        \\iterator names() String { yield "name".clone() }
        \\iterator numbers() u32 { yield 1 }
        \\fn main() {
        \\    for _ in names() {}
        \\    for _ in numbers() {}
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    try std.testing.expectEqual(@as(usize, 2), body.template.iterator_passes.len);
    for (body.template.iterator_passes) |pass| {
        const home = body.temporaryHome(pass.call);
        if (body.value(pass.call).?.type.source != .string) {
            try std.testing.expectEqual(@as(?F.PlaceId, null), home);
            continue;
        }
        const storage = body.storageAt(home.?).?;
        try std.testing.expectEqual(.iterator_pass, storage.extent);
        try std.testing.expectEqual(F.Point{ .site = pass.scope, .role = .install }, storage.begin);
        var actions = body.actionsAt(storage.begin).?;
        const drop = actions.next(m.typeDecls()).?[1];
        try std.testing.expectEqual(.drop, drop.kind);
        try std.testing.expectEqual(home, body.targetPlace(drop.target));
    }
}

test "iterator call owns the header temporary, not the pass or enclosing exit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "iterator_hold.kova",
        \\import std
        \\enum Bad implements std::Error { No }
        \\fn check_count(ok: bool) usize!Bad {
        \\    if ok { return usize(2) }
        \\    return Bad.No
        \\}
        \\iterator items(s: String, n: usize) String in s {
        \\    for _ in 0..<n { yield s }
        \\}
        \\fn first(ok: bool) usize!Bad {
        \\    for s in items("item".clone(), try check_count(ok)) { return s.len() }
        \\    return usize(0)
        \\}
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "first")) break f.body.facts.?.*;
    } else return error.TestExpectedEqual;
    const pass = body.template.iterator_passes[0];
    const input = body.boundaryAt(pass.call, 0).?.input;
    const home = body.temporaryHome(input) orelse return error.TestExpectedEqual;
    const storage = body.storageAt(home).?;
    const target: F.Target = .{ .temporary = input };
    const failed = for (body.template.points) |row| {
        if (row.point.role == .failed_try) break row.point;
    } else return error.TestExpectedEqual;
    for ([_]F.Point{ failed, .{ .site = pass.call, .role = .call_return } }) |edge| {
        var actions = body.actionsAt(edge) orelse return error.TestExpectedEqual;
        // Ownership actions only: a producer may also end the storage here.
        var owned: std.ArrayList(F.Action) = .empty;
        while (actions.next(m.typeDecls())) |row| if (row[1].kind != .end_storage) try owned.append(a, row[1]);
        try std.testing.expectEqualSlices(F.Action, &.{
            .{ .kind = .drop, .target = target, .guard = .live },
            .{ .kind = .clear_live, .target = target },
        }, owned.items);
    }
    try std.testing.expectEqual(.call, storage.extent);
    try std.testing.expectEqual(F.Point{ .site = input, .role = .acquisition }, storage.begin);
    const returned = for (body.template.points) |row| {
        if (row.point.role == .returned and @backingInt(row.point.site) > @backingInt(pass.scope)) break row.point;
    } else return error.TestExpectedEqual;
    var pass_actions = body.passExit(pass, returned).?;
    while (pass_actions.next(m.typeDecls())) |row| try std.testing.expect(!std.meta.eql(row[1].target, target));
    for ([_]F.Point.Role{ .iterator_returned, .loop_exhausted, .expression_end }) |role| {
        var actions = body.actionsAt(.{ .site = pass.site, .role = role }) orelse continue;
        while (actions.next(m.typeDecls())) |row| try std.testing.expect(!std.meta.eql(row[1].target, target));
    }
}

test "match exits unwind the subject and the right loop-local homes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "match_in_loop.kova",
        \\struct Crate { text: String, items: [1]u32 }
        \\fn (b: Crate).view_box() Crate in b { return b }
        \\fn make_box(n: u32) Crate {
        \\    return Crate{ text: "a whole crate ${n}", items: [n] }
        \\}
        \\fn examine(count: u32) u32 {
        \\    let outer = make_box(2)
        \\    var keep = make_box(7)
        \\    for i in u32(0)..<count {
        \\        let source = make_box(3)
        \\        let selected: Crate
        \\        match "case ${i}" {
        \\            "case 0" => {
        \\                selected = source.view_box()
        \\                return selected.items[0]
        \\            }
        \\            "case 1" => {
        \\                if count == 3 { return keep.items[0] }
        \\                selected = make_box(4)
        \\                keep = make_box(8)
        \\                continue
        \\            }
        \\            _ => selected = outer.view_box()
        \\        }
        \\        if selected.items[0] == 2 { break }
        \\    }
        \\    return keep.items[0]
        \\}
        \\fn main() { examine(0) }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const function = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "examine")) break f;
    } else return error.TestExpectedEqual;
    const body = function.body.facts.?.*;
    const keep: F.BindingId = @fromBackingInt(2);
    const source: F.BindingId = @fromBackingInt(4);
    const selected: F.BindingId = @fromBackingInt(5);
    const home = body.ownerHome(selected).?.place;
    var selections: [2]usize = @splat(0);
    for (body.template.boundaries) |edge| {
        const select = edge.select orelse continue;
        try std.testing.expectEqual(selected, edge.destination.binding);
        selections[@intFromBool(select == .home)] += 1;
    }
    try std.testing.expectEqual([2]usize{ 2, 1 }, selections);
    var counts: struct { matched: usize = 0, returned: usize = 0, continued: usize = 0, broken: usize = 0, replaced: usize = 0 } = .{};
    for (body.template.points) |point| {
        var actions = body.actionsOf(point);
        var subject_dropped = false;
        var source_dropped = false;
        var selected_dropped = false;
        var keep_dropped = false;
        while (actions.next(m.typeDecls())) |pair| {
            const action = pair[1];
            if (action.kind != .drop) continue;
            if (action.target == .temporary) {
                const match_home = body.targetPlace(action.target).?;
                if (body.place(match_home).synthetic.role != .match_subject) continue;
                const end = actions.next(m.typeDecls()).?[1];
                try std.testing.expectEqual(.end_storage, end.kind);
                try std.testing.expectEqual(match_home, body.targetPlace(end.target).?);
                subject_dropped = true;
            } else if (action.target == .binding) {
                switch (action.target.binding) {
                    source => source_dropped = true,
                    selected => {
                        try std.testing.expectEqual(home, body.targetPlace(action.target).?);
                        try std.testing.expectEqual(.live, action.guard);
                        selected_dropped = true;
                    },
                    keep => keep_dropped = true,
                    else => {},
                }
            }
        }
        switch (point.point.role) {
            .scope_end => if (subject_dropped) {
                try std.testing.expect(!selected_dropped and !source_dropped and !keep_dropped);
                counts.matched += 1;
            },
            .returned => if (subject_dropped) {
                try std.testing.expect(selected_dropped and source_dropped and keep_dropped);
                counts.returned += 1;
            },
            .continue_ => {
                try std.testing.expect(subject_dropped and selected_dropped and source_dropped and !keep_dropped);
                counts.continued += 1;
            },
            .break_ => {
                try std.testing.expect(!subject_dropped and selected_dropped and source_dropped and !keep_dropped);
                counts.broken += 1;
            },
            .before_replace => if (keep_dropped) {
                var install = body.actionsAt(.{ .site = point.point.site, .role = .install }).?;
                const update = install.next(m.typeDecls()).?[1];
                try std.testing.expectEqual(.set_live, update.kind);
                try std.testing.expectEqual(keep, update.target.binding);
                counts.replaced += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), counts.matched);
    try std.testing.expectEqual(@as(usize, 2), counts.returned);
    try std.testing.expectEqual(@as(usize, 1), counts.continued);
    try std.testing.expectEqual(@as(usize, 1), counts.broken);
    try std.testing.expectEqual(@as(usize, 1), counts.replaced);
}

test "a selection reads without making a second owner" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "place_selection.kova",
        \\fn view(x: String) String in x { return x }
        \\fn select(flag: bool) usize {
        \\    let source = "borrowed".clone()
        \\    let name: String
        \\    if flag {
        \\        name = view(source)
        \\    } else {
        \\        name = "owned".clone()
        \\    }
        \\    return name.len()
        \\}
        \\fn main() { select(true) }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const function = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "select")) break f;
    } else return error.TestExpectedEqual;
    const body = function.body.facts.?.*;
    try @import("../facts_census.zig").validate(body, function.body.locals);
    const id: F.BindingId = @fromBackingInt(2);
    const home = body.ownerHome(id).?;
    const read = body.binding(id);
    try std.testing.expectEqual(id, body.place(read.place.?).selection);
    try std.testing.expectEqual(id, body.place(home.place).binding);
    try std.testing.expect(read.place.? != home.place);
    var owners: usize = 0;
    var view_count: usize = 0;
    for (body.template.boundaries) |row| {
        if (row.destination != .binding or row.destination.binding != id) continue;
        switch (row.select.?) {
            .home => owners += 1,
            .operand => view_count += 1,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), owners);
    try std.testing.expectEqual(@as(usize, 1), view_count);
}

test "facts obligations check stored, sorted cleanup points" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    // A loop's exhaustion edge is planned out of site order.
    const src = try @import("../diag.zig").Source.init(a, "loop.kova",
        \\fn count(n: u32) usize {
        \\    var total: usize = 0
        \\    for k in 0..<n {
        \\        total += usize(k % 3 == 0)
        \\    }
        \\    return total
        \\}
        \\fn main() { count(10) }
        \\
    );
    var census: @import("../facts_census.zig").Census = .{};
    census.begin(a);
    defer census.end();
    _ = try checkFactSourceCounted(a, &src, &diags, &census);
    try std.testing.expect(census.profile.obligation_bodies != 0);
}

test "an item projection names the checked binding and is stored on its result" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "projection.kova",
        \\fn read(n: usize) u32 {
        \\    let xs = [u32(1), 2, 3]
        \\    return xs[n]
        \\}
        \\fn main() { read(1) }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const f = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "read")) break f;
    } else return error.TestUnexpectedResult;
    const packet = f.body.facts.?.*;
    for (packet.template.places, f.body.locals.len..) |place, i| {
        if (place != .projected or place.projected.step != .item) continue;
        const proj = place.projected;
        const binding: F.PlaceId = @fromBackingInt(1);
        try std.testing.expectEqualDeep(@as(@FieldType(F.Projection, "base"), .{ .place = binding }), proj.base);
        const result = packet.value(proj.result.?).?;
        const result_place: F.PlaceId = @fromBackingInt(@intCast(i));
        try std.testing.expectEqual(@as(?F.PlaceId, result_place), result.place);
        return;
    }
    return error.TestUnexpectedResult;
}

test "an owner with no acquisition or hand-off is unclaimed" {
    const a = std.testing.allocator;
    var handed: std.AutoHashMapUnmanaged(F.OccId, void) = .empty;
    defer handed.deinit(a);
    const value: F.OccId = @fromBackingInt(3);
    const fresh: []const Builder.Fresh = &.{.{ .value = value, .kind = .call }};
    const place: F.PlaceId = @fromBackingInt(0);
    try std.testing.expectEqual(value, (try O.unclaimed(a, fresh, &handed, &.{}, &.{}) orelse return error.TestExpectedEqual).value);
    // A projection that unwraps reads the value; it doesn't receive it.
    const unwrap: F.Boundary = .{ .site = @fromBackingInt(2), .role = .projection, .input = value, .destination = .{ .join = @fromBackingInt(2) }, .adjustment = .unwrap };
    try std.testing.expectEqual(value, (try O.unclaimed(a, fresh, &handed, &.{}, &.{unwrap}) orelse return error.TestExpectedEqual).value);
    // Plant the lost arm: acquire the projection, but not the result it reads.
    // The acquisition for ?Error cannot discharge a possible owned success.
    const projected: F.Storage = .{ .place = place, .begin = .{ .site = unwrap.site, .role = .acquisition }, .extent = .expression, .acquisition = .{ .owned_value = unwrap.site } };
    try std.testing.expectEqual(value, (try O.unclaimed(a, fresh, &handed, &.{projected}, &.{unwrap}) orelse return error.TestExpectedEqual).value);
    var take = unwrap;
    take.adjustment = .take;
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{projected}, &.{take}));
    const bound: F.Boundary = .{ .site = @fromBackingInt(1), .role = .binding, .input = value, .destination = .{ .binding = @fromBackingInt(0) } };
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{}, &.{bound}));
    const owned: F.Storage = .{ .place = place, .begin = .{ .site = value, .role = .acquisition }, .extent = .expression, .acquisition = .{ .owned_value = value } };
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{owned}, &.{}));
    try handed.put(a, value, {});
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{}, &.{}));
}

test "an unwrap shares no owner with its operand" {
    const a = std.testing.allocator;
    var handed: std.AutoHashMapUnmanaged(F.OccId, void) = .empty;
    defer handed.deinit(a);
    const value: F.OccId = @fromBackingInt(3);
    const arm: F.OccId = @fromBackingInt(2);
    const fresh: []const Builder.Fresh = &.{.{ .value = value, .kind = .call }};
    const read: F.Boundary = .{ .site = arm, .role = .projection, .input = value, .destination = .{ .join = arm }, .adjustment = .unwrap };
    var take = read;
    take.adjustment = .take;
    const whole: F.Storage = .{ .place = @fromBackingInt(0), .begin = .{ .site = value, .role = .acquisition }, .extent = .expression, .acquisition = .{ .owned_value = value } };
    const projected: F.Storage = .{ .place = @fromBackingInt(1), .begin = .{ .site = arm, .role = .acquisition }, .extent = .expression, .acquisition = .{ .owned_value = arm } };
    // A read borrows the held result; a take hands the result on through its arm.
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{whole}, &.{read}));
    try std.testing.expect(null == try O.unclaimed(a, fresh, &handed, &.{projected}, &.{take}));
    // Plant a second owner: the held result and its read arm both drop the error.
    try std.testing.expectEqual(arm, (try O.unclaimed(a, fresh, &handed, &.{ whole, projected }, &.{read}) orelse return error.TestExpectedEqual).value);
    // Plant a drop of the result whose arm the take has already handed on.
    try std.testing.expectEqual(value, (try O.unclaimed(a, fresh, &handed, &.{ whole, projected }, &.{take}) orelse return error.TestExpectedEqual).value);
}

test "an error read holds the result, not a second owner of its error arm" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "result_read.kova",
        \\import std
        \\struct Bad implements std::Error { text: String }
        \\fn make(fail: bool) String!Bad {
        \\    if fail { return Bad{ text: "error".clone() } }
        \\    return "success".clone()
        \\}
        \\fn main() {
        \\    if make(false).error != null { panic("unexpected error") }
        \\    if make(true).error == null { panic("missing error") }
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const body = m.functionAt(m.main.?).body.facts.?.*;
    var reads: usize = 0;
    for (body.template.boundaries) |row| {
        if (row.role != .projection or row.adjustment != .unwrap) continue;
        reads += 1;
        const types = m.typeDecls();
        const result = F.layout(types, body.value(row.input).?.type).result;
        try std.testing.expect(result.ok.needsDrop(types) and result.err.needsDrop(types));
        try std.testing.expect(!body.value(row.site).?.type.needsDrop(types));
        try std.testing.expect(body.temporaryHome(row.site) == null);
        _ = body.temporaryHome(row.input) orelse return error.TestExpectedEqual;
        const condition = body.occurrence(row.site).?.parent;
        var actions = body.actionsAt(.{ .site = condition, .role = .expression_end }) orelse return error.TestExpectedEqual;
        const drop = actions.next(types).?[1];
        try std.testing.expectEqual(.drop, drop.kind);
        try std.testing.expectEqual(row.input, drop.target.temporary);
        try std.testing.expectEqual(.clear_live, actions.next(types).?[1].kind);
        try std.testing.expect(actions.next(types) == null);
    }
    try std.testing.expectEqual(@as(usize, 2), reads);
}

test "a writable binding past `try` reads the optional its place holds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "place_past_try.kova",
        \\import std
        \\enum Gone implements std::Error { Missing }
        \\struct Job { owner: ?String }
        \\fn (j: mut Job)->slot() mut ?String!Gone in j { return j.owner }
        \\fn (j: mut Job)->clear() !Gone {
        \\    let slot: mut ?String = mut try j->slot()
        \\    if slot != null { slot.* = null }
        \\}
        \\fn main() {
        \\    var j = Job{ owner: null }
        \\    let cleared: !Gone = j->clear()
        \\    if cleared.error != null { panic("unexpected error") }
        \\}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const f = for (m.localFunctions()) |f| {
        if (std.mem.endsWith(u8, f.name, "clear")) break f;
    } else return error.TestExpectedEqual;
    const body = f.body.facts.?.*;
    const tested = for (body.template.boundaries) |row| {
        if (row.role == .null_test) break row.input;
    } else return error.TestExpectedEqual;
    try std.testing.expect(F.layout(m.typeDecls(), body.value(tested).?.type) == .optional);
}

test "a whole `mut` borrow of a cell holding a String literal makes the cell owe its drop" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "literal_replaced.kova",
        \\fn set(p: mut String) { p.* = "heap".clone() }
        \\fn replaced() usize {
        \\    var s = "static"
        \\    set(mut s)
        \\    return s.len()
        \\}
        \\fn main() { replaced() }
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const f = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "replaced")) break f;
    } else return error.TestExpectedEqual;
    const body = f.body.facts.?.*;
    const s: F.BindingId = for (f.body.locals, 0..) |l, i| {
        if (std.mem.eql(u8, l.name, "s")) break @fromBackingInt(@as(u32, @intCast(i)));
    } else return error.TestExpectedEqual;
    _ = body.ownerHome(s) orelse return error.TestExpectedEqual;
    var dropped = false;
    for (body.template.points) |row| {
        if (row.point.role != .returned) continue;
        var actions = body.actionsOf(row);
        while (actions.next(m.typeDecls())) |entry| {
            for ([_]@FieldType(F.Action, "guard"){ .always, .live }) |guard| {
                if (std.meta.eql(entry[1], .{ .target = .{ .binding = s }, .kind = .drop, .guard = guard })) dropped = true;
            }
        }
    }
    try std.testing.expect(dropped);
}

test "a field of a raw read is read where the pointer points" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: @import("../diag.zig").List = .{ .arena = a };
    const src = try @import("../diag.zig").Source.init(a, "raw_field.kova",
        \\import std::ptr
        \\export struct Header { size: u64, tag: u8 }
        \\fn tag_of(p: Ptr<Header>) u8 { return ptr::read(p).tag }
        \\fn main() {}
        \\
    );
    const m = try checkFactSource(a, &src, &diags);
    const f = for (m.localFunctions()) |f| {
        if (std.mem.eql(u8, f.name, "tag_of")) break f;
    } else return error.TestExpectedEqual;
    const body = f.body.facts.?.*;
    // The field projects from the pointee's storage, so lowering loads
    // the field alone, not the whole record the pointer points to.
    const read = for (body.template.places) |p| {
        if (p == .projected and p.projected.step == .field) break p.projected;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 1), read.step.field);
    const storage = body.place(read.base.place).projected;
    try std.testing.expect(storage.step == .indirection and storage.base == .operand);
}
