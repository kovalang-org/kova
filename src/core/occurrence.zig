//! Subtree cursor over owning-edge identities, including holes in instances.
const F = @import("../checked.zig").facts;
const std = @import("std");

pub const Cursor = struct {
    body: *const F.Body,
    next: u32,

    pub fn init(body: *const F.Body) Cursor {
        return .{ .body = body, .next = body.template.binding_count + 1 };
    }

    pub fn take(c: *Cursor, role: F.Role) F.OccId {
        return c.takeChecked(role) catch |err| c.fail(@fromBackingInt(c.next), "{s} while taking {s}", .{ @errorName(err), @tagName(role) });
    }

    fn takeChecked(c: *Cursor, role: F.Role) error{ WrongRole, MissingOccurrence }!F.OccId {
        while (c.next < c.body.template.occurrences.len) {
            const id: F.OccId = @fromBackingInt(c.next);
            if (c.body.occurrence(id)) |row| {
                if (row.meta.role != role) return error.WrongRole;
                c.next += 1;
                return id;
            }
            c.next += 1;
        }
        return error.MissingOccurrence;
    }

    pub fn finish(c: *Cursor, id: F.OccId) void {
        const row = c.body.occurrence(id) orelse c.fail(id, "subtree is absent", .{});
        if (c.next < @backingInt(id) or c.next > row.end or row.end > c.body.template.occurrences.len)
            c.fail(id, "cursor {d} outside subtree ending at {d}", .{ c.next, row.end });
        c.next = row.end;
    }

    pub fn value(c: Cursor, id: F.OccId) F.Value {
        return c.body.value(id) orelse c.fail(id, "value fact is absent", .{});
    }

    pub fn boundary(c: Cursor, id: F.OccId, ordinal: u32) F.Boundary {
        return c.body.boundaryAt(id, ordinal) orelse c.fail(id, "boundary fact {d} is absent", .{ordinal});
    }

    pub fn fail(c: Cursor, id: F.OccId, comptime fmt: []const u8, args: anytype) noreturn {
        std.debug.panic("internal compiler error: core facts in body {x}, occurrence {d}: " ++ fmt, .{ c.body.key.hash(), @backingInt(id) } ++ args);
    }
};

test "cursor rejects an owning edge with the wrong role" {
    const facts: F.Body = .{ .template = &.{
        .occurrences = &.{ .init(.root, 2, .root, null), .init(.root, 2, .statement, null) },
        .values = &.{},
        .binding_count = 0,
    } };
    var c: Cursor = .init(&facts);
    try std.testing.expectError(error.WrongRole, c.takeChecked(.block));
    c = .init(&facts);
    try std.testing.expectEqual(@as(F.OccId, @fromBackingInt(1)), try c.takeChecked(.statement));
    try std.testing.expectError(error.MissingOccurrence, c.takeChecked(.statement));
}
