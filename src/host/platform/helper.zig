//! Early entry point after exec. The compiler's Io and CLI never start here.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const launch = @import("../launch.zig");
const wire = @import("../../native/wire.zig");
const hosted = @import("../hosted.zig");
const lifeline = @import("../lifeline.zig");
const Runtime = @import("runtime.zig");
const test_fork = @import("test_fork.zig");
const Mode = @import("../../precompiled.zig").Runtime;

pub const flag = "--internal-native-helper";
pub const argv0 = "kova:exec-helper";
pub const seals = linux.F.SEAL_WRITE | linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL;
pub const report_seals = linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL;
pub const Setup = enum(u8) { pending, ready, invalid, runtime_missing, unsupported, oom, failed };
/// The report's size: the setup byte; on macOS also, at 8, the address the image was loaded
/// at, which a crash note names the image's code by (`crash_note.zig`).
pub const report_size = if (builtin.os.tag == .macos) 16 else 1;

/// The launcher's view of the helper's setup byte, read after an exit.
pub fn setupResult(byte: u8) error{ NativeHelperSetup, NativeWire, NativeRuntimeMissing, Unsupported, OutOfMemory }!void {
    const setup = std.enums.fromInt(Setup, byte) orelse return error.NativeHelperSetup;
    return switch (setup) {
        .ready => {},
        .invalid => error.NativeWire,
        .runtime_missing => error.NativeRuntimeMissing,
        .unsupported => error.Unsupported,
        .oom => error.OutOfMemory,
        .pending, .failed => error.NativeHelperSetup,
    };
}

/// Reads a test's standard output and error, from the launcher's ends of two pipes, to
/// their ends, into `c.stdout` and `c.stderr`.
pub fn drain(c: anytype, a: std.mem.Allocator, io: std.Io, out: posix.fd_t, err: posix.fd_t) !void {
    var storage: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(a, io, storage.toStreams(), &.{ pipeFile(out), pipeFile(err) });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |e| switch (e) {
        error.EndOfStream => {},
        else => return e,
    }
    try reader.checkAnyError();
    c.stdout = try reader.toOwnedSlice(0);
    c.stderr = try reader.toOwnedSlice(1);
}

fn pipeFile(fd: posix.fd_t) std.Io.File {
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// What differs by OS: Linux's image and report are sealed memory files; macOS's,
/// unlinked files only the parent and the helper hold, which have no seals.
const os = if (builtin.os.tag == .linux) struct {
    const disabled_stack_size = 0;

    fn exit(status: u8) noreturn {
        linux.exit_group(status);
    }

    fn sealed(fd: posix.fd_t, want: usize) bool {
        const flags = linux.fcntl(fd, linux.F.GET_SEALS, 0);
        return linux.errno(flags) == .SUCCESS and flags & want == want;
    }

    fn validReport(fd: posix.fd_t) bool {
        return linux.fcntl(fd, linux.F.GET_SEALS, 0) == report_seals and linux.lseek(fd, 0, linux.SEEK.END) == 1;
    }

    fn imageSize(fd: posix.fd_t) ?usize {
        if (!sealed(fd, seals)) return null;
        const size = linux.lseek(fd, 0, linux.SEEK.END);
        return if (linux.errno(size) != .SUCCESS) null else size;
    }

    fn close(fd: posix.fd_t) void {
        _ = linux.close(fd);
    }

    fn exeDir(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        const n = linux.readlink("/proc/self/exe", buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == buf.len) return null;
        return std.fs.path.dirname(buf[0..n]);
    }

    fn pinnedPath(a: std.mem.Allocator, fd: posix.fd_t) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(a, "/proc/self/fd/{d}", .{fd}, 0);
    }

    fn chdir(path: [:0]const u8) ?linux.E {
        const err = linux.errno(linux.chdir(path));
        return if (err == .SUCCESS) null else err;
    }
} else struct {
    const c = std.c;
    /// macOS checks the size even of a stack it is told to disable: `MINSIGSTKSZ`.
    const disabled_stack_size = 32768;

    fn exit(status: u8) noreturn {
        c._exit(status);
    }

    fn validReport(fd: posix.fd_t) bool {
        return imageSize(fd) == report_size;
    }

    fn imageSize(fd: posix.fd_t) ?usize {
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.mode & c.S.IFMT != c.S.IFREG or st.size < 0) return null;
        return @intCast(st.size);
    }

    fn close(fd: posix.fd_t) void {
        _ = c.close(fd);
    }

    fn exeDir(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        var raw: [std.fs.max_path_bytes]u8 = undefined;
        var len: u32 = raw.len;
        if (c._NSGetExecutablePath(&raw, &len) != 0) return null;
        const path = c.realpath(@ptrCast(&raw), buf) orelse return null;
        return std.fs.path.dirname(std.mem.span(path));
    }

    fn pinnedPath(_: std.mem.Allocator, _: posix.fd_t) ![:0]const u8 {
        // A dynamic library is opened by its path on macOS: the parent passes none.
        return error.NativeWire;
    }

    fn chdir(path: [:0]const u8) ?c.E {
        if (c.chdir(path) == 0) return null;
        return c.errno(-1);
    }
};

pub fn main(args: []const [:0]const u8) noreturn {
    // The flag alone on an ordinary CLI invocation must not open or write
    // the caller's descriptors. No environment variable dispatches here.
    if ((args.len != 5 and args.len != 6) or !std.mem.eql(u8, args[0], argv0)) os.exit(125);
    const fd = parseFd(args[3]) orelse os.exit(125);
    const report_fd = parseFd(args[4]) orelse os.exit(125);
    const runtime_fd = if (args.len == 6) parseFd(args[5]) orelse os.exit(125) else null;
    if (runtime_fd == fd or runtime_fd == report_fd) os.exit(125);
    if (fd == report_fd or !os.validReport(report_fd)) os.exit(125);
    // Keep the setup channel writable after closing the fd.
    const mapped = posix.mmap(null, report_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, report_fd, 0) catch os.exit(125);
    os.close(report_fd);
    const report: *volatile u8 = &mapped[0];
    const loaded_at: ?*volatile u64 = if (report_size == 16) @ptrCast(@alignCast(&mapped[8])) else null;
    execute(fd, report, loaded_at, args[2], runtime_fd) catch |err| fail(report, err);
    unreachable;
}

fn fail(report: *volatile u8, err: anyerror) noreturn {
    const status: Setup = switch (err) {
        error.NativeWire => .invalid,
        error.NativeRuntimeMissing => .runtime_missing,
        error.Unsupported => .unsupported,
        error.OutOfMemory => .oom,
        else => .failed,
    };
    report.* = @backingInt(status);
    os.exit(125);
}

// One directory per command. Each test helper owns a file named by the qualified
// test entry, not by its arrival order, PID, or position in the shipped fragments.
noinline fn writeReceipt(a: std.mem.Allocator, dir: []const u8, req: wire.Request, data: []const u8) !void {
    // Hide the control from the loaded program and forked tests. This helper is
    // still single-threaded; compact the inherited pointers without retaining a
    // new dynamic import (and its loader startup cost) in the ordinary CLI.
    const env = std.mem.span(std.c.environ);
    var kept: usize = 0;
    for (env) |entry| {
        if (std.mem.startsWith(u8, std.mem.span(entry.?), hosted.placement_env ++ "=")) continue;
        env[kept] = entry;
        kept += 1;
    }
    env[kept] = null;
    if (!std.fs.path.isAbsolute(dir)) return;
    const file = switch (req.entry) {
        .program => "program.tsv",
        .tests => "test-server.tsv",
        .test_case => test_file: {
            const entry = req.image.entry;
            const name = switch (req.image.fragments[entry.fragment].symbols[entry.symbol].linkage) {
                .global, .exported => |d| d.name,
                else => return error.UnnamedTestEntry,
            };
            var hasher: std.Io.Writer.Hashing(std.crypto.hash.Blake3) = .init(&.{});
            try wire.putName(&hasher.writer, name);
            var digest: [16]u8 = undefined;
            hasher.hasher.final(&digest);
            break :test_file try std.fmt.allocPrint(a, "test-{x}.tsv", .{&digest});
        },
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, file }), .data = data });
}

fn parseFd(arg: []const u8) ?posix.fd_t {
    const fd = std.fmt.parseInt(posix.fd_t, arg, 10) catch return null;
    return if (fd > posix.STDERR_FILENO) fd else null;
}

fn execute(fd: posix.fd_t, report: *volatile u8, loaded_at: ?*volatile u64, spec: []const u8, runtime_fd: ?posix.fd_t) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Zig's startup still attaches its alternate stack. Let kova_start
    // install the program's stack exactly as it does in a written binary.
    posix.sigaltstack(&.{ .sp = undefined, .flags = std.c.SS.DISABLE, .size = os.disabled_stack_size }, null) catch return error.NativeHelperSetup;
    const bytes = try openImage(fd);
    defer posix.munmap(bytes);
    const req = try wire.read(a, bytes);
    // A pinned runtime is the one a reusable pass is keyed on: development, no checking heap.
    if (runtime_fd != null and (req.mode != .dev or req.checked_heap or switch (req.entry) {
        .test_case => |t| t.launch.capability == .real,
        .tests => false,
        .program => true,
    })) return error.NativeWire;
    switch (req.entry) {
        .test_case => |t| lifeline.hold(.{ .parent = @intCast(t.parent), .guard = t.guard }) catch return error.NativeHelperSetup,
        // Its servers and tests hold the guard's pipe too.
        .tests => |t| {
            if (req.checked_heap or !test_fork.enabled) return error.NativeWire;
            lifeline.holdOpen(.{ .parent = @intCast(t.parent), .guard = t.guard }) catch return error.NativeHelperSetup;
        },
        .program => {},
    }
    var rt = try openRuntime(a, req.mode, switch (req.entry) {
        .test_case => |t| t.launch.backend,
        .tests => |t| t.backend,
        .program => |p| p.backend,
    }, req.checked_heap, runtime_fd);
    // Restore the caller's launch state before user code; a forked run's helper keeps its
    // sockets and, on macOS, the guard's pipe.
    const restored = switch (req.entry) {
        .tests => |t| try launch.withKept(a, spec, try std.mem.concat(a, posix.fd_t, &.{ t.sockets, if (t.guard != -1) &.{t.guard} else &.{} })),
        else => spec,
    };
    try launch.restore(restored, null);
    const heap = if (req.checked_heap) try rt.startHeapCheck() else null;
    const roots = if (req.entry == .tests) req.entry.tests.roots else &.{};
    const destination = std.c.getenv(hosted.placement_env);
    var receipt: std.Io.Writer.Allocating = undefined;
    if (destination != null) receipt = .init(a);
    const published = try hosted.publish(a, .{ .target = hosted.native_target.?, .image = req.image }, rt.resolver(), roots, if (destination != null) &receipt.writer else null);
    if (destination) |dir| writeReceipt(a, std.mem.span(dir), req, receipt.written()) catch {};
    const addr = @intFromPtr(published.mapping.bytes.ptr) + published.entry_offset;
    if (loaded_at) |at| at.* = @intFromPtr(published.mapping.bytes.ptr);
    rt.registerTable(published.mapping.bytes[published.pc_table.offset..][0..published.pc_table.size]);
    switch (req.entry) {
        .test_case => |t| {
            const child = try rt.testChild(t.launch);
            report.* = @backingInt(Setup.ready);
            if (t.launch.capability == .real) {
                const cwd = t.launch.capability.real;
                if (os.chdir(cwd)) |err| std.process.fatal("could not enter the test's module directory `{s}`: {t}", .{ cwd, err });
            }
            const entered = child.enter(t.launch, addr);
            const status = child.status();
            std.c.exit(if (entered) status else 1);
        },
        .tests => |t| {
            const children = try test_fork.Children.of(rt);
            if (!test_fork.singleThreaded()) return error.NativeHelperSetup;
            // What the servers keep: each fork copies what they hold, so the image sent and
            // its decoded tables go, now that the code is loaded.
            const at = try std.heap.page_allocator.alloc(usize, roots.len);
            for (at, published.root_offsets) |*x, offset| x.* = @intFromPtr(published.mapping.bytes.ptr) + offset;
            var kept = t;
            kept.roots = &.{};
            kept.sockets = try std.heap.page_allocator.dupe(i32, t.sockets);
            report.* = @backingInt(Setup.ready);
            // No test may write it: the tests share nothing but their code and layout.
            const page: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(@volatileCast(report)));
            posix.munmap(page[0..report_size]);
            arena.deinit();
            posix.munmap(bytes);
            test_fork.serve(children, at, kept, spec);
        },
        .program => |p| {
            const child = try rt.child();
            const status = blk: {
                const args = try Runtime.programArgs(a, p.argv);
                defer a.free(args);
                report.* = @backingInt(Setup.ready);
                break :blk switch (p.status) {
                    .zero => zero: {
                        child.runProgram(void, addr, args);
                        break :zero 0;
                    },
                    .returned_u8 => child.runProgram(u8, addr, args),
                };
            };
            std.c.exit(if (heapClean(heap)) status else 1);
        },
    }
}

fn heapClean(heap: ?Runtime.HeapCheck) bool {
    const h = heap orelse return true;
    return h.end();
}

fn openImage(fd: posix.fd_t) ![]align(std.heap.page_size_min) u8 {
    defer os.close(fd);
    const size = os.imageSize(fd) orelse return error.NativeWire;
    if (size == 0 or size > wire.max_size) return error.NativeWire;
    return posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
}

fn openRuntime(a: std.mem.Allocator, mode: Mode, backend: @import("../../precompiled.zig").IoBackend, checked_heap: bool, pinned: ?posix.fd_t) !Runtime {
    defer if (pinned) |fd| os.close(fd);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const bin = os.exeDir(&buf) orelse return error.NativeRuntimeMissing;
    // A cacheable miss must execute the same runtime file the parent hashed.
    const path = if (pinned) |fd|
        try os.pinnedPath(a, fd)
    else
        try a.dupeSentinel(u8, try mode.path(a, bin, backend, @import("../target.zig").target.os, checked_heap), 0);
    var rt = try Runtime.openPath(path, mode);
    rt.std_support = .{ .a = a, .bin = try a.dupe(u8, bin) };
    return rt;
}
