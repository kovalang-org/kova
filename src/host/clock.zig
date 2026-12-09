//! The host's clocks where no `Io` reaches: a monotonic time and CPU times, in the units
//! their readers keep.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// Nanoseconds on the monotonic clock, from an unspecified start.
pub fn monotonicNs() u64 {
    return read(.MONOTONIC);
}

/// Nanoseconds of CPU this process has used; 0 where the host doesn't say.
pub fn processCpuNs() u64 {
    return read(.PROCESS_CPUTIME_ID);
}

fn read(comptime id: @EnumLiteral()) u64 {
    const sys = if (builtin.os.tag == .linux) std.os.linux else std.c;
    var ts: sys.timespec = undefined;
    if (sys.clock_gettime(id, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Microseconds of CPU, user and system, of the descendants waited for, through each
/// intermediate process, not just direct children; with this process's own when `self`.
/// Null off Linux, where the case runner doesn't run.
pub fn childrenCpuUs(self: bool) ?i64 {
    if (builtin.os.tag != .linux) return null;
    const Usage = posix.rusage;
    return cpuUs(posix.getrusage(Usage.CHILDREN)) + (if (self) cpuUs(posix.getrusage(Usage.SELF)) else 0);
}

fn cpuUs(r: posix.rusage) i64 {
    return (@as(i64, r.utime.sec) + r.stime.sec) * std.time.us_per_s + r.utime.usec + r.stime.usec;
}
