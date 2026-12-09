//! Format runner output and define the tally, lane and timing receipts.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diff = @import("../diff.zig");
const timing = @import("../cases_time.zig");
const Target = @import("../target.zig").Target;

pub const Lane = enum {
    ordinary,
    @"checked-heap",
    @"sanitized-runtime",
    @"written-static",
    @"release-compile",
    check,

    pub fn flag(lane: Lane) []const u8 {
        return switch (lane) {
            .ordinary => unreachable,
            inline else => |mode| "--mode=" ++ @tagName(mode),
        };
    }

    pub fn parse(arg: []const u8) ?Lane {
        const name = std.mem.cutPrefix(u8, arg, "--mode=") orelse return null;
        const lane = std.meta.stringToEnum(Lane, name) orelse return null;
        return if (lane == .ordinary) null else lane;
    }
};

pub const Mode = struct {
    update: bool = false,
    lane: Lane = .ordinary,
    /// `--target=NAME` with `--mode=written-static`: the programs and the default tests are built for
    /// this target and run by `KOVA_INTERNAL_RUNNER` where it isn't the host's; null for the host's.
    target: ?Target = null,
};

/// What the run of a case adds to the summary.
pub const Tally = struct {
    failed: usize = 0,
    declined: usize = 0,
    /// No supplemental action was applicable.
    not_run: usize = 0,
    /// `--update`: the case's `expected.txt` was written.
    written: usize = 0,
    /// The case was skipped: the C compiler finds no header its `needs.txt` names, the CPU
    /// lacks a feature it names, or a program it names is missing (`absentNeed`).
    absent: usize = 0,
    /// The case ran with actions this host can't run left to its snapshot: a sanitizer's
    /// and a C host's, where `kova` builds no sanitized code (`Runner.leaves`), and a run's
    /// write to `/dev/full`, where there is none.
    unbuilt: usize = 0,

    const fields = std.meta.fieldNames(Tally);

    pub fn add(t: *Tally, other: Tally) void {
        inline for (fields) |f| @field(t, f) += @field(other, f);
    }

    /// The case worker starts its stderr with this tally; `parse` reads it.
    pub fn format(t: Tally, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll("tally");
        inline for (fields) |f| try w.print(" {d}", .{@field(t, f)});
        try w.writeAll("\n");
    }

    /// The tally `text` is the line of, if it is one.
    pub fn parse(text: []const u8) ?Tally {
        var words = std.mem.tokenizeAny(u8, text, " \n");
        if (!std.mem.eql(u8, words.next() orelse "", "tally")) return null;
        var t: Tally = .{};
        inline for (fields) |f| @field(t, f) = std.fmt.parseInt(usize, words.next() orelse return null, 10) catch return null;
        return if (words.next() == null) t else null;
    }
};

test Tally {
    const t: Tally = .{ .failed = 1, .absent = 2 };
    var buf: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{f}", .{t});
    try std.testing.expectEqualStrings("tally 1 0 0 0 2 0\n", line);
    try std.testing.expectEqual(t, Tally.parse(line).?);
    try std.testing.expectEqual(null, Tally.parse("tally 1 0 2\n"));
    try std.testing.expectEqual(null, Tally.parse("error: OutOfMemory\n"));
}

pub const GateClass = enum { eligible, @"host-only", @"sanitizer-only" };

const GateStatus = enum { @"not-run", pass, decline, fail };

pub const CaseClass = struct { case: []const u8, class: GateClass };

const WrittenCounts = struct {
    passed: usize = 0,
    declined: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    musl: usize = 0,
    glibc_linked: usize = 0,

    fn add(total: *WrittenCounts, other: WrittenCounts) void {
        inline for (comptime std.meta.fieldNames(WrittenCounts)) |field| @field(total, field) += @field(other, field);
    }
};

pub const WrittenTotal = struct {
    cases: std.EnumArray(WrittenLane.Status, usize) = .initFill(0),
    actions: WrittenCounts = .{},

    pub fn add(total: *WrittenTotal, lane: WrittenLane) void {
        total.cases.getPtr(lane.status).* += 1;
        total.actions.add(lane.actions);
    }
};

pub const WrittenLane = struct {
    const Status = enum { @"not-run", passed, declined, failed };
    status: Status = .@"not-run",
    first_blocker: ?[]const u8 = null,
    actions: WrittenCounts = .{},

    pub fn finish(lane: *WrittenLane, case_failed: bool) void {
        lane.status = if (case_failed or lane.actions.failed != 0) .failed else if (lane.actions.declined != 0) .declined else if (lane.actions.passed != 0) .passed else .@"not-run";
    }

    pub fn decline(lane: *WrittenLane, reason: []const u8) void {
        lane.actions.declined += 1;
        if (lane.first_blocker == null) lane.first_blocker = reason;
    }
};

pub const ActionTiming = struct {
    kind: enum { test_default, test_variant, run, host, doc, format, build, check },
    variant: ?[]const u8 = null,
    cost: timing.Cost = .{ .wall_us = 0 },
    fix_rechecks: ?timing.Cost = null,
};

pub const CaseTiming = struct {
    wall_us: i64,
    cpu_us: ?i64 = null,
    actions: []const ActionTiming,
};

pub const TimeRow = struct {
    case: []const u8,
    timing: ?CaseTiming = null,
};

pub const GateRow = struct {
    case: []const u8,
    class: GateClass,
    status: GateStatus = .@"not-run",
    first_blocker: ?[]const u8 = null,
    written_static: ?WrittenLane = null,
    timing: ?CaseTiming = null,

    pub fn write(row: GateRow, w: *Io.Writer) !void {
        try writeLane(row, w);
    }
};

pub fn writeLane(lane: anytype, out: *Io.Writer) !void {
    try std.json.Stringify.value(lane, .{ .emit_null_optional_fields = false }, out);
    try out.writeByte('\n');
}

test "case timing row" {
    const costs: CaseTiming = .{ .wall_us = 12000, .cpu_us = 8000, .actions = &.{
        .{ .kind = .test_default, .cost = .{ .wall_us = 8000, .cpu_us = 5000 }, .fix_rechecks = .{ .wall_us = 3000, .cpu_us = 2000 } },
        .{ .kind = .run, .variant = "hello \"world\"", .cost = .{ .wall_us = 1000, .cpu_us = 3000 } },
    } };
    const arena = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try writeLane(TimeRow{ .case = "case", .timing = costs }, &out.writer);
    const parsed = try std.json.parseFromSlice(TimeRow, arena, out.written(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("case", parsed.value.case);
    try std.testing.expectEqual(costs.wall_us, parsed.value.timing.?.wall_us);
    try std.testing.expectEqual(costs.cpu_us, parsed.value.timing.?.cpu_us);
    try std.testing.expectEqual(2, parsed.value.timing.?.actions.len);
    try std.testing.expectEqual(costs.actions[0], parsed.value.timing.?.actions[0]);
    try std.testing.expectEqualStrings(costs.actions[1].variant.?, parsed.value.timing.?.actions[1].variant.?);
    try std.testing.expectEqual(costs.actions[1].cost, parsed.value.timing.?.actions[1].cost);
    try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "\n"));

    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fs.path.join(scratch.allocator(), &.{ try tmp.dir.realPathFileAlloc(io, ".", scratch.allocator()), "case.json" });
    try std.testing.expectEqual(null, timing.read(CaseTiming, scratch.allocator(), io, path));
    timing.emit(io, path, costs);
    const extracted = timing.read(CaseTiming, scratch.allocator(), io, path).?;
    try std.testing.expectEqualStrings(costs.actions[1].variant.?, extracted.actions[1].variant.?);
}

/// The cases a run covers, for its summary: `264 cases`, or with a filter
/// `12 of 264 cases (filter: http)`.
pub const Scope = struct {
    ran: usize,
    all: usize,
    filter: ?[]const u8,

    pub fn format(s: Scope, w: *Io.Writer) Io.Writer.Error!void {
        if (s.filter) |f| return w.print("{d} of {d} cases (filter: {s})", .{ s.ran, s.all, f });
        try w.print("{d} cases", .{s.all});
    }
};

/// How a run ended, after `exit: `: its status, or the signal that ended it, as `SIGTERM`,
/// so a case shows which one did.
pub fn status(arena: Allocator, term: std.process.Child.Term) ![]const u8 {
    return switch (term) {
        .exited => |c| std.fmt.allocPrint(arena, "{d}", .{c}),
        .signal, .stopped => |sig| if (std.enums.tagName(@FieldType(std.process.Child.Term, "signal"), sig)) |n| std.fmt.allocPrint(arena, "SIG{s}", .{n}) else std.fmt.allocPrint(arena, "signal {d}", .{@backingInt(sig)}),
        .unknown => "-1",
    };
}

/// What a run wrote to stdout and to stderr, each line after `| `, and how it ended, for
/// `expected.txt`.
pub fn runOutput(arena: Allocator, out: *std.ArrayList(u8), env: *const std.process.Environ.Map, result: std.process.RunResult) !void {
    for ([_][]const u8{ "stdout", "stderr" }, [_][]const u8{ result.stdout, result.stderr }) |stream, written| {
        if (written.len == 0) continue;
        try out.print(arena, "{s}:\n", .{stream});
        try linesOf(arena, out, env, written);
    }
    try out.print(arena, "exit: {s}\n", .{try status(arena, result.term)});
}

/// `written`, each line after `| `, with the temporary directory, which differs on each run,
/// written `$TMPDIR`.
pub fn linesOf(arena: Allocator, out: *std.ArrayList(u8), env: *const std.process.Environ.Map, written: []const u8) !void {
    const text = if (env.get("TMPDIR")) |tmp| try std.mem.replaceOwned(u8, arena, written, tmp, "$TMPDIR") else written;
    var it = std.mem.splitScalar(u8, if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text, '\n');
    while (it.next()) |l| try out.print(arena, "| {s}\n", .{l});
    if (text[text.len - 1] != '\n') try out.appendSlice(arena, "(no newline at the end)\n");
}

pub fn writeDiff(arena: Allocator, out: *Io.Writer, a: []const u8, b: []const u8) !void {
    for (try diff.diff(arena, a, b)) |l| {
        const mark = switch (l.kind) {
            .same => "  ",
            .removed => "- ",
            .added => "+ ",
        };
        try out.print("{s}{s}\n", .{ mark, l.text });
    }
}
