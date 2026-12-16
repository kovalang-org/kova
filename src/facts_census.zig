//! Opt-in integrity checks and retained-storage accounting for exported facts.

const std = @import("std");
const C = @import("checked.zig");
const F = @import("checked.zig").facts;
const Error = error{InvalidFacts};

pub fn cpuNow() usize {
    return @intCast(@import("host/clock.zig").processCpuNs());
}

pub const Census = struct {
    pub const Table = struct {
        rows: usize = 0,
        bytes: usize = 0,
        nonempty: usize = 0,
    };

    pub const Profile = struct {
        check_cpu_ns: usize = 0,
        seal_cpu_ns: usize = 0,
        copy_cpu_ns: usize = 0,
        obligation_bodies: usize = 0,
        obligation_edges: usize = 0,
        obligation_transitions: usize = 0,
        retained_template_allocs: usize = 0,
        tables: Tables = .{},
    };

    pub const Tables = struct {
        headers: Table = .{},
        occurrences: Table = .{},
        values: Table = .{},
        tracked_parts: Table = .{},
        replacements: Table = .{},
        replacement_parts: Table = .{},
        places: Table = .{},
        owners: Table = .{},
        temporary_homes: Table = .{},
        boundaries: Table = .{},
        capture_sites: Table = .{},
        task_records: Table = .{},
        iterator_passes: Table = .{},
        storage: Table = .{},
        run_effects: Table = .{},
        components: Table = .{},
        captures: Table = .{},
        points: Table = .{},
        point_starts: Table = .{},
        tails: Table = .{},
        actions: Table = .{},
        overlay_headers: Table = .{},
        overlay_types: Table = .{},
        overlay_holes: Table = .{},
    };

    fn account(table: *Table, rows: usize, bytes: usize) void {
        table.rows += rows;
        table.bytes += bytes;
        table.nonempty += @intFromBool(rows != 0);
    }

    const Keys = std.HashMapUnmanaged(F.BodyKey, bool, struct {
        pub fn hash(_: @This(), key: F.BodyKey) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: F.BodyKey, b: F.BodyKey) bool {
            return a.eql(b);
        }
    }, 80);

    keys: Keys = .empty,
    arena: std.mem.Allocator = undefined,
    profile: Profile = .{},
    checked: Counts = .{},
    specialized: Counts = .{},

    pub const Counts = struct {
        expected: usize = 0,
        exported: usize = 0,
        validated: usize = 0,
        rows: usize = 0,
        actions: usize = 0,
        bytes: usize = 0,
    };

    pub fn begin(c: *Census, arena: std.mem.Allocator) void {
        c.arena = arena;
    }

    pub fn end(c: *Census) void {
        c.keys.deinit(c.arena);
        c.keys = .empty;
    }

    pub fn expect(c: *Census, key: F.BodyKey) std.mem.Allocator.Error!void {
        const row = try c.keys.getOrPut(c.arena, key);
        if (row.found_existing) @panic("duplicate expected facts body key");
        row.value_ptr.* = false;
        const counts = if (key.instance == F.BodyKey.template) &c.checked else &c.specialized;
        counts.expected += 1;
    }

    pub fn body(c: *Census, checked: C.Body, concrete: bool) Error!void {
        const counts = if (concrete) &c.specialized else &c.checked;
        const f = checked.facts orelse return error.InvalidFacts;
        const seen = c.keys.getPtr(f.key) orelse return error.InvalidFacts;
        if (seen.*) return error.InvalidFacts;
        seen.* = true;
        counts.exported += 1;
        try validate(f.*, checked.locals);
        counts.validated += 1;
        if (!concrete) {
            const t = f.template;
            counts.rows += t.occurrences.len;
            counts.actions += t.actions.len;
            const headers = @sizeOf(F.Body) + @sizeOf(F.Template);
            counts.bytes += F.packetBytes(t.*);
            account(&c.profile.tables.headers, 1, headers);
            c.profile.retained_template_allocs += 1;
            inline for (@typeInfo(F.Template).@"struct".field_names) |name| {
                const T = @FieldType(F.Template, name);
                if (comptime @typeInfo(T) == .pointer) {
                    const rows = @field(t, name).len;
                    const bytes = @sizeOf(@typeInfo(T).pointer.child) * rows;
                    account(&@field(c.profile.tables, name), rows, bytes);
                }
            }
        } else {
            const holes = f.overlay.holes.len * @sizeOf(F.Range);
            const types = f.overlay.types.len * @sizeOf(F.TypeEdit);
            counts.bytes += holes + types + @sizeOf(F.Body);
            account(&c.profile.tables.overlay_headers, 1, @sizeOf(F.Body));
            account(&c.profile.tables.overlay_holes, f.overlay.holes.len, holes);
            account(&c.profile.tables.overlay_types, f.overlay.types.len, types);
        }
    }

    pub fn instance(c: *Census, source: C.Body, result: C.Body, key: F.BodyKey) std.mem.Allocator.Error!void {
        try c.expect(key);
        c.body(result, true) catch @panic("invalid concrete body facts");
        if (source.anons.len != result.anons.len) @panic("concrete body changed anonymous frame inventory");
        for (source.anons, result.anons, 0..) |a, b, ordinal|
            try c.instance(a.body, b.body, try key.nested(c.arena, @intCast(ordinal)));
    }
};

fn rangeWithin(r: F.Range, len: usize) bool {
    return r.start <= len and r.len <= len - r.start;
}

fn templateValue(t: *const F.Template, site: F.OccId) bool {
    const i = @backingInt(site);
    return i < t.occurrences.len and t.occurrences[i].valueIndex() != null;
}

pub fn validate(b: F.Body, locals: []const C.Local) Error!void {
    const t = b.template;
    if (!rangeWithin(t.signature.formals, locals.len) or t.binding_count != locals.len or t.occurrences.len <= t.binding_count) return error.InvalidFacts;
    for (t.values) |row| {
        if (row.place()) |p| if (@backingInt(p) >= t.binding_count + t.places.len) return error.InvalidFacts;
    }
    var value: u32 = 0;
    for (t.occurrences, 0..) |row, i| {
        const parent = @backingInt(row.parent);
        if (i == 0) {
            if (row.meta.role != .root or parent != 0 or row.end != t.occurrences.len) return error.InvalidFacts;
        } else if (parent >= i or t.occurrences[parent].end < row.end or row.end <= i) return error.InvalidFacts;
        if (i != 0 and i <= locals.len) {
            if (row.meta.role != .binding or row.valueIndex() != value or value >= t.values.len) return error.InvalidFacts;
            const binding = b.value(@fromBackingInt(@as(u32, @intCast(i)))) orelse return error.InvalidFacts;
            if (binding.type.source != locals[i - 1].type) return error.InvalidFacts;
            switch (b.place(binding.place orelse return error.InvalidFacts)) {
                .binding, .selection => |id| if (@backingInt(id) != i - 1) return error.InvalidFacts,
                else => return error.InvalidFacts,
            }
        }
        switch (row.meta.role) {
            .call => if (row.valueIndex()) |index| {
                if (index != value or value >= t.values.len) return error.InvalidFacts;
                value += 1;
            },
            .binding, .expression, .destination => {
                if (row.valueIndex() != value or value >= t.values.len) return error.InvalidFacts;
                value += 1;
            },
            else => if (row.valueIndex() != null) return error.InvalidFacts,
        }
    }
    if (value != t.values.len) return error.InvalidFacts;
    var next: u32 = 0;
    for (b.overlay.types) |row| {
        if (row.value < next or row.value >= t.values.len) return error.InvalidFacts;
        next = row.value + 1;
    }
    next = t.binding_count + 1;
    for (b.overlay.holes) |r| {
        if (r.start < next or r.len == 0 or !rangeWithin(r, t.occurrences.len)) return error.InvalidFacts;
        if (t.occurrences[r.start].end != r.start + r.len) return error.InvalidFacts;
        next = r.start + r.len;
    }
    next = 0;
    for (t.owners) |owner| {
        if (owner.binding < next or owner.binding >= t.binding_count) return error.InvalidFacts;
        next = owner.binding + 1;
    }
    next = 0;
    for (t.temporary_homes) |home| {
        const i = @backingInt(home.place);
        if (home.site < next or i < t.binding_count or i >= t.binding_count + t.places.len) return error.InvalidFacts;
        const place = t.places[i - t.binding_count];
        if (place != .synthetic or @backingInt(place.synthetic.value) != home.site) return error.InvalidFacts;
        next = home.site + 1;
    }
    for (t.places, t.binding_count..) |place, i| {
        const p = switch (place) {
            .binding => return error.InvalidFacts,
            .selection => |binding| blk: {
                if (@backingInt(binding) >= t.binding_count or b.binding(binding).place != @as(F.PlaceId, @fromBackingInt(@intCast(i)))) return error.InvalidFacts;
                break :blk null;
            },
            .synthetic => |home| blk: {
                if (!templateValue(t, home.value)) return error.InvalidFacts;
                if ((home.role == .pending_owner or home.role == .match_subject or home.role == .argument_home) and b.occurrence(home.value) != null and b.temporaryHome(home.value) != @as(F.PlaceId, @fromBackingInt(@intCast(i)))) return error.InvalidFacts;
                break :blk null;
            },
            .projected => |proj| proj,
        } orelse continue;
        switch (p.base) {
            .place => |base| if (@backingInt(base) >= i) return error.InvalidFacts,
            .operand => |site| if (!templateValue(t, site)) return error.InvalidFacts,
        }
        if (p.result) |site| if (!templateValue(t, site)) return error.InvalidFacts;
        switch (p.step) {
            .item, .raw_item => |site| if (!templateValue(t, site)) return error.InvalidFacts,
            else => {},
        }
    }
    const place_limit = t.binding_count + t.places.len;
    const unfiltered: F.Body = .{ .template = t };
    for (t.boundaries, 0..) |use, i| {
        if (@backingInt(use.site) >= t.occurrences.len) return error.InvalidFacts;
        if (use.foreign == .null_pointer) {
            if (use.input != .root or use.role != .foreign_argument) return error.InvalidFacts;
        } else if (!templateValue(t, use.input)) return error.InvalidFacts;
        const expects_run = use.role == .argument and use.destination == .mode and use.destination.mode == .item_run;
        if (expects_run != (use.items != null)) return error.InvalidFacts;
        if (use.items) |items| {
            if (use.adjustment != .take) return error.InvalidFacts;
            switch (items) {
                .snapshot => |place| {
                    const backing = unfiltered.storageAt(place) orelse return error.InvalidFacts;
                    if (backing.acquisition != .snapshot_backing or backing.acquisition.snapshot_backing != use.input or
                        backing.begin.site != use.input or backing.begin.role != .acquisition) return error.InvalidFacts;
                },
                .list => |list| {
                    const backing = unfiltered.storageAt(list.backing) orelse return error.InvalidFacts;
                    const owner = unfiltered.storageAt(list.owner) orelse return error.InvalidFacts;
                    if (owner.acquisition != .owned_value or backing.acquisition != .list_backing) return error.InvalidFacts;
                    const task = for (t.task_records) |r| {
                        if (r.call == use.site) break r;
                    } else null;
                    if (task) |record| {
                        if (use.borrow_group != record.group) return error.InvalidFacts;
                        const home = list.record orelse return error.InvalidFacts;
                        const arg = unfiltered.storageAt(home) orelse return error.InvalidFacts;
                        if (arg.acquisition != .task_argument or arg.acquisition.task_argument != list.owner or
                            arg.extent != .task_group or backing.extent != .task_group or
                            !std.meta.eql(arg.begin, F.TaskRecord.argumentPoint(record.site, .task_enqueue, use.ordinal)) or
                            !std.meta.eql(backing.begin, F.TaskRecord.argumentPoint(record.site, .task_invoked, use.ordinal)) or
                            backing.acquisition.list_backing != home) return error.InvalidFacts;
                    } else if (use.borrow_group != null or list.record != null or backing.acquisition.list_backing != list.owner or backing.begin.site != use.site or
                        backing.begin.role != .call_invoke) return error.InvalidFacts;
                },
                .array => |array| {
                    if (!templateValue(t, array.source)) return error.InvalidFacts;
                    if (array.owner) |place| {
                        const owner = unfiltered.storageAt(place) orelse return error.InvalidFacts;
                        if (owner.acquisition != .owned_value or owner.acquisition.owned_value != array.source) return error.InvalidFacts;
                    }
                },
                .forward => |place| {
                    const owner = unfiltered.storageAt(place) orelse return error.InvalidFacts;
                    if (owner.acquisition != .item_run or owner.acquisition.item_run != use.input) return error.InvalidFacts;
                },
            }
        }
        if (use.select != null and use.destination != .binding) return error.InvalidFacts;
        if (use.borrow_result) |r| if (!templateValue(t, r)) return error.InvalidFacts;
        if (i != 0) {
            const prev = t.boundaries[i - 1];
            if (@backingInt(prev.site) > @backingInt(use.site) or
                (prev.site == use.site and prev.ordinal >= use.ordinal)) return error.InvalidFacts;
        }
        if (use.borrow_group) |group| if (@backingInt(group) >= t.binding_count) return error.InvalidFacts;
        switch (use.destination) {
            .place => |site| if (@backingInt(site) >= t.occurrences.len or t.occurrences[@backingInt(site)].meta.role != .destination) return error.InvalidFacts,
            .binding => |binding| {
                if (@backingInt(binding) >= t.binding_count or (use.select == .home and b.ownerHome(binding) == null)) return error.InvalidFacts;
                if ((use.select != null) != (b.place(b.binding(binding).place.?) == .selection)) return error.InvalidFacts;
            },
            .join => |site| if (@backingInt(site) >= t.occurrences.len or t.occurrences[@backingInt(site)].meta.role != .expression) return error.InvalidFacts,
            .mode => {},
        }
    }
    for (t.storage) |r| {
        if (@backingInt(r.place) >= place_limit or @backingInt(r.begin.site) >= t.occurrences.len) return error.InvalidFacts;
        switch (r.acquisition) {
            .cell => {},
            .owned_value, .item_run, .snapshot_backing, .text_builder => |input| if (!templateValue(t, input)) return error.InvalidFacts,
            .error_payload => |input| if (!templateValue(t, input) or r.begin.role != .failed_try) return error.InvalidFacts,
            .task_result => |input| if (!templateValue(t, input) or r.begin.role != .task_completed) return error.InvalidFacts,
            .task_argument => |parent| {
                const source = unfiltered.storageAt(parent) orelse return error.InvalidFacts;
                if (r.begin.role != .task_enqueue or source.acquisition != .owned_value) return error.InvalidFacts;
                const root = unfiltered.place(r.place);
                if (root != .synthetic or root.synthetic.role != .task_argument or root.synthetic.value != source.acquisition.owned_value) return error.InvalidFacts;
            },
            .list_backing => |owner| if (@backingInt(owner) >= place_limit or (r.begin.role != .call_invoke and r.begin.role != .task_invoked)) return error.InvalidFacts,
        }
    }
    for (t.run_effects) |r| {
        if (@backingInt(r.point.site) >= t.occurrences.len or @backingInt(r.run) >= t.binding_count) return error.InvalidFacts;
        if ((b.ownerHome(r.run) orelse return error.InvalidFacts).type.mode != .item_run) return error.InvalidFacts;
        if (b.occurrence(r.point.site) == null) continue;
        const checkpoint = b.cleanupAt(r.point) orelse return error.InvalidFacts;
        const actions = checkpoint.actions.slice(t.actions);
        const expected: F.Action = .{ .target = .{ .binding = r.run }, .kind = if (r.effect == .adopt) .transfer else .advance_cursor };
        if (actions.len == 0 or !std.meta.eql(actions[0], expected)) return error.InvalidFacts;
        switch (r.effect) {
            .adopt => |dest| {
                const clear: F.Action = .{ .target = expected.target, .kind = .clear_live };
                if (r.point.role != .call_invoke or @backingInt(dest) >= t.binding_count or actions.len != 2 or !std.meta.eql(actions[1], clear)) return error.InvalidFacts;
            },
            .take_prefix => |p| {
                if (r.point.role != .take or @backingInt(p.index) >= t.binding_count or actions.len != 1) return error.InvalidFacts;
                const traversal = b.occurrence(p.traversal) orelse return error.InvalidFacts;
                if (traversal.meta.role != .statement or @backingInt(r.point.site) <= @backingInt(p.traversal) or @backingInt(r.point.site) >= traversal.end) return error.InvalidFacts;
            },
        }
    }
    for (t.components) |r| {
        if (!templateValue(t, r.object) or !templateValue(t, r.input) or t.occurrences[@backingInt(r.input)].parent != r.object) return error.InvalidFacts;
    }
    for (t.capture_sites) |r| {
        if (@backingInt(r.site) >= t.occurrences.len or !rangeWithin(r.entries, t.captures.len)) return error.InvalidFacts;
    }
    for (t.iterator_passes) |r| {
        const site = @backingInt(r.site);
        const call = @backingInt(r.call);
        const scope = @backingInt(r.scope);
        if (site >= t.occurrences.len or scope >= t.occurrences.len or call >= t.occurrences.len or
            t.occurrences[site].meta.role != .statement or t.occurrences[scope].meta.role != .block or
            t.occurrences[scope].parent != r.site or t.occurrences[call].meta.role != .call or
            t.occurrences[call].parent != r.site or !templateValue(t, r.call) or @backingInt(r.caller) > t.tails.len) return error.InvalidFacts;
        for ([_]?F.BindingId{ r.item, r.index }) |id| if (id) |i| if (@backingInt(i) >= t.binding_count) return error.InvalidFacts;
        // A pass that returns makes its caller return: that exit has its own
        // unwind of the caller's prefix, even when the prefix is empty.
        if (b.occurrence(r.site) != null and b.cleanupAt(.{ .site = r.site, .role = .iterator_returned }) == null) return error.InvalidFacts;
    }
    for (t.task_records) |r| {
        if (@backingInt(r.site) >= t.occurrences.len or @backingInt(r.call) >= t.occurrences.len or
            t.occurrences[@backingInt(r.call)].meta.role != .call or @backingInt(r.group) >= locals.len) return error.InvalidFacts;
        if (r.publication) |p| if (@backingInt(p) >= t.occurrences.len or t.occurrences[@backingInt(p)].meta.role != .statement) return error.InvalidFacts;
        if (r.result_home) |home| {
            if (@backingInt(home) >= place_limit) return error.InvalidFacts;
            if (b.occurrence(r.site) != null) {
                const storage = b.storageAt(home) orelse return error.InvalidFacts;
                if (storage.acquisition != .task_result or storage.acquisition.task_result != r.call or storage.begin.site != r.site)
                    return error.InvalidFacts;
            }
        }
    }
    for (t.captures) |capture| switch (capture.source) {
        .binding => |local| if (@backingInt(local) >= t.binding_count) return error.InvalidFacts,
        .operand => |id| if (@backingInt(id) >= t.occurrences.len) return error.InvalidFacts,
    };
    for (t.tails, 0..) |r, i| {
        if (@backingInt(r.parent) > i or !rangeWithin(r.actions, t.actions.len)) return error.InvalidFacts;
    }
    for (t.points) |r| {
        if (@backingInt(r.point.site) >= t.occurrences.len or !rangeWithin(r.actions, t.actions.len) or !rangeWithin(r.after, t.actions.len) or
            @backingInt(r.head) > t.tails.len or @backingInt(r.stop) > t.tails.len) return error.InvalidFacts;
        var tail = r.head;
        while (tail != r.stop) {
            if (tail == .empty) return error.InvalidFacts;
            tail = t.tails[@backingInt(tail) - 1].parent;
        }
    }
    next = 0;
    for (t.tracked_parts) |r| {
        const i = @backingInt(r.root);
        if (i < next or i >= place_limit or r.paths.len == 0) return error.InvalidFacts;
        switch (b.place(r.root)) {
            .binding, .synthetic => {},
            .selection, .projected => return error.InvalidFacts,
        }
        for (r.paths, 0..) |path, k| {
            if (path.len == 0) return error.InvalidFacts;
            for (r.paths[0..k]) |seen| if (C.Part.eqlPath(path, seen)) return error.InvalidFacts;
        }
        next = i + 1;
    }
    for (t.replacements) |r| {
        if (@backingInt(r.site) >= t.occurrences.len or @backingInt(r.target) < t.binding_count or @backingInt(r.target) >= t.binding_count + t.places.len or
            @backingInt(r.root) >= place_limit or !rangeWithin(r.descendants, t.replacement_parts.len)) return error.InvalidFacts;
        const count = b.partPaths(r.root).len;
        if (r.exact) |i| if (i >= count) return error.InvalidFacts;
        for (r.descendants.slice(t.replacement_parts)) |i| if (i >= count) return error.InvalidFacts;
    }
    for (t.actions) |a| {
        const ownership = switch (a.kind) {
            .drop, .drop_remainder, .set_live, .clear_live, .advance_cursor, .release_storage, .transfer => true,
            else => false,
        };
        switch (a.target) {
            .binding => |id| if (@backingInt(id) >= t.binding_count or (ownership and b.ownerHome(id) == null)) return error.InvalidFacts,
            .part => |p| if (@backingInt(p.root) >= place_limit or p.ordinal >= b.partPaths(p.root).len) return error.InvalidFacts,
            .temporary => |id| {
                if (!templateValue(t, id)) return error.InvalidFacts;
                if ((ownership or a.kind == .end_storage) and unfiltered.targetPlace(a.target) == null) return error.InvalidFacts;
            },
            .projection => |id| if (@backingInt(id) >= place_limit) return error.InvalidFacts,
            .storage => |id| {
                if (@backingInt(id) >= place_limit) return error.InvalidFacts;
                const r = unfiltered.storageAt(id) orelse return error.InvalidFacts;
                switch (r.acquisition) {
                    .snapshot_backing, .list_backing => if (a.kind != .release_storage) return error.InvalidFacts,
                    .task_argument => if (a.kind != .drop and a.kind != .transfer) return error.InvalidFacts,
                    .text_builder => if (a.kind != .release_storage and a.kind != .transfer) return error.InvalidFacts,
                    else => return error.InvalidFacts,
                }
            },
        }
    }
}

test "a required value row cannot disappear" {
    const rows: []const F.Occurrence = &.{
        F.Occurrence.init(.root, 2, .root, null),
        F.Occurrence.init(.root, 2, .expression, 0),
    };
    var t: F.Template = .{ .occurrences = rows, .values = &.{.{ .source = .u64 }}, .binding_count = 0 };
    try validate(.{ .template = &t }, &.{});
    t.values = &.{};
    try std.testing.expectError(error.InvalidFacts, validate(.{ .template = &t }, &.{}));
    t.values = &.{.{ .source = .u64, .backing = .place }};
    try std.testing.expectError(error.InvalidFacts, validate(.{ .template = &t }, &.{}));
}

test "an addressable body does not satisfy a different expected key" {
    const a = std.testing.allocator;
    const root = F.Occurrence.init(.root, 1, .root, null);
    const t: F.Template = .{ .occurrences = &.{root}, .values = &.{}, .binding_count = 0 };
    const expected: F.BodyKey = .{ .root = .{ .ordinal = 2, .test_ = true } };
    const actual: F.Body = .{ .template = &t, .key = expected };
    const wrong: F.Body = .{ .template = &t, .key = .{ .root = .{ .ordinal = 2 } } };
    var checked: C.Body = .{ .locals = &.{}, .stmts = &.{}, .facts = &wrong };
    var c: Census = .{};
    c.begin(a);
    defer c.end();
    try c.expect(expected);
    try std.testing.expectError(error.InvalidFacts, c.body(checked, false));
    checked.facts = &actual;
    try c.body(checked, false);
    try std.testing.expectError(error.InvalidFacts, c.body(checked, false));
}

test "temporary cleanup and exact parts require valid storage identities" {
    const site: F.OccId = @fromBackingInt(1);
    const root: F.PlaceId = @fromBackingInt(0);
    const ty = C.Type.ofNamed(0);
    const part: F.PartId = .{ .root = root, .ordinal = 0 };
    const path: []const C.Part = &.{.{ .field = 1 }};
    var t: F.Template = .{
        .occurrences = &.{ F.Occurrence.init(.root, 2, .root, null), F.Occurrence.init(.root, 2, .expression, 0) },
        .values = &.{.{ .source = ty }},
        .binding_count = 0,
        .actions = &.{.{ .kind = .drop, .target = .{ .temporary = site } }},
    };
    const body: F.Body = .{ .template = &t };
    try std.testing.expectError(error.InvalidFacts, validate(body, &.{}));
    t.places = &.{.{ .synthetic = .{ .value = site, .role = .pending_owner } }};
    t.temporary_homes = &.{.{ .site = 1, .place = root }};
    t.storage = &.{.{ .place = root, .begin = .{ .site = site, .role = .acquisition }, .extent = .expression }};
    t.tracked_parts = &.{.{ .root = root, .paths = &.{path} }};
    t.actions = &.{
        .{ .kind = .clear_live, .target = .{ .part = part } },
        .{ .kind = .drop, .target = .{ .temporary = site } },
    };
    try validate(body, &.{});
    try std.testing.expectEqualSlices(C.Part, path, body.partPath(part));
    for (t.actions) |action| try std.testing.expectEqual(@as(?F.PlaceId, root), body.targetPlace(action.target));
    t.tracked_parts = &.{};
    try std.testing.expectError(error.InvalidFacts, validate(body, &.{}));
}
