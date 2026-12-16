//! The process `kova` and its case runner are: its id, limits, session and signals, on
//! Linux. Callers say what they need; how the host does it is here.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const target = @import("target.zig");

pub const Pid = posix.pid_t;
/// A signal, as `std.process` reports one that ended a process.
pub const Signal = posix.SIG;

/// This process's id.
pub fn id() Pid {
    return if (builtin.os.tag == .linux) linux.getpid() else std.c.getpid();
}

/// Ends this process by `sig` with its default action, as the child it ran ended.
pub fn raiseDefault(sig: Signal) !noreturn {
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(sig, &default, null);
    try posix.raise(sig);
    unreachable;
}

/// Starts a session of its own whose controlling terminal is the one on stdin, with the
/// signals a terminal sends at their defaults, as a shell runs what it starts at a
/// terminal; whether stdin is a terminal the session could take.
pub fn takeTerminal() bool {
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]Signal{ .INT, .QUIT, .TSTP }) |sig| posix.sigaction(sig, &default, null);
    if (builtin.os.tag == .macos) {
        const TIOCSCTTY = 0x20007461;
        _ = std.c.setsid();
        return std.c.ioctl(0, TIOCSCTTY, @as(c_int, 0)) == 0;
    }
    _ = linux.setsid();
    return linux.errno(linux.ioctl(0, linux.T.IOCSCTTY, 0)) == .SUCCESS;
}

/// On macOS, has the kqueue `kq` report process `pid`'s exit (`EVFILT_PROC`, `NOTE_EXIT`,
/// `ident` the pid), without reaping it; `error.ProcessNotFound` when it has exited already.
pub fn awaitExit(kq: posix.fd_t, pid: Pid) !void {
    const c = std.c;
    const change: [1]c.Kevent = .{.{ .ident = @intCast(pid), .filter = c.EVFILT.PROC, .flags = c.EV.ADD, .fflags = c.NOTE.EXIT, .data = 0, .udata = 0 }};
    var none: [0]c.Kevent = .{};
    if (c.kevent(kq, &change, 1, &none, 0, null) < 0) return switch (posix.errno(-1)) {
        .SRCH => error.ProcessNotFound,
        else => |e| posix.unexpectedErrno(e),
    };
}

/// Limits the core files of this process and those it starts to one byte: a limit of 0
/// still runs a piped core handler (systemd-coredump), which the dying program waits for,
/// seconds on a busy host; Linux skips it at exactly 1 byte, and a file core needs a page.
/// Every child inherits the limit and can't raise it. A hard limit already at 0 is kept.
pub fn noCoreDumps() void {
    posix.setrlimit(.CORE, .{ .cur = 1, .max = 1 }) catch {};
}

/// Fixes glibc's malloc thresholds for the whole process; called once at start-up.
/// By default glibc raises its mmap threshold each time a mapped block is freed, as
/// scratch chunks are all the time, up to 32 MiB, and its trim threshold with it: from then
/// on large blocks come from the heap, whose freed holes below its top stay resident, so a
/// build's peak memory depends on the order it happened to allocate in. Pinned, a block
/// of 512 KiB or more is mapped and unmapped on its own, and a heap gives back its top once
/// 1 MiB of it is free: twice the mmap threshold, the ratio glibc's own rule keeps. Neither
/// may be as small as glibc's starting 128 KiB: scratch arenas reset per body free and
/// regrow chunks of about 200 KiB, which would then be unmapped, or trimmed off the top of
/// the heap, and faulted in again for every body (a 100k-line release build: 2.3 to 2.8
/// times the page faults and twice the system time, either way). Nor much larger: each
/// thread's heap would keep that much more free memory.
/// Elsewhere (macOS's allocator, musl) there is nothing to set.
pub fn pinMallocThresholds() void {
    if (comptime !(target.linux and target.libc == .gnu)) return;
    _ = mallopt(M_MMAP_THRESHOLD, 512 * 1024);
    _ = mallopt(M_TRIM_THRESHOLD, 1024 * 1024);
}

// <malloc.h>
const M_TRIM_THRESHOLD = -1;
const M_MMAP_THRESHOLD = -3;
extern "c" fn mallopt(param: c_int, value: c_int) c_int;

/// Sets the soft stack limit to `bytes` where the hard limit allows it.
pub fn stackLimit(bytes: u64) void {
    const limit = posix.getrlimit(.STACK) catch return;
    if (limit.max >= bytes) posix.setrlimit(.STACK, .{ .cur = bytes, .max = limit.max }) catch {};
}

/// Whether `path` is a directory, not a link, of this user's that no one else may enter.
pub fn privateDir(arena: Allocator, path: []const u8) !bool {
    const z = try arena.dupeSentinel(u8, path, 0);
    if (builtin.os.tag == .linux) {
        var st: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return false;
        return st.mode & linux.S.IFMT == linux.S.IFDIR and st.uid == linux.geteuid() and st.mode & 0o077 == 0;
    }
    const c = std.c;
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, z, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return st.mode & c.S.IFMT == c.S.IFDIR and st.uid == c.geteuid() and st.mode & 0o077 == 0;
}

/// The soft limits a child inherits that can change what it does: stack, address space,
/// data, CPU time, file size, open files, processes.
pub fn inheritedLimits() ![7]u64 {
    var out: [7]u64 = undefined;
    for ([_]posix.rlimit_resource{ .STACK, .AS, .DATA, .CPU, .FSIZE, .NOFILE, .NPROC }, &out) |resource, *o|
        o.* = (try posix.getrlimit(resource)).cur;
    return out;
}

/// This process's files limited to a size, with the signal a write past it sends ignored,
/// so the write fails (`FileTooBig`) as on a full disk; until `restore`.
pub const FileSizeLimit = struct {
    limit: posix.rlimit,
    signal: posix.Sigaction,

    pub fn set(bytes: u64) !FileSizeLimit {
        const limit = try posix.getrlimit(.FSIZE);
        var ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
        var before: posix.Sigaction = undefined;
        posix.sigaction(posix.SIG.XFSZ, &ignore, &before);
        errdefer posix.sigaction(posix.SIG.XFSZ, &before, null);
        try posix.setrlimit(.FSIZE, .{ .cur = bytes, .max = limit.max });
        return .{ .limit = limit, .signal = before };
    }

    pub fn restore(l: FileSizeLimit) !void {
        defer posix.sigaction(posix.SIG.XFSZ, &l.signal, null);
        try posix.setrlimit(.FSIZE, l.limit);
    }
};

/// Writes `text` to standard error by `write` alone, which a signal handler may call, as a
/// crash's report does (`main.crashReported`). A failed write is dropped: nothing is left to
/// tell.
pub fn writeStderrInSignal(text: []const u8) void {
    var rest = text;
    while (rest.len > 0) {
        const written = posix.system.write(posix.STDERR_FILENO, rest.ptr, rest.len);
        switch (posix.errno(written)) {
            .SUCCESS => rest = rest[@intCast(written)..],
            .INTR => {},
            else => return,
        }
    }
}

/// For a test that a misuse panics: runs `work` in a child forked from this process and
/// gives the start of what it wrote to standard error, up to `out.len` bytes, if it ended
/// by `abort()`, as a panic does; null if it ended otherwise. Linux only.
pub fn abortOutput(comptime work: fn () void, out: []u8) error{ SkipZigTest, Unexpected }!?[]const u8 {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Unexpected;
    defer _ = linux.close(fds[0]);
    const forked = linux.fork();
    if (forked == 0) {
        _ = linux.dup2(fds[1], posix.STDERR_FILENO);
        noCoreDumps();
        work();
        linux.exit_group(0);
    }
    _ = linux.close(fds[1]);
    if (linux.errno(forked) != .SUCCESS) return error.Unexpected;
    var len: usize = 0;
    var rest: [4096]u8 = undefined;
    while (true) {
        const into = if (len < out.len) out[len..] else &rest;
        const n = linux.read(fds[0], into.ptr, into.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        if (len < out.len) len += n;
    }
    var status: u32 = undefined;
    while (true) switch (linux.errno(linux.waitpid(@intCast(forked), @ptrCast(&status), 0))) {
        .SUCCESS => break,
        .INTR => {},
        else => return error.Unexpected,
    };
    const aborted = linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == .ABRT;
    return if (aborted) out[0..len] else null;
}
