//! Observe the real driver's file lookups on cold builds. A depfile reports only
//! winners, so it cannot tell us about a shadowing header or `__has_include`.
//! On x86-64 and arm64 Linux, ptrace follows the compiler's children; tracing is never on
//! the hit path. On other hosts, or if tracing is unavailable, compile without publishing
//! an object record. Another host can provide observations without changing the cache
//! validator or its format.
const std = @import("std");
const builtin = @import("builtin");
const wire = @import("../c_header_wire.zig");
const closure = @import("../c_include_closure.zig");
const temp = @import("temp.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const P = linux.PTRACE;
const Pid = std.posix.pid_t;

pub const virtual_cwd = "/proc/self/cwd";
pub const supported = builtin.os.tag == .linux and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
/// The architecture a traced system call must use: a call through another ABI (x86-64's
/// i386 and x32, arm64's 32-bit compat mode) has other numbers and is not observed.
/// `AUDIT_ARCH_X86_64` and `AUDIT_ARCH_AARCH64` of `<linux/audit.h>`.
const native_abi: u32 = if (builtin.cpu.arch == .x86_64) 0xc000003e else 0xc00000b7;
/// The legacy path calls (`open`, `stat`, `access`, `creat`, `getdents`) exist on x86-64 only;
/// arm64 has just their `*at` and `getdents64` forms.
const legacy_calls = builtin.cpu.arch == .x86_64;

/// Match the observed and plain invocations. Zig's spawn searches the parent PATH,
/// not the supplied map; GCC also needs an absolute argv[0] to find cc1 without PATH.
fn resolve(a: Allocator, io: Io, options: temp.RunOptions) !temp.RunOptions {
    if (builtin.os.tag != .linux) return options;
    const env = options.environ_map orelse return options;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = @import("../c_tools.zig").findProgram(io, env, options.argv[0], &buf) orelse return error.FileNotFound;
    var resolved = options;
    resolved.argv = try std.mem.concat(a, []const u8, &.{ &.{try a.dupe(u8, exe)}, options.argv[1..] });
    return resolved;
}

pub fn runPlain(a: Allocator, io: Io, options: temp.RunOptions) !std.process.RunResult {
    return temp.run(a, io, try resolve(a, io, options));
}

pub const Trace = struct {
    a: Allocator,
    io: Io,
    inputs: std.StringArrayHashMapUnmanaged(?closure.Source) = .empty,
    listings: std.StringHashMapUnmanaged(closure.Source) = .empty,
    writes: std.StringHashMapUnmanaged(void) = .empty,
    changed: std.StringHashMapUnmanaged(void) = .empty,
    valid: bool = false,
    absolute: std.StringHashMapUnmanaged(void) = .empty,
    path_bytes: usize = 0,

    pub fn run(t: *Trace, options: temp.RunOptions) !std.process.RunResult {
        const plain = try resolve(t.a, t.io, options);
        if (!supported) return temp.run(t.a, t.io, plain);
        var traced = plain;
        traced.observe = .{ .context = t, .wait = wait };
        return temp.run(t.a, t.io, traced) catch |err| switch (err) {
            error.ObserverUnavailable => temp.run(t.a, t.io, plain),
            else => |e| e,
        };
    }

    fn wait(ctx: *anyopaque, root: Pid) void {
        const t: *Trace = @ptrCast(@alignCast(ctx));
        // The parent will reap the driver; this thread waits only for tracees
        // (__WNOTHREAD), so simultaneous package compiles cannot steal a stop.
        var status: u32 = 0;
        if (!stopped(root)) return;
        const opts = P.O.TRACESYSGOOD | P.O.TRACEFORK | P.O.TRACEVFORK | P.O.TRACECLONE | P.O.TRACEEXEC | P.O.TRACEEXIT | P.O.EXITKILL;
        if (!ok(P.SEIZE, root, 0, opts)) {
            _ = linux.kill(root, .CONT);
            return;
        }
        // SEIZE reports the already stopped process as a PTRACE_EVENT_STOP.
        _ = linux.kill(root, .CONT);
        var tasks: std.AutoHashMapUnmanaged(Pid, ?Lookup) = .empty;
        defer tasks.deinit(t.a);
        t.valid = true;
        var execed = false;
        var root_detached = false;
        const only_tracees = 0x20000000; // __WNOTHREAD
        while (next(-1, only_tracees, &status)) |pid| {
            if (!linux.W.IFSTOPPED(status)) {
                _ = tasks.remove(pid);
                continue;
            }
            const sig = linux.W.EXITSTATUS(status);
            const event = status >> 16;
            if (event == P.EVENT.EXIT and pid == root) {
                root_detached = ok(P.DETACH, pid, 0, 0);
                if (tasks.count() > @intFromBool(tasks.contains(pid))) t.valid = false;
                // Leave the leader waitable by its parent, but keep servicing
                // tracees: a stopped sibling can still hold the driver's pipes open.
                continue;
            }
            if (event == P.EVENT.EXEC and pid == root) execed = true;
            if (sig == 0x85 and execed and t.valid) t.syscall(&tasks, pid) catch {
                t.valid = false;
            };
            if (!ok(P.SYSCALL, pid, 0, if (event != 0 or sig == 0x85) 0 else sig)) t.valid = false;
        }
        t.valid = t.valid and root_detached;
    }

    fn syscall(t: *Trace, tasks: *std.AutoHashMapUnmanaged(Pid, ?Lookup), pid: Pid) !void {
        var info: SyscallInfo = undefined;
        if (!ok(P.GET_SYSCALL_INFO, pid, @sizeOf(SyscallInfo), @intFromPtr(&info)) or info.arch != native_abi) return error.Unobserved;
        const slot = try tasks.getOrPut(t.a, pid);
        if (!slot.found_existing) slot.value_ptr.* = null;
        switch (info.op) {
            1 => slot.value_ptr.* = try t.enter(pid, info.data.entry),
            2 => if (slot.value_ptr.*) |lookup| {
                slot.value_ptr.* = null;
                try t.leave(pid, lookup, info.data.exit.result);
            },
            else => return error.Unobserved,
        }
    }

    pub fn finish(t: *Trace, root: []const u8, primary: ?[]const u8, outputs: []const []const u8) ![]closure.Observation {
        if (!t.valid) return error.Unobserved;
        var out: std.ArrayList(closure.Observation) = .empty;
        observed: for (t.inputs.keys(), t.inputs.values()) |path, source| {
            // The compiler may stat its output, then rename a temporary onto
            // that name. These names are owned by this build, not searched inputs.
            for (outputs) |output| if (std.mem.eql(u8, path, output)) continue :observed;
            if (t.writes.contains(path)) continue;
            if (t.changed.contains(path)) return error.Unobserved;
            if (primary) |p| {
                if (std.mem.eql(u8, path, p)) continue;
                // Kova owns the generated source's fresh cwd. Its directory
                // identity is not an input; individual lookups in it still are.
                if (source) |present| if (present.stamp.kind == .directory) {
                    if (std.mem.eql(u8, path, root)) continue;
                    const relative = wire.Path.from(root, path);
                    if (relative.local and std.mem.eql(u8, relative.name, ".")) continue;
                };
            }
            const relative: wire.Path = if (std.mem.eql(u8, root, path)) .{ .local = true, .name = "." } else .from(root, path);
            try out.append(t.a, .{ .path = relative, .source = source, .fixed_path = !std.mem.eql(u8, root, path) and t.absolute.contains(path) });
        }
        var dirs = t.listings.iterator();
        while (dirs.next()) |entry| try out.append(t.a, .{
            .path = wire.Path.from(root, entry.key_ptr.*),
            .source = entry.value_ptr.*,
            .directory_listing = true,
        });
        if (out.items.len == 0 or out.items.len > closure.max_inputs or !try closure.validate(t.io, t.a, root, out.items, false)) return error.Unobserved;
        return out.items;
    }

    fn enter(t: *Trace, pid: Pid, entry: SyscallInfo.Entry) !?Lookup {
        // A number this table doesn't name (x86-64's x32 calls, a call newer than it)
        // may read a file.
        const nr = std.enums.fromInt(linux.SYS, entry.nr) orelse return error.Unobserved;
        const args = entry.args;
        if (nr == .getdents64 or (legacy_calls and nr == .getdents)) {
            try t.listDirectory(pid, args[0]);
            return null;
        }
        const is_at, const kind: Lookup.Kind, const flags: u64 = switch (nr) {
            .openat => .{ true, .open, args[2] },
            .newfstatat, .faccessat, .faccessat2, .statx => .{ true, .lookup, 0 },
            .execve => .{ false, .exec, 0 },
            // Reading through an unobserved filesystem interface cannot publish.
            .openat2, .execveat, .open_by_handle_at, .io_uring_setup, .chroot, .pivot_root, .setns, .unshare => return error.Unobserved,
            else => if (legacy_calls) switch (nr) {
                .open => .{ false, .open, args[1] },
                .creat => .{ false, .write, 0 },
                .stat, .access => .{ false, .lookup, 0 },
                else => return null,
            } else return null,
        };
        var bytes: [Io.Dir.max_path_bytes]u8 = undefined;
        const address = args[@intFromBool(is_at)];
        const n = linux.process_vm_readv(pid, &.{.{ .base = &bytes, .len = bytes.len }}, &.{.{ .base = @ptrFromInt(address), .len = bytes.len }}, 0);
        if (linux.errno(n) != .SUCCESS) return error.Unobserved;
        const name = std.mem.sliceTo(bytes[0..n], 0);
        if (name.len == n) return error.Unobserved;
        // AT_EMPTY_PATH is a query on an already opened file.
        if (name.len == 0) return null;
        const cwd: i32 = if (is_at) @bitCast(@as(u32, @truncate(args[0]))) else linux.AT.FDCWD;
        // Procfs magic links are relative to the process, not the working
        // directory. Clang uses its exe to locate its resource directory, and
        // enumerates its own fds for housekeeping (not an include lookup).
        const path = if (std.mem.eql(u8, name, "/proc/self/exe")) blk: {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            break :blk try t.a.dupe(u8, try procLink(pid, "exe", &buf));
        } else if (wire.Path.isWithin(virtual_cwd, name)) blk: {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            break :blk try std.mem.concat(t.a, u8, &.{ try procLink(pid, "cwd", &buf), name[virtual_cwd.len..] });
        } else if (std.mem.eql(u8, name, "/proc/self/fd"))
            return null
        else if (std.mem.startsWith(u8, name, "/proc/"))
            return error.Unobserved
        else if (std.fs.path.isAbsolute(name))
            try t.a.dupe(u8, name)
        else blk: {
            var fd_buf: [32]u8 = undefined;
            const link = if (cwd == linux.AT.FDCWD) "cwd" else try std.fmt.bufPrint(&fd_buf, "fd/{d}", .{cwd});
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const base = try procLink(pid, link, &buf);
            // Do not resolve `..` lexically: it can follow a symlink.
            break :blk try std.mem.concat(t.a, u8, &.{ base, "/", name });
        };
        // Cap transient memory as well as the number of distinct observations.
        t.path_bytes += path.len;
        if (t.path_bytes > 8 * 1024 * 1024) return error.Unobserved;
        if (std.fs.path.isAbsolute(name) and !wire.Path.isWithin(virtual_cwd, name)) try t.absolute.put(t.a, path, {});
        const mode: Lookup.Kind = if (kind == .open and flags & 0x43 != 0) .write else kind;
        if (mode == .write) try t.writes.put(t.a, path, {});
        return .{ .path = path, .kind = mode };
    }

    // Clang enumerates GCC version directories. Statting the chosen version
    // alone won't notice a newer sibling that is installed later.
    fn listDirectory(t: *Trace, pid: Pid, fd: u64) !void {
        var desc: [40]u8 = undefined;
        const field = try std.fmt.bufPrint(&desc, "fd/{d}", .{fd});
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = try procLink(pid, field, &buf);
        var proc_fd: [40]u8 = undefined;
        if (std.mem.eql(u8, path, try std.fmt.bufPrint(&proc_fd, "/proc/{d}/fd", .{pid}))) return;
        if (std.mem.startsWith(u8, path, "/proc/") or t.listings.count() >= closure.max_inputs) return error.Unobserved;
        const st = try Io.Dir.cwd().statFile(t.io, path, .{});
        if (st.kind != .directory) return error.Unobserved;
        const stamp = closure.Stamp.full(st);
        if (t.listings.get(path)) |before| {
            if (!std.meta.eql(before.stamp, stamp)) return error.Unobserved;
        } else try t.listings.put(t.a, try t.a.dupe(u8, path), .{ .stamp = stamp });
    }

    fn leave(t: *Trace, pid: Pid, lookup: Lookup, result: i64) !void {
        const path = lookup.path;
        if (lookup.kind == .write or t.writes.contains(path)) return;
        const source: ?closure.Source = if (result >= 0) blk: {
            var buf: [80]u8 = undefined;
            const opened = if (lookup.kind == .open) try std.fmt.bufPrint(&buf, "/proc/{d}/fd/{d}", .{ pid, result }) else path;
            const st = try Io.Dir.cwd().statFile(t.io, opened, .{});
            // The driver opens /dev/null and similar compiler infrastructure.
            if (st.kind != .file and st.kind != .directory and !std.mem.eql(u8, path, "/dev/null")) return error.Unobserved;
            break :blk .{ .stamp = closure.Stamp.observed(st) };
        } else switch (-result) {
            @backingInt(linux.E.NOENT) => null,
            // Invalid probes (e.g. a directory where a file is wanted) are safe only
            // if their result can be replayed by the same stat-based validator.
            else => return error.Unobserved,
        };
        if (t.inputs.count() >= closure.max_inputs) return error.Unobserved;
        const slot = try t.inputs.getOrPut(t.a, path);
        if (slot.found_existing and !std.meta.eql(slot.value_ptr.*, source)) {
            // A temporary is often checked for existence and then created.
            // Only defer mismatches until we know whether it is an output.
            try t.changed.put(t.a, path, {});
        }
        slot.value_ptr.* = source;
    }
};

const Lookup = struct {
    path: []const u8,
    kind: Kind,
    const Kind = enum { open, lookup, exec, write };
};

const SyscallInfo = extern struct {
    op: u8,
    arch: u32,
    ip: u64,
    sp: u64,
    data: extern union {
        entry: Entry,
        exit: extern struct { result: i64, is_error: u8 },
    },
    const Entry = extern struct { nr: u64, args: [6]u64 };
};

fn procLink(pid: Pid, field: []const u8, buf: []u8) ![]const u8 {
    var link: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(link[0 .. link.len - 1], "/proc/{d}/{s}", .{ pid, field });
    link[name.len] = 0;
    const len = linux.readlink(link[0..name.len :0], buf.ptr, buf.len);
    if (linux.errno(len) != .SUCCESS or len == buf.len or !std.fs.path.isAbsolute(buf[0..len])) return error.Unobserved;
    return buf[0..len];
}

fn stopped(pid: Pid) bool {
    var info: linux.siginfo_t = undefined;
    while (true) switch (linux.errno(linux.waitid(.PID, pid, &info, linux.W.STOPPED | linux.W.EXITED | linux.W.NOWAIT, null))) {
        .SUCCESS => return info.code == @backingInt(linux.CLD.STOPPED),
        .INTR => continue,
        else => return false,
    };
}

fn next(pid: Pid, flags: u32, status: *u32) ?Pid {
    while (true) {
        const n = linux.waitpid(pid, @ptrCast(status), flags);
        switch (linux.errno(n)) {
            .SUCCESS => return @intCast(n),
            .INTR => continue,
            else => return null,
        }
    }
}

fn ok(req: u32, pid: Pid, addr: usize, data: usize) bool {
    return linux.errno(linux.ptrace(req, pid, addr, data, 0)) == .SUCCESS;
}

test "C include trace drains a worker after its leader exits" {
    if (!supported) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var lifetime = std.heap.ArenaAllocator.init(testing.allocator);
    defer lifetime.deinit();
    const a = lifetime.allocator();
    var env: std.process.Environ.Map = .init(a);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cc = @import("../c_tools.zig").findProgram(io, &env, "cc", &buf) orelse return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try std.fs.path.join(a, &.{ root, "driver" });
    try tmp.dir.writeFile(io, .{ .sub_path = "driver.c", .data =
        \\#include <pthread.h>
        \\#include <signal.h>
        \\#include <unistd.h>
        \\static pthread_t leader;
        \\static void *worker(void *unused) {
        \\    _exit(pthread_join(leader, 0) == 0 ? 42 : 1);
        \\}
        \\int main(void) {
        \\    pthread_t thread;
        \\    raise(SIGSTOP);
        \\    leader = pthread_self();
        \\    if (pthread_create(&thread, 0, worker, 0)) return 2;
        \\    pthread_exit(0);
        \\}
    });
    const build = try temp.run(a, io, .{ .argv = &.{ cc, "-pthread", "driver.c", "-o", exe }, .cwd = .{ .dir = tmp.dir } });
    try testing.expectEqualStrings("", build.stderr);
    try testing.expect(build.term.success());
    var trace: Trace = .{ .a = a, .io = io };
    var child = try std.process.spawn(io, .{ .argv = &.{exe} });
    defer child.kill(io);
    // A dedicated observer makes regressions fail rather than hang the test:
    // EXITKILL ends any tracee that wait leaves stopped when this thread exits.
    const observer = try std.Thread.spawn(.{}, Trace.wait, .{ &trace, child.id.? });
    observer.join();
    try testing.expectEqual(std.process.Child.Term{ .exited = 42 }, try child.wait(io));
}

test "an enumerated compiler search directory invalidates the include closure" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var lifetime: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer lifetime.deinit();
    const a = lifetime.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cc = @import("../c_tools.zig").findProgram(io, &env, "cc", &buf) orelse return error.SkipZigTest;
    try tmp.dir.createDirPath(io, "choices/1");
    try tmp.dir.writeFile(io, .{ .sub_path = "choices/1/choice.h", .data = "#define VALUE 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "source.c", .data = "#include <choice.h>\nint value(void) { return VALUE; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "driver.sh", .data = "cc=$1; shift\nfor d in choices/*; do last=$d; done\nexec \"$cc\" -I\"$last\" \"$@\"\n" });
    var trace: Trace = .{ .a = a, .io = io };
    const result = try trace.run(.{ .argv = &.{ "/bin/sh", "driver.sh", cc, "-c", "source.c", "-o", "object.o" }, .cwd = .{ .dir = tmp.dir }, .environ_map = &env });
    try std.testing.expect(result.term.success());
    const observations = try trace.finish(root, null, &.{});
    try std.testing.expectEqual(closure.Check.held, try closure.validateObject(io, a, root, observations, false));
    try tmp.dir.createDirPath(io, "choices/2");
    try std.testing.expectEqual(closure.Check.stale, try closure.validateObject(io, a, root, observations, false));
}
