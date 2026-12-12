//! A child that dies with the process that started it, even one killed by SIGKILL: a test
//! `kova test` starts, in memory or from a written file (`launch.fileArgs`), and a written
//! program the case runner's supervisor starts. The parent
//! gives the child a `Lifeline` (`ofThisProcess`); the child holds it (`hold`) before it runs
//! user code or executes another program, with no thread of its own. A run's tests forked
//! from one helper (`platform/test_fork.zig`) make a chain, each link held after its fork:
//! `kova` starts the helper, which holds a lifeline to `kova`; the helper forks a server per
//! worker, each holding one to the helper; a server forks each test, which holds one to the
//! server. Each waits for the processes it forks, and `kova` for the helper; a helper `kova`
//! kills, as a run that ends early does, takes its servers and their tests with it.
//!
//! Linux: `PR_SET_PDEATHSIG` with SIGKILL, which lasts through exec, not `fork`, and is tied
//! to the thread that started the child: `kova` starts a helper from a thread that waits for
//! it, a run's forked helper from the one that runs the whole run.
//!
//! macOS has no parent-death signal. The parent starts a guard once, a `kova` of its own
//! (`guard_flag`, `guardMain`), which waits on a kqueue for the parent's exit
//! (`EVFILT_PROC`, `NOTE_EXIT`) and for the children that hold a lifeline: each writes its
//! pid, its start time and the pid of the process it dies with to the guard's pipe before
//! user code. When the parent ends the guard kills each such child still running and exits.
//! A run's forked helper and its servers keep the pipe open (`holdOpen`), so each process of
//! the chain registers with `kova`'s guard, which kills them all when `kova` ends, and each
//! one when the process that forked it ends, as Linux's parent-death signal would: a server
//! with its helper, a test with its server. The guard's process
//! group is its own, so a terminal's Ctrl-C to the parent's group leaves it running until
//! the parent ends. Why a guard process: a thread watching the parent would be a thread in
//! the test before user code, and would end at exec; a pipe whose end of file the child
//! watches needs the child's code to watch it, which a test's or a written program's isn't;
//! `fork` would share the compiler's memory copy-on-write for the rest of its life.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const process = @import("process.zig");
const macos = builtin.os.tag == .macos;

/// What a child needs to die with its parent.
pub const Lifeline = struct {
    parent: process.Pid,
    /// macOS: the write end of the parent's guard's pipe, which the child inherits and
    /// closes once it has written to it; -1 elsewhere.
    guard: posix.fd_t = -1,

    /// `pid` and `guard` as one word, for a command line.
    pub fn format(l: Lifeline, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}", .{ l.parent, l.guard });
    }

    /// What a spawn of the child passes on to it besides its standard streams.
    pub fn file(l: Lifeline) ?std.Io.File {
        return if (l.guard == -1) null else .{ .handle = l.guard, .flags = .{ .nonblocking = false } };
    }

    pub fn parse(text: []const u8) !Lifeline {
        const pid, const guard = std.mem.cutScalar(u8, text, ':') orelse return error.InvalidLifeline;
        return .{ .parent = try std.fmt.parseInt(process.Pid, pid, 10), .guard = try std.fmt.parseInt(posix.fd_t, guard, 10) };
    }
};

/// The lifeline a child of this process holds. On macOS the first call starts the guard.
pub fn ofThisProcess(io: std.Io) !Lifeline {
    if (!macos) return .{ .parent = process.id() };
    const Guard = struct {
        var lock: std.Io.Mutex = .init;
        var pipe: posix.fd_t = -1;
    };
    try Guard.lock.lock(io);
    defer Guard.lock.unlock(io);
    if (Guard.pipe == -1) Guard.pipe = try startGuard();
    return .{ .parent = process.id(), .guard = Guard.pipe };
}

/// Has this process killed when its parent ends; `error.ParentExited` when it has already.
/// Before user code or exec, with no thread but the caller.
pub fn hold(l: Lifeline) !void {
    defer if (macos) {
        _ = std.c.close(l.guard);
    };
    return holdOpen(l);
}

/// `hold`, keeping the guard's pipe open on macOS, for a process that forks children which
/// hold a lifeline of their own (`platform/test_fork.zig`). Linux clears the parent-death
/// signal at `fork`, so each child holds one again.
pub fn holdOpen(l: Lifeline) !void {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.KILL), 0, 0, 0)) != .SUCCESS)
            return error.ParentDeathSignal;
        if (linux.getppid() != l.parent) return error.ParentExited;
        return;
    }
    const c = std.c;
    const self = c.getpid();
    const record: Record = .{ .pid = self, .parent = l.parent, .started = startedAt(self) orelse return error.ParentGuard };
    // One write of less than `PIPE_BUF` bytes: whole, never mixed with another child's.
    while (c.write(l.guard, std.mem.asBytes(&record), @sizeOf(Record)) != @sizeOf(Record)) {
        if (c.errno(-1) != .INTR) return error.ParentGuard;
    }
    // After the write: a parent that ends from here on finds this process in the guard's pipe.
    if (c.getppid() != l.parent) return error.ParentExited;
}

/// What a child writes to its parent's guard: itself, and the process it dies with.
const Record = extern struct { started: u64, pid: i32, parent: i32 };

/// The command-line flag that makes `kova` and the case runner a guard: `<argv0> <flag>
/// <parent> <pipe>`. Their `main`s dispatch it before anything else.
pub const guard_flag = "--internal-parent-guard";
const guard_argv0 = "kova:parent-guard";

/// Starts the guard of this process; the write end of its pipe, close-on-exec, which
/// reports `EPIPE` rather than raising SIGPIPE should the guard be gone.
fn startGuard() !posix.fd_t {
    const c = std.c;
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.ParentGuard;
    defer _ = c.close(fds[0]);
    errdefer _ = c.close(fds[1]);
    for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    if (c.fcntl(fds[1], c.F.SETNOSIGPIPE, @as(c_int, 1)) != 0) return error.ParentGuard;

    var raw: [std.fs.max_path_bytes]u8 = undefined;
    var len: u32 = raw.len;
    if (c._NSGetExecutablePath(&raw, &len) != 0) return error.ParentGuard;
    var exe: [std.fs.max_path_bytes]u8 = undefined;
    const path = c.realpath(@ptrCast(&raw), &exe) orelse return error.ParentGuard;

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.ParentGuard;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.ParentGuard;
    defer _ = c.posix_spawnattr_destroy(&attr);
    // Its read end and nothing else, whatever another thread opens meanwhile; no standard
    // stream of the parent's, so a reader of the parent's output never waits for the guard.
    if (c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true, .SETPGROUP = true }) != 0 or
        c.posix_spawnattr_setpgroup(&attr, 0) != 0 or
        c.posix_spawn_file_actions_addinherit_np(&actions, fds[0]) != 0) return error.ParentGuard;
    for (0..3) |i| {
        if (c.posix_spawn_file_actions_addopen(&actions, @intCast(i), "/dev/null", @bitCast(c.O{ .ACCMODE = .RDWR }), 0) != 0) return error.ParentGuard;
    }
    var parent_text: [16]u8 = undefined;
    var fd_text: [16]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        guard_argv0,
        guard_flag,
        (std.fmt.bufPrintSentinel(&parent_text, "{d}", .{c.getpid()}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&fd_text, "{d}", .{fds[0]}, 0) catch unreachable).ptr,
    };
    const no_env = [_:null]?[*:0]const u8{};
    var pid: c.pid_t = undefined;
    if (c.posix_spawn(&pid, path, &actions, &attr, &argv, &no_env) != 0) return error.ParentGuard;
    return fds[1];
}

/// The guard's whole life (`guard_flag`); it never returns.
pub fn guardMain(args: []const [:0]const u8) noreturn {
    if (!macos) std.process.exit(125);
    const parent = if (args.len == 4) std.fmt.parseInt(process.Pid, args[2], 10) catch null else null;
    const pipe = if (args.len == 4) std.fmt.parseInt(posix.fd_t, args[3], 10) catch null else null;
    if (parent == null or pipe == null) std.process.exit(125);
    runGuard(parent.?, pipe.?) catch {};
    std.process.exit(0);
}

const Held = struct { pid: process.Pid, started: u64, parent: process.Pid };

fn runGuard(parent: process.Pid, pipe: posix.fd_t) !void {
    const c = std.c;
    const kq = c.kqueue();
    if (kq < 0) return error.Kqueue;
    var held: std.ArrayList(Held) = .empty;
    // A parent gone before its exit could be awaited ends what has come.
    process.awaitExit(kq, parent) catch return end(pipe, kq, &held, parent);
    if (c.getppid() != parent) return end(pipe, kq, &held, parent);
    if (c.fcntl(pipe, c.F.SETFL, @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) != 0) return error.Fcntl;
    try change(kq, .{ .ident = @intCast(pipe), .filter = c.EVFILT.READ, .flags = c.EV.ADD, .fflags = 0, .data = 0, .udata = 0 });
    while (true) {
        var events: [16]c.Kevent = undefined;
        const n = c.kevent(kq, &events, 0, &events, events.len, null);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.Kevent;
        }
        for (events[0..@intCast(n)]) |e| {
            if (e.filter == c.EVFILT.READ) {
                // End of file: no writer is left, the parent included.
                if (!try take(pipe, kq, &held, parent)) return end(pipe, kq, &held, parent);
            } else if (e.ident == @as(usize, @intCast(parent))) {
                return end(pipe, kq, &held, parent);
            } else {
                const gone: process.Pid = @intCast(e.ident);
                for (held.items, 0..) |h, i| {
                    if (h.pid == gone) {
                        _ = held.swapRemove(i);
                        break;
                    }
                }
                // Its children die with it; each one's own exit then ends its children.
                for (held.items) |h| {
                    if (h.parent == gone) kill(h);
                }
            }
        }
    }
}

/// Reads the records in the pipe and awaits each child's exit; false at end of file. A child
/// that dies with a process other than `parent` (a server with its helper, a test with its
/// server) dies with it as a child of `parent` dies with `parent`. That process wrote its own
/// record before it forked the child, and a process's exit can't be missed: one attached to
/// before it begins to exit reports its exit, one after is gone (`ESRCH`). So a child whose
/// process isn't held when its record is read has outlived it, and is killed at once.
fn take(pipe: posix.fd_t, kq: posix.fd_t, held: *std.ArrayList(Held), parent: process.Pid) !bool {
    const c = std.c;
    var records: [64]Record = undefined;
    while (true) {
        const n = c.read(pipe, std.mem.sliceAsBytes(&records).ptr, @sizeOf(@TypeOf(records)));
        if (n == 0) return false;
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            .AGAIN => return true,
            else => return error.Read,
        };
        // Every write is one whole record, so every read is whole records.
        for (records[0..@divExact(@as(usize, @intCast(n)), @sizeOf(Record))]) |r| {
            // A child gone already needs nothing.
            process.awaitExit(kq, r.pid) catch continue;
            // The pid of a child gone and reaped since it wrote may be another process's now.
            if (startedAt(r.pid) != r.started) {
                change(kq, .{ .ident = @intCast(r.pid), .filter = c.EVFILT.PROC, .flags = c.EV.DELETE, .fflags = 0, .data = 0, .udata = 0 }) catch {};
                continue;
            }
            const h: Held = .{ .pid = r.pid, .started = r.started, .parent = r.parent };
            try held.append(std.heap.page_allocator, h);
            if (h.parent != parent) for (held.items) |p| {
                if (p.pid == h.parent) break;
            } else kill(h);
        }
    }
}

/// The parent has ended: kills every child that holds a lifeline and is still running.
fn end(pipe: posix.fd_t, kq: posix.fd_t, held: *std.ArrayList(Held), parent: process.Pid) void {
    // A child that wrote before the parent ended is in the pipe still.
    _ = take(pipe, kq, held, parent) catch {};
    for (held.items) |h| kill(h);
}

/// Kills child `h` if it still runs: its pid may be another process's once it has ended.
fn kill(h: Held) void {
    if (startedAt(h.pid) == h.started) _ = std.c.kill(h.pid, std.c.SIG.KILL);
}

fn change(kq: posix.fd_t, event: std.c.Kevent) !void {
    var none: [0]std.c.Kevent = .{};
    if (std.c.kevent(kq, &.{event}, 1, &none, 0, null) < 0) return error.Kevent;
}

extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;

/// When process `pid` started, in microseconds since the epoch: with the pid, a process no
/// other is, as two processes with one pid can't start in the same microsecond; null when it
/// has exited.
fn startedAt(pid: process.Pid) ?u64 {
    // `struct proc_bsdinfo` (`PROC_PIDTBSDINFO`, `<sys/proc_info.h>`): 136 bytes, its start
    // time's seconds at byte 120 and microseconds at 128.
    const flavor = 3;
    var info: [136]u8 align(8) = undefined;
    if (proc_pidinfo(pid, flavor, 0, &info, info.len) != info.len) return null;
    const sec = std.mem.readInt(u64, info[120..128], .native);
    const usec = std.mem.readInt(u64, info[128..136], .native);
    return sec * std.time.us_per_s + usec;
}
