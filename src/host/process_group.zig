//! macOS case containment, which has no cgroups: the case is its worker's process group.
//! The watchdog starts the worker as the leader of a group of its own and waits on a kqueue
//! for the worker's exit, the coordinator's exit or the wall deadline, whichever comes first.
//! Then it ends what is left of the case: the group, and the worker's descendants that left
//! it while they are still in its tree. A descendant that leaves the group and outlives its
//! parent escapes (macOS has no subreaper); no `kova` command does.
//!
//! Each process of the case inherits a soft `RLIMIT_CPU` of the case's CPU limit, which the
//! kernel enforces per process, and the tree's total, every process the worker waited for,
//! is checked once it ends. Each file the case writes is held to `output_bytes` by
//! `RLIMIT_FSIZE`, so a runaway writer fails rather than fill the disk. The worker's limits
//! are set in the worker, between `fork` and `exec` (`spawnLimited`); the watchdog never
//! changes its own: the coordinator's probe runs it inline, and lives longer than a case.
const std = @import("std");
const builtin = @import("builtin");
const temp = @import("temp.zig");
const process = @import("process.zig");
const Usage = @import("case_group.zig").Usage;
const c = std.c;
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const output_bytes: u64 = 1 << 30;

extern "c" fn proc_listchildpids(ppid: c.pid_t, buffer: ?*anyopaque, size: c_int) c_int;

/// `argv[0]` is a path, not a name to look up in `PATH`.
pub fn watch(a: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, parent: posix.pid_t, argv: []const []const u8, cpu_seconds: i64, wall_seconds: i64) !Usage {
    if (builtin.os.tag != .macos) @compileError("macOS only");
    // An ignored SIGCHLD survives exec and has children reaped unseen: keep the worker
    // waitable.
    const child_signal: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.CHLD, &child_signal, null);
    if (parent != 0) _ = c.setsid();
    const kq = c.kqueue();
    if (kq < 0) return error.Kqueue;
    defer _ = c.close(kq);
    if (parent != 0) {
        try process.awaitExit(kq, parent);
        if (c.getppid() != parent) return error.CaseCoordinatorExited;
    }
    const started = std.Io.Clock.awake.now(io);
    const pid = try spawnLimited(a, environ_map, argv, @intCast(cpu_seconds));
    errdefer {
        end(pid);
        _ = wait(pid) catch {};
    }
    var usage: Usage = undefined;
    // A worker that has exited already is the event awaited.
    var exited = false;
    process.awaitExit(kq, pid) catch |err| if (err == error.ProcessNotFound) {
        exited = true;
    } else return err;
    const wall_ns = wall_seconds * std.time.ns_per_s;
    usage.limit = while (true) {
        try temp.checkInterrupted();
        if (exited) break null;
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        if (elapsed >= wall_ns) break .wall;
        const left: u64 = @intCast(wall_ns - elapsed);
        const timeout: c.timespec = .{ .sec = @intCast(left / std.time.ns_per_s), .nsec = @intCast(left % std.time.ns_per_s) };
        var events: [2]c.Kevent = undefined;
        const n = c.kevent(kq, &events, 0, &events, events.len, &timeout);
        if (n < 0) switch (posix.errno(n)) {
            .INTR => continue,
            else => |e| return posix.unexpectedErrno(e),
        };
        for (events[0..@intCast(n)]) |e| {
            if (e.ident == @as(usize, @intCast(pid))) exited = true else return error.CaseCoordinatorExited;
        }
    };
    usage.wall_us = started.durationTo(std.Io.Clock.awake.now(io)).toMicroseconds();
    end(pid);
    usage.term = try wait(pid);
    const all = posix.getrusage(c.rusage.CHILDREN);
    usage.cpu_us = micros(all.utime) + micros(all.stime);
    if (usage.cpu_us >= cpu_seconds * std.time.us_per_s) usage.limit = .cpu;
    return usage;
}

/// Starts `argv` as the leader of a process group of its own, with the soft `RLIMIT_CPU` of
/// `cpu_seconds` and the soft `RLIMIT_FSIZE` of `output_bytes` (or the hard limits, if lower)
/// set in the child between `fork` and `exec`. Never in this process around a spawn: on
/// macOS, a process that lowers its CPU limit and restores it while another of its threads
/// returns from a system call can get `SIGXCPU` with a fraction of a second used, as the
/// thread checks the CPU timer the restore is clearing and reads it as run out.
fn spawnLimited(a: Allocator, environ_map: *const std.process.Environ.Map, argv: []const []const u8, cpu_seconds: u64) !posix.pid_t {
    if (std.mem.indexOfScalar(u8, argv[0], '/') == null) return error.FileNotFound;
    // Everything the child needs is made before the fork: another thread may hold a lock
    // that `malloc` takes, so the child makes only system calls.
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |arg, *z| z.* = try a.dupeSentinel(u8, arg, 0);
    const env = try environ_map.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    const resources = [_]posix.rlimit_resource{ .CPU, .FSIZE };
    var limits: [resources.len]posix.rlimit = undefined;
    for (resources, [_]u64{ cpu_seconds, output_bytes }, &limits) |resource, cap, *limit| {
        const own = try posix.getrlimit(resource);
        limit.* = .{ .cur = @min(cap, own.max), .max = own.max };
    }
    var failed_buf: [512]u8 = undefined;
    const failed = std.fmt.bufPrint(&failed_buf, "cases: could not start `{s}`: ", .{argv[0]}) catch "cases: could not start the case: ";
    const pid = c.fork();
    if (pid < 0) return posix.unexpectedErrno(posix.errno(pid));
    if (pid > 0) {
        // Both sides set the group, so the worker leads its own once this returns, as with
        // `posix_spawn`, whichever runs first: a signal to this process's group then misses it.
        _ = c.setpgid(pid, pid);
        return pid;
    }
    if (c.setpgid(0, 0) == 0 and
        c.setrlimit(resources[0], &limits[0]) == 0 and
        c.setrlimit(resources[1], &limits[1]) == 0) _ = c.execve(args[0].?, args.ptr, env.slice.ptr);
    const reason = std.enums.tagName(posix.E, posix.errno(-1)) orelse "unknown error";
    _ = c.write(posix.STDERR_FILENO, failed.ptr, failed.len);
    _ = c.write(posix.STDERR_FILENO, reason.ptr, reason.len);
    _ = c.write(posix.STDERR_FILENO, "\n", 1);
    c._exit(127);
}

/// Waits for the child `pid` to end and reaps it.
fn wait(pid: posix.pid_t) !std.process.Child.Term {
    var status: c_int = undefined;
    while (c.waitpid(pid, &status, 0) < 0) switch (posix.errno(-1)) {
        .INTR => continue,
        else => |e| return posix.unexpectedErrno(e),
    };
    return std.Io.Threaded.statusToTerm(@bitCast(status));
}

/// Ends the worker `pid`'s group and every descendant still in its tree, in or out of the
/// group: stopped first, so none forks or leaves while the tree is read, then killed.
fn end(pid: posix.pid_t) void {
    posix.kill(-pid, .STOP) catch {};
    var found: [1024]posix.pid_t = undefined;
    found[0] = pid;
    var count: usize = 1;
    var next: usize = 0;
    while (next < count) : (next += 1) {
        var children: [256]c.pid_t = @splat(0);
        const n = proc_listchildpids(found[next], &children, @sizeOf(@TypeOf(children)));
        if (n <= 0) continue;
        for (children[0..@min(@as(usize, @intCast(n)), children.len)]) |child| {
            if (child <= 0 or count == found.len) continue;
            posix.kill(child, .STOP) catch {};
            found[count] = child;
            count += 1;
        }
    }
    for (found[1..count]) |p| posix.kill(p, .KILL) catch {};
    posix.kill(-pid, .KILL) catch {};
    posix.kill(pid, .KILL) catch {};
}

fn micros(t: c.timeval) i64 {
    return @as(i64, t.sec) * std.time.us_per_s + t.usec;
}

test "the case's CPU limit is the worker's, not the watchdog's" {
    const own = try posix.getrlimit(.CPU);
    if (own.max < 3600) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const usage = try watch(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "test \"$(ulimit -t)\" = 3600" }, 3600, 10);
    try std.testing.expect(usage.term.success() and usage.limit == null);
    try std.testing.expectEqual(own.cur, (try posix.getrlimit(.CPU)).cur);
}

test "a worker that spins is ended at the case's CPU limit" {
    if ((try posix.getrlimit(.CPU)).max < 1) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const usage = try watch(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "while :; do :; done" }, 1, 60);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .XCPU }, usage.term);
    try std.testing.expectEqual(.cpu, usage.limit.?);
}
