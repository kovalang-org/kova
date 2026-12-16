//! Qualification-only ownership inventory. A cursor is a path through live
//! storage roots, not through the plan's cleanup instructions. The same
//! acquired value can owe a discharge on several alternative edges.

const std = @import("std");
const F = @import("checked.zig").facts;
const Allocator = std.mem.Allocator;

pub const Fresh = struct { value: F.OccId, kind: std.meta.Tag(@import("checked.zig").Expr.Kind), at: ?*const @import("checked.zig").Loc = null };

pub const Loss = struct {
    value: F.OccId,
    at: @FieldType(Fresh, "at") = null,
    reason: union(enum) { unclaimed: @FieldType(Fresh, "kind"), shared },
};

/// An owner nobody acquires or receives is lost; one an unwrap shares with
/// its operand is freed twice. The inventory checks only duties the plan
/// opens, so this enumerates owners from the evaluations.
pub fn unclaimed(a: Allocator, fresh: []const Fresh, handed: *const std.AutoHashMapUnmanaged(F.OccId, void), storage: []const F.Storage, boundaries: []const F.Boundary) Allocator.Error!?Loss {
    var acquired: std.AutoHashMapUnmanaged(F.OccId, void) = .empty;
    defer acquired.deinit(a);
    for (storage) |row| switch (row.acquisition) {
        .owned_value, .item_run => |site| try acquired.put(a, site, {}),
        else => {},
    };
    var claims = try handed.clone(a);
    defer claims.deinit(a);
    var owners = acquired.keyIterator();
    while (owners.next()) |site| try claims.put(a, site.*, {});
    // Only a checked take hands on the wrapper. Receiving a projected read
    // says nothing about the other arm. Parent boundaries precede children.
    for (boundaries) |row| {
        const claimed = switch (row.role) {
            .binding, .store, .returned, .yielded, .join_input => true,
            .projection => switch (row.adjustment) {
                .inject_optional, .inject_success, .inject_error, .erase_interface => true,
                .take => claims.contains(row.site),
                else => false,
            },
            else => false,
        };
        if (claimed) try claims.put(a, row.input, {});
    }
    for (fresh) |owner| if (!claims.contains(owner.value)) return .{ .value = owner.value, .at = owner.at, .reason = .{ .unclaimed = owner.kind } };
    // A read borrows its operand's owner; a take hands that owner on
    // through the arm. Either one with an acquisition of its own frees twice.
    for (boundaries) |row| if (row.role == .projection) {
        const shared = switch (row.adjustment) {
            .unwrap => row.site,
            .take => row.input,
            else => continue,
        };
        if (acquired.contains(shared)) return .{ .value = shared, .reason = .shared };
    };
    return null;
}

pub fn hasTarget(targets: []const F.Target, target: F.Target) bool {
    for (targets) |candidate| if (std.meta.eql(candidate, target)) return true;
    return false;
}

pub const Cursor = enum(u32) { empty, _ };

pub const Duty = struct {
    target: F.Target,
    resource: enum { value, run, allocation, group },
    conditional: bool = false,
    /// A borrowed temporary survives the operation that borrows it; other
    /// pending operands pass to the operation (or a callee) on invocation.
    survives_operand_commit: bool = false,

    fn discharge(d: Duty) F.Action {
        return .{
            .target = d.target,
            .kind = switch (d.resource) {
                .value => .drop,
                .run => .drop_remainder,
                .allocation => .release_storage,
                .group => .close,
            },
            .guard = if (d.conditional) .live else .always,
        };
    }
};

const Node = struct { duty: Duty, parent: Cursor };
const Edge = struct { point: F.Point, head: Cursor, stop: Cursor };

pub const Inventory = struct {
    a: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    direct: std.ArrayList(Direct) = .empty,

    const Direct = struct { point: F.Point, effect: F.Action };

    pub fn deinit(i: *Inventory) void {
        i.nodes.deinit(i.a);
        i.edges.deinit(i.a);
        i.direct.deinit(i.a);
    }

    pub fn acquire(i: *Inventory, parent: Cursor, duty: Duty) Allocator.Error!Cursor {
        try i.nodes.append(i.a, .{ .duty = duty, .parent = parent });
        return @fromBackingInt(@as(u32, @intCast(i.nodes.items.len)));
    }

    fn get(i: Inventory, cursor: Cursor) Node {
        return i.nodes.items[@backingInt(cursor) - 1];
    }

    pub fn commit(i: *Inventory, head: Cursor, stop: Cursor) Allocator.Error!Cursor {
        var cursor = head;
        while (cursor != stop and i.get(cursor).duty.survives_operand_commit) cursor = i.get(cursor).parent;
        if (cursor == stop) return head;
        var retained: std.ArrayList(Duty) = .empty;
        defer retained.deinit(i.a);
        cursor = head;
        while (cursor != stop) {
            const node = i.get(cursor);
            if (node.duty.survives_operand_commit) try retained.append(i.a, node.duty);
            cursor = node.parent;
        }
        var result = stop;
        while (retained.pop()) |duty| result = try i.acquire(result, duty);
        return result;
    }

    pub fn without(i: *Inventory, head: Cursor, stop: Cursor, targets: []const F.Target) Allocator.Error!Cursor {
        var retained: std.ArrayList(Duty) = .empty;
        defer retained.deinit(i.a);
        var cursor = head;
        while (cursor != stop) {
            const node = i.get(cursor);
            if (!hasTarget(targets, node.duty.target)) try retained.append(i.a, node.duty);
            cursor = node.parent;
        }
        var result = stop;
        while (retained.pop()) |duty| result = try i.acquire(result, duty);
        return result;
    }

    pub fn edge(i: *Inventory, point: F.Point, head: Cursor, stop: Cursor) Allocator.Error!void {
        try i.edges.append(i.a, .{ .point = point, .head = head, .stop = stop });
    }

    pub fn require(i: *Inventory, point: F.Point, effect: F.Action) Allocator.Error!void {
        try i.direct.append(i.a, .{ .point = point, .effect = effect });
    }

    pub fn includeAdaptations(i: *Inventory, b: F.Body) Allocator.Error!?Failure {
        for (b.template.boundaries) |boundary| {
            const items = boundary.items orelse continue;
            // A spawned call is never invoked in the parent: its record's
            // outcomes discharge what the call's items owe.
            if (boundary.borrow_group != null and items != .snapshot) {
                const record = for (b.template.task_records) |record| {
                    if (record.call == boundary.site) break record;
                } else return .{ .point = .{ .site = boundary.site, .role = .call_invoke }, .target = null, .reason = .missing_task_home };
                switch (items) {
                    // The worker doesn't consume the parent's home. A queued
                    // List is either dropped intact or split after invocation.
                    .list => |list| {
                        const a = boundary.ordinal;
                        const enqueue = F.TaskRecord.argumentPoint(record.site, .task_enqueue, a);
                        const parent: F.Target = .{ .temporary = b.place(list.owner).synthetic.value };
                        const home = list.record orelse return .{ .point = enqueue, .target = parent, .reason = .missing_task_home };
                        try i.require(enqueue, .{ .target = parent, .kind = .transfer });
                        try i.require(F.TaskRecord.argumentPoint(record.site, .task_unstarted, a), .{ .target = .{ .storage = home }, .kind = .drop });
                        try i.require(F.TaskRecord.argumentPoint(record.site, .task_invoked, a), .{ .target = .{ .storage = home }, .kind = .transfer });
                        try i.require(F.TaskRecord.argumentPoint(record.site, .task_completed, a), .{ .target = .{ .storage = list.backing }, .kind = .release_storage });
                    },
                    // The record takes an array's or a forwarded run's owner
                    // where it lies, drops it if unstarted and hands it to
                    // the worker on invocation, at its record-wide points.
                    .array, .forward => {
                        const owner, const drop: @FieldType(F.Action, "kind") = switch (items) {
                            .array => |array| .{ array.owner orelse continue, .drop },
                            .forward => |run| .{ run, .drop_remainder },
                            .list, .snapshot => unreachable,
                        };
                        const target: F.Target = .{ .temporary = b.place(owner).synthetic.value };
                        try i.require(.{ .site = record.site, .role = .task_unstarted }, .{ .target = target, .kind = drop });
                        try i.require(.{ .site = record.site, .role = .task_invoked }, .{ .target = target, .kind = .transfer });
                    },
                    .snapshot => unreachable,
                }
                continue;
            }
            const transfer: F.Point = .{ .site = boundary.site, .role = .call_invoke };
            const returned: F.Point = .{ .site = boundary.site, .role = .call_return };
            const backing = switch (items) {
                .snapshot => |storage| storage,
                .list => |list| list.backing,
                .array, .forward => null,
            };
            if (backing) |allocation|
                try i.require(returned, .{ .target = .{ .storage = allocation }, .kind = .release_storage });
            const owner = switch (items) {
                .snapshot => null,
                .list => |list| list.owner,
                .array => |array| array.owner,
                .forward => |run| run,
            };
            if (owner) |place|
                try i.require(transfer, .{ .target = .{ .temporary = b.place(place).synthetic.value }, .kind = .transfer });
        }
        return null;
    }

    pub const Failure = struct {
        point: F.Point,
        target: ?F.Target,
        reason: enum { untracked_acquisition, missing_task_home, missing_edge, missing_discharge, unexpected_discharge, wrong_discharge },
    };

    fn acquiredDuty(i: Inventory, b: F.Body, storage: F.Storage) ?F.Target {
        const target: F.Target = switch (storage.acquisition) {
            .cell => return null,
            .owned_value, .item_run => |site| .{ .temporary = site },
            .snapshot_backing, .list_backing, .text_builder, .task_argument => .{ .storage = storage.place },
            .error_payload => .{ .projection = storage.place },
            .task_result => blk: {
                for (b.template.task_records) |record| if (record.result_home == storage.place)
                    break :blk .{ .binding = record.group };
                return .{ .storage = storage.place };
            },
        };
        for (i.nodes.items) |node| {
            if (std.meta.eql(node.duty.target, target)) return null;
        }
        for (i.direct.items) |d| {
            if (!std.meta.eql(d.effect.target, target)) continue;
            switch (d.effect.kind) {
                .drop, .drop_remainder, .release_storage, .transfer => return null,
                else => {},
            }
        }
        return target;
    }

    pub fn verify(i: Inventory, b: F.Body) ?Failure {
        for (b.template.storage) |storage| if (i.acquiredDuty(b, storage)) |target|
            return .{ .point = storage.begin, .target = target, .reason = .untracked_acquisition };
        for (i.edges.items) |edge_| {
            const p = edge_.point;
            const actual = b.cleanupAt(p) orelse {
                if (edge_.head == edge_.stop and p.role == .expression_end) continue;
                return .{ .point = p, .target = if (edge_.head != edge_.stop) i.get(edge_.head).duty.target else null, .reason = .missing_edge };
            };
            // In-line transitions (for example accepting a task's outgoing
            // payload) belong to their own checkpoint. This comparison is of
            // the unwind itself, regardless of how the plan shared its tails.
            var cursor = edge_.head;
            var tail = actual.head;
            while (tail != actual.stop) {
                if (tail == .empty or @backingInt(tail) > b.template.tails.len) return .{ .point = p, .target = null, .reason = .wrong_discharge };
                const row = b.template.tails[@backingInt(tail) - 1];
                var clear: ?F.Target = null;
                for (row.actions.slice(b.template.actions)) |action| {
                    if (clear) |target| {
                        const retire: F.Action = .{ .target = target, .kind = .clear_live };
                        if (!std.meta.eql(retire, action)) return .{ .point = p, .target = target, .reason = .wrong_discharge };
                        clear = null;
                        continue;
                    }
                    if (!isOwnership(action)) continue;
                    if (cursor == edge_.stop) return .{ .point = p, .target = action.target, .reason = .unexpected_discharge };
                    const node = i.get(cursor);
                    if (!std.meta.eql(action, node.duty.discharge()))
                        return .{ .point = p, .target = node.duty.target, .reason = .wrong_discharge };
                    if (node.duty.survives_operand_commit and node.duty.conditional) clear = node.duty.target;
                    cursor = node.parent;
                }
                if (clear) |target| return .{ .point = p, .target = target, .reason = .missing_discharge };
                tail = row.parent;
            }
            if (cursor != edge_.stop)
                return .{ .point = p, .target = i.get(cursor).duty.target, .reason = .missing_discharge };
        }
        for (b.template.points, 0..) |cleanup, index| {
            const p = cleanup.point;
            for (b.template.points[0..index]) |prior| {
                if (std.meta.eql(prior.point, p)) return .{ .point = p, .target = null, .reason = .wrong_discharge };
            }
            if (cleanup.head != cleanup.stop) {
                if (p.role != .fatal) {
                    for (i.edges.items) |edge_| {
                        if (std.meta.eql(edge_.point, p)) break;
                    } else return .{ .point = p, .target = null, .reason = .unexpected_discharge };
                } else return .{ .point = p, .target = null, .reason = .unexpected_discharge };
            }
            if (p.role == .fatal and (cleanup.actions.len != 0 or cleanup.after.len != 0))
                return .{ .point = p, .target = null, .reason = .unexpected_discharge };
            for ([_][]const F.Action{ cleanup.actions.slice(b.template.actions), cleanup.after.slice(b.template.actions) }) |actions| {
                for (actions) |action| {
                    if (!isOwnership(action)) continue;
                    for (i.direct.items) |d| {
                        if (std.meta.eql(d.point, cleanup.point) and std.meta.eql(d.effect, action)) break;
                    } else return .{ .point = cleanup.point, .target = action.target, .reason = .unexpected_discharge };
                }
            }
        }
        for (i.direct.items) |d| {
            const p = d.point;
            const actual = b.cleanupAt(p) orelse return .{ .point = p, .target = d.effect.target, .reason = .missing_edge };
            var count: u32 = 0;
            for ([_][]const F.Action{ actual.actions.slice(b.template.actions), actual.after.slice(b.template.actions) }) |actions| {
                for (actions) |action| {
                    if (std.meta.eql(action, d.effect)) count += 1;
                }
            }
            if (count != 1) return .{ .point = p, .target = d.effect.target, .reason = if (count == 0) .missing_discharge else .unexpected_discharge };
        }
        return null;
    }

    fn isOwnership(a: F.Action) bool {
        return switch (a.kind) {
            .drop, .drop_remainder, .release_storage, .transfer, .set_live, .clear_live, .advance_cursor, .close, .publish, .take_error => true,
            else => false,
        };
    }
};

test "unwind obligations reject missing, duplicated, and misplaced releases" {
    var i: Inventory = .{ .a = std.testing.allocator };
    defer i.deinit();
    const value: F.Target = .{ .storage = @fromBackingInt(1) };
    const acquire = try i.acquire(.empty, .{ .target = value, .resource = .allocation });
    const before: F.Point = .{ .site = @fromBackingInt(1), .role = .failed_try };
    const after: F.Point = .{ .site = @fromBackingInt(2), .role = .failed_try };
    try i.edge(before, .empty, .empty);
    try i.edge(after, acquire, .empty);
    const actions: []const F.Action = &.{
        .{ .target = value, .kind = .release_storage },
        .{ .target = value, .kind = .release_storage },
    };
    var tails = [_]F.Tail{.{ .parent = .empty, .actions = .{ .start = 0, .len = 1 } }};
    var points = [_]F.Cleanup{
        .{ .point = before },
        .{ .point = after, .head = @fromBackingInt(1) },
    };
    const t: F.Template = .{
        .occurrences = &.{ F.Occurrence.init(.root, 3, .root, null), F.Occurrence.init(.root, 2, .expression, 0), F.Occurrence.init(.root, 3, .expression, 1) },
        .values = &.{ .{ .source = .u64 }, .{ .source = .u64 } },
        .binding_count = 0,
        .tails = &tails,
        .points = &points,
        .actions = actions,
    };
    const b: F.Body = .{ .template = &t };
    try std.testing.expect(i.verify(b) == null);
    tails[0].actions.len = 0;
    try std.testing.expectEqual(.missing_discharge, i.verify(b).?.reason);
    tails[0].actions.len = 2;
    try std.testing.expectEqual(.unexpected_discharge, i.verify(b).?.reason);
    tails[0].actions.len = 1;
    std.mem.swap(F.TailId, &points[0].head, &points[1].head);
    try std.testing.expectEqual(before, i.verify(b).?.point);
    try std.testing.expectEqual(.unexpected_discharge, i.verify(b).?.reason);
}

test "ownership instructions cannot hide on an unrecorded edge" {
    var i: Inventory = .{ .a = std.testing.allocator };
    defer i.deinit();
    const value: F.Target = .{ .storage = @fromBackingInt(1) };
    const head = try i.acquire(.empty, .{ .target = value, .resource = .allocation });
    const roles: []const F.Point.Role = &.{ .scope_end, .failed_try, .break_, .continue_ };
    const actions: []const F.Action = &.{
        .{ .target = value, .kind = .release_storage },
        .{ .target = value, .kind = .release_storage },
    };
    var points: [5]F.Cleanup = undefined;
    for (roles, 0..) |role, j| {
        const edge: F.Point = .{ .site = @fromBackingInt(1), .role = role };
        points[j] = .{ .point = edge, .head = @fromBackingInt(1) };
        try i.edge(edge, head, .empty);
    }
    points[4] = .{ .point = .{ .site = @fromBackingInt(1), .role = .fatal } };
    var tails = [_]F.Tail{.{ .parent = .empty, .actions = .{ .start = 0, .len = 1 } }};
    const t: F.Template = .{
        .occurrences = &.{ F.Occurrence.init(.root, 2, .root, null), F.Occurrence.init(.root, 2, .statement, null) },
        .values = &.{},
        .binding_count = 0,
        .tails = &tails,
        .points = &points,
        .actions = actions,
    };
    const b: F.Body = .{ .template = &t };
    try std.testing.expect(i.verify(b) == null);
    for (points[0..4]) |*point| {
        point.head = .empty;
        try std.testing.expectEqual(point.point, i.verify(b).?.point);
        try std.testing.expectEqual(.missing_discharge, i.verify(b).?.reason);
        point.head = @fromBackingInt(1);
    }
    tails[0].actions.len = 2;
    try std.testing.expectEqual(.unexpected_discharge, i.verify(b).?.reason);
    tails[0].actions.len = 1;
    points[4].head = @fromBackingInt(1);
    try std.testing.expectEqual(.unexpected_discharge, i.verify(b).?.reason);
    try std.testing.expectEqual(points[4].point, i.verify(b).?.point);
}
