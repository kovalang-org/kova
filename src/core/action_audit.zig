//! Checks that lowering consumes the checked cleanup points of one emitted body.
const std = @import("std");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");

pub const enabled = @import("builtin").mode == .debug or @import("build_options").verify_lowered;

pub const Audit = struct {
    // The lexical body/closure owns the whole namespace, except for the
    // subtrees emitted as separate iterator continuations.
    excluded: std.DynamicBitSetUnmanaged,
    no_fallthrough: std.DynamicBitSetUnmanaged,
    emitted: std.DynamicBitSetUnmanaged,
    pass: ?F.IteratorPass,

    pub fn init(a: std.mem.Allocator, body: F.Body, pass: ?F.IteratorPass) !Audit {
        return initScope(a, body, if (pass) |p| p.scope else .root, pass);
    }

    /// A task publication callback owns only its statement's subtree.
    pub fn initScope(a: std.mem.Allocator, body: F.Body, scope: F.OccId, pass: ?F.IteratorPass) !Audit {
        const n = body.template.occurrences.len;
        var out: Audit = .{
            .excluded = try .initEmpty(a, n),
            .no_fallthrough = try .initEmpty(a, body.template.points.len),
            .emitted = try .initEmpty(a, body.template.points.len),
            .pass = pass,
        };
        const start = @backingInt(scope);
        const end = body.occurrence(scope).?.end;
        out.excluded.setRangeValue(.{ .start = 0, .end = start }, true);
        out.excluded.setRangeValue(.{ .start = end, .end = n }, true);
        for (body.template.iterator_passes) |nested| {
            const i = @backingInt(nested.scope);
            if (i <= start or i >= end) continue;
            const row = body.occurrence(nested.scope) orelse continue;
            out.excluded.setRangeValue(.{ .start = i, .end = row.end }, true);
        }
        return out;
    }

    pub fn deadSubtree(a: *Audit, body: F.Body, id: F.OccId) void {
        a.excluded.setRangeValue(.{ .start = @backingInt(id), .end = body.occurrence(id).?.end }, true);
    }

    pub fn noFallthrough(a: *Audit, body: F.Body, point: F.Point) void {
        if (body.cleanupIndex(point)) |i| a.no_fallthrough.set(i);
    }

    pub fn complete(a: *Audit, i: usize) void {
        a.emitted.set(i);
    }

    pub fn missing(a: Audit, body: F.Body, context: anytype) ?F.Body.ActionId {
        for (body.template.points, 0..) |row, i| {
            // The task record's generated callbacks own these edges.
            switch (row.point.role) {
                .task_unstarted, .task_invoked, .task_completed => continue,
                else => {},
            }
            if (a.emitted.isSet(i) or a.no_fallthrough.isSet(i) or body.occurrence(row.point.site) == null) continue;
            // A user iterator's backedge is in its continuation even though
            // the point is named by the caller's iterate statement.
            const backedge_pass = if (row.point.role == .loop_backedge) body.iteratorPassAt(row.point.site) else null;
            const site = if (backedge_pass) |p| p.scope else row.point.site;
            if (a.excluded.isSet(@backingInt(site))) continue;
            var it = body.actionsOf(row);
            if (a.pass) |pass| if (unwindsCaller(row.point.role)) {
                it.stop = pass.caller;
            };
            while (it.next(context.declaredTypes())) |action| {
                if (context.actionEffect(action[1]) != .none) return action[0];
            }
        }
        return null;
    }
};

pub fn sameActions(types: @import("values.zig").Types, first: F.Body.Actions, second: F.Body.Actions) bool {
    var a = first;
    var b = second;
    while (a.next(types)) |left| {
        const right = b.next(types) orelse return false;
        if (!std.meta.eql(left[1], right[1])) return false;
    }
    return b.next(types) == null;
}

pub fn unwindsCaller(role: F.Point.Role) bool {
    return switch (role) {
        .returned, .failed_try, .stopped, .iterator_returned => true,
        else => false,
    };
}

pub fn requiresRow(role: F.Point.Role) bool {
    return switch (role) {
        .scope_end, .returned, .failed_try, .break_, .continue_, .loop_exhausted, .iterator_returned, .loop_backedge, .yielded, .resumed, .stopped, .present, .absent, .bypass, .fatal, .group_success, .group_failure, .task_unstarted, .task_invoked, .task_completed => true,
        else => false,
    };
}

const TestContext = struct {
    fn declaredTypes(_: TestContext) @import("values.zig").Types {
        return .{};
    }

    fn actionEffect(_: TestContext, action: F.Action) Effect {
        return if (action.kind == .release_storage) .release else .none;
    }
};

fn testOmission(omitted: usize) !void {
    const occurrences = [_]F.Occurrence{
        .init(.root, 4, .root, null),
        .init(.root, 2, .statement, null),
        .init(.root, 3, .expression, null),
        .init(.root, 4, .statement, null),
    };
    const points = [_]F.Cleanup{
        .{ .point = .{ .site = @fromBackingInt(1), .role = .returned }, .actions = .{ .len = 1 } },
        .{ .point = .{ .site = @fromBackingInt(2), .role = .failed_try }, .actions = .{ .len = 1 } },
        .{ .point = .{ .site = @fromBackingInt(3), .role = .break_ }, .actions = .{ .len = 1 } },
    };
    const body: F.Body = .{ .template = &.{
        .occurrences = &occurrences,
        .values = &.{},
        .binding_count = 0,
        .points = &points,
        .actions = &.{.{ .target = .{ .storage = @fromBackingInt(0) }, .kind = .release_storage }},
    } };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var audit = try Audit.init(arena.allocator(), body, null);
    for (points, 0..) |_, i| if (i != omitted) audit.complete(i);
    try std.testing.expectEqual(@as(?F.Body.ActionId, .{ .point = points[omitted].point, .position = 0 }), audit.missing(body, TestContext{}));
    audit.complete(omitted);
    try std.testing.expectEqual(null, audit.missing(body, TestContext{}));
}

test "action audit catches an omitted return cleanup" {
    try testOmission(0);
}

test "action audit catches an omitted failed-try cleanup" {
    try testOmission(1);
}

test "action audit catches an omitted break cleanup" {
    try testOmission(2);
}

test "a continuation owns its pass's exit points but not its caller's unwind" {
    const iter: F.OccId = @fromBackingInt(1);
    const scope: F.OccId = @fromBackingInt(2);
    const ret: F.OccId = @fromBackingInt(3);
    const caller: F.TailId = @fromBackingInt(1);
    const pass: F.IteratorPass = .{
        .site = iter,
        .call = iter,
        .scope = scope,
        .item = null,
        .index = null,
        .item_mode = .value,
        .caller = caller,
    };
    const return_point: F.Point = .{ .site = ret, .role = .returned };
    const backedge: F.Point = .{ .site = iter, .role = .loop_backedge };
    const body: F.Body = .{ .template = &.{
        .occurrences = &.{
            .init(.root, 4, .root, null),
            .init(.root, 4, .statement, null),
            .init(iter, 4, .block, null),
            .init(scope, 4, .statement, null),
        },
        .values = &.{},
        .binding_count = 0,
        .iterator_passes = &.{pass},
        .points = &.{
            .{ .point = backedge, .actions = .{ .len = 1 } },
            .{ .point = return_point, .head = caller },
        },
        .tails = &.{.{ .parent = .empty, .actions = .{ .len = 1 } }},
        .actions = &.{.{ .target = .{ .storage = @fromBackingInt(0) }, .kind = .release_storage }},
    } };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const owner = try Audit.init(arena.allocator(), body, null);
    try std.testing.expectEqual(null, owner.missing(body, TestContext{}));
    var continuation = try Audit.init(arena.allocator(), body, pass);
    try std.testing.expectEqual(@as(?F.Body.ActionId, .{ .point = backedge, .position = 0 }), continuation.missing(body, TestContext{}));
    // The pass returns; its normal backedge is unreachable.
    continuation.noFallthrough(body, backedge);
    try std.testing.expectEqual(null, continuation.missing(body, TestContext{}));
}

/// Match an effect in the instructions appended by a single action. Address
/// calculations, flag tests, and mere dispatch are not cleanup evidence.
pub const Effect = union(enum) {
    none,
    store: G.Value,
    lifetime: [2]?G.Slot,
    runtime: G.Runtime,
    release,
    drop,

    pub fn observed(effect: Effect, insts: []const G.Inst) bool {
        var slots = if (effect == .lifetime) effect.lifetime else [2]?G.Slot{ null, null };
        for (insts) |inst| switch (inst.op) {
            .store => |store| if (effect == .store and store.pointer == effect.store) return true,
            .runtime_call => |call| {
                if (effect == .runtime and effect.runtime == call.callee) return true;
                if ((effect == .release or effect == .drop) and call.callee == .free) return true;
            },
            .call => if (effect == .drop) return true,
            .lifetime => |life| if (effect == .lifetime and !life.live) {
                for (&slots) |*slot| if (slot.* == life.slot) {
                    slot.* = null;
                    break;
                };
            },
            else => {},
        };
        return effect == .none or (effect == .lifetime and slots[0] == null and slots[1] == null);
    }
};

test "dispatch without its required graph effect is not consumption" {
    const cell: G.Value = @fromBackingInt(0);
    const other: G.Value = @fromBackingInt(1);
    const value: G.Value = @fromBackingInt(2);
    const clear: Effect = .{ .store = cell };
    const release: Effect = .release;
    const different_store: G.Inst = .{ .result = null, .op = .{ .store = .{ .pointer = other, .value = value } } };
    try std.testing.expect(!clear.observed(&.{}));
    try std.testing.expect(!clear.observed(&.{different_store}));
    try std.testing.expect(clear.observed(&.{.{ .result = null, .op = .{ .store = .{ .pointer = cell, .value = value } } }}));
    try std.testing.expect(!release.observed(&.{different_store}));
    try std.testing.expect(release.observed(&.{.{ .result = null, .op = .{ .runtime_call = .{ .callee = .free, .args = &.{cell} } } }}));
}
