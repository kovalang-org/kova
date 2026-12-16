//! Case containment. A watchdog outside the case owns the worker from its start through
//! its exit, and watches the coordinator, so a killed chunk cannot orphan a case.
//!
//! On Linux the case is a cgroup of its own: its CPU is counted across every descendant
//! and `cgroup.kill` ends them all. macOS has no cgroups: the case
//! is the worker's process group.
const std = @import("std");
const builtin = @import("builtin");
const temp = @import("temp.zig");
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
    if (macos) _ = Darwin;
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
/// macOS (`Darwin.limit`). Its first act, before a second thread or a child.
pub fn limitWorker() !void {
    if (macos) try Darwin.limit(cpu_seconds);
}

pub fn watch(init: std.process.Init, leaf: []const u8, parent: std.posix.pid_t, argv: []const []const u8) !Usage {
    if (macos) return Darwin.watchWorker(init.arena.allocator(), init.io, init.environ_map, parent, argv, cpu_seconds, wall_seconds);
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

// macOS case containment, which has no cgroups: the case is its worker's process group.
// The watchdog starts the worker as the leader of a group of its own and waits on a kqueue
// for the worker's exit, the coordinator's exit or the wall deadline, whichever comes first.
// Then it ends what is left of the case: the group, and the worker's descendants that left
// it while they are still in its tree. A descendant that leaves the group and outlives its
// parent escapes (macOS has no subreaper); no `kova` command does.
//
// Each process of the case inherits a soft `RLIMIT_CPU` of the case's CPU limit, which the
// kernel enforces per process, and the tree's total, every process the worker waited for,
// is checked once it ends. Each file the case writes is held to `output_bytes` by
// `RLIMIT_FSIZE`, so a runaway writer fails rather than fill the disk. The worker, the
// runner itself, sets these limits on itself as its first act (`limit`), before it
// has a second thread or a child; the watchdog never changes its own: the coordinator's
// probe runs it inline, and lives longer than a case.
const Darwin = struct {
    const process = @import("process.zig");
    const c = std.c;
    const posix = std.posix;

    pub const output_bytes: u64 = 1 << 30;

    extern "c" fn proc_listchildpids(ppid: c.pid_t, buffer: ?*anyopaque, size: c_int) c_int;

    /// `argv[0]` is a path, not a name to look up in `PATH`.
    pub fn watchWorker(a: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, parent: posix.pid_t, argv: []const []const u8, cpu_cap: i64, wall_cap: i64) !Usage {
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
        const wall_ns = wall_cap * std.time.ns_per_s;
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
        if (usage.cpu_us >= cpu_cap * std.time.us_per_s) usage.limit = .cpu;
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
    /// the soft `RLIMIT_CPU` of `cpu_cap` and the soft `RLIMIT_FSIZE` of `output_bytes`, or
    /// the hard limits if lower. Set once, as the worker's first act, while it has one thread:
    /// on macOS, a process that lowers its CPU limit and restores it while another of its
    /// threads returns from a system call can get `SIGXCPU` with a fraction of a second used, as
    /// the thread checks the CPU timer the restore is clearing and reads it as run out. The CPU
    /// the worker used before counts too: the limit is on the process's whole CPU time.
    pub fn limit(cpu_cap: u64) !void {
        for ([_]posix.rlimit_resource{ .CPU, .FSIZE }, [_]u64{ cpu_cap, output_bytes }) |resource, cap| {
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
        const usage = try watchWorker(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "test $(/bin/ps -o pgid= -p $$) = $$ && test $(/bin/sh -c '/bin/ps -o pgid= -p $$') = $$" }, 10, 10);
        try std.testing.expect(usage.term.success() and usage.limit == null);
        try std.testing.expectEqual(cpu, try posix.getrlimit(.CPU));
        try std.testing.expectEqual(fsize, try posix.getrlimit(.FSIZE));
    }

    test "a worker not started is an error, not a case that ran" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try std.testing.expectError(error.CaseWorkerNotStarted, watchWorker(arena.allocator(), std.testing.io, &env, 0, &.{"/nonexistent/worker"}, 10, 10));
    }

    test "a worker that spins is ended at its CPU limit" {
        if ((try posix.getrlimit(.CPU)).max < 1) return error.SkipZigTest;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        // The worker sets its own limit, as `limit` does in the runner.
        const usage = try watchWorker(arena.allocator(), std.testing.io, &env, 0, &.{ "/bin/sh", "-c", "ulimit -St 1 && while :; do :; done" }, 1, 60);
        try std.testing.expectEqual(std.process.Child.Term{ .signal = .XCPU }, usage.term);
        try std.testing.expectEqual(.cpu, usage.limit.?);
    }
};
