//! macOS executable mappings and the helper's launch. No instruction encoding or calling
//! convention.
//!
//! An image is one `MAP_JIT` mapping, the only executable memory a process may write under
//! the hardened runtime with no entitlement but `allow-jit`. Its code is written while the
//! loading thread is in write mode (`pthread_jit_write_protect_np(0)`), which no other
//! thread shares, and the instruction cache is flushed before that thread goes back to
//! execute mode and enters it. A `MAP_JIT` region can't be `mprotect`ed, and a thread in
//! execute mode faults storing to it, so the constants and the data are ordinary memory
//! mapped `MAP_FIXED` over the region's tail, before anything is written there: data is
//! writable from every thread, and the constants are made read-only once relocated. Code
//! stays writable to a thread that switches to write mode, unlike Linux's sealed code.
//!
//! The first switch of a new process to write mode can fail on macOS 27 (`writeMode`).
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const image = @import("../../native/image.zig");
const Error = image.Error;
const memory = @import("../../native/load.zig");

extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

const jit_prot: c.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };

pub const Mapping = struct {
    bytes: []align(std.heap.page_size_min) u8,

    pub const pageSize = std.heap.pageSize;

    pub fn open(size: usize, alignment: usize, regions: memory.Regions) Error!Mapping {
        const length = std.math.add(usize, size, alignment - pageSize()) catch return error.Unsupported;
        // Include zero-fill and alignment slack, not just bytes sent over exec.
        if (length > 1024 * 1024 * 1024) return error.Unsupported;
        const raw = c.mmap(null, length, jit_prot, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0);
        if (raw == c.MAP_FAILED) return if (c._errno().* == @backingInt(c.E.NOMEM)) error.OutOfMemory else error.Unsupported;
        const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
        const skip = (0 -% @intFromPtr(bytes)) & (alignment - 1);
        if (skip != 0) _ = c.munmap(bytes, skip);
        if (skip + size < length) _ = c.munmap(@ptrCast(@alignCast(bytes + skip + size)), length - skip - size);
        const m: Mapping = .{ .bytes = @alignCast((bytes + skip)[0..size]) };
        const tail = regions.get(.read_only).offset;
        if (tail < size) {
            const at: [*]align(std.heap.page_size_min) u8 = @alignCast(m.bytes.ptr + tail);
            const over = c.mmap(at, size - tail, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
            if (over != @as(*anyopaque, at)) {
                _ = c.munmap(m.bytes.ptr, size);
                return error.Unsupported;
            }
        }
        writeMode();
        return m;
    }

    /// Back to execute mode with the code flushed, then the constants read-only.
    pub fn publish(m: Mapping, regions: memory.Regions) Error!void {
        pthread_jit_write_protect_np(1);
        const code = regions.get(.code);
        if (code.size != 0) sys_icache_invalidate(m.bytes.ptr + code.offset, code.size);
        const constants = regions.get(.read_only);
        if (constants.size != 0 and c.mprotect(@ptrCast(@alignCast(m.bytes.ptr + constants.offset)), constants.size, .{ .READ = true }) != 0)
            return error.Unsupported;
    }

    pub fn close(m: Mapping) void {
        pthread_jit_write_protect_np(1);
        _ = c.munmap(m.bytes.ptr, m.bytes.len);
    }
};

pub const Publication = memory.Published(Mapping);

/// Switches this thread to write mode. On macOS 27 the first switch of a new process now and
/// then doesn't take: the system puts the register's old value back between libpthread's
/// write of it and its check of it, an `isb` later, and libpthread stops the process with a
/// `brk` (SIGTRAP). It comes with load, at the first switch of a process only, and a second
/// try succeeds. So the switch is tried with SIGTRAP caught on this thread: a trap there
/// resumes `attempt` past the call, as if it had returned, with the thread still in execute
/// mode, and the switch is tried again after a pause. The last try is uncaught: a switch that
/// never takes still stops the process. One thread at a time tries it so: another that switches
/// meanwhile makes the plain call, rather than saving this handler as SIGTRAP's action before.
fn writeMode() void {
    if (builtin.cpu.arch != .aarch64 or trying_busy.swap(true, .acquire)) return pthread_jit_write_protect_np(0);
    defer trying_busy.store(false, .release);
    const resume_trap: posix.Sigaction = .{ .handler = .{ .sigaction = Attempt.caught }, .mask = posix.sigemptyset(), .flags = posix.SA.SIGINFO };
    trying = .{ .thread = c.pthread_self(), .before = undefined };
    posix.sigaction(.TRAP, &resume_trap, &trying.before);
    var pause: c.timespec = .{ .sec = 0, .nsec = 50_000 };
    const switched = for (0..8) |_| {
        if (attempt(&trying, &pthread_jit_write_protect_np) == 0) break true;
        _ = c.nanosleep(&pause, null);
        pause.nsec *= 2;
    } else false;
    posix.sigaction(.TRAP, &trying.before, null);
    if (!switched) pthread_jit_write_protect_np(0);
}

/// Where a trap in `attempt` resumes: the stack `attempt` saved its registers on, and the
/// instruction that restores them and returns 1, both set by `attempt`; the thread it runs
/// on, and SIGTRAP's action before.
const Attempt = extern struct {
    sp: usize = 0,
    resume_at: usize = 0,
    thread: c.pthread_t,
    before: posix.Sigaction,

    /// SIGTRAP's handler while the switch is tried: resumes `attempt` on its thread. A trap on
    /// another thread puts the action before back and returns to trap again under it.
    fn caught(_: posix.SIG, _: *const posix.siginfo_t, context: ?*anyopaque) callconv(.c) void {
        if (c.pthread_self() != trying.thread) return posix.sigaction(.TRAP, &trying.before, null);
        const uc: *const Ucontext = @ptrCast(@alignCast(context.?));
        uc.mcontext.sp = trying.sp;
        uc.mcontext.pc = trying.resume_at;
    }
};

var trying: Attempt = undefined;
var trying_busy: std.atomic.Value(bool) = .init(false);

/// `<sys/_types/_ucontext.h>` and `<mach/arm/_structs.h>` of an arm64 (not arm64e) process.
const Ucontext = extern struct {
    onstack: c_int,
    sigmask: c.sigset_t,
    stack: c.stack_t,
    link: ?*anyopaque,
    mcsize: usize,
    mcontext: *extern struct {
        far: u64,
        esr: u32,
        exception: u32,
        x: [29]u64,
        fp: u64,
        lr: u64,
        sp: u64,
        pc: u64,
        cpsr: u32,
        flags: u32,
    },
};

/// Calls `switch_to(0)` and returns 0, or 1 when `Attempt.caught` resumed it after a trap in
/// the call. Saves every register the call must preserve, and in `at` where to resume.
const attempt: *const fn (at: *Attempt, switch_to: *const fn (c_int) callconv(.c) void) callconv(.c) c_int = @ptrCast(&attemptCode);

fn attemptCode() callconv(.naked) void {
    asm volatile (
        \\stp x29, x30, [sp, #-160]!
        \\mov x29, sp
        \\stp x19, x20, [sp, #16]
        \\stp x21, x22, [sp, #32]
        \\stp x23, x24, [sp, #48]
        \\stp x25, x26, [sp, #64]
        \\stp x27, x28, [sp, #80]
        \\stp d8, d9, [sp, #96]
        \\stp d10, d11, [sp, #112]
        \\stp d12, d13, [sp, #128]
        \\stp d14, d15, [sp, #144]
        \\mov x9, sp
        \\str x9, [x0]
        \\adr x9, 1f
        \\str x9, [x0, #8]
        \\mov x16, x1
        \\mov w0, #0
        \\blr x16
        \\mov w0, #0
        \\b 2f
        \\1:
        \\mov w0, #1
        \\2:
        \\ldp d14, d15, [sp, #144]
        \\ldp d12, d13, [sp, #128]
        \\ldp d10, d11, [sp, #112]
        \\ldp d8, d9, [sp, #96]
        \\ldp x27, x28, [sp, #80]
        \\ldp x25, x26, [sp, #64]
        \\ldp x23, x24, [sp, #48]
        \\ldp x21, x22, [sp, #32]
        \\ldp x19, x20, [sp, #16]
        \\ldp x29, x30, [sp], #160
        \\ret
    );
}

const temp = @import("../temp.zig");
const launch = @import("../launch.zig");
const wire = @import("../../native/wire.zig");
const helper = @import("helper.zig");
const lifeline = @import("../lifeline.zig");
const crash_note = @import("../crash_note.zig");

pub fn launchTest(a: std.mem.Allocator, io: std.Io, input: image.Image, mode: @import("../../precompiled.zig").Runtime, checked_heap: bool, test_case: wire.Test, timeout: ?u32, runtime_file: ?std.Io.File, started: *posix.pid_t) !std.process.RunResult {
    // The helper opens the runtime by its path: a dynamic library is opened by path.
    _ = runtime_file;
    var capture: TestCapture = .{};
    const line = try lifeline.ofThisProcess(io);
    const term = try launchExec(a, io, .{
        .image = input,
        .mode = mode,
        .checked_heap = checked_heap,
        .entry = .{ .test_case = .{
            .parent = @intCast(line.parent),
            .guard = line.guard,
            .launch = test_case,
        } },
    }, &capture, timeout, started);
    try temp.checkInterrupted();
    return .{ .term = term, .stdout = capture.stdout, .stderr = capture.stderr };
}

pub fn launchProgram(a: std.mem.Allocator, io: std.Io, input: image.Image, entry: wire.Program, mode: @import("../../precompiled.zig").Runtime, checked_heap: bool) !std.process.Child.Term {
    return launchExec(a, io, .{ .image = input, .mode = mode, .checked_heap = checked_heap, .entry = .{ .program = entry } }, null, null, null);
}

const TestCapture = struct {
    stdout: []u8 = &.{},
    stderr: []u8 = &.{},

    const drain = helper.drain;
};

fn closeFd(fd: posix.fd_t) void {
    _ = c.close(fd);
}

/// A file no other process can open: created in the temporary directory and unlinked at
/// once, above the standard streams, closed on exec unless a spawn passes it on.
fn privateFile() !posix.fd_t {
    const dir = if (c.getenv("TMPDIR")) |d| std.mem.span(d) else "/tmp";
    var random: [8]u8 = undefined;
    c.arc4random_buf(&random, random.len);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/kova-image-{x}", .{ std.mem.trimEnd(u8, dir, "/"), random }, 0) catch return error.NativeImageSeal;
    const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.NativeImageSeal;
    _ = c.unlink(path);
    if (fd > posix.STDERR_FILENO) return fd;
    defer closeFd(fd);
    const copy = c.fcntl(fd, c.F.DUPFD_CLOEXEC, @as(c_int, posix.STDERR_FILENO + 1));
    if (copy < 0) return error.NativeCapture;
    return copy;
}

fn pipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.NativeCapture;
    for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return fds;
}

fn launchExec(a: std.mem.Allocator, io: std.Io, req: wire.Request, capture: ?*TestCapture, timeout: ?u32, started: ?*posix.pid_t) !std.process.Child.Term {
    try temp.checkInterrupted();
    const stdout = if (capture != null) try pipe() else null;
    defer if (stdout) |fds| closeFd(fds[0]);
    const stderr = if (capture != null) pipe() catch |e| {
        closeFd(stdout.?[1]);
        return e;
    } else null;
    defer if (stderr) |fds| closeFd(fds[0]);
    const helper_process = spawn: {
        // Close both parent writers as soon as spawn returns, before draining.
        defer if (stdout) |fds| closeFd(fds[1]);
        defer if (stderr) |fds| closeFd(fds[1]);
        break :spawn try spawnHelper(a, io, req, if (capture != null) .{ stdout.?[1], stderr.?[1] } else null, null, &.{});
    };
    const report = helper_process.report;
    defer closeFd(report);
    const pid = helper_process.pid;
    if (started) |p| p.* = pid;
    var child: std.process.Child = .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    defer child.kill(io);
    // A crash of the image's code is named by it (`crash_note`).
    var loaded: crash_note.Loaded = .{ .pid = pid, .report = report, .fragments = req.image.fragments };
    crash_note.watch(&loaded);
    defer crash_note.unwatch(&loaded);
    var slot = temp.track(&child, false);
    defer temp.untrack(slot);
    var watch = try temp.TestWatch.start(io, pid, timeout);
    errdefer if (watch) |*w| w.abort(io, &child);
    if (capture) |cap| try cap.drain(a, io, stdout.?[0], stderr.?[0]);
    const term = if (watch) |*w| try w.wait(io, &child, &slot) else try child.wait(io);
    // Do not turn a signal during startup into an exit code; it may have
    // been delivered to the helper by the terminal or the parent.
    if (term == .exited) try checkSetup(report);
    return term;
}

/// A helper started: its process, and the file of its setup byte (`helper.Setup`), which the
/// caller closes.
pub const Spawned = struct { pid: posix.pid_t, report: posix.fd_t };

/// Starts a `kova` helper sent `req`. `streams`: the write ends of its standard output and
/// error, null to inherit them (a program's); `keep`: descriptors it gets besides, at the same
/// numbers, as a forked run's sockets (`test_fork.zig`). The helper opens the runtime by its
/// path, as a dynamic library is opened by path here: `runtime_file` is unused.
pub fn spawnHelper(a: std.mem.Allocator, io: std.Io, req: wire.Request, streams: ?[2]posix.fd_t, runtime_file: ?std.Io.File, keep: []const posix.fd_t) !Spawned {
    _ = runtime_file;
    const fd = try privateFile();
    defer closeFd(fd);
    var buf: [4096]u8 = undefined;
    var writer: std.Io.File.Writer = .initStreaming(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io, &buf);
    try wire.write(&writer.interface, req);
    try writer.interface.flush();
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.NativeImageSeal;
    if (st.size > wire.max_size) return error.NativeImageTooLarge;

    // A readiness byte distinguishes every program exit from a setup exit,
    // even if the helper exits before Zig code can report a specific error.
    const report = try privateFile();
    errdefer closeFd(report);
    if (c.ftruncate(report, helper.report_size) != 0) return error.NativeImageSeal;

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.NativeSpawn;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.NativeSpawn;
    defer _ = c.posix_spawnattr_destroy(&attr);
    // Every descriptor but those passed on here is closed in the helper, whatever its
    // close-on-exec flag: no race with a descriptor another thread opens meanwhile.
    if (c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true }) != 0) return error.NativeSpawn;
    const inherit = struct {
        fn f(acts: *c.posix_spawn_file_actions_t, d: posix.fd_t) !void {
            if (c.posix_spawn_file_actions_addinherit_np(acts, d) != 0) return error.NativeSpawn;
        }
    }.f;
    try inherit(&actions, fd);
    try inherit(&actions, report);
    switch (req.entry) {
        .test_case => |t| try inherit(&actions, t.guard),
        .tests => |t| try inherit(&actions, t.guard),
        .program => {},
    }
    for (keep) |k| try inherit(&actions, k);
    // The descriptors `kova` was started with, which the program gets as it would.
    var kept = std.mem.splitScalar(u8, launch.snapshot(), ',');
    _ = kept.first();
    while (kept.next()) |field| try inherit(&actions, std.fmt.parseInt(posix.fd_t, field, 10) catch return error.NativeSpawn);

    if (streams) |pipes| {
        if (c.posix_spawn_file_actions_addopen(&actions, posix.STDIN_FILENO, "/dev/null", @bitCast(c.O{ .ACCMODE = .RDWR }), 0) != 0) return error.NativeSpawn;
        if (c.posix_spawn_file_actions_adddup2(&actions, pipes[0], posix.STDOUT_FILENO) != 0) return error.NativeSpawn;
        if (c.posix_spawn_file_actions_adddup2(&actions, pipes[1], posix.STDERR_FILENO) != 0) return error.NativeSpawn;
    } else for (0..3) |i| {
        if (launch.stdio(@intCast(i)) == .inherit) try inherit(&actions, @intCast(i));
    }
    var fd_text: [16]u8 = undefined;
    var report_text: [16]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        helper.argv0,
        helper.flag,
        launch.snapshot().ptr,
        (std.fmt.bufPrintSentinel(&fd_text, "{d}", .{fd}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&report_text, "{d}", .{report}, 0) catch unreachable).ptr,
    };
    // Match the C launch: the original environment, minus Zig's own progress fd.
    const env = if (c.getenv("ZIG_PROGRESS") != null) env: {
        const parent: std.process.Environ = .{ .block = .{ .slice = std.mem.span(c.environ) } };
        break :env try parent.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    } else null;
    defer if (env) |block| block.deinit(a);
    try temp.checkInterrupted();
    var pid: c.pid_t = undefined;
    if (c.posix_spawn(&pid, launch.self(), &actions, &attr, &argv, if (env) |block| block.slice.ptr else c.environ) != 0)
        return error.NativeSpawn;
    return .{ .pid = pid, .report = report };
}

pub fn checkSetup(report: posix.fd_t) !void {
    var byte: [1]u8 = undefined;
    while (true) {
        const n = c.pread(report, &byte, 1, 0);
        if (n == 1) break;
        if (n < 0 and c._errno().* == @backingInt(c.E.INTR)) continue;
        return error.NativeHelperSetup;
    }
    return helper.setupResult(byte[0]);
}
