//! CLI launch state, captured before the compiler starts its threaded I/O, on Linux and
//! macOS. Both user-program paths, the in-memory helper and the relay of a written file
//! (`fileArgs`), restore it after re-exec, never in the compiler's workers.
const std = @import("std");
const linux = std.os.linux;
const builtin = @import("builtin");
const is_linux = builtin.os.tag == .linux;
/// Whether `kova` captures its launch state and starts a written program through `fileArgs`.
pub const relays = is_linux or @import("builtin").os.tag == .macos;
/// The directory listing this process's open descriptors.
const fd_dir = if (is_linux) "/proc/self/fd" else "/dev/fd";

fn getFd(fd: posix.fd_t) ?usize {
    if (is_linux) {
        const flags = linux.fcntl(fd, linux.F.GETFD, 0);
        return if (linux.errno(flags) != .SUCCESS) null else flags;
    }
    const flags = std.c.fcntl(fd, std.c.F.GETFD);
    return if (flags < 0) null else @intCast(flags);
}

fn closeFd(fd: posix.fd_t) void {
    _ = if (is_linux) linux.close(fd) else std.c.close(fd);
}
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Lifeline = @import("lifeline.zig").Lifeline;

const signals = [_]posix.SIG{ .PIPE, .IO, .CHLD };
fn disposition(ignored: bool) posix.Sigaction {
    return .{ .handler = .{ .handler = if (ignored) posix.SIG.IGN else posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
}
pub const file_flag = "--internal-exec-file";
pub const placement_env = "KOVA_INTERNAL_IMAGE_PLACEMENT";

/// Compiler observations that need not disable test-pass reuse. A report may still
/// explicitly request execution, and the result-hashes-only mode can skip launching.
pub const report_controls = std.StaticStringMap(void).initComptime(.{
    .{"KOVA_INTERNAL_BACKEND_REPORT"},
    .{"KOVA_INTERNAL_CACHE_STATS"},
    .{"KOVA_INTERNAL_CHECKED_BODIES"},
    .{"KOVA_INTERNAL_CORE_GRAPH_ROWS"},
    .{"KOVA_INTERNAL_CORE_GRAPHS"},
    .{"KOVA_INTERNAL_FACTS_CENSUS"},
    .{placement_env},
    .{"KOVA_INTERNAL_INSTANCE_CENSUS"},
    .{"KOVA_INTERNAL_OPT_REPORT"},
    .{"KOVA_INTERNAL_RESULT_HASHES"},
    .{"KOVA_INTERNAL_RESULT_HASHES_ALL"},
    .{"KOVA_INTERNAL_RESULT_HASHES_ONLY"},
    .{@import("../seam_wire.zig").env_name},
    .{@import("../seam_wire.zig").all_mir_env_name},
    .{"KOVA_INTERNAL_SPAN_STATS"},
    .{"KOVA_INTERNAL_STD_PACK_DIFF"},
    .{"KOVA_INTERNAL_STD_PACK_STATS"},
    .{"KOVA_INTERNAL_STD_PREFIX_DIFF"},
});

fn recorderControl(name: []const u8) bool {
    const extra = std.StaticStringMap(void).initComptime(.{
        .{"KOVA_INTERNAL_CHECKER_KERNEL"},
        .{"KOVA_INTERNAL_LLVM_IR"},
        .{"KOVA_INTERNAL_LLVM_LINK_MAP"},
        .{"KOVA_INTERNAL_MIR_KERNEL"},
    });
    return report_controls.has(name) or extra.has(name);
}

fn recorderEntry(entry: [*:0]const u8) bool {
    return recorderControl(std.mem.sliceTo(entry, '='));
}

/// Default environment for written programs, their tests and any target runner.
/// Copy only the pointers when needed, retaining order and even duplicate names.
/// Hosted helpers start from libc's original environment to read the placement control.
pub fn programEnv(a: Allocator, env: std.process.Environ) !std.process.Environ {
    for (env.block.slice) |entry| {
        if (!recorderEntry(entry.?)) continue;
        const copy = try a.allocSentinel(?[*:0]const u8, env.block.slice.len, null);
        @memcpy(copy, env.block.slice);
        const kept = stripRecorderControls(copy);
        return .{ .block = .{ .slice = copy[0..kept :null] } };
    }
    return env;
}

/// Compact a writable POSIX environment, leaving the strings alone. The hosted
/// helper does this in place after reading the placement destination.
pub fn stripRecorderControls(entries: anytype) usize {
    var kept: usize = 0;
    for (entries) |entry| {
        if (recorderEntry(entry.?)) continue;
        entries[kept] = entry;
        kept += 1;
    }
    entries[kept] = null;
    return kept;
}

// One immutable snapshot per CLI invocation. The helpers dispatch before capture.
var inherited: ?[:0]const u8 = null;
/// This executable, which the helpers run: on Linux the file this process runs, even if its
/// path names another since; on macOS, which has no such name, its real path at `capture`.
var exe: [:0]const u8 = if (is_linux) "/proc/self/exe" else "";

pub fn self() [:0]const u8 {
    return exe;
}

/// The standard streams `kova` was started without, a bit per descriptor, whose slots hold a
/// close-on-exec `/dev/null` (`capture`).
var unopened: u3 = 0;

/// Standard stream `fd` of a program `kova` starts with its own: closed if `kova` was started
/// without it. Inheriting the slot would hand it `kova`'s `/dev/null` on macOS, whose
/// `posix_spawn` keeps an inherited descriptor open whatever its close-on-exec flag.
pub fn stdio(fd: u2) std.process.SpawnOptions.StdIo {
    return if (unopened >> fd & 1 != 0) .close else .inherit;
}

pub fn capture(a: Allocator, user_launch: bool) !void {
    var mask: u8 = 0;
    for (signals, 0..) |sig, i| {
        var action: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &action);
        const ignored = action.handler.handler == posix.SIG.IGN;
        if (ignored) mask |= @as(u8, 1) << @intCast(i);
        // Tools (including cc) as well as user programs must be waitable. Keep
        // SIGCHLD waitable for the entire lifetime of the compiler, not just spawn.
        if (sig == .CHLD and (ignored or action.flags & posix.SA.NOCLDWAIT != 0))
            posix.sigaction(.CHLD, &disposition(false), null);
    }
    if (!user_launch) return;
    if (!is_linux) {
        var raw: [std.fs.max_path_bytes]u8 = undefined;
        var len: u32 = raw.len;
        var real: [std.fs.max_path_bytes]u8 = undefined;
        if (std.c._NSGetExecutablePath(&raw, &len) != 0) return error.LaunchState;
        exe = try a.dupeSentinel(u8, std.mem.span(std.c.realpath(@ptrCast(&raw), &real) orelse return error.LaunchState), 0);
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    var fds: std.ArrayList(posix.fd_t) = .empty;
    defer fds.deinit(a);
    {
        var dir = try std.Io.Dir.cwd().openDir(io, fd_dir, .{ .iterate = true });
        defer dir.close(io);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            const fd = std.fmt.parseInt(posix.fd_t, entry.name, 10) catch continue;
            if (fd < 3 or fd == dir.handle) continue;
            const flags = getFd(fd) orelse return error.LaunchFd;
            if (flags & posix.FD_CLOEXEC == 0) try fds.append(a, fd);
        }
    }
    // Keep Zig's spawn pipes and internal opens out of closed stdio slots.
    // An exec drops these reservations unless a spawn explicitly redirects a slot.
    for (0..3) |i| {
        if (getFd(@intCast(i)) != null) continue;
        unopened |= @as(u3, 1) << @intCast(i);
        const fd = if (is_linux)
            linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0)
        else
            @as(usize, @bitCast(@as(isize, std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }))));
        if (fd != i) return error.LaunchFd;
    }
    std.mem.sort(posix.fd_t, fds.items, {}, std.sort.asc(posix.fd_t));
    var spec: std.Io.Writer.Allocating = .init(a);
    defer spec.deinit();
    try spec.writer.print("{d}", .{mask});
    for (fds.items) |fd| try spec.writer.print(",{d}", .{fd});
    inherited = try a.dupeSentinel(u8, spec.written(), 0);
}

/// Whether a written program starts through `fileArgs`: where `kova` relays and this process
/// captured its launch state, as the CLI does. A caller of `run` that skipped the capture, as a
/// unit test, starts it directly.
pub fn relaying() bool {
    return relays and inherited != null;
}

pub fn snapshot() [:0]const u8 {
    return inherited.?;
}

/// Close the gaps in the inherited fd set after exec, in a private fd table.
/// Stdio comes from the spawn (possibly redirected for tests); `report` is a
/// native helper's setup channel, closed before it enters user code.
pub fn restore(spec: []const u8, report: ?posix.fd_t) !void {
    var fields = std.mem.splitScalar(u8, spec, ',');
    _ = fields.first();
    if (!is_linux) try closeFromProc(fields, report) else closeRanges(fields, report) catch |err| switch (err) {
        error.CloseRangeUnavailable => try closeFromProc(fields, report),
        else => |e| return e,
    };
    try restoreSignals(spec);
}

/// The signal dispositions of `spec` alone: a test forked from a helper that restored them
/// and changed SIGCHLD's since, to wait for its children (`platform/test_fork.zig`).
pub fn restoreSignals(spec: []const u8) !void {
    const mask = std.fmt.parseInt(u3, std.mem.sliceTo(spec, ','), 10) catch return error.LaunchState;
    for (signals, 0..) |sig, i| {
        const bit = @as(u3, 1) << @intCast(i);
        posix.sigaction(sig, &disposition(mask & bit != 0), null);
    }
}

/// `spec` with `extra` kept too, for a helper that keeps descriptors of its own past `restore`.
pub fn withKept(a: Allocator, spec: []const u8, extra: []const posix.fd_t) ![]const u8 {
    var fields = std.mem.splitScalar(u8, spec, ',');
    const mask = fields.first();
    var keep: std.ArrayList(posix.fd_t) = .empty;
    while (fields.next()) |f| try keep.append(a, std.fmt.parseInt(posix.fd_t, f, 10) catch return error.LaunchState);
    try keep.appendSlice(a, extra);
    std.mem.sort(posix.fd_t, keep.items, {}, std.sort.asc(posix.fd_t));
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(mask);
    for (keep.items) |fd| try out.writer.print(",{d}", .{fd});
    return out.written();
}

const Fields = std.mem.SplitIterator(u8, .scalar);

fn nextFd(fields: *Fields, first: posix.fd_t) !?posix.fd_t {
    const field = fields.next() orelse return null;
    const fd = std.fmt.parseInt(posix.fd_t, field, 10) catch return error.LaunchState;
    if (fd < first or fd == std.math.maxInt(posix.fd_t)) return error.LaunchState;
    return fd;
}

fn closeRanges(fields: Fields, report: ?posix.fd_t) !void {
    var fds = fields;
    var first: posix.fd_t = 3;
    while (try nextFd(&fds, first)) |fd| {
        try closeGap(first, fd - 1, report);
        first = fd + 1;
    }
    try closeGap(first, -1, report); // unsigned UINT_MAX in the syscall
}

// Linux before 5.9 (or a sandbox denying close_range), and macOS. Enumerate actual fds,
// not RLIMIT_NOFILE: an inherited one may be above a subsequently lowered limit.
fn closeFromProc(fields: Fields, report: ?posix.fd_t) !void {
    const a = std.heap.page_allocator;
    var keep: std.ArrayList(posix.fd_t) = .empty;
    defer keep.deinit(a);
    var fds = fields;
    var first: posix.fd_t = 3;
    while (try nextFd(&fds, first)) |fd| {
        try keep.append(a, fd);
        first = fd + 1;
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, fd_dir, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const fd = std.fmt.parseInt(posix.fd_t, entry.name, 10) catch continue;
        if (fd < 3 or fd == dir.handle or fd == report) continue;
        if (std.sort.binarySearch(posix.fd_t, keep.items, fd, fdOrder) == null)
            closeFd(fd);
    }
}

fn fdOrder(want: posix.fd_t, fd: posix.fd_t) std.math.Order {
    return std.math.order(want, fd);
}

fn closeGap(first: posix.fd_t, last: posix.fd_t, report: ?posix.fd_t) !void {
    if (report) |fd| if (fd >= first and (last == -1 or fd <= last)) {
        try closeGap(first, fd - 1, null);
        return closeGap(fd + 1, last, null);
    };
    if (last != -1 and last < first) return;
    switch (linux.errno(linux.close_range(first, last, .{ .UNSHARE = false, .CLOEXEC = false }))) {
        .SUCCESS => {},
        .NOSYS, .PERM, .ACCES => return error.CloseRangeUnavailable,
        else => return error.LaunchFd,
    }
}

/// A written file starts at the same exec boundary as the native helper: `kova` runs itself,
/// which restores the launch state (`restore`) and executes `path` with `argv`, its first
/// the name the program sees. Spawning `path` directly would hand it what the compiler
/// holds: `Io.Threaded`'s cached `/dev/null` isn't close-on-exec, a standard stream `kova`
/// was started without holds a `/dev/null` (`capture`), and signals `kova` handles or
/// stopped ignoring would start at their default rather than as `kova` got them.
/// A test passes its `lifeline`, which the relay holds before it restores the launch state,
/// so the test dies with `kova`; a program passes none, and outlives `kova` as a shell's would.
pub fn fileArgs(a: Allocator, path: []const u8, argv: []const []const u8, line: ?Lifeline) ![]const []const u8 {
    const held = if (line) |l| try std.fmt.allocPrint(a, "{f}", .{l}) else "-";
    return std.mem.concat(a, []const u8, &.{ &.{ exe, file_flag, inherited.?, held, path }, argv });
}

/// What runs the program at `path`, built for another target, through `runner`, the words of
/// the command that runs such a program here (`KOVA_INTERNAL_RUNNER`), with `argv`, whose first
/// is the name the program sees as its `argv[0]` where it runs natively. qemu-user takes that
/// name as `-0 NAME` (it would give the path); another runner, as a remote host, gets the path.
/// On Linux qemu-user starts through this binary (`execQemu`), which `kova` and `cases` dispatch.
pub fn runnerArgs(a: Allocator, runner: []const []const u8, path: []const u8, argv: []const []const u8) ![]const []const u8 {
    const qemu = std.mem.startsWith(u8, std.fs.path.basename(runner[0]), "qemu-");
    const name: []const []const u8 = if (qemu) &.{ "-0", argv[0] } else &.{};
    const relay: []const []const u8 = if (qemu and qemu_relays) &.{ exe, qemu_flag } else &.{};
    return std.mem.concat(a, []const u8, &.{ relay, runner, name, &.{path}, argv[1..] });
}

pub const qemu_flag = "--internal-exec-qemu";
pub const qemu_relays = is_linux and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

/// Executes qemu-user, `args[2..]`, found on the `PATH` as `std.process.spawn` finds it,
/// unable to change its core size limit: as a program crashes it lowers its own to 0, which
/// would pipe its core to systemd-coredump past the 1 byte that skips it (`process.noCoreDumps`).
pub fn execQemu(a: Allocator, args: []const [:0]const u8, environ: std.process.Environ) !noreturn {
    if (args.len < 3 or !std.mem.eql(u8, args[1], qemu_flag)) return error.LaunchState;
    // Without the filter qemu-user still runs, and dumps as before.
    if (linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0) == 0)
        _ = linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &core_limit_filter);
    const argv = try a.allocSentinel(?[*:0]const u8, args.len - 2, null);
    for (args[2..], argv) |arg, *out| out.* = arg.ptr;
    const name = args[2];
    var err: linux.E = .NOENT;
    if (std.mem.findScalar(u8, name, '/') != null) {
        err = linux.errno(linux.execve(name, argv.ptr, environ.block.slice.ptr));
    } else {
        var dirs = std.mem.tokenizeScalar(u8, environ.getPosix("PATH") orelse std.Io.Threaded.default_PATH, ':');
        while (dirs.next()) |dir| {
            const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
            switch (linux.errno(linux.execve(path, argv.ptr, environ.block.slice.ptr))) {
                .ACCES => err = .ACCES,
                .NOENT, .NOTDIR => |e| if (err != .ACCES) {
                    err = e;
                },
                else => |e| {
                    err = e;
                    break;
                },
            }
        }
    }
    std.process.fatal("could not execute `{s}`: {t}", .{ name, err });
}

/// A seccomp filter that fails `setrlimit` and `prlimit64` setting `RLIMIT_CORE` with `EPERM`
/// and allows every other call (`execQemu`). Offsets are into `struct seccomp_data`: `nr` at 0,
/// `arch` at 4, `args[i]` at 16 + 8i, its low half first (both hosts are little-endian).
const core_limit_filter: extern struct { len: u16, filter: [*]const Insn } = .{ .len = insns.len, .filter = &insns };
const Insn = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const insns = [_]Insn{
    load(4),
    jumpIf(if (builtin.cpu.arch == .x86_64) 0xc000003e else 0xc00000b7, 0, 11), // AUDIT_ARCH_*
    load(0),
    jumpIf(@backingInt(linux.SYS.setrlimit), 7, 0),
    jumpIf(@backingInt(linux.SYS.prlimit64), 0, 8),
    load(32), // prlimit64's new limit: null only reads
    jumpIf(0, 0, 2),
    load(36),
    jumpIf(0, 4, 0),
    load(24), // prlimit64's resource
    jumpIf(@backingInt(posix.rlimit_resource.CORE), 3, 2),
    load(16), // setrlimit's resource
    jumpIf(@backingInt(posix.rlimit_resource.CORE), 1, 0),
    .{ .code = 0x06, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
    .{ .code = 0x06, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ERRNO | @as(u32, @backingInt(linux.E.PERM)) },
};

/// `BPF_LD | BPF_W | BPF_ABS`.
fn load(offset: u32) Insn {
    return .{ .code = 0x20, .jt = 0, .jf = 0, .k = offset };
}

/// `BPF_JMP | BPF_JEQ | BPF_K`: skips `jt` instructions if the value is `k`, else `jf`.
fn jumpIf(k: u32, jt: u8, jf: u8) Insn {
    return .{ .code = 0x15, .jt = jt, .jf = jf, .k = k };
}

test runnerArgs {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const qemu = try runnerArgs(a, &.{"/usr/bin/qemu-aarch64-static"}, "/tmp/x/main", &.{ "main", "a b" });
    const relay: []const []const u8 = if (qemu_relays) &.{ exe, qemu_flag } else &.{};
    const want = try std.mem.concat(a, []const u8, &.{ relay, &.{ "/usr/bin/qemu-aarch64-static", "-0", "main", "/tmp/x/main", "a b" } });
    try std.testing.expectEqual(want.len, qemu.len);
    for (want, qemu) |w, got| try std.testing.expectEqualStrings(w, got);
    const remote = try runnerArgs(a, &.{ "tools/remote_run.py", "--exec" }, "/tmp/x/main", &.{"main"});
    try std.testing.expectEqual(3, remote.len);
    try std.testing.expectEqualStrings("/tmp/x/main", remote[2]);
}

pub fn execFile(a: Allocator, args: []const [:0]const u8, env: std.process.Environ.Block) !noreturn {
    if (args.len < 6 or !std.mem.eql(u8, args[1], file_flag)) return error.LaunchState;
    const argv = try a.allocSentinel(?[*:0]const u8, args.len - 5, null);
    for (args[5..], argv) |arg, *out| out.* = arg.ptr;
    if (!std.mem.eql(u8, args[3], "-")) @import("lifeline.zig").hold(try .parse(args[3])) catch |err|
        std.process.fatal("could not tie `{s}` to kova: {t}", .{ args[4], err });
    try restore(args[2], null);
    const err = if (is_linux) linux.errno(linux.execve(args[4], argv.ptr, env.slice.ptr)) else posix.errno(std.c.execve(args[4], argv.ptr, env.slice.ptr));
    std.process.fatal("could not execute `{s}`: {t}", .{ args[4], err });
}
