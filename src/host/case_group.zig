//! Case containment. A watchdog outside the case owns the worker from its start through
//! its exit, and watches the coordinator, so a killed chunk cannot orphan a case.
//!
//! On Linux the case is a cgroup of its own: its CPU is counted across every descendant
//! and `cgroup.kill` ends them all. macOS has no cgroups (`process_group.zig`): the case
//! is the worker's process group.
const std = @import("std");
const builtin = @import("builtin");
const temp = @import("temp.zig");
const process_group = @import("process_group.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const cpu_seconds: i64 = 60;
pub const wall_seconds: i64 = 300;
const macos = builtin.os.tag == .macos;
pub const supported = builtin.os.tag == .linux or macos;
/// What a host must give the runner to contain its cases, for the error that it doesn't.
pub const requirement = if (macos)
    "a process group of its own for each case"
else
    "delegated cgroup v2 with clone3 and cgroup.kill required";
/// The program the runner's probe of containment runs: `true`.
pub const probe = if (macos) "/usr/bin/true" else "/bin/true";
pub const remedy = if (macos) "" else "; run under heavy.sh or systemd-run --user --scope -p Delegate=yes";
const cpu_limit_us = cpu_seconds * std.time.us_per_s;
const wall_limit_us = wall_seconds * std.time.us_per_s;
pub const Usage = struct {
    cpu_us: i64,
    wall_us: i64,
    limit: ?enum { cpu, wall } = null,
    term: std.process.Child.Term,
};

/// Where the cases' groups go: the runner's cgroup on Linux; on macOS, where a group is
/// no directory, "".
pub fn root(a: Allocator, io: Io) ![]const u8 {
    if (macos) return "";
    if (!supported) return error.CgroupV2Required;
    const membership = try readSmall(io, .cwd(), "/proc/self/cgroup");
    var lines = std.mem.tokenizeScalar(u8, membership.slice(), '\n');
    while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, "0::/")) |path| {
        return std.fmt.allocPrint(a, "/sys/fs/cgroup/{s}", .{path});
    };
    return error.CgroupV2Required;
}

const Small = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,
    fn slice(s: *const Small) []const u8 {
        return s.bytes[0..s.len];
    }
};

fn readSmall(io: Io, dir: Io.Dir, name: []const u8) !Small {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var result: Small = .{};
    result.len = try reader.interface.readSliceShort(&result.bytes);
    if (result.len == result.bytes.len) return error.CgroupFileTooLong;
    return result;
}

fn field(text: []const u8, name: []const u8) !i64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, name)) |value| {
        return std.fmt.parseInt(i64, value, 10);
    };
    return error.MissingCgroupStat;
}

test field {
    try std.testing.expectEqual(153281, try field("user_usec 9\nusage_usec 153281\nsystem_usec 0\n", "usage_usec "));
    try std.testing.expectError(error.MissingCgroupStat, field("user_usec 9\n", "usage_usec "));
}

// Its tests run its macOS watchdog: on another host there is nothing to test, not a skip.
test {
    if (macos) _ = process_group;
}

fn checked(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .NOSYS => error.CgroupSyscallUnavailable,
        .ACCES, .PERM => error.CgroupPermissionDenied,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

/// CLONE_INTO_CGROUP closes the race between a worker starting and migration.
/// The child does only syscalls until exec, and never executes outside the leaf.
fn launch(a: Allocator, init: std.process.Init, dir: Io.Dir, argv: []const []const u8, pidfd: *linux.fd_t) !linux.pid_t {
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, args) |arg, *arg_z| arg_z.* = try a.dupeSentinel(u8, arg, 0);
    const env = try init.environ_map.createPosixBlock(a, .{});
    // Linux clone_args v2. On failure there is no child to clean up.
    const CloneArgs = extern struct {
        flags: u64,
        pidfd: u64,
        child_tid: u64 = 0,
        parent_tid: u64 = 0,
        exit_signal: u64,
        stack: u64 = 0,
        stack_size: u64 = 0,
        tls: u64 = 0,
        set_tid: u64 = 0,
        set_tid_size: u64 = 0,
        cgroup: u64,
    };
    const clone_args: CloneArgs = .{
        .flags = linux.CLONE.INTO_CGROUP | linux.CLONE.PIDFD,
        .pidfd = @intFromPtr(pidfd),
        .exit_signal = @backingInt(linux.SIG.CHLD),
        .cgroup = @intCast(dir.handle),
    };
    const pid = try checked(linux.syscall2(.clone3, @intFromPtr(&clone_args), @sizeOf(CloneArgs)));
    if (pid == 0) {
        _ = linux.setsid();
        _ = linux.execve(args[0].?, args.ptr, env.slice.ptr);
        const message = "cases: cannot exec case worker\n";
        _ = linux.write(2, message, message.len);
        linux.exit(127);
    }
    return @intCast(pid);
}

/// Makes the case's group `leaf`, under `root`, before its watchdog starts.
pub fn enter(io: Io, leaf: []const u8) !void {
    if (!macos) try Io.Dir.cwd().createDir(io, leaf, .default_dir);
}

/// Deletes the case's group `leaf` once its watchdog drained it.
pub fn leave(io: Io, leaf: []const u8) !void {
    if (!macos) try Io.Dir.cwd().deleteDir(io, leaf);
}

/// Ends what is left in the case's group `leaf`, if it is still there, and deletes it: for
/// a watchdog that failed. On macOS the watchdog's process group ends with it. What
/// outlives the kill is named on `left`.
pub fn remove(io: Io, leaf: []const u8, left: *Io.Writer) !void {
    if (macos) return;
    const cwd = Io.Dir.cwd();
    const dir = cwd.openDir(io, leaf, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    try drain(io, dir, left);
    try cwd.deleteDir(io, leaf);
}

/// The coordinator uses this too, if the watchdog itself fails. `cgroup.kill`
/// is atomic with respect to forks. Wait for exit before reading final CPU or
/// deleting the group; never silently accept a cleanup failure: each process
/// that outlives the deadline is named on `left`.
fn drain(io: Io, dir: Io.Dir, left: *Io.Writer) !void {
    try dir.writeFile(io, .{ .sub_path = "cgroup.kill", .data = "1" });
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(drain_seconds), .clock = .awake });
    while (true) {
        const events = try readSmall(io, dir, "cgroup.events");
        if (try field(events.slice(), "populated ") == 0) return;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
            left.print("cases: processes of the case outlived its kill by {d} s:\n", .{drain_seconds}) catch {};
            reportWaitSites(io, dir, left);
            return error.CgroupStillPopulated;
        }
        try Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(10), .clock = .awake }, io);
    }
}

/// How long killed processes have to exit. Most do at once; on a loaded host, as a virtual
/// machine whose host swaps, one that waits on its disk or its memory may take seconds, and
/// a deadline it misses fails the case for the host's state, not for its own processes.
const drain_seconds = 30;

fn reportWaitSites(io: Io, dir: Io.Dir, w: *Io.Writer) void {
    writeWaitSites(io, dir, w) catch |err| w.print("  wait sites incomplete: {t}\n", .{err}) catch {};
    w.flush() catch {};
}

fn writeWaitSites(io: Io, dir: Io.Dir, w: *Io.Writer) !void {
    const procs = try dir.openFile(io, "cgroup.procs", .{});
    defer procs.close(io);
    var buf: [1024]u8 = undefined;
    var reader = procs.readerStreaming(io, &buf);
    var any = false;
    while (try reader.interface.takeDelimiter('\n')) |pid| {
        any = true;
        try w.print("  pid {s}:\n", .{pid});
        writeThreads(io, pid, w) catch |err| try w.print("    threads unavailable: {t}\n", .{err});
    }
    if (!any) try w.writeAll("  no live processes found\n");
}

/// Read only stat and wchan. In particular cmdline takes the process's memory lock,
/// which a thread stuck in the kernel may hold for good.
fn writeThreads(io: Io, pid: []const u8, w: *Io.Writer) !void {
    var path: [64]u8 = undefined;
    const tasks = try Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, "/proc/{s}/task", .{pid}), .{ .iterate = true });
    defer tasks.close(io);
    var it = tasks.iterate();
    var any = false;
    while (try it.next(io)) |thread| {
        any = true;
        const tid = thread.name;
        const stat = readSmall(io, tasks, try std.fmt.bufPrint(&path, "{s}/stat", .{tid})) catch Small{};
        // `tid (comm) S …`: the state follows the last `)`, as comm may hold one.
        const after = if (std.mem.lastIndexOfScalar(u8, stat.slice(), ')')) |i| stat.slice()[i + 1 ..] else "";
        const state = std.mem.trimStart(u8, after, " ");
        const comm = if (std.mem.indexOfScalar(u8, stat.slice(), '(')) |i| stat.slice()[i .. stat.len - after.len] else "?";
        const wchan = readSmall(io, tasks, try std.fmt.bufPrint(&path, "{s}/wchan", .{tid})) catch Small{};
        const site = std.mem.trimEnd(u8, wchan.slice(), "\n");
        try w.print("    tid {s} {s}, state {s}, wchan: {s}\n", .{
            tid,                                                                                     comm, if (state.len != 0) state[0..1] else "?",
            if (site.len == 0 or std.mem.eql(u8, site, "0")) "unavailable or not waiting" else site,
        });
    }
    if (!any) try w.writeAll("    no live threads found\n");
}

test "wait sites include a process blocked on its stdin" {
    if (builtin.os.tag != .linux) return;
    const t = std.testing;
    const io = t.io;
    var child = try std.process.spawn(io, .{ .argv = &.{"/bin/cat"}, .stdin = .pipe, .stdout = .ignore });
    defer child.kill(io);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const pid = try std.fmt.bufPrint(&buf, "{d}\n", .{child.id.?});
    try tmp.dir.writeFile(io, .{ .sub_path = "cgroup.procs", .data = pid });
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    while (true) {
        out.clearRetainingCapacity();
        try writeWaitSites(io, tmp.dir, &out.writer);
        if (std.mem.indexOf(u8, out.written(), "(cat), state S, wchan: ") != null) break;
        try t.expect(deadline.durationFromNow(io).raw.nanoseconds > 0);
        try Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(10), .clock = .awake }, io);
    }
    try t.expectStringStartsWith(out.written(), try std.fmt.bufPrint(&buf, "  pid {d}:\n    tid {d} ", .{ child.id.?, child.id.? }));
}

/// Holds a case's worker, this process, to the case's limits where its group doesn't: on
/// macOS (`process_group.limitWorker`). Its first act, before a second thread or a child.
pub fn limitWorker() !void {
    if (macos) try process_group.limitWorker(cpu_seconds);
}

pub fn watch(init: std.process.Init, leaf: []const u8, parent: std.posix.pid_t, argv: []const []const u8) !Usage {
    if (macos) return process_group.watch(init.arena.allocator(), init.io, init.environ_map, parent, argv, cpu_seconds, wall_seconds);
    if (!supported) return error.CgroupV2Required;
    // SIG_IGN survives exec and makes the kernel auto-reap children. Keep
    // workers waitable and, in the coordinator's inline probe, watchdogs too.
    const child_signal: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.CHLD, &child_signal, null);
    const io = init.io;
    const a = init.arena.allocator();
    if (parent != 0) _ = try checked(linux.setsid());
    const parent_fd: linux.fd_t = if (parent == 0) -1 else fd: {
        const fd: linux.fd_t = @intCast(try checked(linux.pidfd_open(parent, 0)));
        errdefer _ = linux.close(fd);
        if (linux.getppid() != parent) return error.CaseCoordinatorExited;
        break :fd fd;
    };
    defer if (parent_fd != -1) {
        _ = linux.close(parent_fd);
    };
    var dir = try Io.Dir.cwd().openDir(io, leaf, .{});
    defer dir.close(io);
    var left_buf: [1024]u8 = undefined;
    var left_writer = Io.File.stderr().writerStreaming(io, &left_buf);
    const left = &left_writer.interface;
    // Verify kill access before any case starts, including on hosts that
    // expose cpu.stat but do not delegate the subtree. Ask, never kill the
    // empty group: from Linux 6.14 until the fix "cgroup: fix spurious
    // SIGKILL of CLONE_INTO_CGROUP children" (8e3599202166), a group once
    // killed has every child later cloned into it SIGKILLed at its start.
    // `faccessat` asks as the real ids, which the kill's effective ones equal:
    // the runner is never a set-id program.
    const access = linux.faccessat(dir.handle, "cgroup.kill", linux.W_OK, 0);
    if (linux.errno(access) == .NOENT) return error.CgroupKillUnavailable; // before Linux 5.14
    _ = try checked(access);
    if (parent != 0) try temp.adoptCaseChildren();
    const started = Io.Clock.awake.now(io);
    var worker_fd: linux.fd_t = undefined;
    const pid = try launch(a, init, dir, argv, &worker_fd);
    defer _ = linux.close(worker_fd);
    errdefer if (drain(io, dir, left)) |_| {
        var discarded: i32 = undefined;
        waitPid(pid, &discarded) catch {};
        if (parent != 0) reap() catch {};
    } else |_| {};
    var poll = [_]linux.pollfd{
        .{ .fd = parent_fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = worker_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    var usage: Usage = undefined;
    // Bound enforcement delay, not the accounting: cpu.stat retains work
    // across exit, reparenting and exec. Check it again after the final drain.
    while (true) {
        try temp.checkInterrupted();
        const cpu = try readSmall(io, dir, "cpu.stat");
        const elapsed = started.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
        if (try field(cpu.slice(), "usage_usec ") >= cpu_limit_us) {
            usage.limit = .cpu;
            break;
        }
        if (elapsed >= wall_limit_us) {
            usage.limit = .wall;
            break;
        }
        if (poll[0].revents != 0) return error.CaseCoordinatorExited;
        if (poll[1].revents != 0) {
            usage.limit = null;
            break;
        }
        _ = try std.posix.poll(&poll, @intCast(@min(50, @divTrunc(wall_limit_us - elapsed + 999, 1000))));
    }
    usage.wall_us = started.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
    if (usage.limit != null) {
        left.writeAll("  thread wait sites before kill:\n") catch {};
        reportWaitSites(io, dir, left);
    }
    try drain(io, dir, left);
    var status: i32 = undefined;
    try waitPid(pid, &status);
    if (parent != 0) try reap();
    const cpu = try readSmall(io, dir, "cpu.stat");
    usage.cpu_us = try field(cpu.slice(), "usage_usec ");
    if (usage.cpu_us >= cpu_limit_us) {
        if (usage.limit == null) {
            left.writeAll("  thread wait sites unavailable: CPU limit detected after worker exit\n") catch {};
            left.flush() catch {};
        }
        usage.limit = .cpu;
    }
    usage.term = if (linux.W.IFEXITED(@bitCast(status))) .{ .exited = linux.W.EXITSTATUS(@bitCast(status)) } else .{ .signal = linux.W.TERMSIG(@bitCast(status)) };
    return usage;
}

fn waitPid(pid: linux.pid_t, status: *i32) !void {
    while (true) switch (linux.errno(linux.waitpid(pid, status, 0))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

fn reap() !void {
    var status: i32 = undefined;
    while (true) switch (linux.errno(linux.waitpid(-1, &status, 0))) {
        .SUCCESS, .INTR => continue,
        .CHILD => return,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}
