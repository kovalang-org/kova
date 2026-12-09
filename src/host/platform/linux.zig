//! Linux executable mappings. No instruction encoding or calling convention.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const image = @import("../../native/image.zig");
const Error = image.Error;
const memory = @import("../../native/load.zig");

pub const Mapping = struct {
    bytes: []align(std.heap.page_size_min) u8,

    pub const pageSize = std.heap.pageSize;

    pub fn open(size: usize, alignment: usize, _: memory.Regions) Error!Mapping {
        const length = std.math.add(usize, size, alignment - pageSize()) catch return error.Unsupported;
        // Include zero-fill and alignment slack, not just bytes sent over exec.
        if (length > 1024 * 1024 * 1024) return error.Unsupported;
        const bytes = posix.mmap(null, length, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unsupported,
        };
        const skip = (0 -% @intFromPtr(bytes.ptr)) & (alignment - 1);
        if (skip != 0) posix.munmap(bytes[0..skip]);
        if (skip + size < length) posix.munmap(@alignCast(bytes[skip + size ..]));
        return .{ .bytes = @alignCast(bytes[skip..][0..size]) };
    }

    /// Code, constants, then data; code written through the writable mapping reaches the
    /// instruction stream only after a flush where the processor's caches don't keep them
    /// coherent (arm64), done before the code becomes executable.
    pub fn publish(m: Mapping, regions: memory.Regions) Error!void {
        const code = regions.get(.code);
        if (builtin.cpu.arch == .aarch64) if (code.size != 0) {
            const start = @intFromPtr(m.bytes.ptr) + code.offset;
            @import("../../native/arm64/relocate.zig").syncInstructions(start, start + code.size);
        };
        for (std.enums.values(image.Permissions)) |perm| {
            if (perm == .writable) continue;
            const r = regions.get(perm);
            if (r.size == 0) continue;
            if (linux.errno(linux.mprotect(m.bytes.ptr + r.offset, r.size, .{ .READ = true, .EXEC = perm == .code })) != .SUCCESS)
                return error.Unsupported;
        }
    }

    pub fn close(m: Mapping) void {
        posix.munmap(m.bytes);
    }
};

pub const Publication = memory.Published(Mapping);

const temp = @import("../temp.zig");
const ExitStatus = @import("../../native/machine.zig").ExitStatus;
const launch = @import("../launch.zig");

const Capture = struct {
    fn memfd(name: [*:0]const u8, flags: u32) !posix.fd_t {
        const fd = try posix.memfd_createZ(name, linux.MFD.CLOEXEC | flags);
        if (fd > posix.STDERR_FILENO) return fd;
        defer _ = linux.close(fd);
        const copy = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, posix.STDERR_FILENO + 1);
        if (linux.errno(copy) != .SUCCESS) return error.NativeCapture;
        return @intCast(copy);
    }
};

const wire = @import("../../native/wire.zig");
const helper = @import("helper.zig");
const lifeline = @import("../lifeline.zig");

pub fn launchTest(a: std.mem.Allocator, io: std.Io, input: image.Image, mode: @import("../../precompiled.zig").Runtime, checked_heap: bool, test_case: wire.Test, timeout: ?u32, runtime_file: ?std.Io.File, started: *posix.pid_t) !std.process.RunResult {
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
    }, &capture, timeout, runtime_file, started);
    try temp.checkInterrupted();
    return .{ .term = term, .stdout = capture.stdout, .stderr = capture.stderr };
}

pub fn launchProgram(a: std.mem.Allocator, io: std.Io, input: image.Image, entry: wire.Program, mode: @import("../../precompiled.zig").Runtime, checked_heap: bool) !std.process.Child.Term {
    return launchExec(a, io, .{ .image = input, .mode = mode, .checked_heap = checked_heap, .entry = .{ .program = entry } }, null, null, null, null);
}

// glibc's <spawn.h> ABI, used only on the hosted GNU/Linux target. No
// post-fork code from kova runs in the child. File actions change only
// the child's descriptors; they never clear CLOEXEC in the compiler.
const FileActions = extern struct {
    allocated: c_int,
    used: c_int,
    actions: ?*anyopaque,
    pad: [16]c_int,
};
extern "c" fn posix_spawn_file_actions_init(*FileActions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(*FileActions) c_int;
extern "c" fn posix_spawn_file_actions_addopen(*FileActions, posix.fd_t, [*:0]const u8, linux.O, linux.mode_t) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(*FileActions, posix.fd_t, posix.fd_t) c_int;
extern "c" fn posix_spawn(*posix.pid_t, [*:0]const u8, *const FileActions, ?*const anyopaque, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8) c_int;

fn dup(actions: *FileActions, fd: posix.fd_t, to: posix.fd_t) !void {
    // Even dup2(fd, fd) here clears FD_CLOEXEC (POSIX spawn file action).
    if (posix_spawn_file_actions_adddup2(actions, fd, to) != 0) return error.NativeSpawn;
}

const TestCapture = struct {
    stdout: []u8 = &.{},
    stderr: []u8 = &.{},

    const drain = helper.drain;

    fn pipe() ![2]posix.fd_t {
        var fds: [2]posix.fd_t = undefined;
        // The launcher reserves stdio slots before starting any workers.
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.NativeCapture;
        return fds;
    }
};

fn launchExec(a: std.mem.Allocator, io: std.Io, req: wire.Request, capture: ?*TestCapture, timeout: ?u32, runtime_file: ?std.Io.File, started: ?*posix.pid_t) !std.process.Child.Term {
    try temp.checkInterrupted();
    const stdout = if (capture != null) try TestCapture.pipe() else null;
    defer if (stdout) |fds| {
        _ = linux.close(fds[0]);
    };
    const stderr = if (capture != null) TestCapture.pipe() catch |e| {
        _ = linux.close(stdout.?[1]);
        return e;
    } else null;
    defer if (stderr) |fds| {
        _ = linux.close(fds[0]);
    };
    if (timeout != null) try temp.adoptCaseChildren();
    const helper_process = spawn: {
        // Close both parent writers as soon as spawn returns, before draining.
        defer if (stdout) |fds| {
            _ = linux.close(fds[1]);
        };
        defer if (stderr) |fds| {
            _ = linux.close(fds[1]);
        };
        break :spawn try spawnHelper(a, io, req, if (capture != null) .{ stdout.?[1], stderr.?[1] } else null, runtime_file, &.{});
    };
    defer _ = linux.close(helper_process.report);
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
    var slot = temp.track(&child, false);
    defer temp.untrack(slot);
    var watch = try temp.TestWatch.start(io, pid, timeout);
    errdefer if (watch) |*w| w.abort(io, &child);
    if (capture) |c| try c.drain(a, io, stdout.?[0], stderr.?[0]);
    const term = if (watch) |*w| try w.wait(io, &child, &slot) else try child.wait(io);
    // Do not turn a signal during startup into an exit code; it may have
    // been delivered to the helper by the terminal or the parent.
    if (term == .exited) try checkSetup(helper_process.report);
    return term;
}

/// A helper started: its process, and the file of its setup byte (`helper.Setup`), which the
/// caller closes.
pub const Spawned = struct { pid: posix.pid_t, report: posix.fd_t };

/// Starts a `kova` helper sent `req`. `streams`: the write ends of its standard output and
/// error, null to inherit them (a program's); `keep`: descriptors it gets besides, at the same
/// numbers, as a forked run's sockets (`test_fork.zig`).
pub fn spawnHelper(a: std.mem.Allocator, io: std.Io, req: wire.Request, streams: ?[2]posix.fd_t, runtime_file: ?std.Io.File, keep: []const posix.fd_t) !Spawned {
    const fd = try Capture.memfd("kova-image", linux.MFD.ALLOW_SEALING);
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    var writer: std.Io.File.Writer = .initStreaming(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io, &buf);
    try wire.write(&writer.interface, req);
    try writer.interface.flush();
    const size = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(size) != .SUCCESS) return error.NativeImageSeal;
    if (size > wire.max_size) return error.NativeImageTooLarge;
    if (linux.errno(linux.fcntl(fd, linux.F.ADD_SEALS, helper.seals)) != .SUCCESS) return error.NativeImageSeal;

    // A readiness byte distinguishes every program exit from a setup exit,
    // even if the helper exits before Zig code can report a specific error.
    const report = try Capture.memfd("kova-helper-status", linux.MFD.ALLOW_SEALING);
    errdefer _ = linux.close(report);
    if (linux.errno(linux.ftruncate(report, 1)) != .SUCCESS or
        linux.errno(linux.fcntl(report, linux.F.ADD_SEALS, helper.report_seals)) != .SUCCESS) return error.NativeImageSeal;
    var actions: FileActions = undefined;
    if (posix_spawn_file_actions_init(&actions) != 0) return error.NativeSpawn;
    defer _ = posix_spawn_file_actions_destroy(&actions);
    try dup(&actions, fd, fd);
    try dup(&actions, report, report);
    if (runtime_file) |file| try dup(&actions, file.handle, file.handle);
    for (keep) |k| try dup(&actions, k, k);
    if (streams) |pipes| {
        if (posix_spawn_file_actions_addopen(&actions, posix.STDIN_FILENO, "/dev/null", .{ .ACCMODE = .RDWR }, 0) != 0) return error.NativeSpawn;
        try dup(&actions, pipes[0], posix.STDOUT_FILENO);
        try dup(&actions, pipes[1], posix.STDERR_FILENO);
    }
    var fd_text: [16]u8 = undefined;
    var report_text: [16]u8 = undefined;
    var runtime_text: [16]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{
        helper.argv0,
        helper.flag,
        launch.snapshot().ptr,
        (std.fmt.bufPrintSentinel(&fd_text, "{d}", .{fd}, 0) catch unreachable).ptr,
        (std.fmt.bufPrintSentinel(&report_text, "{d}", .{report}, 0) catch unreachable).ptr,
        if (runtime_file) |file| (std.fmt.bufPrintSentinel(&runtime_text, "{d}", .{file.handle}, 0) catch unreachable).ptr else null,
    };
    // Match the C launch: the original environment, minus Zig's own progress fd.
    const env = if (std.c.getenv("ZIG_PROGRESS") != null) env: {
        const parent: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
        break :env try parent.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    } else null;
    defer if (env) |block| block.deinit(a);
    try temp.checkInterrupted();
    var pid: posix.pid_t = undefined;
    if (posix_spawn(&pid, launch.self(), &actions, null, &argv, if (env) |block| block.slice.ptr else std.c.environ) != 0)
        return error.NativeSpawn;
    return .{ .pid = pid, .report = report };
}

pub fn checkSetup(report: posix.fd_t) !void {
    var byte: [1]u8 = undefined;
    while (true) {
        const n = linux.pread(report, &byte, 1, 0);
        switch (linux.errno(n)) {
            .SUCCESS => if (n != 1) return error.NativeHelperSetup else break,
            .INTR => continue,
            else => return error.NativeHelperSetup,
        }
    }
    return helper.setupResult(byte[0]);
}
