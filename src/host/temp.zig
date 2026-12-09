//! A temporary directory that is deleted however the process ends, short of SIGKILL, and
//! the child processes that run while it exists: `kova` (`main.zig`) and the case runner
//! (`cases.zig`) use both.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The directory temporary ones go in: `$TMPDIR`, else, unset or empty, `/tmp`.
pub fn root(env: *const std.process.Environ.Map) []const u8 {
    const dir = env.get("TMPDIR") orelse "";
    return if (dir.len > 0) dir else "/tmp";
}

/// A private directory under `root`, `<prefix>-<hex>`, which `deinit` deletes.
/// The root path must be trusted: other users must not be able to replace entries
/// we own there (a sticky `/tmp` suffices). While the directory exists, signals
/// that would end the process at once (`caught`)
/// are caught instead. One that comes stops the work once the children that run end
/// (`run`), and `deinit`, once the directory is gone, ends the process by it, as it would
/// have.
pub const Temp = struct {
    path: []const u8,
    signals: SignalScope,

    pub fn init(arena: Allocator, io: Io, env: *const std.process.Environ.Map, prefix: []const u8) !Temp {
        const signals: SignalScope = .init();
        errdefer signals.restore();
        var random: [8]u8 = undefined;
        io.random(&random);
        const path = try std.fmt.allocPrint(arena, "{s}/{s}-{x}", .{ root(env), prefix, &random });
        // This directory holds executables and panic notes. Do not rely on umask
        // to keep other users from replacing them between creation and execution.
        const permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
        try Io.Dir.cwd().createDir(io, path, permissions);
        return .{ .path = path, .signals = signals };
    }

    /// `out` is flushed before a caught signal ends the process, so what it reported, as
    /// the tests that passed, isn't lost.
    pub fn deinit(t: *const Temp, io: Io, out: *Io.Writer) void {
        Io.Dir.cwd().deleteTree(io, t.path) catch {};
        t.signals.deinit(out);
    }
};

/// Track children across a run, with or without a temporary directory. One
/// scope at a time in a process; after cleanup, re-raise the first signal.
pub const SignalScope = struct {
    // Null if ignored (e.g. SIGHUP under nohup); leave it ignored in the child.
    old: [caught.len]?std.posix.Sigaction,

    pub fn init() SignalScope {
        var scope: SignalScope = undefined;
        // Exec resets caught dispositions, unlike ignored ones.
        const catch_it: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
        for (caught, &scope.old) |sig, *old| {
            var before: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &before);
            old.* = if (before.handler.handler == std.posix.SIG.IGN) null else before;
            if (old.* != null) std.posix.sigaction(sig, &catch_it, null);
        }
        return scope;
    }

    pub fn deinit(scope: SignalScope, out: *Io.Writer) void {
        scope.restore();
        const sig = signalled.swap(0, .seq_cst);
        if (sig == 0 or sig == forgotten) return;
        out.flush() catch {};
        std.posix.raise(@fromBackingInt(sig)) catch {};
    }

    fn restore(scope: SignalScope) void {
        for (caught, scope.old) |sig, old| if (old) |*o| std.posix.sigaction(sig, o, null);
    }
};

/// The signals that end a process by default, caught while it holds a `Temp`. The terminal
/// sends SIGINT (Ctrl-C) and SIGQUIT (Ctrl-\) to the whole process group, so the children
/// in that group get them too. INT and QUIT addressed only to this process aren't
/// forwarded within its group either: `kill` reports the same signal info for a PID and
/// a process group. TERM and HUP are forwarded to each child PID.
const caught = [_]std.posix.SIG{ .INT, .QUIT, .TERM, .HUP };
/// The first caught signal; 0 for none; `forgotten` once `forget` has run.
var signalled: std.atomic.Value(u32) = .init(0);
/// No signal's number: `signalled` after `forget`, which a handler that runs late leaves as is.
const forgotten = std.math.maxInt(u32);

/// The caught signal that still decides how the process ends: none before one comes or once
/// `forget` has run.
fn pending() ?std.posix.SIG {
    const sig = signalled.load(.seq_cst);
    return if (sig == 0 or sig == forgotten) null else @fromBackingInt(sig);
}

const Running = packed struct(u64) {
    /// Negative for a child that leads a process group of its own; 0 for an empty slot.
    pid: std.posix.pid_t = 0,
    first_forwarded: bool = false,
    unused: u31 = 0,

    const Slot = std.atomic.Value(Running);
    const Delivery = enum { first, later, replay };

    fn target(pid: std.posix.pid_t, sig: std.posix.SIG, delivery: Delivery) ?std.posix.pid_t {
        if (pid == 0) return null;
        if (sig == .TERM or sig == .HUP) return @intCast(@abs(pid));
        if (pid > 0) return null;
        // A child that calls setsid after exec may not have its own group yet. Keep
        // registration's direct replay to the child; live signals go to its group.
        return if (delivery == .replay) -pid else pid;
    }

    fn claimTarget(slot: *Slot, sig: std.posix.SIG, delivery: Delivery) ?std.posix.pid_t {
        const state = slot.load(.seq_cst);
        const pid = target(state.pid, sig, delivery) orelse return null;
        if (delivery != .later) {
            // Either the handler or registration forwards the first signal, not both.
            if (state.first_forwarded) return null;
            // Don't claim a group send before setsid creates the group. Registration
            // can still reach the child by PID; signal 0 only checks group existence.
            if (pid < 0) std.posix.kill(pid, @fromBackingInt(0)) catch |err| {
                if (err == error.ProcessNotFound) return null;
            };
            var claimed = state;
            claimed.first_forwarded = true;
            if (slot.cmpxchgStrong(state, claimed, .seq_cst, .seq_cst) != null) return null;
        }
        return pid;
    }
};

/// One slot per child: several run at once (`objects.zig`, `cases.zig`).
var running: [256]Running.Slot = @splat(.init(.{}));

fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    const first = signalled.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst) == null;
    for (&running) |*slot| {
        if (Running.claimTarget(slot, sig, if (first) .first else .later)) |pid| std.posix.kill(pid, sig) catch {};
    }
}

/// A signal this process ignores, caught while a child that is sent it starts (`run`).
fn swallowSignal(_: std.posix.SIG) callconv(.c) void {}

/// Records `child` as running, which `onSignal` forwards to until `untrack` of the slot it
/// returns; `group` when it leads a process group of its own. Replays the first caught
/// signal to the child PID if the handler hasn't claimed it. Never replays INT or QUIT
/// to a child in our group. Null when every slot is taken: no forwarding after registration.
pub fn track(child: *const std.process.Child, group: bool) ?usize {
    const pid = if (group) -child.id.? else child.id.?;
    const slot = for (&running, 0..) |*s, i| {
        if (s.cmpxchgStrong(.{}, .{ .pid = pid }, .seq_cst, .seq_cst) == null) break i;
    } else null;
    if (pending()) |sig| {
        const to = if (slot) |s| Running.claimTarget(&running[s], sig, .replay) else Running.target(pid, sig, .replay);
        if (to) |dest| std.posix.kill(dest, sig) catch {};
    }
    return slot;
}

pub fn untrack(slot: ?usize) void {
    if (slot) |s| running[s].store(.{}, .seq_cst);
}

test "a tool runs with LC_ALL=C, a program in the locale it is given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("LANG", "fr_FR.UTF-8");
    try env.put("LC_ALL", "fr_FR.UTF-8");
    try env.put("LC_MESSAGES", "fr_FR.UTF-8");
    try env.put("LANGUAGE", "fr");
    const argv: []const []const u8 = &.{ "sh", "-c", "printf %s \"$LC_ALL $LANG\"" };
    const tool = try run(a, std.testing.io, .{ .argv = argv, .environ_map = &env });
    try std.testing.expectEqualStrings("C fr_FR.UTF-8", tool.stdout);
    const program = try run(a, std.testing.io, .{ .argv = argv, .environ_map = &env, .program = true });
    try std.testing.expectEqualStrings("fr_FR.UTF-8 fr_FR.UTF-8", program.stdout);
}
test "registration leaves INT and QUIT to a shared process group" {
    for ([_]std.posix.SIG{ .INT, .QUIT }) |sig| {
        var shared: Running.Slot = .init(.{ .pid = 123 });
        try std.testing.expectEqual(null, Running.claimTarget(&shared, sig, .first));
        try std.testing.expectEqual(null, Running.claimTarget(&shared, sig, .replay));
        try std.testing.expectEqual(null, Running.claimTarget(&shared, sig, .later));
    }
}

test "live INT and QUIT reach the separate group; registration can reach its child before setsid" {
    // A child whose setsid is pending still shares this test runner's group.
    for ([_]bool{ false, true }) |group_exists| {
        var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sh", "-c", "read line" }, .stdin = .pipe, .pgid = if (group_exists) 0 else null });
        defer child.kill(std.testing.io);
        const pid = child.id.?;
        for ([_]std.posix.SIG{ .INT, .QUIT }) |sig| {
            var slot: Running.Slot = .init(.{ .pid = -pid });
            try std.testing.expectEqual(if (group_exists) @as(?std.posix.pid_t, -pid) else null, Running.claimTarget(&slot, sig, .first));
            try std.testing.expectEqual(if (group_exists) null else @as(?std.posix.pid_t, pid), Running.claimTarget(&slot, sig, .replay));
            try std.testing.expectEqual(@as(?std.posix.pid_t, -pid), Running.claimTarget(&slot, sig, .later));
        }
    }
}

test "registration and handler forward the first direct signal only once" {
    for ([_]std.posix.SIG{ .TERM, .HUP }) |sig| {
        for ([_]std.posix.pid_t{ 123, -123 }) |pid| {
            var slot: Running.Slot = .init(.{});
            // A handler that runs too early leaves the signal for registration to replay.
            try std.testing.expectEqual(null, Running.claimTarget(&slot, sig, .first));
            for ([_]Running.Delivery{ .replay, .first }, [_]Running.Delivery{ .first, .replay }) |winner, loser| {
                slot.store(.{ .pid = pid }, .seq_cst);
                try std.testing.expectEqual(@as(?std.posix.pid_t, 123), Running.claimTarget(&slot, sig, winner));
                try std.testing.expectEqual(null, Running.claimTarget(&slot, sig, loser));
                try std.testing.expectEqual(@as(?std.posix.pid_t, 123), Running.claimTarget(&slot, sig, .later));
            }
        }
    }
}

pub fn checkInterrupted() error{Interrupted}!void {
    if (pending() != null) return error.Interrupted;
}

pub const Observe = struct {
    context: *anyopaque,
    wait: *const fn (*anyopaque, std.posix.pid_t) void,

    fn run(o: Observe, pid: std.posix.pid_t) void {
        o.wait(o.context, pid);
    }
};

/// This process's environment with `LC_ALL=C` (`toolEnviron`), which a tool gets when its
/// caller gives none (`RunOptions.program`); null until `toolsSee`, and a tool inherits this
/// process's.
var tool_environ: ?*const std.process.Environ.Map = null;

/// Makes `env`, this process's environment, the one a tool `run` starts sees.
pub fn toolsSee(arena: Allocator, env: *const std.process.Environ.Map) !void {
    const tools = try arena.create(std.process.Environ.Map);
    tools.* = try toolEnviron(arena, env);
    tool_environ = tools;
}

/// `env` for a tool: `LC_ALL=C`, so what it says is in English, with ASCII quotes, whatever
/// the machine's locale. Kova reads what the C compiler, the linker and `ar` say, in those
/// words (`link_report.zig`): GNU ld, GCC and `collect2` are translated (`définitions
/// multiples de « f »`), and GCC's quotes are `‘f’` under a UTF-8 locale. What kova shows of
/// it unread is then English too, as kova's own words are, and as the case runner's runs show
/// it (`cases/pool.zig`). `LC_ALL` overrides `LANG` and each `LC_*`, and under `C` gettext
/// ignores `LANGUAGE`.
fn toolEnviron(arena: Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    var tools = try env.clone(arena);
    try tools.put("LC_ALL", "C");
    return tools;
}

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    /// Replaces the child's environment when given; a tool's has `LC_ALL=C` (`toolEnviron`).
    environ_map: ?*const std.process.Environ.Map = null,
    /// The child is a program kova built, or its test, which runs in this process's locale;
    /// else a tool, whose output kova reads (`toolEnviron`).
    program: bool = false,
    /// Where the child's stdout goes: a pipe read to its end; a pipe closed once its first
    /// `head` lines are read, as `| head -n 1` closes it; or a file of the caller's, as
    /// `> /dev/full`. What isn't read is no part of the result.
    stdout: union(enum) { pipe, head: usize, file: Io.File } = .pipe,
    /// The child's stdin: a file of the caller's, else none, as `/dev/null` gives.
    stdin: ?Io.File = null,
    /// Signals sent to the child while its stdout is a pipe read to its end: the n-th once
    /// it has written n lines. With any, the child leads a process group of its own, and
    /// `INT` goes to the group, as a terminal's Ctrl-C does; another to the child alone.
    signals: []const std.posix.SIG = &.{},
    /// The child makes a session of its own as it starts (`setsid`), with no terminal: the
    /// case runner. It leads a process group then, which gets `INT` as with
    /// `signals`.
    session: bool = false,
    /// Per-child deadline for the test driver, which then runs one test at a time; not the
    /// case runner's clock.
    test_timeout: ?u32 = null,
    /// A descriptor the child gets besides its standard streams (`Lifeline.file`).
    inherit: ?Io.File = null,
    /// Observe a Linux child before it execs its command, then leave it waitable.
    observe: ?Observe = null,
    /// Where the child's process ID is written once it starts.
    started: ?*std.posix.pid_t = null,
};

/// `std.process.run`, with no limit on the output and the child tracked (see `track`).
/// `error.Interrupted` when a signal was caught (see `Temp`), before or while it ran, so no
/// more work starts. `error.Timeout` when a test deadline passed and the child was ended.
pub fn run(arena: Allocator, io: Io, options: RunOptions) !std.process.RunResult {
    try checkInterrupted();
    if (options.test_timeout != null) {
        std.debug.assert(options.observe == null and options.stdout == .pipe);
        try adoptCaseChildren();
    }
    const stdout: std.process.SpawnOptions.StdIo = switch (options.stdout) {
        .pipe, .head => .pipe,
        .file => |f| .{ .file = f },
    };
    const group = options.signals.len > 0;
    var given_tool_env: std.process.Environ.Map = undefined;
    const environ_map = if (options.program) options.environ_map else if (options.environ_map) |given| env: {
        given_tool_env = try toolEnviron(arena, given);
        break :env &given_tool_env;
    } else tool_environ;
    const argv = if (options.observe != null) try std.mem.concat(arena, []const u8, &.{
        &.{ "/bin/sh", "-c", "kill -STOP $$; exec \"$@\"", "kova-cc" }, options.argv,
    }) else options.argv;
    var child = child: {
        // A signal sent to the child that this process ignores, as a shell's background job
        // ignores `INT`, would be ignored by the child too, which then never gets it: it is
        // caught while the child starts, since a handler, unlike an ignored signal, is the
        // default again in the child.
        var ignored: [caught.len]bool = @splat(false);
        const swallow: std.posix.Sigaction = .{ .handler = .{ .handler = swallowSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for (caught, &ignored) |sig, *was| {
            if (std.mem.indexOfScalar(std.posix.SIG, options.signals, sig) == null) continue;
            var before: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &before);
            was.* = before.handler.handler == std.posix.SIG.IGN;
            if (was.*) std.posix.sigaction(sig, &swallow, null);
        }
        defer for (caught, ignored) |sig, was| if (was) std.posix.sigaction(sig, &ignore, null);
        break :child try std.process.spawn(io, .{ .argv = argv, .cwd = options.cwd, .environ_map = environ_map, .stdin = if (options.stdin) |f| .{ .file = f } else .ignore, .stdout = stdout, .stderr = .pipe, .pgid = if (group) 0 else null, .inherit_files = if (options.inherit) |*f| f[0..1] else &.{} });
    };
    defer child.kill(io);
    if (options.started) |pid| pid.* = child.id.?;
    var observe: ?Io.Future(void) = null;
    if (options.observe) |o| {
        observe = io.concurrent(Observe.run, .{ o, child.id.? }) catch {
            // The shell may not have raised STOP yet. Kill instead of racing it.
            return error.ObserverUnavailable;
        };
    }
    errdefer if (observe) |*o| {
        std.posix.kill(child.id.?, .KILL) catch {};
        o.await(io);
    };
    var slot = track(&child, group or options.session);
    defer untrack(slot);
    var watch = try TestWatch.start(io, child.id.?, options.test_timeout);
    errdefer if (watch) |*w| w.abort(io, &child);
    if (options.stdout != .pipe) {
        // One stream to read at a time: the child writes little to stderr meanwhile.
        var head: std.ArrayList(u8) = .empty;
        if (options.stdout == .head) {
            const out = child.stdout.?;
            child.stdout = null;
            var buf: [4096]u8 = undefined;
            var r = out.readerStreaming(io, &buf);
            for (0..options.stdout.head) |_| {
                const line = r.interface.takeDelimiterInclusive('\n') catch break;
                try head.appendSlice(arena, line);
            }
            out.close(io);
        }
        var buf: [4096]u8 = undefined;
        var r = child.stderr.?.readerStreaming(io, &buf);
        const err_text = try r.interface.allocRemaining(arena, .unlimited);
        if (observe) |*o| o.await(io);
        observe = null;
        const term = try child.wait(io);
        try checkInterrupted();
        return .{ .term = term, .stdout = head.items, .stderr = err_text };
    }
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    var sent: usize = 0;
    while (reader.fill(64, .none)) |_| {
        if (sent == options.signals.len) continue;
        const lines = std.mem.count(u8, reader.reader(0).buffered(), "\n");
        while (sent < options.signals.len and lines > sent) : (sent += 1) {
            const sig = options.signals[sent];
            std.posix.kill(if (sig == .INT) -child.id.? else child.id.?, sig) catch {};
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    if (observe) |*o| o.await(io);
    observe = null;
    const term = if (watch) |*w| try w.wait(io, &child, &slot) else try child.wait(io);
    try checkInterrupted();
    return .{ .term = term, .stdout = try reader.toOwnedSlice(0), .stderr = try reader.toOwnedSlice(1) };
}

/// A Linux case worker adopts descendants even when a test starts a separate
/// process group or session. No unrelated commands may run in this worker.
pub fn adoptCaseChildren() !void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)) != .SUCCESS)
        return error.CaseSubreaper;
}

/// Under a deadline the test driver runs one test at a time (`run_tests.workerCount`), so it
/// adopts only that test's descendants. Watch
/// the leader independently of capture: an orphan may be holding a capture pipe
/// open even after the leader exits. Leave the leader waitable, both to pin its
/// PID during cleanup and to preserve its exit status for Child.wait. macOS has no
/// subreaper: a timed-out test's orphans are left to its process group.
pub const TestWatch = struct {
    future: Io.Future(anyerror!bool),

    pub fn start(io: Io, pid: std.posix.pid_t, seconds: ?u32) !?TestWatch {
        const budget = seconds orelse return null;
        errdefer killTest(io, pid) catch {};
        const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(budget), .clock = .awake });
        const exit: Exit = try .open(pid);
        errdefer exit.close();
        return .{ .future = try io.concurrent(watchExit, .{ io, pid, exit, deadline }) };
    }

    pub fn abort(w: *TestWatch, io: Io, child: *const std.process.Child) void {
        // Capture failed; wake the watcher before reaping the leader.
        if (child.id) |pid| std.posix.kill(pid, .KILL) catch {};
        _ = w.future.await(io) catch {};
    }

    pub fn wait(w: *TestWatch, io: Io, child: *std.process.Child, slot: *?usize) !std.process.Child.Term {
        const expired = try w.future.await(io);
        untrack(slot.*);
        slot.* = null;
        const term = try child.wait(io);
        try checkInterrupted();
        if (expired) return error.Timeout;
        return term;
    }

    fn watchExit(io: Io, pid: std.posix.pid_t, exit: Exit, deadline: Io.Clock.Timestamp) anyerror!bool {
        defer exit.close();
        const exited = exit.by(io, deadline) catch |err| {
            try killTest(io, pid);
            return err;
        };
        if (exited) try reapAdopted(io, pid) else try killTest(io, pid);
        return !exited;
    }

    fn killTest(io: Io, pid: std.posix.pid_t) !void {
        std.posix.kill(pid, .KILL) catch |err| if (err != error.ProcessNotFound) return err;
        try waitExited(pid);
        try reapAdopted(io, pid);
    }
};

/// A child's exit, awaited without reaping it: a pidfd on Linux, a kqueue on macOS (-1
/// for a child that had exited already).
const Exit = struct {
    fd: std.posix.fd_t,

    fn open(pid: std.posix.pid_t) !Exit {
        if (builtin.os.tag == .macos) {
            const kq = std.c.kqueue();
            if (kq < 0) return error.TestKqueue;
            @import("process.zig").awaitExit(kq, pid) catch |err| {
                _ = std.c.close(kq);
                return if (err == error.ProcessNotFound) .{ .fd = -1 } else err;
            };
            return .{ .fd = kq };
        }
        if (builtin.os.tag != .linux) return error.Unsupported;
        const linux = std.os.linux;
        const opened = linux.pidfd_open(pid, 0);
        if (linux.errno(opened) != .SUCCESS) return error.TestPidfd;
        return .{ .fd = @intCast(opened) };
    }

    fn close(e: Exit) void {
        if (e.fd == -1) return;
        if (builtin.os.tag == .linux) _ = std.os.linux.close(e.fd) else _ = std.c.close(e.fd);
    }

    /// Whether the child exited by `deadline`.
    fn by(e: Exit, io: Io, deadline: Io.Clock.Timestamp) !bool {
        if (e.fd == -1) return true;
        while (true) {
            const ns = @max(0, deadline.durationFromNow(io).raw.nanoseconds);
            const sec = @divTrunc(ns, std.time.ns_per_s);
            const nsec = @mod(ns, std.time.ns_per_s);
            if (builtin.os.tag == .macos) {
                const c = std.c;
                var left: c.timespec = .{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
                var event: [1]c.Kevent = undefined;
                const n = c.kevent(e.fd, &event, 0, &event, 1, &left);
                if (n >= 0) return n != 0;
                switch (std.posix.errno(n)) {
                    .INTR => continue,
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            }
            const linux = std.os.linux;
            var poll_fd: [1]linux.pollfd = .{.{ .fd = e.fd, .events = linux.POLL.IN }};
            var left: linux.timespec = .{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
            const result = linux.ppoll(&poll_fd, 1, &left, null);
            switch (linux.errno(result)) {
                .SUCCESS => return result != 0,
                .INTR => continue,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
};

/// Waits for child `pid` to exit, leaving it waitable.
fn waitExited(pid: std.posix.pid_t) !void {
    if (builtin.os.tag == .macos) {
        // `waitid`'s `WNOWAIT`, as Linux has it.
        const P_PID = 1;
        const WEXITED = 0x04;
        const WNOWAIT = 0x20;
        const waitid = struct {
            extern "c" fn waitid(idtype: c_int, id: u32, info: *std.c.siginfo_t, options: c_int) c_int;
        }.waitid;
        var info: std.c.siginfo_t = undefined;
        while (waitid(P_PID, @intCast(pid), &info, WEXITED | WNOWAIT) != 0) {
            if (std.posix.errno(-1) != .INTR) return std.posix.unexpectedErrno(std.posix.errno(-1));
        }
        return;
    }
    const linux = std.os.linux;
    var info: linux.siginfo_t = undefined;
    while (true) switch (linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT, null))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

fn reapAdopted(io: Io, leader: std.posix.pid_t) !void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    const a = std.heap.page_allocator;
    // Linux gives a subreaper's orphans to its first live thread, the main thread,
    // whichever thread spawned the leader (`kova` runs on another, `main.cli`). Read a
    // snapshot before reaping any children; the next scan sees their adoptees.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/self/task/{d}/children", .{linux.getpid()});
    while (true) {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var reader = file.readerStreaming(io, &.{});
        const text = try reader.interface.allocRemaining(a, .unlimited);
        defer a.free(text);
        var children = std.mem.tokenizeAny(u8, text, " \n");
        var found = false;
        while (children.next()) |word| {
            const pid = try std.fmt.parseInt(std.posix.pid_t, word, 10);
            if (pid == leader) continue; // `Child` still owns and reaps it.
            found = true;
            std.posix.kill(pid, .KILL) catch |err| if (err != error.ProcessNotFound) return err;
            var status: i32 = undefined;
            while (true) switch (linux.errno(linux.wait4(pid, &status, 0, null))) {
                .SUCCESS => break,
                .INTR => continue,
                else => |err| return std.posix.unexpectedErrno(err),
            };
        }
        if (!found) return;
    }
}

/// Forgets a caught signal, so `Temp.deinit` doesn't end the process by it: `kova run`, when
/// the program it ran exited as it decided. That includes this process's own copy of a signal
/// the program got too and handled, as Ctrl-C reaches the whole group, even one not handled
/// yet: the kernel may have given it to another thread of this process (the main one, which
/// waits for the command's thread), which runs the handler whenever it is next scheduled, so
/// after the program ended, and then, as `signalled` or as the default action once `deinit`
/// has restored it, would end the process by a signal the program already answered. So the
/// caught signals are ignored until the scope ends, which drops a copy still pending, and a
/// handler already running finds `signalled` taken. A child started meanwhile would inherit
/// the ignored ones: none is.
pub fn forget() void {
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (caught) |sig| {
        var now: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &now);
        if (now.handler.handler == onSignal) std.posix.sigaction(sig, &ignore, null);
    }
    signalled.store(forgotten, .seq_cst);
}

test "after forget, neither a copy of the signal still pending nor a handler running late ends the process" {
    const Count = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        fn handler(_: std.posix.SIG) callconv(.c) void {
            _ = calls.fetchAdd(1, .seq_cst);
        }
    };
    // What `deinit` restores counts the signals that reach it, as the default action would end
    // the process.
    const counting: std.posix.Sigaction = .{ .handler = .{ .handler = Count.handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var outer: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &counting, &outer);
    defer std.posix.sigaction(.INT, &outer, null);
    var int = std.posix.sigemptyset();
    std.posix.sigaddset(&int, .INT);
    var mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &int, &mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &mask, null);

    const scope: SignalScope = .init();
    // Even when this test fails, the tests after it aren't interrupted.
    defer signalled.store(0, .seq_cst);
    // A copy given to a thread that hasn't run its handler yet, as Ctrl-C reaches the program
    // and this process both.
    try std.posix.raise(.INT);
    forget();
    // A handler already running when `forget` came.
    onSignal(.INT);
    try checkInterrupted();
    var buffer: [16]u8 = undefined;
    var out: Io.Writer.Discarding = .init(&buffer);
    scope.deinit(&out.writer);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &int, null);
    try std.testing.expectEqual(0, Count.calls.load(.seq_cst));
    try std.testing.expectEqual(0, signalled.load(.seq_cst));
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "a timed test reaps its leader and orphans, preserving exits before the deadline" {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        const linux = std.os.linux;
        const io = std.testing.io;
        const a = std.testing.allocator;
        defer _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 0, 0, 0, 0);
        const script =
            \\echo $$ > leader
            \\setsid sh -c 'echo $$ > orphan; exec sleep 8' &
            \\while [ ! -s orphan ]; do sleep 0.01; done
            \\case $1 in
            \\    exit) exit 37 ;;
            \\    signal) kill -TERM $$ ;;
            \\    timeout) trap '' TERM; exec sleep 8 ;;
            \\esac
        ;
        for ([_][]const u8{ "exit", "signal", "timeout" }) |mode| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const result = run(arena.allocator(), io, .{
                .argv = &.{ "sh", "-c", script, "sh", mode },
                .cwd = .{ .dir = tmp.dir },
                .test_timeout = 1,
            });
            for ([_][]const u8{ "leader", "orphan" }) |name| {
                const text = try tmp.dir.readFileAlloc(io, name, arena.allocator(), .limited(32));
                const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
                var status: i32 = undefined;
                defer if (linux.wait4(pid, &status, linux.W.NOHANG, null) == 0) {
                    std.posix.kill(pid, .KILL) catch {};
                    _ = linux.wait4(pid, &status, 0, null);
                };
                try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
            }
            if (std.mem.eql(u8, mode, "timeout")) {
                try std.testing.expectError(error.Timeout, result);
            } else {
                const want: std.process.Child.Term = if (std.mem.eql(u8, mode, "exit")) .{ .exited = 37 } else .{ .signal = .TERM };
                try std.testing.expectEqual(want, (try result).term);
            }
        }
    }
};
