//! A run's in-memory tests, each forked from one helper that loaded and bound their code
//! once (src/design/build.md, "In memory"), so a test costs a `fork`, not an exec, a dynamic
//! load and a bind of its own. Each test is still a process of its own, with memory of its own;
//! the tests one server forks share its address layout.
//!
//! What starts what: `kova` starts the helper (`Servers.start`) as it starts an in-memory
//! test's, sent the run's code and the tests' roots (`wire.Tests`). The helper loads and binds
//! the code, single-threaded, and never calls the runtime's start, a test or anything else
//! of the image, then forks one server per worker of the run and waits for them (`serve`). A
//! server takes one test at a time from its worker's socket (`wire.ForkedTest`, the test's
//! standard output and error passed with it), forks the test from itself, answers its pid,
//! waits for it and answers how it ended and its setup byte. Each process holds a lifeline to
//! the one that started it (kova → helper → server → test, `lifeline.zig`), held again after
//! each fork, so every one dies with `kova`, even one killed by SIGKILL. `kova` ends the
//! helper when the run ends; its servers die with it.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const wire = @import("../../native/wire.zig");
const image = @import("../../native/image.zig");
const lifeline = @import("../lifeline.zig");
const launch = @import("../launch.zig");
const temp = @import("../temp.zig");
const crash_note = @import("../crash_note.zig");
const helper = @import("helper.zig");
const Runtime = @import("runtime.zig");
const macos = builtin.os.tag == .macos;
const platform = if (macos) @import("darwin.zig") else @import("linux.zig");

/// Whether this host forks a run's tests from one loaded helper. Not yet on macOS, where
/// what a forked child may run from a `MAP_JIT` region has not been checked on a Mac: there
/// each test is a helper of its own.
pub const enabled = builtin.os.tag == .linux;

/// A server's first answer to a test: the test's pid, or 0 when none was forked and `Ended`
/// follows at once.
const Started = extern struct { pid: i32 };
/// Its second: the test's wait status, and its setup byte (`helper.Setup`).
const Ended = extern struct { status: u32, setup: u8, unused: [3]u8 = @splat(0) };

/// What a request's descriptors take in a control message: two, the test's standard output
/// and error (`CMSG_LEN`, `CMSG_SPACE`).
const cmsg_align = if (macos) 4 else @sizeOf(usize);
const cmsg_head = std.mem.alignForward(usize, @sizeOf(c.cmsghdr), cmsg_align);
const rights_len = cmsg_head + 2 * @sizeOf(c_int);
const rights_space = std.mem.alignForward(usize, rights_len, cmsg_align);

fn closeFd(fd: posix.fd_t) void {
    _ = c.close(fd);
}

fn exit(status: u8) noreturn {
    c._exit(status);
}

// ---- the helper's side ----

/// The test entry points of the runtime the helper loaded, found before it reports ready.
pub const Children = struct {
    plain: Runtime.TestChild,
    simulated: Runtime.TestChild,

    pub fn of(rt: Runtime) !Children {
        return .{
            .plain = try rt.testChild(.{ .note = null, .seed = 0 }),
            .simulated = try rt.testChild(.{ .note = null, .seed = 0, .capability = .{ .simulated = .{ .testdata = "" } } }),
        };
    }
};

/// Whether this process has one thread, as it must to fork a test whose memory holds no
/// other thread's half-done work, a lock held among it: false where a library the loader was
/// told to add (`LD_PRELOAD`) or an initialiser started one, and each test is then a helper of
/// its own.
pub fn singleThreaded() bool {
    if (macos) {
        // `pti_threadnum` of `struct proc_taskinfo` (`PROC_PIDTASKINFO`), at byte 84 of 96.
        var info: [96]u8 align(8) = undefined;
        if (proc_pidinfo(c.getpid(), 4, 0, &info, info.len) != info.len) return false;
        return std.mem.readInt(i32, info[84..88], .native) == 1;
    }
    // `num_threads`, the 20th field of `/proc/self/stat`, the 18th after the name's `)`.
    var buf: [1024]u8 = undefined;
    const fd = c.open("/proc/self/stat", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return false;
    defer closeFd(fd);
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    const text = buf[0..@intCast(n)];
    const after = (std.mem.lastIndexOfScalar(u8, text, ')') orelse return false) + 2;
    var fields = std.mem.tokenizeScalar(u8, text[@min(after, text.len)..], ' ');
    for (0..17) |_| _ = fields.next() orelse return false;
    return std.mem.eql(u8, fields.next() orelse return false, "1");
}

extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;

/// The helper once it has loaded the run's code and reported ready (`helper.execute`):
/// `roots`, the tests' addresses; `spec`, the launch state it restored. Forks a server per
/// socket and waits for them.
pub fn serve(children: Children, roots: []const usize, tests: wire.Tests, spec: []const u8) noreturn {
    // A server waits for its tests, and the helper for its servers, whatever SIGCHLD's
    // disposition the launch gave; a test gets the launch's back (`runTest`).
    posix.sigaction(.CHLD, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    const me = c.getpid();
    for (tests.sockets) |mine| {
        // A server not forked leaves its worker a closed socket, which fails its test.
        if (c.fork() != 0) continue;
        for (tests.sockets) |s| if (s != mine) closeFd(s);
        lifeline.holdOpen(.{ .parent = me, .guard = tests.guard }) catch exit(125);
        server(mine, children, roots, tests.guard, spec);
    }
    for (tests.sockets) |s| closeFd(s);
    if (macos) closeFd(tests.guard);
    while (c.waitpid(-1, null, 0) != -1 or c.errno(-1) == .INTR) {}
    exit(0);
}

/// What a server receives, cleared before each request so that no test's process holds the
/// bytes of a request before its own.
var received: struct {
    request: [4 + wire.max_forked_test]u8 align(8),
    control: [rights_space]u8 align(8),
} = undefined;

fn server(sock: posix.fd_t, children: Children, roots: []const usize, guard: posix.fd_t, spec: []const u8) noreturn {
    if (macos) {
        const on: c_int = 1;
        if (c.setsockopt(sock, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int)) != 0) exit(125);
    }
    const me = c.getpid();
    while (true) {
        received = std.mem.zeroes(@TypeOf(received));
        const request = receive(sock) orelse exit(0);
        const streams = request.streams;
        const t = wire.readForkedTest(request.bytes) catch null;
        if (t == null or t.?.root >= roots.len) {
            for (streams) |fd| closeFd(fd);
            answer(sock, .{ .pid = 0 }, .{ .status = 0, .setup = @backingInt(helper.Setup.invalid) });
            continue;
        }
        // The test's setup byte, set ready before its code runs: shared with it alone.
        const shared = c.mmap(null, std.heap.pageSize(), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        // Nor the error of a call this server made for an earlier one.
        std.c._errno().* = 0;
        const pid = if (shared == c.MAP_FAILED) -1 else c.fork();
        const setup: *volatile u8 = @ptrCast(shared);
        if (pid == 0) runTest(sock, streams, me, guard, children, roots[t.?.root], t.?.launch, setup, spec);
        for (streams) |fd| closeFd(fd);
        if (pid < 0) {
            if (shared != c.MAP_FAILED) _ = c.munmap(@alignCast(shared), std.heap.pageSize());
            answer(sock, .{ .pid = 0 }, .{ .status = 0, .setup = @backingInt(helper.Setup.failed) });
            continue;
        }
        send(sock, std.mem.asBytes(&Started{ .pid = pid }));
        var status: c_int = 0;
        while (c.waitpid(pid, &status, 0) == -1) {
            if (c.errno(-1) != .INTR) exit(124);
        }
        const ended: Ended = .{ .status = @bitCast(status), .setup = setup.* };
        _ = c.munmap(@alignCast(shared), std.heap.pageSize());
        send(sock, std.mem.asBytes(&ended));
    }
}

fn answer(sock: posix.fd_t, started: Started, ended: Ended) void {
    send(sock, std.mem.asBytes(&started));
    send(sock, std.mem.asBytes(&ended));
}

/// Sends `bytes` whole; a worker gone ends the server.
fn send(sock: posix.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = c.send(sock, rest.ptr, rest.len, if (macos) 0 else c.MSG.NOSIGNAL);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            exit(0);
        }
        rest = rest[@intCast(n)..];
    }
}

/// The next request: its bytes and the two descriptors that came with them; null when the
/// worker's end is closed or breaks the protocol.
fn receive(sock: posix.fd_t) ?struct { bytes: []const u8, streams: [2]posix.fd_t } {
    var iov = [_]posix.iovec{.{ .base = &received.request, .len = received.request.len }};
    var msg: c.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &received.control, .controllen = received.control.len, .flags = 0 };
    const n = while (true) {
        const got = c.recvmsg(sock, &msg, if (macos) 0 else c.MSG.CMSG_CLOEXEC);
        if (got < 0 and c.errno(got) == .INTR) continue;
        break got;
    };
    if (n <= 0) return null;
    const head: *const c.cmsghdr = @ptrCast(&received.control);
    if (msg.controllen < rights_len or msg.flags & c.MSG.CTRUNC != 0 or head.level != c.SOL.SOCKET or head.type != c.SCM.RIGHTS or head.len != rights_len) return null;
    const streams = std.mem.bytesToValue([2]c_int, received.control[cmsg_head..][0..8]);
    // The rest of the message, if a read stopped short of it: its length comes first.
    var got: usize = @intCast(n);
    while (got < 4 or got < 4 + std.mem.readInt(u32, received.request[0..4], .little)) {
        if (got >= 4 and std.mem.readInt(u32, received.request[0..4], .little) > wire.max_forked_test) return null;
        const more = c.read(sock, received.request[got..].ptr, received.request.len - got);
        if (more < 0 and c.errno(more) == .INTR) continue;
        if (more <= 0) return null;
        got += @intCast(more);
    }
    const len = std.mem.readInt(u32, received.request[0..4], .little);
    if (got != 4 + len) return null;
    return .{ .bytes = received.request[4..][0..len], .streams = streams };
}

/// The test's process, forked from its server: what an in-memory test's helper does once it
/// has loaded its code (`helper.execute`).
fn runTest(sock: posix.fd_t, streams: [2]posix.fd_t, server_pid: posix.pid_t, guard: posix.fd_t, children: Children, addr: usize, t: wire.Test, setup: *volatile u8, spec: []const u8) noreturn {
    if (c.dup2(streams[0], posix.STDOUT_FILENO) < 0 or c.dup2(streams[1], posix.STDERR_FILENO) < 0) exit(125);
    for (streams) |fd| closeFd(fd);
    closeFd(sock);
    lifeline.hold(.{ .parent = server_pid, .guard = guard }) catch exit(125);
    launch.restoreSignals(spec) catch exit(125);
    // A forked child runs code of a `MAP_JIT` region only in execute mode, which it may not
    // inherit as the thread that loaded the code left it.
    if (macos) pthread_jit_write_protect_np(1);
    const child = if (t.capability == .simulated) children.simulated else children.plain;
    setup.* = @backingInt(helper.Setup.ready);
    if (t.capability == .real) {
        const cwd = t.capability.real;
        if (c.chdir(cwd) != 0) std.process.fatal("could not enter the test's module directory `{s}`: {t}", .{ cwd, c.errno(-1) });
    }
    const entered = child.enter(t, addr);
    const status = child.status();
    std.c.exit(if (entered) status else 1);
}

extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;

// ---- kova's side ----

/// The helper of a run whose tests it forks, and a socket to a server of it per worker.
pub const Servers = struct {
    pid: posix.pid_t,
    /// Its setup byte, and on macOS the address it loaded the code at (`crash_note`).
    report: posix.fd_t,
    sockets: []posix.fd_t,
    slot: ?usize,
    /// Set once the helper is found to have ended before it was ready: each test from then
    /// on is a helper of its own, which reports what failed as it does.
    down: std.atomic.Value(bool) = .init(false),
    /// Set when a worker stops reading a server's answers to a test, which may still run.
    abandoned: std.atomic.Value(bool) = .init(false),
    /// What names the code of a test that crashes, on macOS.
    loaded: crash_note.Loaded,

    /// Starts the helper sent `input`, the run's code, and `roots`, its tests' functions in
    /// it, with a server for each of `workers`. From the thread that runs the whole run: the
    /// helper dies with that thread (`lifeline.zig`).
    pub fn start(a: std.mem.Allocator, io: std.Io, input: image.Image, roots: []const image.Ref, mode: @import("../../precompiled.zig").Runtime, backend: @import("../../precompiled.zig").IoBackend, workers: usize, runtime_file: ?std.Io.File) !*Servers {
        const line = try lifeline.ofThisProcess(io);
        const mine = try a.alloc(posix.fd_t, workers);
        const theirs = try a.alloc(posix.fd_t, workers);
        var made: usize = 0;
        errdefer for (mine[0..made]) |fd| closeFd(fd);
        defer for (theirs[0..made]) |fd| closeFd(fd);
        while (made < workers) : (made += 1) {
            var pair: [2]posix.fd_t = undefined;
            if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM | if (macos) 0 else c.SOCK.CLOEXEC, 0, &pair) != 0) return error.NativeSpawn;
            if (macos) for (pair) |fd| {
                _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            };
            mine[made] = pair[0];
            theirs[made] = pair[1];
        }
        const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        if (null_fd < 0) return error.NativeSpawn;
        defer closeFd(null_fd);
        const s = try a.create(Servers);
        const spawned = try platform.spawnHelper(a, io, .{
            .image = input,
            .mode = mode,
            .entry = .{ .tests = .{ .parent = @intCast(line.parent), .guard = line.guard, .backend = backend, .roots = roots, .sockets = theirs } },
        }, .{ null_fd, null_fd }, runtime_file, theirs);
        s.* = .{ .pid = spawned.pid, .report = spawned.report, .sockets = mine, .slot = null, .loaded = .{ .pid = spawned.pid, .report = spawned.report, .fragments = input.fragments, .forks = true } };
        var child = processOf(spawned.pid);
        s.slot = temp.track(&child, false);
        if (macos) crash_note.watch(&s.loaded);
        return s;
    }

    /// Ends the helper and its servers, once the workers have ended. Each server, idle, ends
    /// at its socket's end, and the helper once it has waited for them all; where a worker left
    /// a test running, `kova` ends the helper at once, and the servers and their tests die
    /// with it.
    pub fn stop(s: *Servers) void {
        for (s.sockets) |fd| closeFd(fd);
        if (s.abandoned.load(.monotonic)) _ = c.kill(s.pid, .KILL);
        while (c.waitpid(s.pid, null, 0) == -1 and c.errno(-1) == .INTR) {}
        temp.untrack(s.slot);
        if (macos) crash_note.unwatch(&s.loaded);
        closeFd(s.report);
    }

    /// Runs the test whose root is `roots[root]` on worker `worker`'s server, as a helper of
    /// its own would (`hosted.launchTest`). `error.NotForked` when the test must have one: the
    /// helper ended before it was ready, or the request doesn't fit a message.
    pub fn run(s: *Servers, a: std.mem.Allocator, io: std.Io, worker: usize, root: u32, test_case: wire.Test, started: *posix.pid_t) !std.process.RunResult {
        try temp.checkInterrupted();
        if (s.down.load(.monotonic)) return error.NotForked;
        // A worker that stopped reading its server's answers may have left some unread, which
        // the next test would take for its own; the run is ending anyway.
        if (s.abandoned.load(.monotonic)) return error.Canceled;
        var message: [4 + wire.max_forked_test]u8 = undefined;
        var w: std.Io.Writer = .fixed(message[4..]);
        wire.writeForkedTest(&w, .{ .root = root, .launch = test_case }) catch return error.NotForked;
        std.mem.writeInt(u32, message[0..4], @intCast(w.end), .little);
        const sock = s.sockets[worker];
        const stdout = try pipe();
        defer closeFd(stdout[0]);
        const stderr = pipe() catch |e| {
            closeFd(stdout[1]);
            return e;
        };
        defer closeFd(stderr[0]);
        {
            defer closeFd(stdout[1]);
            defer closeFd(stderr[1]);
            if (!sendRequest(sock, message[0 .. 4 + w.end], .{ stdout[1], stderr[1] })) return s.lost();
        }
        errdefer s.abandoned.store(true, .monotonic);
        var begun: Started = undefined;
        readAnswer(io, sock, std.mem.asBytes(&begun)) catch |err| return if (err == error.Canceled) err else s.lost();
        // Not this process's child: its server may have waited for it and its pid been reused
        // by now, so nothing here signals it. A run that ends early ends it with the helper
        // (`stop`), and a signal `kova` forwards goes to the helper (`start`).
        started.* = begun.pid;
        var capture: struct { stdout: []u8 = &.{}, stderr: []u8 = &.{} } = .{};
        try helper.drain(&capture, a, io, stdout[0], stderr[0]);
        var ended: Ended = undefined;
        readAnswer(io, sock, std.mem.asBytes(&ended)) catch |err| return if (err == error.Canceled) err else s.lost();
        try temp.checkInterrupted();
        const term = std.Io.Threaded.statusToTerm(ended.status);
        if (term == .exited) try helper.setupResult(ended.setup);
        return .{ .term = term, .stdout = capture.stdout, .stderr = capture.stderr };
    }

    /// What a closed socket means: the helper failed before it was ready, or a server died.
    fn lost(s: *Servers) error{ NotForked, NativeHelperSetup, Interrupted } {
        try temp.checkInterrupted();
        var byte: [1]u8 = .{0};
        while (c.pread(s.report, &byte, 1, 0) == -1 and c.errno(-1) == .INTR) {}
        if (byte[0] == @backingInt(helper.Setup.ready)) return error.NativeHelperSetup;
        s.down.store(true, .monotonic);
        return error.NotForked;
    }
};

/// A process this one doesn't wait for, as `temp.track` takes it.
fn processOf(pid: posix.pid_t) std.process.Child {
    return .{ .id = pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
}

fn pipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (macos) {
        if (c.pipe(&fds) != 0) return error.NativeCapture;
        for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    } else if (c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.NativeCapture;
    return fds;
}

/// Sends a request with the test's standard output and error; false when the server is gone.
fn sendRequest(sock: posix.fd_t, bytes: []const u8, streams: [2]posix.fd_t) bool {
    var control: [rights_space]u8 align(8) = @splat(0);
    const head: *c.cmsghdr = @ptrCast(&control);
    head.* = .{ .len = rights_len, .level = c.SOL.SOCKET, .type = c.SCM.RIGHTS };
    @memcpy(control[cmsg_head..][0..8], std.mem.asBytes(&[2]c_int{ streams[0], streams[1] }));
    var rest = bytes;
    var first = true;
    while (rest.len != 0) {
        const iov = [_]posix.iovec_const{.{ .base = rest.ptr, .len = rest.len }};
        const msg: c.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = if (first) &control else null, .controllen = if (first) control.len else 0, .flags = 0 };
        const n = c.sendmsg(sock, &msg, if (macos) 0 else c.MSG.NOSIGNAL);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return false;
        }
        first = false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

/// Reads one answer whole, as the run's I/O, which a run that ends early cancels.
fn readAnswer(io: std.Io, sock: posix.fd_t, into: []u8) !void {
    const file: std.Io.File = .{ .handle = sock, .flags = .{ .nonblocking = false } };
    var got: usize = 0;
    while (got < into.len) got += try file.readStreaming(io, &.{into[got..]});
}
