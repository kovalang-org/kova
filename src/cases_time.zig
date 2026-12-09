//! Wall and CPU measurements for the case runner and its in-process fix rechecks.

const std = @import("std");
const Io = std.Io;

pub const fix_flag = "--internal-fix-times=";

pub const Cost = struct {
    wall_us: i64,
    cpu_us: ?i64 = null,
};

pub const Sample = struct {
    wall: Io.Timestamp,
    cpu: ?i64,
    scope: Cpu,

    pub const Cpu = enum { children, process_tree };

    pub fn start(io: Io, cpu: Cpu) Sample {
        return .{ .wall = Io.Clock.awake.now(io), .cpu = cpuNow(cpu), .scope = cpu };
    }

    pub fn elapsed(s: Sample, io: Io) Cost {
        return .{
            .wall_us = s.wall.durationTo(Io.Clock.awake.now(io)).toMicroseconds(),
            .cpu_us = if (s.cpu) |before| cpuNow(s.scope).? - before else null,
        };
    }
};

pub fn cpuNow(scope: Sample.Cpu) ?i64 {
    return @import("host/clock.zig").childrenCpuUs(scope == .process_tree);
}

/// Timing is best effort and never travels on the streams that carry verdicts.
pub fn emit(io: Io, path: []const u8, value: anytype) void {
    const file = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch return;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buf);
    const w = &writer.interface;
    std.json.Stringify.value(value, .{}, w) catch return;
    w.flush() catch {};
}

pub fn read(comptime T: type, arena: std.mem.Allocator, io: Io, path: []const u8) ?T {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return null;
    return std.json.parseFromSliceLeaky(T, arena, text, .{}) catch null;
}
