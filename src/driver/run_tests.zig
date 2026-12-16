//! Run native tests and report verdicts, including expected panics.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const arena_backing = @import("../arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const native_protocol = @import("../native/report.zig");
const native_target = @import("../native/machine.zig");
const io_backend = @import("../io_backend.zig");
const C = @import("../checked.zig");
const package = @import("../package.zig");
const temp = @import("../host/temp.zig");
const objects = @import("../objects.zig");
const io_failure = @import("../io_failure.zig");
const launch = @import("../host/launch.zig");
const lifeline = @import("../host/lifeline.zig");
const crash_note = @import("../host/crash_note.zig");
const run = @import("../main.zig").run;
const NativeRuntime = @import("c_build.zig").NativeRuntime;
const compileNativeCc = @import("native_build.zig").compileNativeCc;
const linkNativeExecutable = @import("native_build.zig").linkNativeExecutable;
const usesProgramC = @import("native_build.zig").usesProgramC;
const tempDir = @import("package_io.zig").tempDir;
const test_replay = @import("test_replay.zig");
const test_cache = @import("test_cache.zig");
const test_reach = @import("test_reach.zig");
const TestIo = @import("../native/wire.zig").TestIo;
const Pid = @import("../host/process.zig").Pid;
const hosted = @import("../host/hosted.zig");

/// The seed of the test named `name`, its hashing's and its simulated world's: 64-bit FNV-1a
/// of the name, so it stays the same from run to run, and a cached pass stays valid.
fn nameSeed(name: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (name) |b| h = (h ^ b) *% 0x100000001b3;
    return h;
}

/// How a test that expects a panic, `test "…" panics "…"`, ended, for its report.
const PanicOutcome = enum { pass, no_panic, other_message, sanitizer, signal };

/// How a test that expects a panic whose message starts with `want` ended: `term`, with
/// `panicked`, the message its panic wrote apart from standard error, if any, and `stderr`.
/// It passes only on a panic with that message, and no sanitizer's report, which a race
/// that ThreadSanitizer reports before the panic would be.
fn panicOutcome(want: []const u8, term: std.process.Child.Term, panicked: ?[]const u8, stderr: []const u8) PanicOutcome {
    // UndefinedBehaviorSanitizer's report is `file.c:12:5: runtime error: …`.
    for ([_][]const u8{ "ERROR: AddressSanitizer", "ERROR: LeakSanitizer", "WARNING: ThreadSanitizer", ": runtime error: " }) |report| {
        if (std.mem.indexOf(u8, stderr, report) != null) return .sanitizer;
    }
    if (panicked) |m| if (m.len > 0) return if (std.mem.startsWith(u8, m, want)) .pass else .other_message;
    return if (term == .exited) .no_panic else .signal;
}

test panicOutcome {
    const abort: std.process.Child.Term = .{ .signal = .ABRT };
    const ok: std.process.Child.Term = .{ .exited = 0 };
    try std.testing.expectEqual(.pass, panicOutcome("the handle", abort, "the handle is stale", ""));
    try std.testing.expectEqual(.pass, panicOutcome("the handle is stale", abort, "the handle is stale", "panic: other at x.kova:1:1\n"));
    try std.testing.expectEqual(.other_message, panicOutcome("is stale", abort, "the handle is stale", ""));
    try std.testing.expectEqual(.other_message, panicOutcome("the handle is stale!", abort, "the handle is stale", ""));
    // The test wrote the line itself: no panic.
    try std.testing.expectEqual(.no_panic, panicOutcome("the handle", ok, null, "panic: the handle is stale at x.kova:1:1\n"));
    try std.testing.expectEqual(.no_panic, panicOutcome("the handle", .{ .exited = 1 }, "", ""));
    try std.testing.expectEqual(.signal, panicOutcome("the handle", .{ .signal = .SEGV }, null, ""));
    try std.testing.expectEqual(.sanitizer, panicOutcome("the handle", abort, "the handle is stale", "WARNING: ThreadSanitizer: data race (pid=1)\n"));
    try std.testing.expectEqual(.sanitizer, panicOutcome("the handle", .{ .exited = 1 }, null, "==1==ERROR: AddressSanitizer: heap-use-after-free\n"));
    try std.testing.expectEqual(.sanitizer, panicOutcome("the handle", .{ .exited = 1 }, null, "fixture.c:9:5: runtime error: signed integer overflow\n"));
}

/// The byte a test binary starts each `debug_print` line with, on its standard error
/// (`KOVA_DEBUG_MARK` in `runtime/core/core.h`): a passing test shows those lines, and only those. A
/// line the test writes itself that starts with the byte shows too: the mark keeps the order
/// of a failing test's lines, which a stream of their own would lose.
const debug_mark = 0x1e;

/// `runner`: the words of the command that runs an executable for another target here, as
/// `qemu-aarch64-static`; none for the host's.
/// `started`: the test's process, once it has one.
fn runWrittenTest(a: Allocator, io: Io, exe: []const u8, runner: []const []const u8, index: []const u8, seed: u64, cap: TestIo, note: ?[:0]const u8, timeout: ?u32, started: *Pid) !std.process.RunResult {
    const seed_arg = try std.fmt.allocPrint(a, "{d}", .{seed});
    const args = [_][]const u8{ exe, index, seed_arg, note orelse "", if (cap == .simulated) cap.simulated.testdata else "" };
    const argv = args[0..if (cap == .simulated) 5 else if (note != null) 4 else 3];
    // The test dies with `kova`, as an in-memory one does.
    const line = if (runner.len == 0 and launch.relaying()) try lifeline.ofThisProcess(io) else null;
    return temp.run(a, io, .{
        .argv = if (runner.len != 0) try launch.runnerArgs(a, runner, exe, argv) else if (launch.relaying()) try launch.fileArgs(a, exe, argv, line) else argv,
        .cwd = if (cap == .real) .{ .path = cap.real } else .inherit,
        .test_timeout = timeout,
        .inherit = if (line) |l| l.file() else null,
        .program = true,
        .started = started,
    });
}

fn testIo(a: Allocator, dir: []const u8, t: C.Test) !TestIo {
    if (t.io == .none) return .none;
    const module_dir = try std.fs.path.join(a, &.{ dir, std.fs.path.dirname(t.file) orelse "." });
    return switch (t.io) {
        .none => unreachable,
        .real => .{ .real = try a.dupeSentinel(u8, module_dir, 0) },
        .simulated => .{ .simulated = .{ .testdata = try std.fmt.allocPrintSentinel(a, "{s}/testdata", .{module_dir}, 0) } },
    };
}

/// Run admitted native tests in separate child processes. If system linking is needed,
/// link the test executable once. The sanitizer mode applies to both linked C and Kova code.
/// A failing test shows what it wrote; a passing one shows only its `debug_print` lines.
/// Expected panics are checked against the runtime's panic note (`panicOutcome`). A test's
/// hashing and simulated I/O use the command-line seed if given, or one derived from its name.
pub const CoreTests = struct {
    /// What the tests are built for.
    target: @import("../target.zig").Target,
    code: union(enum) {
        hosted: struct {
            fragments: []const @import("../native/image.zig").Fragment,
            machine: native_target.Machine,
            entries: ?[]const @import("../native/image.zig").Ref,
            batch: ?*@import("../core/fragment_cache.zig").TestBatch,
        },
        system: @import("native_build.zig").CoreCode,
        /// One static executable for every root, selected by index.
        written: struct {
            fragments: []const @import("../native/image.zig").Fragment,
            machine: native_target.Machine,
        },
    },
    built: *?bool,
    /// What runs a written or system-linked image for another target here
    /// (`runWrittenTest`); none for the host's.
    runner: []const []const u8 = &.{},
};

pub const RootResult = enum { not_started, timed_out, pass, expected_panic, fail };

const Outcome = union(enum) {
    timed_out,
    /// `crash`: where it crashed, on macOS, if a signal ended it (`crash_note`).
    ran: struct { result: std.process.RunResult, fragments: usize, crash: []const u8 },
    /// A reach that missed a fragment: the helper refused this name, which it wasn't sent.
    unsent: @import("../native/image.zig").Name,
};

/// How a test of a run is launched, and whether it runs.
const Job = struct {
    seed: u64,
    capability: TestIo,
    /// Where the test writes its panic's message, if it expects one.
    note: ?[:0]const u8,
    /// Its pass's key, where a pass can be reused.
    key: ?@import("../store.zig").Key = null,
    cached: bool = false,
};

/// How a test ended, which a worker writes before `done` and the report reads after.
const Ran = struct {
    outcome: Runner.Error!Outcome = undefined,
    done: Io.Event = .unset,
    /// When it started, which its worker writes before it names the test its `current`.
    started: Io.Timestamp = .zero,
    /// How many times the report has said it is still running (`LongTests`).
    notices: u6 = 0,
};

/// How long a test runs before the report says so on standard error, as Cargo's notice
/// does, and again at each doubling: one long test holds back every later result, which the
/// report lists in order, so without it a hung test shows nothing. It ends no test.
/// `KOVA_INTERNAL_TEST_NOTICE_SECONDS` sets it, for a test of the notice; `0` notes none.
const notice_seconds = 60;

/// The notices of tests that run long, written by the report's thread while it waits.
const LongTests = struct {
    after: Io.Duration,

    /// Past the last, about 34 years at a second, a test is noted no more.
    const max_notices = 30;

    fn of(env: *const std.process.Environ.Map) ?LongTests {
        const text = env.get("KOVA_INTERNAL_TEST_NOTICE_SECONDS") orelse "";
        const seconds = std.fmt.parseInt(u32, text, 10) catch notice_seconds;
        return if (seconds == 0) null else .{ .after = .fromSeconds(seconds) };
    }

    /// When test `ran` is next noted: at `after`, then at each doubling.
    fn due(l: LongTests, ran: *const Ran) Io.Timestamp {
        return ran.started.addDuration(.{ .nanoseconds = l.after.nanoseconds << ran.notices });
    }

    /// When the report next looks at the tests running: the earliest notice due, and at the
    /// latest `after` from now, so a test that starts meanwhile, which wakes no one, is noted
    /// in time too.
    fn next(l: LongTests, r: *const Runner) Io.Timestamp {
        var soonest = Io.Clock.awake.now(r.io).addDuration(l.after);
        for (r.workers) |*w| if (running(r, w)) |i| {
            if (r.ran[i].notices == max_notices) continue;
            const at = l.due(&r.ran[i]);
            if (at.nanoseconds < soonest.nanoseconds) soonest = at;
        };
        return soonest;
    }

    /// Notes each running test whose notice is due, once for the longest time it has passed.
    fn note(l: LongTests, r: *const Runner, tests: []const C.Test, report: *Io.Writer) !void {
        const now = Io.Clock.awake.now(r.io);
        var wrote = false;
        for (r.workers) |*w| if (running(r, w)) |i| {
            const ran = &r.ran[i];
            if (ran.notices == max_notices or l.due(ran).nanoseconds > now.nanoseconds) continue;
            while (ran.notices < max_notices and l.due(ran).nanoseconds <= now.nanoseconds) ran.notices += 1;
            const over = l.after.nanoseconds << (ran.notices - 1);
            const t = tests[i];
            try report.print("test {s}: \"{s}\" has been running for over {d} second{s}\n", .{ t.file, t.name, @divTrunc(over, std.time.ns_per_s), if (over == std.time.ns_per_s) "" else "s" });
            wrote = true;
        };
        if (wrote) try report.flush();
    }

    /// The test worker `w` runs now, by index, if it hasn't ended.
    fn running(r: *const Runner, w: *const Runner.Worker) ?usize {
        const i = w.current.load(.acquire);
        if (i == Runner.Worker.idle or r.ran[i].done.isSet()) return null;
        return i;
    }

    /// Waits for test `ended`, noting on `report` each test that runs long meanwhile.
    fn wait(l: ?LongTests, r: *const Runner, ended: *Ran, tests: []const C.Test, report: *Io.Writer) !void {
        while (true) {
            const timeout: Io.Timeout = if (l) |long| .{ .deadline = long.next(r).withClock(.awake) } else .none;
            ended.done.waitTimeout(r.io, timeout) catch |err| switch (err) {
                error.Timeout => {
                    // A notice that can't be written costs the run nothing.
                    l.?.note(r, tests, report) catch {};
                    continue;
                },
                error.Canceled => |e| return e,
            };
            return;
        }
    }
};

/// Whether a run's in-memory tests are forked from one helper that loaded and bound their
/// code once (`host/platform/test_fork.zig`), rather than each started as a helper of its own
/// that loads what it reaches: the run's process image is then shared by the tests of a
/// worker, never their memory. Every other run starts a process image per test:
/// - a per-test time limit: its watch reaps every process the run adopts, which would end
///   the servers, and can't wait for a test it didn't start;
/// - the checking heap, which a helper starts before any runtime code, per process;
/// - mimalloc options that reserve arenas before the first allocation;
/// - sanitizers, tests with C and tests that read their own executable, which run a written or
///   system-linked file, never code loaded in memory;
/// - a selection whose references can't be trusted (`test_reach.Graph`), whose tests are each
///   sent all of it, and which no loader takes;
/// - a host where `hosted.forks_tests` is false.
fn forksTests(core: CoreTests, runtime: NativeRuntime, timeout: ?u32, graph: ?test_reach.Graph, env: *const std.process.Environ.Map) bool {
    if (!hosted.forks_tests or core.code != .hosted or runtime != .plain or timeout != null or graph == null) return false;
    // Both options can reserve large OS pages in the allocator's constructor, before
    // any Kova allocation. Linux children don't inherit private HugeTLB reservations
    // and can fault with SIGBUS even on first touch; macOS superpage mappings aren't
    // inherited at all. Linux can also charge a regular committed arena again at fork.
    // Match the option names as mimalloc does, without interpreting their values.
    var vars = env.iterator();
    while (vars.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.ascii.eqlIgnoreCase(name, "MIMALLOC_RESERVE_HUGE_OS_PAGES") or
            std.ascii.eqlIgnoreCase(name, "MIMALLOC_RESERVE_OS_MEMORY")) return false;
    }
    return true;
}

/// How many tests run at once: as many as the CPUs this process may use, as the C
/// compiles of a build do (`objects.zig`), since each test is a process of its own. One at a
/// time under a time limit: a timed test's watch reaps every process this one adopts
/// (`temp.TestWatch`), which would end another test's.
fn workerCount(tests: usize, timeout: ?u32) usize {
    if (tests == 0) return 0;
    if (timeout != null) return 1;
    return @min(tests, std.Thread.getCpuCount() catch 1);
}

/// Runs a selection's tests that can't reuse a pass, several at once, each in a process of
/// its own, so no test sees another's state: the report reads them in the selection's order
/// (`Ran.done`), and its output doesn't depend on which ends first.
const Runner = struct {
    io: Io,
    core: CoreTests,
    /// The fragments of the written or system-linked image, which every test runs.
    written: ?usize,
    native_exe: []const u8,
    release: bool,
    runtime: NativeRuntime,
    backend: @import("../precompiled.zig").IoBackend,
    timeout: ?u32,
    /// The runtime a test whose pass can be reused is run with (`test_cache.Cache`).
    runtime_file: ?Io.File,
    jobs: []const Job,
    ran: []Ran,
    /// The jobs to run, by index, in the order they start.
    order: []const usize,
    next: std.atomic.Value(usize) = .init(0),
    /// Set when the report ends early: no more tests start, and those running are ended.
    stop: std.atomic.Value(bool) = .init(false),
    workers: []Worker,
    /// What forks the run's tests (`forksTests`), and each test's root in what it loaded.
    servers: ?*hosted.TestServers = null,
    root_of: []const u32 = &.{},

    const Worker = struct {
        /// Its server's, where the run's tests are forked (`servers`).
        index: usize,
        /// The test it runs, by index, or `idle`; its `Ran.started` is written before.
        current: std.atomic.Value(usize) = .init(idle),
        /// What its tests' results are made in, read by the report until the run ends.
        arena: std.heap.ArenaAllocator,
        /// What an in-memory test is sent, where the selection's references can be trusted.
        shipper: ?test_reach.Shipper,

        const idle = std.math.maxInt(usize);
    };

    const Error = @typeInfo(@typeInfo(@TypeOf(one)).@"fn".return_type.?).error_union.error_set;

    fn work(r: *Runner, w: *Worker) void {
        while (!r.stop.load(.monotonic)) {
            const k = r.next.fetchAdd(1, .monotonic);
            if (k >= r.order.len) break;
            const i = r.order[k];
            r.ran[i].started = Io.Clock.awake.now(r.io);
            w.current.store(i, .release);
            r.ran[i].outcome = r.one(w, i);
            r.ran[i].done.set(r.io);
        }
        w.current.store(Worker.idle, .release);
    }

    fn one(r: *Runner, w: *Worker, i: usize) !Outcome {
        const a = w.arena.allocator();
        const job = r.jobs[i];
        const index = try std.fmt.allocPrint(a, "{d}", .{i});
        const crashes = crash_note.mark();
        var pid: Pid = 0;
        if (r.written) |fragments| {
            const result = runWrittenTest(a, r.io, r.native_exe, r.core.runner, index, job.seed, job.capability, job.note, r.timeout, &pid) catch |err| switch (err) {
                error.Timeout => return .timed_out,
                else => return err,
            };
            return finished(a, result, fragments, pid, crashes);
        }
        const image = r.core.code.hosted;
        const entry = entryOf(image.entries, i);
        if (comptime hosted.forks_tests) if (r.servers) |servers| forked: {
            const result = servers.run(a, r.io, w.index, r.root_of[i], .{
                .note = job.note,
                .seed = job.seed,
                .capability = job.capability,
                .backend = r.backend,
            }, &pid) catch |err| switch (err) {
                // A helper of its own reports what the run's failed on, or runs it.
                error.NotForked => break :forked,
                else => return err,
            };
            return finished(a, result, image.fragments.len, pid, crashes);
        };
        // What an in-memory test's helper is sent where the selection's references can be
        // trusted; else it is sent the whole selection, and there is no cache.
        const part = if (w.shipper) |*s| s.imageOf(entry) else null;
        const program: native_target.Program = .{ .target = image.machine, .image = if (part) |p| p.image else .{ .fragments = image.fragments, .entry = entry } };
        const result = hosted.launchTest(a, r.io, program, if (r.release) .release else .dev, r.runtime == .checked_heap, .{
            .note = job.note,
            .seed = job.seed,
            .capability = job.capability,
            .backend = r.backend,
        }, r.timeout, if (job.key != null) r.runtime_file else null, &pid) catch |err| switch (err) {
            error.Timeout => return .timed_out,
            // A reach that missed a fragment: the helper refused a name it wasn't sent.
            error.Unsupported => return .{ .unsent = (if (part != null) try test_reach.unsent(a, program.image) else null) orelse return err },
            else => return err,
        };
        return finished(a, result, image.fragments.len, pid, crashes);
    }

    /// What the test on process `pid` ran to, with the crash noted on it since `crashes`
    /// (`crash_note.mark`), read as it ends: notes are kept only until a few more tests crash.
    fn finished(a: Allocator, result: std.process.RunResult, fragments: usize, pid: Pid, crashes: u64) !Outcome {
        var crash: Io.Writer.Allocating = .init(a);
        if (result.term == .signal) try crash_note.writeSince(&crash.writer, crashes, pid, "      ");
        return .{ .ran = .{ .result = result, .fragments = fragments, .crash = crash.written() } };
    }
};

fn entryOf(entries: ?[]const @import("../native/image.zig").Ref, i: usize) @import("../native/image.zig").Ref {
    return if (entries) |refs| refs[i] else .{ .fragment = i, .symbol = 0 };
}

/// Starts what forks the tests of `order` (`forksTests`): sent the fragments they reach, each
/// once, in the selection's order, and their roots in them, `root_of` each test's. Each test's
/// part is closed (`test_reach.Shipper.imageOf`), so the helper, which binds the union of the
/// parts, binds each test's code to its own part, the code its key covers.
fn startServers(arena: Allocator, io: Io, image: @FieldType(@FieldType(CoreTests, "code"), "hosted"), graph: test_reach.Graph, order: []const usize, root_of: []u32, release: bool, backend: @import("../precompiled.zig").IoBackend, workers: usize, runtime_file: ?Io.File) !*hosted.TestServers {
    const Ref = @import("../native/image.zig").Ref;
    const n = image.fragments.len;
    // One walk from every root: the union of the tests' parts.
    const sent = try arena.alloc(bool, n);
    @memset(sent, false);
    var next: std.ArrayList(u32) = .empty;
    for (order) |i| {
        const f = entryOf(image.entries, i).fragment;
        if (sent[f]) continue;
        sent[f] = true;
        try next.append(arena, @intCast(f));
    }
    while (next.pop()) |f| for (graph.calleesOf(f)) |callee| {
        if (sent[callee]) continue;
        sent[callee] = true;
        try next.append(arena, callee);
    };
    const renumbered = try arena.alloc(u32, n);
    var fragments: std.ArrayList(@import("../native/image.zig").Fragment) = .empty;
    for (sent, image.fragments, renumbered) |yes, f, *at| if (yes) {
        at.* = @intCast(fragments.items.len);
        try fragments.append(arena, f);
    };
    const roots = try arena.alloc(Ref, order.len);
    for (order, roots, 0..) |i, *root, k| {
        const entry = entryOf(image.entries, i);
        root.* = .{ .fragment = renumbered[entry.fragment], .symbol = entry.symbol };
        root_of[i] = @intCast(k);
    }
    return hosted.TestServers.start(arena, io, .{ .fragments = fragments.items, .entry = roots[0] }, roots, if (release) .release else .dev, backend, workers, runtime_file);
}

pub const SelectionSummary = struct { total: usize, path: []const u8 };

/// `package_name`: the name of the package the tests are of, null for a standalone file.
pub fn runWithCore(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, module: C.Module, packages: package.PackageRows, dir: []const u8, package_name: ?[]const u8, c: package.CBuild, release: bool, runtime: NativeRuntime, seed: ?u64, fresh: bool, report: *Io.Writer, test_fragments: bool, timeout: ?u32, invocation: test_replay.Invocation, selection: ?SelectionSummary, core: CoreTests, receipt: ?[]RootResult) !u8 {
    const long_tests = LongTests.of(env);
    const tmp = try tempDir(arena, io, env);
    defer tmp.deinit(io, out);
    const tmp_path = if (std.fs.path.isAbsolute(tmp.path)) tmp.path else try Io.Dir.cwd().realPathFileAlloc(io, tmp.path, arena);
    const native_exe = try std.fs.path.join(arena, &.{ tmp_path, "tests" });
    std.debug.assert((runtime == .sanitized or usesProgramC(module, c)) == (core.code == .system));
    core.built.* = false;
    const eligibility = try io_backend.select(arena, module, .tests, core.target);
    // A written image links every root once, before running any test children.
    const written: ?usize = if (module.tests.len == 0) null else switch (core.code) {
        .hosted => null,
        .system => |code| built: {
            var link: std.heap.ArenaAllocator = .init(arena_backing.allocator);
            defer link.deinit();
            var build: objects.BuildDir = .{ .path = tmp.path };
            // C's link errors are the build's: on stdout, with the checker's.
            switch (try compileNativeCc(link.allocator(), io, env, out, module, packages, c, release, &build, native_exe, core.target, .tests, runtime, code)) {
                .declined => @panic("core: an admitted test image was declined during linking"),
                .failed => return 1,
                .built => |b| {
                    core.built.* = true;
                    break :built b.fragments;
                },
            }
        },
        // A Mach-O keeps its symbol table, which changes no code or data, so a crash names
        // the test's functions (`crash_note`).
        .written => |image| switch (try linkNativeExecutable(arena, io, env, report, image.machine, image.fragments, native_exe, release, eligibility.runtimeBackend(), runtime == .checked_heap, image.machine.target.objectFormat() == .macho, .copy)) {
            .built => built: {
                core.built.* = true;
                break :built image.fragments.len;
            },
            .failed => return 1,
            .declined => |why| {
                try native_protocol.writeBlocked(report, .@"test", why);
                return native_protocol.decline_status;
            },
        },
    };
    try @import("c_build.zig").writeIoNote(out, eligibility, packages);
    const backend = eligibility.runtimeBackend();
    // What each in-memory test reaches, from one walk of the selection's references.
    const graph = if (core.code == .hosted and module.tests.len != 0) try test_reach.Graph.init(arena, core.code.hosted.fragments) else null;
    // Oracle images, execution reports and execution controls must exercise the runner.
    var cache = if (!fresh and !release and runtime == .plain and seed == null and timeout == null and
        !test_fragments and receipt == null and core.code == .hosted and core.code.hosted.entries == null)
        test_cache.Cache.open(arena, io, env, package_name, module.tests, graph, backend) catch null
    else
        null;
    // Writes the run's passes, after its tests have ended or been ended (`runner`'s `defer`).
    defer if (cache) |*c_pass| c_pass.close();
    // Each test's launch, and whether a pass of it is reused, before any runs.
    const batch = if (core.code == .hosted) core.code.hosted.batch else null;
    if (batch) |b| if (cache) |c_pass| b.restore(c_pass.digests);
    const jobs = try arena.alloc(Job, module.tests.len);
    var to_run: std.ArrayList(usize) = .empty;
    {
        var shipper = if (cache != null) try test_reach.Shipper.init(arena, graph.?) else null;
        for (module.tests, jobs, 0..) |t, *job, i| {
            const test_seed = seed orelse nameSeed(t.name);
            job.* = .{ .seed = test_seed, .capability = try testIo(arena, dir, t), .note = if (t.panics != null) try std.fmt.allocPrintSentinel(arena, "{s}/panic-{d}", .{ tmp_path, i }, 0) else null };
            if (cache) |*c_pass| {
                job.key = c_pass.key(t, shipper.?.imageOf(.{ .fragment = i, .symbol = 0 }), test_seed, &job.capability);
                if (job.key) |k| job.cached = c_pass.has(k);
            }
            if (!job.cached) try to_run.append(arena, i);
        }
    }
    if (batch) |b| try b.publish(core.code.hosted.fragments, if (cache) |c_pass| c_pass.digests else null);
    if (core.code == .hosted and module.tests.len != 0) core.built.* = true;
    const ran = try arena.alloc(Ran, module.tests.len);
    @memset(ran, .{});
    var runner: Runner = .{
        .io = io,
        .core = core,
        .written = written,
        .native_exe = native_exe,
        .release = release,
        .runtime = runtime,
        .backend = backend,
        .timeout = timeout,
        .runtime_file = if (cache) |c_pass| c_pass.runtime_file else null,
        .jobs = jobs,
        .ran = ran,
        .order = to_run.items,
        .workers = try arena.alloc(Runner.Worker, workerCount(to_run.items.len, timeout)),
    };
    for (runner.workers, 0..) |*w, k| w.* = .{ .index = k, .arena = .init(arena_backing.allocator), .shipper = if (graph) |g| try test_reach.Shipper.init(arena, g) else null };
    defer for (runner.workers) |*w| w.arena.deinit();
    // Started from this thread, which outlives every test: the helper dies with it.
    if (comptime hosted.forks_tests) if (to_run.items.len != 0 and forksTests(core, runtime, timeout, graph, env)) {
        const root_of = try arena.alloc(u32, module.tests.len);
        runner.root_of = root_of;
        // One that doesn't start, as its code passes what one helper is sent, leaves each test
        // a helper of its own, which reports what fails as it does.
        runner.servers = startServers(arena, io, core.code.hosted, graph.?, to_run.items, root_of, release, backend, runner.workers.len, runner.runtime_file) catch null;
    };
    // After the workers have ended (`group`'s `defer`, below).
    defer if (comptime hosted.forks_tests) if (runner.servers) |s| s.stop();
    var group: Io.Group = .init;
    // A report that ends early, on an error, leaves the tests not yet started unstarted and
    // ends those running, which no one reads (`Child.kill`, as a cancelled wait leaves it):
    // the run ends as it would have at that test, had they run one at a time.
    defer {
        runner.stop.store(true, .monotonic);
        group.cancel(io);
    }
    for (runner.workers) |*w| group.concurrent(io, Runner.work, .{ &runner, w }) catch group.async(io, Runner.work, .{ &runner, w });
    var native_fragments: usize = 0;
    var passed: usize = 0;
    var cached: usize = 0;
    for (module.tests, jobs, ran, 0..) |t, job, *ended, i| {
        if (job.cached) {
            try out.print("cached  {s} \"{s}\"\n", .{ t.file, t.name });
            cached += 1;
            passed += 1;
            continue;
        }
        // A replay keeps a simulated test's seed, and any test's under `--seed=N`.
        const replay_seed = if (t.io == .simulated or seed != null) job.seed else null;
        if (!ended.done.isSet()) {
            // The results so far show while the run waits for this one.
            try out.flush();
            try LongTests.wait(long_tests, &runner, ended, module.tests, report);
        }
        const native = try ended.outcome;
        const result = switch (native) {
            .ran => |r| result: {
                if (test_fragments) native_fragments = r.fragments;
                break :result r.result;
            },
            .timed_out => {
                if (receipt) |rows| rows[i] = .timed_out;
                try out.print("FAIL  {s} \"{s}\"\n      test timed out\n", .{ t.file, t.name });
                try test_replay.write(arena, out, invocation, t.file, t.name, replay_seed, t.io == .simulated);
                continue;
            },
            .unsent => |name| {
                try out.print("error: kova sent test \"{s}\" no definition of `{s}` ({s}), which its code names, so the test didn't run; " ++ bug_report.report ++ " with this message\n", .{ t.name, name.spelling, name.scope });
                return 1;
            },
        };
        const panicked = if (job.note) |path| Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return io_failure.fail(.{ .temp = path }, e),
        } else null;
        const outcome = if (t.panics) |want| panicOutcome(want.text, result.term, panicked, result.stderr) else null;
        const pass = if (outcome) |o| o == .pass else result.term.success();
        if (receipt) |rows| rows[i] = if (!pass) .fail else if (outcome != null) .expected_panic else .pass;
        if (pass) {
            passed += 1;
            try out.print("pass  {s} \"{s}\"\n", .{ t.file, t.name });
            // Its `debug_print` lines, and nothing else it wrote.
            var lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
            var printed = false;
            while (lines.next()) |line| if (line[0] == debug_mark) {
                printed = true;
                try out.print("      {s}\n", .{line[1..]});
            };
            if (job.key) |k| {
                if (!printed and test_cache.reusablePanic(panicked)) cache.?.remember(k);
            }
            continue;
        }
        try out.print("FAIL  {s} \"{s}\"\n", .{ t.file, t.name });
        if (outcome) |o| {
            try out.print("      wanted a panic whose message starts with {s}; ", .{t.panics.?.written});
            switch (o) {
                .pass => unreachable,
                .no_panic => try out.writeAll("it ended with no panic\n"),
                .other_message => try out.writeAll("its panic's message doesn't start with that\n"),
                .sanitizer => try out.writeAll("a sanitizer reported an error\n"),
                .signal => try out.print("it ended by signal {d}, with no panic\n", .{@backingInt(result.term.signal)}),
            }
        }
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| try out.print("      {s}\n", .{line});
        lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
        while (lines.next()) |line| try out.print("      {s}\n", .{if (line[0] == debug_mark) line[1..] else line});
        if (outcome == null and result.stdout.len == 0 and result.stderr.len == 0) switch (result.term) {
            .exited => |code| try out.print("      exited with code {d}\n", .{code}),
            .signal => |sig| try out.print("      killed by signal {d}\n", .{@backingInt(sig)}),
            else => try out.writeAll("      stopped\n"),
        };
        // Where it crashed, on macOS, where no crash report is written.
        try out.writeAll(native.ran.crash);
        try test_replay.write(arena, out, invocation, t.file, t.name, replay_seed, t.io == .simulated);
    }
    const total = module.tests.len;
    if (test_fragments) try report.print("native selected test: {d} emitted fragments\n", .{native_fragments});
    if (selection) |scope| {
        try out.print("{d} of {d} tests ({s}): {d} passed", .{ total, scope.total, scope.path, passed });
        if (total != passed) try out.print(", {d} failed", .{total - passed});
    } else try out.print("{d} test{s}: {d} passed, {d} failed", .{ total, if (total == 1) "" else "s", passed, total - passed });
    if (cached != 0) try out.print(", {d} cached", .{cached});
    try out.writeByte('\n');
    return if (passed != total) 1 else 0;
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    // A `crypto::Secret`'s bytes are zeros when they are freed: its `cleanup` wipes them before
    // the `List` that holds them frees them (design/security.md, Cryptography), and so are an `AeadKey`'s,
    // a `Secret`. No Kova test can read freed memory, so a package's C wraps the program's `free`
    // (`$CC` with `-Wl,--wrap=free`) and reads the secret's bytes as they go, and counts the
    // blocks freed that still hold a key's bytes, 32 of 0xa5: one, the plain `List` of them the
    // test frees, and none of the key's. So too a forged AES-GCM record's plaintext, which Vale
    // decrypts before it compares the tag: 32 zeros under a bad tag open to the keystream at that
    // nonce, which the blocks freed hold once, the sealed 32 zeros the test frees, and not the
    // plaintext `open` drops; and an AES-256 key, 32 of 0x3c, whose expanded bytes, kept for
    // every seal and open, begin with it: no block freed holds it. With no `cc` the test is
    // skipped.
    test "a crypto::Secret's cleanup wipes its bytes before they are freed" {
        if (!@import("../host/target.zig").linux) return error.SkipZigTest;
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][2][]const u8{
            .{ "kova.toml", "name = \"wipe\"\nversion = \"0.1.0\"\n\n[c]\nsources = [\"probe.c\"]\n" },
            .{ "c.h", "#include <stddef.h>\n#include <stdint.h>\nvoid probe_watch(const uint8_t *p, size_t n);\nint32_t probe_wiped(void);\nint32_t probe_keys_freed(void);\nint32_t probe_aes_keys_freed(void);\nvoid probe_keystream(const uint8_t *p);\nint32_t probe_keystreams_freed(void);\n" },
            .{
                "probe.c",
                \\#define _GNU_SOURCE
                \\#include "c.h"
                \\
                \\#include <malloc.h>
                \\#include <string.h>
                \\
                \\void __real_free(void *p);
                \\
                \\static const uint8_t *watched;
                \\static size_t watched_n;
                \\static int32_t wiped = -1;
                \\static int32_t keys_freed = 0;
                \\static int32_t aes_keys_freed = 0;
                \\static uint8_t keystream[32];
                \\static int32_t keystream_set = 0;
                \\static int32_t keystreams_freed = 0;
                \\
                \\void probe_watch(const uint8_t *p, size_t n) {
                \\    watched = p;
                \\    watched_n = n;
                \\}
                \\
                \\int32_t probe_wiped(void) {
                \\    return wiped;
                \\}
                \\
                \\int32_t probe_keys_freed(void) {
                \\    return keys_freed;
                \\}
                \\
                \\int32_t probe_aes_keys_freed(void) {
                \\    return aes_keys_freed;
                \\}
                \\
                \\void probe_keystream(const uint8_t *p) {
                \\    memcpy(keystream, p, sizeof keystream);
                \\    keystream_set = 1;
                \\}
                \\
                \\int32_t probe_keystreams_freed(void) {
                \\    return keystreams_freed;
                \\}
                \\
                \\void __wrap_free(void *p) {
                \\    uint8_t key[32];
                \\    memset(key, 0xa5, sizeof key);
                \\    if (p != NULL && memmem(p, malloc_usable_size(p), key, sizeof key) != NULL) keys_freed++;
                \\    memset(key, 0x3c, sizeof key);
                \\    if (p != NULL && memmem(p, malloc_usable_size(p), key, sizeof key) != NULL) aes_keys_freed++;
                \\    if (p != NULL && keystream_set && memmem(p, malloc_usable_size(p), keystream, sizeof keystream) != NULL) keystreams_freed++;
                \\    if (p != NULL && p == watched) {
                \\        wiped = 1;
                \\        for (size_t i = 0; i < watched_n; i++) if (watched[i] != 0) wiped = 0;
                \\        watched = NULL;
                \\    }
                \\    __real_free(p);
                \\}
                \\
            },
            .{
                "src/wipe.test.kova",
                \\import c
                \\import std::crypto
                \\import std::testing
                \\
                \\#c(never_blocks)
                \\fn keep() {
                \\    let secret = crypto::Secret.from("not all zeros")
                \\    c::probe_watch(secret.bytes(), secret.bytes().len())
                \\}
                \\
                \\fn plain() {
                \\    let bytes = List<u8>.filled(32, 0xa5)
                \\    testing::expect(bytes.len() == 32)
                \\}
                \\
                \\fn seal() {
                \\    let key = crypto::AeadKey.new(crypto::AeadAlgorithm.ChaCha20Poly1305, [32]u8.filled(0xa5))
                \\    testing::expect(key.seal([12]u8.filled(0), "", "x").len() == 17)
                \\}
                \\
                \\#c(never_blocks)
                \\fn forge() {
                \\    let key = crypto::AeadKey.new(crypto::AeadAlgorithm.Aes256Gcm, [32]u8.filled(0x3c))
                \\    let keystream: List<u8> = key.seal([12]u8.filled(0), "", [32]u8.filled(0))
                \\    c::probe_keystream(keystream)
                \\    testing::expect(key.open([12]u8.filled(0), "", [48]u8.filled(0)).error == crypto::CryptoError.BadTag)
                \\}
                \\
                \\#c(never_blocks)
                \\test "wiped" {
                \\    keep()
                \\    testing::expect(c::probe_wiped() == 1)
                \\    plain()
                \\    testing::expect(c::probe_keys_freed() == 1)
                \\    seal()
                \\    testing::expect(c::probe_keys_freed() == 1)
                \\    forge()
                \\    testing::expect(c::probe_keystreams_freed() == 1)
                \\    testing::expect(c::probe_aes_keys_freed() == 0)
                \\}
                \\
            },
        }) |f| {
            if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
            try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var env: std.process.Environ.Map = .init(arena);
        try env.put("XDG_CACHE_HOME", try std.fmt.allocPrint(arena, "{s}/cache", .{dir}));
        try env.put("CC", "cc -Wl,--wrap=free");
        // `kova` here is the test binary, with no install beside it to take the runtime's
        // object from: the build compiles the runtime from its source with `$CC`.
        try env.put(native_protocol.runtime_source, "1");
        var out: Io.Writer.Allocating = .init(arena);
        const code = run(arena, io, &env, &out.writer, &out.writer, &.{ "kova", "test", dir }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => |e| return e,
        };
        try std.testing.expectStringEndsWith(out.written(), "pass  src/wipe.test.kova \"wiped\"\n1 test: 1 passed, 0 failed\n");
        try std.testing.expectEqual(0, code);
    }
};

test {
    _ = @import("../native/machine.zig");
    _ = @import("../native/system_cc.zig");
    _ = @import("../host/hosted.zig");
    _ = test_reach;
    _ = test_cache;
}

// Here, not in `native/report.zig`: a `Reason` reaches the checker, which the case runner,
// which also imports that file, doesn't build.
test "a decline says where to report it, on a line the case runner doesn't read as the decline" {
    const p = native_protocol;
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const why = "the installed static runtime bundle is missing";
    try p.writeBlocked(&w, .build, .{ .text = why });
    try std.testing.expectEqualStrings(p.build_blocked ++ why ++ "\n" ++ p.decline_note, w.buffered());
    try std.testing.expect(std.mem.indexOf(u8, p.decline_note, bug_report.url) != null);
    try std.testing.expectEqualStrings(p.build_blocked ++ why, p.blocker(.{ .exited = p.decline_status }, w.buffered(), p.build_blocked).?);
}
