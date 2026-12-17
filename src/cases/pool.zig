//! Run supervised case workers and collect their results in case order.

const native_protocol = @import("../native/report.zig");
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const temp = @import("../host/temp.zig");
const timing = @import("../cases_time.zig");
const case_group = @import("../host/case_group.zig");
const process = @import("../host/process.zig");
const host = @import("../host/target.zig");
const Runner = @import("actions.zig").Runner;
const runCase = @import("actions.zig").runCase;
const runWrittenCase = @import("actions.zig").runWrittenCase;
const runCompileCase = @import("actions.zig").runCompileCase;
const runCheckCase = @import("actions.zig").runCheckCase;
const caseFile = @import("case_files.zig").caseFile;
const absentNeed = @import("case_files.zig").absentNeed;
const target_runner = @import("actions.zig").target_runner;
const testsCache = @import("case_files.zig").testsCache;
const ActionTiming = @import("report.zig").ActionTiming;
const CaseTiming = @import("report.zig").CaseTiming;
const GateClass = @import("report.zig").GateClass;
const GateRow = @import("report.zig").GateRow;
const Lane = @import("report.zig").Lane;
const Mode = @import("report.zig").Mode;
const Tally = @import("report.zig").Tally;
const TimeRow = @import("report.zig").TimeRow;
const WrittenLane = @import("report.zig").WrittenLane;
const WrittenTotal = @import("report.zig").WrittenTotal;
const status = @import("report.zig").status;
const writeLane = @import("report.zig").writeLane;
const trace = @import("trace.zig");

pub const case_work_flag = "--internal-case-work=";

pub const watch_flag = "--internal-case-watch";
const active_action = "active-action";

/// The directory `sharedCCache` gave the run, passed to each case's runner.
pub const c_cache_flag = "--internal-c-cache=";

/// Where runs keep the C objects their cases share, one directory per generation.
pub const c_cache_base = "/var/tmp" ++ std.fs.path.sep_str ++ "kova-cases-cache";

const generation_s = 2 * std.time.s_per_day;

const shared_dirs = std.enums.values(enum { obj, @"std-c", @"std-prefix", bodies });

/// The directory whose C objects, std declarations and body cache every case of the run shares
/// (`shareCCache`), as later runs do: `<base>/<generation>`, one each 2 days of `now_s`. Each
/// run deletes the generations before the last. `base` and the generation must be this
/// user's own, `0700`, not links; else `fallback`, which only this run's cases share.
/// `objects.zig` and `std_c.zig` key an entry by compiler, flags and source text and publish
/// it whole, so a case reads only what it would have built; the C is most of the time of a
/// sanitized or musl case (`math_musl`, a Debug `kova`: 26.7 s CPU cold, 3.9 s warm).
pub fn sharedCCache(arena: Allocator, io: Io, base: []const u8, fallback: []const u8, now_s: i64) ![]const u8 {
    const root = (generation(arena, io, base, now_s) catch null) orelse fallback;
    for (shared_dirs) |sub| {
        const path = try std.fs.path.join(arena, &.{ root, @tagName(sub) });
        Io.Dir.cwd().createDirPath(io, path) catch |err| {
            if (sub != .bodies) return err;
        };
    }
    return root;
}

fn generation(arena: Allocator, io: Io, base: []const u8, now_s: i64) !?[]const u8 {
    if (!try ownDir(arena, io, base)) return null;
    const current = @divFloor(now_s, generation_s);
    var dir = try Io.Dir.cwd().openDir(io, base, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var old: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const g = std.fmt.parseInt(i64, e.name, 10) catch continue;
        if (g < current - 1) try old.append(arena, try arena.dupe(u8, e.name));
    }
    for (old.items) |name| dir.deleteTree(io, name) catch {};
    const path = try std.fmt.allocPrint(arena, "{s}/{d}", .{ base, current });
    return if (try ownDir(arena, io, path)) path else null;
}

/// Makes `path`, `0700`, if it isn't there; whether it is then a directory, not a link, of
/// this user's that no one else may enter.
fn ownDir(arena: Allocator, io: Io, path: []const u8) !bool {
    Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return false,
    };
    return process.privateDir(arena, path);
}

/// Links the case's shared caches, under `cache` (its `XDG_CACHE_HOME`), to
/// those of `shared`; the rest, `deps/` and `store-v1/`, stays the case's own.
fn shareCCache(arena: Allocator, io: Io, cache: []const u8, shared: []const u8) !void {
    const kova = try std.fs.path.join(arena, &.{ cache, "kova" });
    try Io.Dir.cwd().createDirPath(io, kova);
    for (shared_dirs) |sub| {
        const target = try std.fs.path.join(arena, &.{ shared, @tagName(sub) });
        const link = try std.fs.path.join(arena, &.{ kova, @tagName(sub) });
        Io.Dir.cwd().symLink(io, target, link, .{ .is_directory = true }) catch |err| {
            if (sub != .bodies) return err;
        };
    }
}

/// A build that compiles `std`'s C with the flags some cases' builds give it: under a
/// sanitizer, for a program or a library (`-fPIC`), or plain for a library. A plain program
/// without C of its own links `std`'s C that `kova` was built with, and compiles none; one
/// with C compiles what it calls, which is left to it.
const Warm = struct {
    sanitize: ?[]const u8,
    library: bool,

    const all = [_]Warm{
        .{ .sanitize = "--sanitize", .library = false },
        .{ .sanitize = "--sanitize=thread", .library = false },
        .{ .sanitize = "--sanitize", .library = true },
        .{ .sanitize = "--sanitize=thread", .library = true },
        .{ .sanitize = null, .library = true },
    };

    fn index(sanitize: ?[]const u8, library: bool) usize {
        for (all, 0..) |w, i| {
            const same = if (w.sanitize) |s| sanitize != null and std.mem.eql(u8, s, sanitize.?) else sanitize == null;
            if (same and w.library == library) return i;
        }
        unreachable;
    }
};

/// Which of `Warm.all` the `lane`'s run of `cases` in `dir` builds: the sanitized lane's
/// programs; the ordinary lane's lines of `tests.txt` and `runs.txt` that name a sanitizer,
/// and its C hosts' libraries, each under a sanitizer `host.txt` names (`--sanitize` without
/// one); the plain libraries of the release lane's builds. Another `$CC` a case sets is its own.
fn warmsOf(arena: Allocator, io: Io, dir: Io.Dir, cases: []const []const u8, lane: Lane) ![Warm.all.len]bool {
    var out: [Warm.all.len]bool = @splat(false);
    if (lane == .@"sanitized-runtime") out[Warm.index("--sanitize", false)] = cases.len != 0;
    if (lane != .ordinary and lane != .@"release-compile") return out;
    for (cases) |name| {
        var case_dir = try dir.openDir(io, name, .{});
        defer case_dir.close(io);
        if (try caseFile(io, case_dir, "host.c")) {
            if (lane == .@"release-compile") {
                out[Warm.index(null, true)] = true;
                continue;
            }
            const runs = if (try caseFile(io, case_dir, "host.txt")) try case_dir.readFileAlloc(io, "host.txt", arena, .unlimited) else "--sanitize";
            markSanitizers(runs, true, &out);
        }
        if (lane == .ordinary) for ([_][]const u8{ "tests.txt", "runs.txt" }) |file| {
            if (try caseFile(io, case_dir, file)) markSanitizers(try case_dir.readFileAlloc(io, file, arena, .unlimited), false, &out);
        };
    }
    return out;
}

/// Marks in `out` each sanitizer a line of `text` (`tests.txt`, `runs.txt`, `host.txt`) names.
fn markSanitizers(text: []const u8, library: bool, out: *[Warm.all.len]bool) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "#")) continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        while (words.next()) |word| for ([_][]const u8{ "--sanitize", "--sanitize=thread" }) |s| {
            if (std.mem.eql(u8, word, s)) out[Warm.index(s, library)] = true;
        };
    }
}

test warmsOf {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "host", "thread_host", "tests" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "host/host.c", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "thread_host/host.c", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "thread_host/host.txt", .data = "# not --sanitize\n--sanitize=thread\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tests/tests.txt", .data = "# --sanitize=thread\nA=1 --release --sanitize --name=x\n" });
    const cases: []const []const u8 = &.{ "host", "thread_host", "tests" };
    const ordinary = try warmsOf(arena, io, tmp.dir, cases, .ordinary);
    try std.testing.expectEqual([_]bool{ true, false, true, true, false }, ordinary);
    try std.testing.expectEqual([_]bool{ false, false, false, false, true }, try warmsOf(arena, io, tmp.dir, cases, .@"release-compile"));
    try std.testing.expectEqual([_]bool{ true, false, false, false, false }, try warmsOf(arena, io, tmp.dir, cases[2..], .@"sanitized-runtime"));
    try std.testing.expectEqual(@as([5]bool, @splat(false)), try warmsOf(arena, io, tmp.dir, cases, .@"checked-heap"));
}

/// Before the run's cases start, builds what `warmsOf` says they will, each with the C of
/// every module of `std` (`native_protocol.every_std_c`), into `shared` (`sharedCCache`), so
/// a case's time counts no C it shares, only its own: where the cache is cold, as on a new
/// machine, the first case that needs `std::crypto`'s C under a sanitizer would compile it,
/// most of a minute of CPU on a slow one. Each build reports its time on `err`, and is the
/// run's, not a case's. A build done once for this `kova`, `$CC` and `$PATH` leaves a stamp in
/// `shared`, so another run, as the next chunk of a lane, starts at once; runs at once wait on
/// it, not each compiling the same. One that fails is said on `err`, leaves no stamp, and
/// doesn't stop the run: its cases compile the C they need themselves, as before, and fail
/// on their own where the machine can't; one build of every module's C can fail where no
/// case's would (a module none of them calls, under a sanitizer on another OS), and would
/// otherwise fail every case of the run.
pub fn warmSharedC(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, err: *Io.Writer, kova: []const u8, dir: Io.Dir, cases: []const []const u8, lane: Lane, scratch: []const u8, shared: []const u8) !void {
    const wanted = try warmsOf(arena, io, dir, cases, lane);
    if (std.mem.indexOfScalar(bool, &wanted, true) == null) return;
    const root = try std.fs.path.join(arena, &.{ scratch, "warm" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ root, "library/src" }));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "main.kova" }), .data = "fn main() {}\n" });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "library/kova.toml" }), .data = "name = \"warm\"\nversion = \"0.1.0\"\n" });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "library/src/warm.kova" }), .data = "// Does nothing.\nexport fn warm_nothing() {}\n" });
    const cache = try std.fs.path.join(arena, &.{ root, "cache" });
    try shareCCache(arena, io, cache, shared);
    var env = try environ.clone(arena);
    try env.put("XDG_CACHE_HOME", cache);
    try env.put("TMPDIR", root);
    try env.put("LC_ALL", "C");
    try env.put(native_protocol.every_std_c, "1");
    // What the stamps are of: the objects a build makes are of `kova`'s `std` and of the C
    // compiler `$CC` and `$PATH` find.
    const stat = try cwd.statFile(io, kova, .{});
    var key: std.hash.Wyhash = .init(0);
    key.update(std.mem.asBytes(&stat.inode));
    key.update(std.mem.asBytes(&stat.size));
    key.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    for ([_][]const u8{ "CC", "PATH" }) |name| {
        key.update(environ.get(name) orelse "");
        key.update("\x00");
    }
    for (Warm.all, wanted, 0..) |w, want, i| if (want) {
        var one = key;
        one.update(std.mem.asBytes(&i));
        const stamp = try std.fmt.allocPrint(arena, "{s}/warm-{x:0>16}", .{ shared, one.final() });
        const held = try cwd.createFile(io, stamp, .{ .read = true, .truncate = false, .lock = .exclusive });
        defer held.close(io);
        if ((try held.stat(io)).size != 0) continue;
        const out_dir = try std.fmt.allocPrint(arena, "--out-dir={s}/out-{d}", .{ root, i });
        const argv = try std.mem.concat(arena, []const u8, &.{
            &.{ kova, "build", out_dir, "--release" },
            if (w.sanitize) |s| &.{s} else &.{},
            &.{try std.fs.path.join(arena, &.{ root, if (w.library) "library" else "main.kova" })},
        });
        const sample: timing.Sample = .start(io, .children);
        const result = try temp.run(arena, io, .{ .argv = argv, .cwd = .{ .path = root }, .environ_map = &env });
        const cost = sample.elapsed(io);
        const shown = try std.fmt.allocPrint(arena, "build --release{s}{s} ({s})", .{ if (w.sanitize != null) " " else "", w.sanitize orelse "", if (w.library) "a library" else "a program" });
        if (!result.term.success()) {
            try err.print("shared C: `kova {s}` failed ({f}); its cases compile their own:\n{s}{s}", .{ shown, result.term, result.stdout, result.stderr });
            continue;
        }
        try err.print("shared C: `kova {s}`: {d:.1}s wall, {d:.1}s CPU\n", .{ shown, Pool.seconds(cost.wall_us), Pool.seconds(cost.cpu_us orelse 0) });
        try held.writeStreamingAll(io, "built\n");
    };
    try err.flush();
}

test "warmSharedC: a failing build leaves the C to the cases" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "shared");
    const shared = try std.fs.path.join(arena, &.{ root, "shared" });
    // A `kova` whose every build fails, as one would where only the build of every module's
    // C does (a module no case of the run calls), or where the machine can't build the flags.
    try tmp.dir.writeFile(io, .{ .sub_path = "kova", .data = "#!/bin/sh\necho refused >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    var said: Io.Writer.Allocating = .init(arena);
    // Two runs, each with its scratch, sharing the cache.
    for ([_][]const u8{ "run1", "run2" }) |run| {
        try tmp.dir.createDirPath(io, run);
        try warmSharedC(arena, io, &env, &said.writer, try std.fs.path.join(arena, &.{ root, "kova" }), tmp.dir, &.{"case"}, .@"sanitized-runtime", try std.fs.path.join(arena, &.{ root, run }), shared);
    }
    // Said each time, and no stamp: the next run tries again.
    try std.testing.expectEqual(2, std.mem.count(u8, said.written(), "refused"));
    var stamps: usize = 0;
    var dir = try tmp.dir.openDir(io, "shared", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| if (std.mem.startsWith(u8, e.name, "warm-")) {
        stamps += 1;
        try std.testing.expectEqual(0, (try dir.statFile(io, e.name, .{})).size);
    };
    try std.testing.expectEqual(1, stamps);
}

pub fn checkCgroupsOrReport(init: std.process.Init, name: []const u8, out: *Io.Writer) !?[]const u8 {
    return checkCgroups(init, name, out) catch |err| {
        try out.print("cases: {s} ({t}){s}\n", .{ case_group.requirement, err, case_group.remedy });
        try out.flush();
        return null;
    };
}

fn checkCgroups(init: std.process.Init, name: []const u8, out: *Io.Writer) ![]const u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const root = try case_group.root(a, io);
    const leaf = try std.fs.path.join(a, &.{ root, name });
    try case_group.enter(io, leaf);
    errdefer case_group.leave(io, leaf) catch {};
    const usage = try case_group.watch(init, leaf, 0, &.{case_group.probe});
    if (!usage.term.success() or usage.limit != null) {
        // What the probe saw, so a host that fails it shows why.
        try out.print("cases: the probe `{s}` in {s}: {f}, limit {?t}, {d} CPU us, {d} wall us\n", .{ case_group.probe, leaf, usage.term, usage.limit, usage.cpu_us, usage.wall_us });
        return error.CgroupProbeFailed;
    }
    try case_group.leave(io, leaf);
    return root;
}

pub fn watchCase(init: std.process.Init, out: *Io.Writer, leaf: []const u8, meter: []const u8, parent_arg: []const u8, argv: []const []const u8) !u8 {
    const io = init.io;
    const signals: temp.SignalScope = .init();
    defer signals.deinit(out);
    const usage = watchIn(init, leaf, parent_arg, argv) catch |err| {
        // The coordinator fails the case with this line (`runGuarded`).
        var buf: [256]u8 = undefined;
        var w = Io.File.stderr().writerStreaming(io, &buf);
        w.interface.print("cases: the case's watchdog failed: {t}\n", .{err}) catch {};
        w.interface.flush() catch {};
        return 1;
    };
    timing.emit(io, meter, usage);
    return 0;
}

fn watchIn(init: std.process.Init, leaf: []const u8, parent_arg: []const u8, argv: []const []const u8) !case_group.Usage {
    try case_group.enter(init.io, leaf);
    errdefer case_group.leave(init.io, leaf) catch {};
    const usage = try case_group.watch(init, leaf, try std.fmt.parseInt(process.Pid, parent_arg, 10), argv);
    try case_group.leave(init.io, leaf);
    return usage;
}

/// Runs cases, each in a runner of its own (`runOne`), `jobs` at once, and prints each
/// case's report in the order of the cases, as soon as it and those before it are done, so
/// the output is the same with any `jobs`.
pub const Pool = struct {
    io: Io,
    out: *Io.Writer,
    /// Ordered case diagnostics and timing notes.
    err: *Io.Writer,
    /// The runner, `kova` and the case directory, the start of each case's command line.
    argv: []const []const u8,
    jobs: usize,
    scratch: []const u8 = "",
    cgroup_root: []const u8 = "",
    times: ?*Io.Writer = null,
    slowest: usize = 0,

    const Job = struct {
        name: []const u8,
        argv: []const []const u8,
        slot: usize = 0,
        /// What the case's runner printed, and its tally, once `done` is set.
        report: []const u8 = "",
        tally: Tally = .{},
        err: ?anyerror = null,
        done: Io.Event = .unset,
        timing: ?CaseTiming = null,
        gate: ?GateRow = null,
        blocker: []const u8 = "",
    };

    const Gate = struct {
        writer: *Io.Writer,
        classes: []const GateClass,
        lane: Lane,
        written_total: ?*WrittenTotal = null,
    };
    pub const native_available = host.target.codegen();

    /// Runs `cases` with `flags` and the runner's `extra`, and returns the
    /// sum of their tallies. With more than one job at once, the cases with the most
    /// `builds` start first, so the slowest don't start last and end the run late; the rest
    /// in the order of `cases`.
    pub fn run(p: Pool, arena: Allocator, flags: []const []const u8, cases: []const []const u8, builds: ?[]const usize, gate: ?Gate) !Tally {
        const jobs = try arena.alloc(Job, cases.len);
        for (jobs, cases, 0..) |*j, path, i| {
            const name = std.fs.path.basename(path);
            j.* = .{ .name = name, .slot = i, .argv = try std.mem.concat(arena, []const u8, &.{ p.argv, flags, &.{try std.fmt.allocPrint(arena, "--case={s}", .{path})} }) };
            if (gate) |g| {
                j.gate = .{ .case = name, .class = g.classes[i] };
                if (g.lane == .@"written-static") j.gate.?.written_static = .{};
                // A supplemental lane runs every case's other actions and leaves its sanitizer and
                // C host actions to the ordinary pass (`Runner.leaves`).
                if (g.lane != .ordinary and g.lane != .check and !native_available) j.argv = &.{};
            }
        }
        const order = try arena.alloc(usize, cases.len);
        for (order, 0..) |*o, i| o.* = i;
        if (p.jobs > 1) if (builds) |b| std.sort.block(usize, order, b, struct {
            fn more(counts: []const usize, x: usize, y: usize) bool {
                return counts[x] > counts[y];
            }
        }.more);
        var next: std.atomic.Value(usize) = .init(0);
        const workers = @min(p.jobs, jobs.len);
        var group: Io.Group = .init;
        defer group.cancel(p.io);
        // Set before the cancelation, which a case may swallow (a `catch {}`): a stopped run
        // starts no other case.
        var stopped: std.atomic.Value(bool) = .init(false);
        errdefer stopped.store(true, .release);
        for (0..workers) |_| try group.concurrent(p.io, work, .{ p, arena, jobs, order, &next, &stopped });
        var total: Tally = .{};
        var times_writer = p.times;
        for (jobs) |*j| {
            try j.done.wait(p.io);
            if (j.err) |e| return e;
            try p.out.writeAll(j.report);
            try p.out.flush();
            if (j.blocker.len != 0) {
                try p.err.print("{s}: {s}\n", .{ j.name, j.blocker });
                try p.err.flush();
            }
            total.add(j.tally);
            if (gate) |g| {
                if (g.written_total) |written| written.add(j.gate.?.written_static.?);
                try j.gate.?.write(g.writer);
            }
            if (times_writer) |w| writeLane(TimeRow{ .case = j.name, .timing = j.timing }, w) catch {
                // The caller reports the receipt's write error after the usual summary.
                times_writer = null;
            };
        }
        try group.await(p.io);
        p.reportTimes(arena, jobs) catch {};
        return total;
    }

    fn reportTimes(p: Pool, arena: Allocator, jobs: []const Job) !void {
        const warn_us = @divExact(case_group.cpu_seconds * 2 * std.time.us_per_s, 3);
        for (jobs) |j| {
            const cpu = measure(j.timing, .cpu_us) orelse 0;
            if (cpu > warn_us) try p.err.print("near limit: {s} {d:.1}s CPU\n", .{ j.name, seconds(cpu) });
        }
        if (p.slowest != 0) {
            var ranked: std.ArrayList(*const Job) = .empty;
            for ([_]Metric{ .wall_us, .cpu_us }) |metric| {
                ranked.clearRetainingCapacity();
                for (jobs) |*j| if (measure(j.timing, metric) != null) try ranked.append(arena, j);
                // Stable, so tied times retain case-name order.
                std.mem.sort(*const Job, ranked.items, metric, slower);
                try p.err.print("slowest by {s}:\n", .{if (metric == .wall_us) "wall" else "CPU"});
                for (ranked.items[0..@min(p.slowest, ranked.items.len)]) |j| {
                    try p.err.print("  {s} {d:.3}s\n", .{ j.name, seconds(measure(j.timing, metric).?) });
                }
            }
        }
        try p.err.flush();
    }

    const Metric = enum { wall_us, cpu_us };

    fn measure(cost: ?CaseTiming, metric: Metric) ?i64 {
        const c = cost orelse return null;
        return switch (metric) {
            .wall_us => c.wall_us,
            .cpu_us => c.cpu_us,
        };
    }

    fn slower(metric: Metric, a: *const Job, b: *const Job) bool {
        return measure(a.timing, metric).? > measure(b.timing, metric).?;
    }

    fn seconds(us: i64) f64 {
        return @as(f64, @floatFromInt(us)) / std.time.us_per_s;
    }

    fn work(p: Pool, arena: Allocator, jobs: []Job, order: []const usize, next: *std.atomic.Value(usize), stopped: *const std.atomic.Value(bool)) void {
        while (!stopped.load(.acquire)) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= jobs.len) return;
            const j = &jobs[order[i]];
            p.runJob(arena, j) catch |err| {
                j.err = err;
            };
            j.done.set(p.io);
        }
    }

    /// A runner that fails, as one that returns an error, fails its case, not the whole run.
    fn runJob(p: Pool, arena: Allocator, j: *Job) !void {
        if (j.argv.len == 0) return;
        const result = if (builtin.is_test and p.cgroup_root.len == 0)
            try temp.run(arena, p.io, .{ .argv = j.argv })
        else
            try p.runGuarded(arena, j);
        const cut_at = std.mem.indexOfScalar(u8, result.stderr, '\n');
        const trailer = if (cut_at) |i| result.stderr[i + 1 ..] else "";
        j.tally, j.report = try jobResult(arena, j.name, result, if (cut_at) |i| result.stderr[0 .. i + 1] else result.stderr);
        if (j.tally.declined != 0) j.blocker = std.mem.trimEnd(u8, trailer, "\n");
        if (j.gate) |*row| {
            row.timing = j.timing;
            row.first_blocker = if (j.blocker.len != 0) j.blocker else null;
            if (row.written_static != null) {
                const detail = std.json.parseFromSliceLeaky(WrittenLane, arena, trailer, .{}) catch null;
                row.written_static = detail orelse WrittenLane{};
                row.written_static.?.finish(j.tally.failed != 0 or detail == null);
                row.status = switch (row.written_static.?.status) {
                    .@"not-run" => .@"not-run",
                    .passed => .pass,
                    .declined => .decline,
                    .failed => .fail,
                };
                row.first_blocker = row.written_static.?.first_blocker;
                j.tally.failed = @intFromBool(row.status == .fail);
            } else row.status = if (j.tally.declined != 0) .decline else if (j.tally.failed != 0) .fail else if (j.tally.absent != 0 or j.tally.not_run != 0) .@"not-run" else .pass;
        }
    }

    fn runGuarded(p: Pool, a: Allocator, j: *Job) !std.process.RunResult {
        if (!case_group.supported) return error.CgroupV2Required;
        try temp.checkInterrupted();
        const io = p.io;
        const cwd = Io.Dir.cwd();
        const name = try std.fmt.allocPrint(a, "{s}-{d}", .{ std.fs.path.basename(p.scratch), j.slot });
        const leaf = try std.fs.path.join(a, &.{ p.cgroup_root, name });
        const job_dir = try std.fs.path.join(a, &.{ p.scratch, name });
        try cwd.createDir(io, job_dir, .fromMode(0o700));
        defer cwd.deleteTree(io, job_dir) catch {};
        const stdout_path = try std.fs.path.join(a, &.{ job_dir, "stdout" });
        const stderr_path = try std.fs.path.join(a, &.{ job_dir, "stderr" });
        const meter = try std.fs.path.join(a, &.{ job_dir, "usage.json" });
        const stdout = try cwd.createFile(io, stdout_path, .{ .exclusive = true });
        defer stdout.close(io);
        const stderr = try cwd.createFile(io, stderr_path, .{ .exclusive = true });
        defer stderr.close(io);
        const worker = try std.mem.concat(a, []const u8, &.{ j.argv, &.{try std.fmt.allocPrint(a, case_work_flag ++ "{s}", .{job_dir})} });
        const argv = try std.mem.concat(a, []const u8, &.{
            &.{ j.argv[0], watch_flag, leaf, meter, try std.fmt.allocPrint(a, "{d}", .{process.id()}) }, worker,
        });
        var watch = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .{ .file = stdout }, .stderr = .{ .file = stderr } });
        // Unlike the worker's own capture, these files cannot hold a pipe open
        // if a detached descendant survives an unexpected watchdog crash.
        const slot = temp.track(&watch, true);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        var left: Io.Writer.Allocating = .init(a);
        const term = watch.wait(io) catch |err| {
            temp.untrack(slot);
            watch.kill(io);
            try case_group.remove(io, leaf, &left.writer);
            return err;
        };
        temp.untrack(slot);
        // A group that outlives this kill too stays behind: the next case's has another name.
        const removed = case_group.remove(io, leaf, &left.writer);
        try temp.checkInterrupted();
        const err_text = try cwd.readFileAlloc(io, stderr_path, a, .unlimited);
        const usage = timing.read(case_group.Usage, a, io, meter);
        if (!term.success() or usage == null or std.meta.isError(removed)) {
            // Fails this case alone: the others run on.
            return .{
                .term = .{ .exited = 0 },
                .stderr = try std.fmt.allocPrint(a, "{f}", .{Tally{ .failed = 1 }}),
                .stdout = try std.fmt.allocPrint(a, "FAIL {s}: its watchdog failed, exit: {s}\n{s}{s}{s}\n", .{
                    j.name,
                    try status(a, term),
                    err_text,
                    left.written(),
                    if (removed) |_| "" else |err| try std.fmt.allocPrint(a, "cases: the runner couldn't end the case's processes: {t}\n", .{err}),
                }),
            };
        }
        const actions = try std.fs.path.join(a, &.{ job_dir, "actions.json" });
        const cost = usage.?;
        j.timing = .{ .cpu_us = cost.cpu_us, .wall_us = cost.wall_us, .actions = timing.read([]const ActionTiming, a, io, actions) orelse &.{} };
        if (cost.limit) |limit| {
            const path = try std.fs.path.join(a, &.{ job_dir, active_action });
            const action = cwd.readFileAlloc(io, path, a, .unlimited) catch "";
            return .{
                .term = .{ .exited = 0 },
                .stderr = try std.fmt.allocPrint(a, "{f}", .{Tally{ .failed = 1 }}),
                .stdout = try std.fmt.allocPrint(a, "FAIL {s}: {s} limit ({d} s) exceeded\n  active action: {s}\n{s}\n", .{
                    j.name,
                    if (limit == .cpu) "CPU" else "wall (hang watchdog)",
                    if (limit == .cpu) case_group.cpu_seconds else case_group.wall_seconds,
                    if (action.len != 0) action else "none recorded (outside an action or unavailable)",
                    err_text,
                }),
            };
        }
        return .{ .term = cost.term, .stdout = try cwd.readFileAlloc(io, stdout_path, a, .unlimited), .stderr = err_text };
    }

    fn jobResult(arena: Allocator, name: []const u8, result: std.process.RunResult, stderr: []const u8) !struct { Tally, []const u8 } {
        if (Tally.parse(stderr)) |t| {
            const code: u8 = if (t.declined != 0) native_protocol.decline_status else 0;
            if (result.term == .exited and result.term.exited == code) return .{ t, result.stdout };
        }
        return .{ .{ .failed = 1 }, try std.fmt.allocPrint(arena, "{s}FAIL {s}: its runner failed, exit: {s}\n{s}\n", .{ result.stdout, name, try status(arena, result.term), result.stderr }) };
    }
};

test "case timing ranks case costs by each metric and warns on CPU only" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const pool: Pool = .{ .io = std.testing.io, .out = undefined, .err = &out.writer, .argv = &.{}, .jobs = 1, .slowest = 1 };
    try pool.reportTimes(arena, &.{
        .{ .name = "cpu", .argv = &.{}, .timing = .{ .wall_us = 1_000_000, .cpu_us = 83_100_000, .actions = &.{} } },
        .{ .name = "skipped", .argv = &.{} },
        .{
            .name = "wall",
            .argv = &.{},
            .timing = .{ .wall_us = 100_000_000, .cpu_us = 1_000_000, .actions = &.{} },
        },
    });
    try std.testing.expectEqualStrings("near limit: cpu 83.1s CPU\nslowest by wall:\n  wall 100.000s\nslowest by CPU:\n  cpu 83.100s\n", out.written());
}

test Pool {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A runner whose case `hang` passes the limit each time it runs, and `slow` the first
    // time in the directory `$1`.
    const runner =
        \\case $2 in
        \\--case=hang) echo 'FAIL hang'; echo 'tally 1 0 0 0 0 0' >&2 ;;
        \\--case=slow) if mkdir "$1/slow" 2>/dev/null; then echo 'FAIL slow'; echo 'tally 1 0 0 0 0 0' >&2; else echo 'tally 0 0 0 0 0 0' >&2; fi ;;
        \\*) echo 'tally 0 0 0 0 0 0' >&2 ;;
        \\esac
    ;
    const cases = [_][]const u8{ "a", "hang", "slow", "z" };
    for ([_]usize{ 1, 3 }) |jobs| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(arena);
        var err: Io.Writer.Allocating = .init(arena);
        const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const pool: Pool = .{
            .io = io,
            .out = &out.writer,
            .err = &err.writer,
            .argv = &.{ "sh", "-c", runner, "sh", path },
            .jobs = jobs,
        };
        const total = try pool.run(arena, &.{}, &cases, null, null);
        try std.testing.expectEqualStrings("FAIL hang\nFAIL slow\n", out.written());
        try std.testing.expectEqualStrings("", err.written());
        try std.testing.expectEqual(2, total.failed);
    }
}

test sharedCCache {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const base = try std.fs.path.join(arena, &.{ root, "base" });
    const fallback = try std.fs.path.join(arena, &.{ root, "run" });
    const now = 100 * generation_s;
    try tmp.dir.createDir(io, "base", .fromMode(0o700));
    try tmp.dir.createDirPath(io, "base/98/obj");
    try tmp.dir.createDirPath(io, "base/99/obj");
    const shared = try sharedCCache(arena, io, base, fallback, now);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ base, "100" }), shared);
    // The generation before stays for a run that started in it; older ones go.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "base/98", .{}));
    try tmp.dir.access(io, "base/99/obj", .{});

    // Deleting the case leaves all shared entries in place.
    try tmp.dir.createDirPath(io, "case/cache");
    try shareCCache(arena, io, try std.fs.path.join(arena, &.{ root, "case/cache" }), shared);
    inline for (shared_dirs) |sub| try tmp.dir.writeFile(io, .{ .sub_path = "case/cache/kova/" ++ @tagName(sub) ++ "/a", .data = "" });
    try tmp.dir.deleteTree(io, "case");
    inline for (shared_dirs) |sub| try tmp.dir.access(io, "base/100/" ++ @tagName(sub) ++ "/a", .{});

    // An unusable body store must not prevent a run, even without a linked cache.
    try tmp.dir.deleteTree(io, "base/100/bodies");
    try tmp.dir.writeFile(io, .{ .sub_path = "base/100/bodies", .data = "" });
    try std.testing.expectEqualStrings(shared, try sharedCCache(arena, io, base, fallback, now));

    // A base that isn't the user's alone gives the run's own.
    try tmp.dir.symLink(io, "base", "link", .{ .is_directory = true });
    try tmp.dir.createDir(io, "open", .default_dir);
    try tmp.dir.setFilePermissions(io, "open", .fromMode(0o755), .{});
    for ([_][]const u8{ "link", "open" }) |name| {
        const other = try std.fs.path.join(arena, &.{ root, name });
        try std.testing.expectEqualStrings(fallback, try sharedCCache(arena, io, other, fallback, now));
    }
    try tmp.dir.access(io, "run/std-c", .{});

    // A case that names or sizes a cache keeps a cache of its own; one that only empties
    // the variables names none, and shares.
    for ([_][]const u8{ "# HOME=x\nmain\n", "main\nHOME= XDG_CACHE_HOME= main\n", "HOME='' main\n" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "runs.txt", .data = text });
        try std.testing.expect(!try testsCache(arena, io, tmp.dir));
    }
    for ([_][]const u8{ "HOME=x main\n", "XDG_CACHE_HOME=/tmp/c main\n", "KOVA_CACHE_MIB= main\n", "HOME= KOVA_CACHE_MIB=1 main\n" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "runs.txt", .data = text });
        try std.testing.expect(try testsCache(arena, io, tmp.dir));
    }
}

/// `--case=NAME`: runs the case `name` of the case directory `dir_path` alone, in a
/// temporary directory of its own, which its tests and runs see as `TMPDIR`. Prints its
/// report, with its `Tally` and any lane detail on stderr and timing in a side file. Its C
/// objects come from and go to `c_cache` (`sharedCCache`), unless it tests the cache.
pub fn runOne(init: std.process.Init, out: *Io.Writer, kova: []const u8, dir_path: []const u8, name: []const u8, mode: Mode, work: []const u8, c_cache: ?[]const u8) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var actions: std.ArrayList(ActionTiming) = .empty;
    const time_path = try std.fs.path.join(arena, &.{ work, "actions.json" });
    defer timing.emit(io, time_path, actions.items);
    const signals: temp.SignalScope = .init();
    defer signals.deinit(out);
    const tmp = try std.fs.path.join(arena, &.{ work, "tmp" });
    try Io.Dir.cwd().createDir(io, tmp, .fromMode(0o700));
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};

    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    // Every run of kova and git sees the machine through this, and through the case's own,
    // which adds where its repositories are (see `caseEnv`).
    var env = try init.environ_map.clone(arena);
    // The receipt controls belong to the runner, not the compiler or fixture.
    if (env.contains(trace.env_name)) {
        _ = env.swapRemove(trace.env_name);
        _ = env.swapRemove(trace.emission_env);
        _ = env.swapRemove(trace.placement_env);
        _ = env.swapRemove(trace.commands_env);
        _ = env.swapRemove(trace.reference_env);
    }
    const cache = try std.fmt.allocPrint(arena, "{s}/cache", .{tmp});
    try env.put("XDG_CACHE_HOME", cache);
    const io_note = io_note: {
        var case_dir = try dir.openDir(io, name, .{});
        defer case_dir.close(io);
        if (c_cache) |shared| {
            // Prefix passes share the body store across cache settings. They
            // never run the tests.txt or runs.txt lines that change cache paths.
            if (env.contains("KOVA_INTERNAL_STD_PREFIX_DIFF") or !try testsCache(arena, io, case_dir)) try shareCCache(arena, io, cache, shared);
        }
        break :io_note try caseFile(io, case_dir, "io-note.txt");
    };
    // Keep the observed TMPDIR distinct from caches, repos and runner work files.
    const program_tmp = if (init.environ_map.contains(trace.env_name) and init.environ_map.contains(trace.commands_env)) command: {
        const path = try std.fs.path.join(arena, &.{ tmp, "program" });
        try Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
        break :command path;
    } else tmp;
    try env.put("TMPDIR", program_tmp);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    // The C compiler's errors, which a case shows (`tests/cases/c-abi/err_c_compiler`), in one language
    // and with one kind of quote whatever the machine's locale: GCC's `‘labs’` is `'labs'` here.
    try env.put("LC_ALL", "C");
    // A case's stack is what `kova` gives, whatever started the runner: `zig build` raises its
    // own limit (46 MiB), which its children inherit and `kova` would keep, so the runner sets a
    // shell's 8 MiB, which `kova`'s start-up raises to its binary's 16. A stack overflow's trace
    // counts the frames that fit (`tests/cases/tooling/dev_trace_overflow`).
    process.stackLimit(8 << 20);

    var blocker: ?[]const u8 = null;
    var written_detail: WrittenLane = .{};
    const tally: Tally = tally: {
        // A target's lane on a machine of that target builds the case's C with this
        // machine's compiler, whose headers the case needs; elsewhere the lane's builds
        // don't read them.
        const native_target = if (mode.target) |t| t.eql(host.target) else false;
        const missing = try absentNeed(arena, io, dir, name, tmp, init.environ_map, mode.lane == .@"written-static" and !native_target, mode.target orelse host.target);
        if (missing) |why| {
            try out.print("skip {s}: {s}, which its `needs.txt` names; expected.txt kept\n", .{ name, why });
            break :tally .{ .absent = 1 };
        }
        const case_dir = try dir.openDir(io, name, .{ .iterate = true });
        defer case_dir.close(io);
        const target = @import("case_files.zig").caseTarget(arena, io, case_dir) catch |err| switch (err) {
            error.MultipleCaseTargets, error.MissingCaseTarget => {
                try out.print("FAIL {s}: expected kova.toml or one standalone file pair\n", .{name});
                break :tally .{ .failed = 1 };
            },
            else => return err,
        };
        var r: Runner = .{
            .target = target,
            .arena = arena,
            .io = io,
            .out = out,
            .kova = kova,
            .show_io_note = io_note,
            .tmp = tmp,
            .env = &env,
            .update = mode.update,
            .lane = mode.lane,
            .written_lane = mode.lane == .@"written-static",
            .build_for = mode.target,
            .exec_runner = if (mode.target) |t| if (t.eql(host.target)) "" else init.environ_map.get(target_runner) orelse return error.MissingTargetRunner else "",
            .actions = &actions,
            .time_path = time_path,
            .active_path = try std.fs.path.join(arena, &.{ work, active_action }),
            .trace = if (init.environ_map.get(trace.env_name)) |root| .{
                .root = try std.fs.path.join(arena, &.{ root, name }),
                .mode = if (init.environ_map.contains(trace.emission_env)) .emission else if (init.environ_map.contains(trace.placement_env)) .placement else if (init.environ_map.contains(trace.commands_env)) .scoreboard else .command,
                .commands = init.environ_map.get(trace.commands_env) orelse "",
                .reference = if (init.environ_map.get(trace.reference_env)) |reference| try std.fs.path.join(arena, &.{ reference, name }) else null,
            } else null,
        };
        const outcome = (if (r.written_lane) runWrittenCase(&r, dir, name) else switch (mode.lane) {
            .@"release-compile" => runCompileCase(&r, dir, name),
            .check => runCheckCase(&r, dir, name),
            else => runCase(&r, dir, name),
        }) catch |err| if (r.written_lane) failed: {
            try out.print("FAIL {s}: written lane: {t}\n", .{ name, err });
            break :failed .failed;
        } else return err;
        blocker = r.blocker;
        written_detail = r.written_detail;
        if (blocker != null) try out.print("FAIL {s}: native decline (exit 125); expected.txt kept\n", .{name});
        break :tally .{
            .failed = @intFromBool(outcome == .failed or blocker != null),
            .declined = @intFromBool(blocker != null),
            .not_run = @intFromBool(outcome == .not_run),
            .written = @intFromBool(outcome == .written),
            .unbuilt = @intFromBool(r.unbuilt),
        };
    };
    try out.flush();
    var buf: [64]u8 = undefined;
    var stderr_writer: Io.File.Writer = .initStreaming(.stderr(), io, &buf);
    try stderr_writer.interface.print("{f}", .{tally});
    if (mode.lane == .@"written-static") try writeLane(written_detail, &stderr_writer.interface);
    if (blocker) |line| try stderr_writer.interface.print("{s}\n", .{line});
    try stderr_writer.interface.flush();
    return if (blocker != null) native_protocol.decline_status else 0;
}
