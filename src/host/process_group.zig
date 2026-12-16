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
//! `RLIMIT_FSIZE`, so a runaway writer fails rather than fill the disk. The worker, the
//! runner itself, sets these limits on itself as its first act (`limitWorker`), before it
//! has a second thread or a child; the watchdog never changes its own: the coordinator's
//! probe runs it inline, and lives longer than a case.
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
    const pid = try spawnGrouped(a, environ_map, argv);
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
    if (usage.limit != null) std.Io.File.stderr().writeStreamingAll(io, "  thread wait sites unavailable on macOS (no procfs snapshot)\n") catch {};
    return usage;
}

/// Starts `argv` as the leader of a process group of its own, made by `posix_spawn` before
/// the child runs: no child of the worker's can start outside the group, and a signal to this
/// process's group misses the worker. Not `fork` with `setpgid` on both sides: the child's
/// `setpgid(0, 0)` fails now and then with `EPERM` on macOS (5 in 45,763 starts on a hosted
/// macOS 26 runner, none in 45,762 by `posix_spawn`), which failed the case.
fn spawnGrouped(a: Allocator, environ_map: *const std.process.Environ.Map, argv: []const []const u8) !posix.pid_t {
    if (std.mem.indexOfScalar(u8, argv[0], '/') == null) return error.FileNotFound;
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |arg, *z| z.* = try a.dupeSentinel(u8, arg, 0);
    const env = try environ_map.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SystemResources;
    defer _ = c.posix_spawnattr_destroy(&attr);
    // No file actions and no other flag: the worker inherits what `exec` would keep.
    if (c.posix_spawnattr_setflags(&attr, .{ .SETPGROUP = true }) != 0 or
        c.posix_spawnattr_setpgroup(&attr, 0) != 0) return error.SystemResources;
    var pid: c.pid_t = undefined;
    const rc = c.posix_spawn(&pid, args[0].?, null, &attr, args.ptr, env.slice.ptr);
    if (rc == 0) return pid;
    // Named on the case's stderr, which the runner shows with the case's failure.
    var buf: [600]u8 = undefined;
    const reason = std.enums.tagName(posix.E, @fromBackingInt(@intCast(rc))) orelse "unknown error";
    const line = std.fmt.bufPrint(&buf, "cases: could not start `{s}`: {s}\n", .{ argv[0], reason }) catch "cases: could not start the case\n";
    _ = c.write(posix.STDERR_FILENO, line.ptr, line.len);
    return error.CaseWorkerNotStarted;
}

/// Holds this process, a case's worker, and every process it starts to the case's limits:
/// the soft `RLIMIT_CPU` of `cpu_seconds` and the soft `RLIMIT_FSIZE` of `output_bytes`, or
/// the hard limits if lower. Set once, as the worker's first act, while it has one thread:
/// on macOS, a process that lowers its CPU limit and restores it while another of its
/// threads returns from a system call can get `SIGXCPU` with a fraction of a second used, as
/// the thread checks the CPU timer the restore is clearing and reads it as run out. The CPU
/// the worker used before counts too: the limit is on the process's whole CPU time.
pub fn limitWorker(cpu_seconds: u64) !void {
    for ([_]posix.rlimit_resource{ .CPU, .FSIZE }, [_]u64{ cpu_seconds, output_bytes }) |resource, cap| {
        const own = try posix.getrlimit(resource);
        try posix.setrlimit(resource, .{ .cur = @min(cap, own.max), .max = own.max });
    }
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

test "the worker leads a group of its own, and the watchdog's limits stay its own" {
    const cpu = try posix.getrlimit(.CPU);
    const fsize = try posix.getrlimit(.FSIZE);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    // Its child is in its group too: `ps` names the group of each.
    const usage = try watch(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "test $(/bin/ps -o pgid= -p $$) = $$ && test $(/bin/sh -c '/bin/ps -o pgid= -p $$') = $$" }, 10, 10);
    try std.testing.expect(usage.term.success() and usage.limit == null);
    try std.testing.expectEqual(cpu, try posix.getrlimit(.CPU));
    try std.testing.expectEqual(fsize, try posix.getrlimit(.FSIZE));
}

test "a worker not started is an error, not a case that ran" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.CaseWorkerNotStarted, watch(arena.allocator(), std.testing.io, &env, 0, &.{"/nonexistent/worker"}, 10, 10));
}

test "a worker that spins is ended at its CPU limit" {
    if ((try posix.getrlimit(.CPU)).max < 1) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    // The worker sets its own limit, as `limitWorker` does in the runner.
    const usage = try watch(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "ulimit -St 1 && while :; do :; done" }, 1, 60);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .XCPU }, usage.term);
    try std.testing.expectEqual(.cpu, usage.limit.?);
}
