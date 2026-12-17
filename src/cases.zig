//! The case runner executes native test, program and host actions against expected.txt.
//! The ordinary pass runs every fixture action; a decline fails with status 125 and
//! never updates a snapshot. A failing case exits 1, a run the runner itself stopped
//! before its last case 3, with the report rows of the cases before it. `--list` prints
//! case classes as JSONL without running kova.
//! `--filter=a,b` selects cases by name substring, or `=a` by whole name (none is an error).
//!
//! Each case runs in a worker of its own, with
//! its own temporary directory, `TMPDIR`, deadline and output; `--jobs=N` of them at once,
//! the CPU count by default (`-Djobs=N`). Each case's report is printed whole, in the order
//! of the cases' names, so the output is the same with any `N`; `--jobs=1` runs the cases
//! one at a time, in that order. The cases share `obj/`, `std-c/` and the optional `bodies/`
//! across runs (see `sharedCCache` in `cases/pool.zig`). The run compiles `std` C before its
//! cases start (`warmSharedC`), so no case's time counts it. Other cache entries are private to the case,
//! as are all entries when a case names or sizes a cache of its own (`testsCache`).
//!
//! `--times=FILE` creates an ordinary-lane JSONL receipt, one row per case in name order.
//! `--report=FILE` adds each case's class and verdict (`pass`, `fail`, `decline`,
//! `not-run`). Use it with `--mode=checked-heap`, `--mode=sanitized-runtime` or
//! `--mode=written-static` to report supplemental checks; these leave to the ordinary pass what
//! runs alike in every lane (`Runner.leaves`). `--mode=written-static --target=NAME` builds the
//! programs and the default tests for that target (`--target`) and runs them with
//! `KOVA_INTERNAL_RUNNER`'s words before them where it isn't the host's (`writtenTests`): a build or a run that stops at a limit the
//! compiler names for the target is "not yet", not a failure (`targetRefusal`, `standIn`). `--mode=release-compile` gives only the release
//! compilations of the ordinary pass (`runCompileCase`), `--mode=check` only `kova check`
//! (`runCheckCase`), with or without `--report`: the one lane of a host `kova` makes no
//! code for, where the others are refused. The `timing` object has:
//! `wall_us`, `cpu_us` (kernel CPU usage of the case worker and all descendants), and `actions`, each with `kind`, optional `variant`, and
//! `cost` (`wall_us` and `cpu_us`, in integer microseconds). A test action's optional
//! `fix_rechecks` uses the same cost fields and is included in `cost`. Action CPU covers waited-for children only.
//! `timing` is absent if a case does not run. `--slowest[=N]` ranks cases
//! by wall and CPU on stderr, default 10. `near limit` warns past two thirds of the CPU limit.
//! Receipt files must not exist yet.
//!
//! A case selects the package in its directory or its one standalone source/test pair.
//!
//! Case format: `tests/cases/README.md` at the repository root.
//!
//! Subjects:
//! - `src/cases/pool.zig` — Run supervised case workers and collect their results in case order.
//! - `src/cases/case_files.zig` — Read case metadata, parse fixture words and prepare local
//!   dependencies.
//! - `src/cases/actions.zig` — Run case tests, programs, pseudo-terminal sessions and C library hosts.
//! - `src/cases/checks.zig` — Compare snapshots and check formatting, fixes and case name rules.
//! - `src/cases/report.zig` — Format runner output and define the tally, lane and timing receipts.

const native_protocol = @import("native/report.zig");
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diff = @import("diff.zig");
const temp = @import("host/temp.zig");
const cflags = @import("cflags.zig");
const timing = @import("cases_time.zig");
const case_group = @import("host/case_group.zig");
const host = @import("host/target.zig");
const Target = @import("target.zig").Target;
const target_runner = @import("cases/actions.zig").target_runner;

const ctty = @import("cases/actions.zig").ctty;
const execWritten = @import("cases/actions.zig").execWritten;
const launchWritten = @import("cases/actions.zig").launchWritten;
const buildCounts = @import("cases/case_files.zig").buildCounts;
const caseFile = @import("cases/case_files.zig").caseFile;
const gateClasses = @import("cases/case_files.zig").gateClasses;
const Pool = @import("cases/pool.zig").Pool;
const case_work_flag = @import("cases/pool.zig").case_work_flag;
const c_cache_base = @import("cases/pool.zig").c_cache_base;
const c_cache_flag = @import("cases/pool.zig").c_cache_flag;
const sharedCCache = @import("cases/pool.zig").sharedCCache;
const trace = @import("cases/trace.zig");
const warmSharedC = @import("cases/pool.zig").warmSharedC;
const checkCgroupsOrReport = @import("cases/pool.zig").checkCgroupsOrReport;
const runOne = @import("cases/pool.zig").runOne;
const watchCase = @import("cases/pool.zig").watchCase;
const watch_flag = @import("cases/pool.zig").watch_flag;
const CaseClass = @import("cases/report.zig").CaseClass;
const Lane = @import("cases/report.zig").Lane;
const Mode = @import("cases/report.zig").Mode;
const Scope = @import("cases/report.zig").Scope;
const WrittenTotal = @import("cases/report.zig").WrittenTotal;
const writeLane = @import("cases/report.zig").writeLane;

/// Whether this process is a case's worker: the runner's command line with `case_work_flag`,
/// not that of an internal mode, as the watchdog's, which carries the worker's.
fn isWorker(args: []const [:0]const u8) bool {
    if (args.len < 4 or std.mem.startsWith(u8, args[1], "--")) return false;
    for (args[3..]) |arg| if (std.mem.startsWith(u8, arg, case_work_flag)) return true;
    return false;
}

/// Returns the exit status rather than calling `std.process.exit`, which would skip the
/// `defer` that deletes the temporary directory.
pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    const out = &stdout_writer.interface;
    const args = try init.minimal.args.toSlice(arena);
    // Before anything else, while it has one thread: the crash relay below starts one on macOS.
    if (isWorker(args)) case_group.limitWorker() catch |err| {
        // The case fails with this line; it never runs without its limits.
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "cases: the case's worker could not set its limits: {t}\n", .{err}) catch unreachable;
        Io.File.stderr().writeStreamingAll(io, line) catch {};
        return 127;
    };
    const lifeline = @import("host/lifeline.zig");
    if (args.len > 1 and std.mem.eql(u8, args[1], lifeline.guard_flag)) lifeline.guardMain(args);
    // A written program's runner relays through this binary (`launch.runnerArgs`).
    const launch = @import("host/launch.zig");
    if (launch.qemu_relays and args.len > 1 and std.mem.eql(u8, args[1], launch.qemu_flag)) try launch.execQemu(arena, args, init.minimal.environ);
    // Many case programs panic on purpose: no core dump waits for each.
    @import("host/process.zig").noCoreDumps();
    @import("host/crash_note.zig").quietCrashes();

    if (args.len == 2 and std.mem.eql(u8, args[1], "--check-cgroups")) {
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = try std.fmt.allocPrint(arena, "kova-probe-{x}", .{&random});
        if (try checkCgroupsOrReport(init, name, out) == null) return 2;
        try out.writeAll("cases: cgroup v2 containment ready\n");
        try out.flush();
        return 0;
    }
    if (args.len >= 6 and std.mem.eql(u8, args[1], watch_flag)) return watchCase(init, out, args[2], args[3], args[4], args[5..]);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "--ctty")) return ctty(io, out, args[2..]);
    if (Pool.native_available and args.len >= 4 and std.mem.eql(u8, args[1], "--run-written")) return launchWritten(arena, io, args[2], args[3..]);
    if (Pool.native_available and args.len >= 4 and std.mem.eql(u8, args[1], "--exec-written")) return execWritten(arena, io, args[2], args[3..]);
    const usage = "usage: cases <kova> <cases-dir> [--update] [--filter=a,b] [--jobs=N] [--slowest[=N]] [--list | --times=FILE | --report=FILE [--mode=checked-heap|sanitized-runtime|written-static [--target=NAME]|release-compile|check]]\n";
    if (args.len < 3) {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    }
    var mode: Mode = .{};
    var filter: ?[]const u8 = null;
    var jobs: ?usize = null;
    var one: ?[]const u8 = null;
    var case_work: ?[]const u8 = null;
    var c_cache: ?[]const u8 = null;
    var times_path: ?[]const u8 = null;
    var slowest: usize = 0;
    var report_path: ?[]const u8 = null;
    var list = false;
    for (args[3..]) |arg| {
        if (std.mem.eql(u8, arg, "--update")) {
            mode.update = true;
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            filter = arg["--filter=".len..];
        } else if (std.mem.startsWith(u8, arg, "--jobs=")) {
            jobs = std.fmt.parseInt(usize, arg["--jobs=".len..], 10) catch 0;
            if (jobs == 0) {
                try out.print("cases: `{s}`: --jobs takes the number of cases to run at once, at least 1\n" ++ usage, .{arg});
                try out.flush();
                return 2;
            }
        } else if (times_path == null and std.mem.startsWith(u8, arg, "--times=") and arg.len > "--times=".len) {
            times_path = arg["--times=".len..];
        } else if (std.mem.eql(u8, arg, "--slowest")) {
            slowest = 10;
        } else if (std.mem.startsWith(u8, arg, "--slowest=")) {
            slowest = std.fmt.parseInt(usize, arg["--slowest=".len..], 10) catch 0;
            if (slowest == 0) {
                try out.print("cases: `{s}`: --slowest takes a positive number of cases\n" ++ usage, .{arg});
                try out.flush();
                return 2;
            }
        } else if (report_path == null and std.mem.startsWith(u8, arg, "--report=") and arg.len > "--report=".len) {
            report_path = arg["--report=".len..];
        } else if (if (mode.lane == .ordinary) Lane.parse(arg) else null) |lane| {
            mode.lane = lane;
        } else if (std.mem.eql(u8, arg, "--list")) {
            list = true;
        } else if (std.mem.startsWith(u8, arg, "--case=")) {
            one = arg["--case=".len..];
        } else if (case_work == null and std.mem.startsWith(u8, arg, case_work_flag)) {
            case_work = arg[case_work_flag.len..];
        } else if (c_cache == null and std.mem.startsWith(u8, arg, c_cache_flag)) {
            c_cache = arg[c_cache_flag.len..];
        } else if (std.mem.cutPrefix(u8, arg, "--target=")) |name| {
            mode.target = Target.parse(name) orelse {
                try out.print("cases: `{s}` names no target; one of them, as `--target` takes it\n" ++ usage, .{arg});
                try out.flush();
                return 2;
            };
        } else {
            try out.print("cases: unknown argument `{s}`\n" ++ usage, .{arg});
            try out.flush();
            return 2;
        }
    }
    if ((mode.update and (mode.lane != .ordinary or list)) or
        (mode.lane != .ordinary and mode.lane != .check and one == null and report_path == null) or
        (one != null and (list or report_path != null or times_path != null or slowest != 0)) or
        (times_path != null and report_path != null) or
        (mode.target != null and mode.lane != .@"written-static") or
        (list and (report_path != null or times_path != null or slowest != 0)))
    {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    }
    if (mode.target) |t| if (!t.eql(host.target) and init.environ_map.get(target_runner) == null) {
        try out.print("cases: --target={s} needs {s}, the command that runs a program for it here, as `qemu-aarch64-static`\n", .{ t.name(), target_runner });
        try out.flush();
        return 2;
    };
    if (!Pool.native_available and !list and mode.lane != .check) {
        try out.print("cases: kova runs no program or test on {s} yet, so only `--mode=check` runs here\n", .{host.target.name()});
        try out.flush();
        return 2;
    }
    // Absolute, because each case runs with its own directory as the working directory.
    const kova = if (list) "" else try Io.Dir.cwd().realPathFileAlloc(io, args[1], arena);
    if (one) |path| {
        const root = if (std.fs.path.dirname(path)) |subject|
            try std.fs.path.join(arena, &.{ args[2], subject })
        else
            args[2];
        return runOne(init, out, kova, root, std.fs.path.basename(path), mode, case_work orelse return error.UnsupervisedCase, c_cache);
    }

    var dir = try Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer dir.close(io);
    var cases: std.ArrayList([]const u8) = .empty;
    var all: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
        defer sub.close(io);
        // Staged chunks are flat; the source tree groups cases by subject.
        if (try caseFile(io, sub, "expected.txt")) {
            all += 1;
            if (filter == null or matches(filter.?, entry.name)) try cases.append(arena, try arena.dupe(u8, entry.name));
            continue;
        }
        const subject = try arena.dupe(u8, entry.name);
        var children = sub.iterate();
        while (try children.next(io)) |case| {
            if (case.kind != .directory) continue;
            if (list) {
                var case_dir = try sub.openDir(io, case.name, .{});
                defer case_dir.close(io);
                if (!try caseFile(io, case_dir, "expected.txt")) continue;
            }
            all += 1;
            if (filter == null or matches(filter.?, case.name))
                try cases.append(arena, try std.fs.path.join(arena, &.{ subject, case.name }));
        }
    }
    if (all == 0) {
        try out.writeAll("cases: no cases with expected.txt\n");
        try out.flush();
        return 1;
    }
    if (filter != null and cases.items.len == 0) {
        try out.print("cases: no case's name matches the filter: `{s}`\n", .{filter.?});
        try out.flush();
        return 1;
    }
    const scope: Scope = .{ .ran = cases.items.len, .all = all, .filter = filter };
    std.mem.sort([]const u8, cases.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, std.fs.path.basename(a), std.fs.path.basename(b)) == .lt;
        }
    }.lessThan);

    const tracing = init.environ_map.contains(trace.env_name);
    const scratch = if (list) null else if (tracing) traced: {
        // The comparison recreates its private TMPDIR at the same path for each install.
        const path = try std.fs.path.join(arena, &.{ temp.root(init.environ_map), "cases" });
        try Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
        break :traced temp.Temp{ .path = path, .signals = .init() };
    } else try temp.Temp.init(arena, io, init.environ_map, "kova-cases");
    defer if (scratch) |d| d.deinit(io, out);
    const scratch_root = if (scratch) |d| try Io.Dir.cwd().realPathFileAlloc(io, d.path, arena) else "";
    const cgroup_root = if (list) "" else (try checkCgroupsOrReport(init, std.fs.path.basename(scratch_root), out)) orelse return 2;

    const receipt_file = if (report_path orelse times_path) |path| try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) else null;
    defer if (receipt_file) |f| f.close(io);
    var receipt_buffer: [4096]u8 = undefined;
    var receipt_writer: Io.File.Writer = undefined;
    const receipt = if (receipt_file) |f| w: {
        receipt_writer = .initStreaming(f, io, &receipt_buffer);
        break :w &receipt_writer.interface;
    } else null;
    const classes = if (list or report_path != null) try gateClasses(arena, io, dir, cases.items) else null;
    if (list) {
        for (cases.items, classes.?) |name, class| try writeLane(CaseClass{ .case = std.fs.path.basename(name), .class = class }, out);
        try out.flush();
        return 0;
    }

    var err_buffer: [256]u8 = undefined;
    var stderr_writer: Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
    const pool: Pool = .{
        .io = io,
        .out = out,
        .err = &stderr_writer.interface,
        .argv = &.{ try std.process.executablePathAlloc(io, arena), kova, args[2] },
        .jobs = jobs orelse std.Thread.getCpuCount() catch 1,
        .scratch = scratch_root,
        .cgroup_root = cgroup_root,
        .times = if (times_path != null) receipt else null,
        .slowest = slowest,
    };
    var flags: std.ArrayList([]const u8) = .empty;
    if (mode.update) try flags.append(arena, "--update");
    if (mode.lane != .ordinary) try flags.append(arena, mode.lane.flag());
    if (mode.target) |t| try flags.append(arena, try std.mem.concat(arena, u8, &.{ "--target=", t.name() }));
    const now_s = @divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s);
    const private_cache = try std.fs.path.join(arena, &.{ scratch_root, "c-cache" });
    const shared = try sharedCCache(arena, io, if (tracing) private_cache else c_cache_base, private_cache, if (tracing) 0 else @intCast(now_s));
    try flags.append(arena, try std.mem.concat(arena, u8, &.{ c_cache_flag, shared }));
    if (init.environ_map.get(trace.commands_env) == null or trace.supports(init.environ_map.get(trace.commands_env).?, "build"))
        try warmSharedC(arena, io, init.environ_map, &stderr_writer.interface, kova, dir, cases.items, mode.lane, scratch_root, shared);
    var written: WrittenTotal = .{};
    const total = pool.run(arena, flags.items, cases.items, try buildCounts(arena, io, dir, cases.items), if (report_path != null) .{
        .writer = receipt.?,
        .classes = classes.?,
        .lane = mode.lane,
        .written_total = if (mode.lane == .@"written-static") &written else null,
    } else null) catch |err| {
        // The rows of the cases before the one that stopped the run stay whole.
        if (receipt) |w| w.flush() catch {};
        try out.flush();
        try stderr_writer.interface.print("cases: the run stopped before its last case: {t}\n", .{err});
        try stderr_writer.interface.flush();
        return stopped_status;
    };
    if (total.absent > 0) try out.print("cases: {d} case(s) skipped for missing prerequisites, named above\n", .{total.absent});
    if (total.unbuilt > 0) try out.print("cases: {d} case(s) left to their snapshot a write to /dev/full, which {s} lacks\n", .{ total.unbuilt, host.target.name() });
    if (mode.target) |t| try out.print("{s} ", .{t.name()}) else if (mode.lane != .ordinary) try out.print("{t} ", .{mode.lane});
    if (mode.update) {
        try out.print("cases: {f}, wrote expected.txt for {d}, {d} failed\n", .{ scope, total.written, total.failed });
    } else {
        try out.print("cases: {f}, {d} failed\n", .{ scope, total.failed });
    }
    if (mode.target) |t| {
        // A case or a run that "declined" here is one the compiler doesn't build for the
        // target yet, or whose program reached a part of the runtime it doesn't have yet.
        try out.print("{s} outcomes: {d} passed, {d} not yet, {d} failed, {d} not run\n", .{
            t.name(), written.cases.get(.passed), written.cases.get(.declined), written.cases.get(.failed), written.cases.get(.@"not-run"),
        });
        const actions = written.actions;
        try out.print("{s} runs: {d} passed, {d} not yet, {d} failed, {d} not run\n", .{
            t.name(), actions.passed, actions.declined, actions.failed, actions.skipped,
        });
    } else if (mode.lane == .@"written-static") {
        try out.print("written-static cases: {d} passed, {d} declined, {d} failed, {d} not run\n", .{
            written.cases.get(.passed), written.cases.get(.declined), written.cases.get(.failed), written.cases.get(.@"not-run"),
        });
        const actions = written.actions;
        try out.print("written-static actions: {d} passed, {d} declined, {d} failed, {d} not run; {d} musl, {d} glibc-linked\n", .{
            actions.passed, actions.declined, actions.failed, actions.skipped, actions.musl, actions.glibc_linked,
        });
    }
    try out.flush();
    if (receipt) |w| {
        if (receipt_writer.err) |err| return err;
        w.flush() catch return receipt_writer.err orelse error.WriteFailed;
    }
    return if (total.declined != 0) native_protocol.decline_status else if (total.failed == 0) 0 else 1;
}

/// The exit status of a run that stopped before its last case, as on an error of the runner
/// itself: its report holds whole rows of the cases before, and no others.
const stopped_status = 3;

/// Whether a case's `name` matches one of the comma-separated parts of `filter`: contains it, or
/// is it whole after a leading `=` (a list of names, as a tool routes, never runs a longer one
/// that contains a name). An empty one matches nothing, so `--filter=` or a stray comma never
/// runs every case.
fn matches(filter: []const u8, name: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, filter, ',');
    while (parts.next()) |part| {
        if (if (std.mem.startsWith(u8, part, "=")) std.mem.eql(u8, name, part[1..]) else std.mem.indexOf(u8, name, part) != null)
            return true;
    }
    return false;
}

test matches {
    try std.testing.expect(matches("http", "err_http_client"));
    try std.testing.expect(matches("tasks,http", "http_client"));
    try std.testing.expect(!matches("nosuchcase", "http_client"));
    try std.testing.expect(!matches("", "http_client"));
    try std.testing.expect(!matches(",", "http_client"));
    try std.testing.expect(matches("=http_client", "http_client"));
    try std.testing.expect(!matches("=http_client", "err_http_client"));
    try std.testing.expect(!matches("=", "http_client"));
}

test {
    _ = @import("cases/pool.zig");
    _ = @import("cases/case_files.zig");
    _ = @import("cases/actions.zig");
    _ = @import("cases/checks.zig");
    _ = @import("cases/report.zig");
}
