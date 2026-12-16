//! Provide checked summaries and optional read observation to the image planner.
const plan = @import("../core/plan.zig");
const checks = @import("../result_hashes.zig");
const Cache = @import("../checker/check_cache.zig").Cache;

pub fn inputs() plan.Inputs {
    const state = checks.active orelse return .{};
    return .{
        .summaries = if (state.cache) |cache| &cache.summaries else null,
        .observation = if (state.contain) .{ .context = state, .begin = watch } else null,
    };
}

pub fn replay() Cache.Replay {
    return .{ .cache = if (checks.active) |s| s.cache else null };
}

fn watch(context: *anyopaque, subject: plan.ReadObserver.Subject, phase: []const u8) !?plan.ReadObserver.Scope {
    const s: *checks.State = @ptrCast(@alignCast(context));
    const id: checks.Subject = switch (subject) {
        .function => |f| .{ .function = f },
        .display => |impl| id: {
            // A witness's display recipes belong to the implementing type,
            // not the body that requested the table.
            const body = try s.a.create(@import("../checker/fingerprints.zig").Body);
            body.* = try checks.recipeKey(&s.keys.?, &.{impl});
            break :id .{ .recipe = body };
        },
    };
    const scope = try checks.watchReads(s, id, phase) orelse return null;
    return .{ .context = scope, .finish = end };
}

fn end(context: *anyopaque) void {
    const scope: *checks.Scope = @ptrCast(@alignCast(context));
    scope.end();
}
