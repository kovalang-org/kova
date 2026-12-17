//! Run case tests, programs, pseudo-terminal sessions and C library hosts.

const native_protocol = @import("../native/report.zig");
const elf_written = @import("../native/elf_written.zig");
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const temp = @import("../host/temp.zig");
const process = @import("../host/process.zig");
const lifeline = @import("../host/lifeline.zig");
const launch = @import("../host/launch.zig");
const Pty = @import("../host/pty.zig").Pty;
const cflags = @import("../cflags.zig");
const io_backend = @import("../io_backend.zig");
const timing = @import("../cases_time.zig");
const trace = @import("trace.zig");
const test_replay = @import("../driver/test_replay.zig");
const TtyMode = @import("case_files.zig").TtyMode;
const TtyStep = @import("case_files.zig").TtyStep;
const caseEnv = @import("case_files.zig").caseEnv;
const caseFile = @import("case_files.zig").caseFile;
const runFlags = @import("case_files.zig").runFlags;
const internalsFlag = @import("case_files.zig").internalsFlag;
const runWords = @import("case_files.zig").runWords;
const ttySteps = @import("case_files.zig").ttySteps;
const diff = @import("../diff.zig");
const format_header = @import("checks.zig").format_header;
const hasExecutableAction = @import("checks.zig").hasExecutableAction;
const kindMismatch = @import("checks.zig").kindMismatch;
const rejectedProgramOracle = @import("checks.zig").rejectedProgramOracle;
const rewriteNotice = @import("checks.zig").rewriteNotice;
const sectionEnd = @import("checks.zig").sectionEnd;
const snapshotMatches = @import("checks.zig").snapshotMatches;
const stableDiagnostics = @import("checks.zig").stableDiagnostics;
const testSummary = @import("checks.zig").testSummary;
const ActionTiming = @import("report.zig").ActionTiming;
const Lane = @import("report.zig").Lane;
const WrittenLane = @import("report.zig").WrittenLane;
const linesOf = @import("report.zig").linesOf;
const runOutput = @import("report.zig").runOutput;
const status = @import("report.zig").status;
const writeDiff = @import("report.zig").writeDiff;
const Target = @import("../target.zig").Target;
const host_target = @import("../host/target.zig").target;

/// The variable `kova run` takes the command that runs a program for another target from,
/// as `qemu-aarch64-static`; the written lane for a target runs its programs with it too.
pub const target_runner = "KOVA_INTERNAL_RUNNER";

/// `--ctty PROGRAM ARGS…`: runs the program in a session of its own whose controlling
/// terminal is the one on stdin, a run's pseudo-terminal (`ttyRun`), with the signals a
/// terminal sends at their defaults, as a shell runs what it starts at a terminal, though
/// the case runner was started where they are ignored (a background job): what
/// `std.process.spawn` can't.
pub fn ctty(io: Io, out: *Io.Writer, argv: []const [:0]const u8) !u8 {
    if (!process.takeTerminal()) {
        try out.writeAll("cases: --ctty: stdin is no terminal this session can take\n");
        try out.flush();
        return 127;
    }
    const plain = try std.heap.page_allocator.alloc([]const u8, argv.len);
    for (argv, plain) |a, *p| p.* = a;
    const err = std.process.replace(io, .{ .argv = plain });
    try out.print("cases: --ctty: can't run `{s}`: {t}\n", .{ argv[0], err });
    try out.flush();
    return 127;
}

/// What the runs of a case share.
pub const Runner = struct {
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    /// Absolute.
    kova: []const u8,
    target: []const u8,
    tmp: []const u8,
    env: *const std.process.Environ.Map,
    update: bool,
    /// The case keeps `kova`'s threaded-I/O note in its snapshot (`io-note.txt`).
    show_io_note: bool,
    lane: Lane = .ordinary,
    blocker: ?[]const u8 = null,
    written_lane: bool = false,
    written_detail: WrittenLane = .{},
    /// The written lane's target (`--target`), null for the host's.
    build_for: ?Target = null,
    /// What runs a program built for `build_for` here: `KOVA_INTERNAL_RUNNER`'s words, empty
    /// where the target is the host's.
    exec_runner: []const u8 = "",
    /// `--internals=` and the module `internals.txt` names, for each `kova test` of the
    /// case; empty without one.
    internals: []const []const u8 = &.{},
    actions: ?*std.ArrayList(ActionTiming) = null,
    time_path: ?[]const u8 = null,
    active_path: ?[]const u8 = null,
    trace: ?trace.Trace = null,
    /// Whether a run's write to `/dev/full`, where there is none (macOS), was left to the
    /// snapshot.
    unbuilt: bool = false,

    pub const Action = struct {
        r: *Runner,
        index: usize,
        start: timing.Sample,

        pub fn finish(measured: ?Action) void {
            const a = measured orelse return;
            a.r.actions.?.items[a.index].cost = a.start.elapsed(a.r.io);
            if (a.r.active_path) |path| Io.Dir.cwd().deleteFile(a.r.io, path) catch {};
        }
    };

    pub fn startAction(r: *Runner, kind: @FieldType(ActionTiming, "kind"), variant: ?[]const u8) ?Action {
        const actions = r.actions orelse return null;
        const index = actions.items.len;
        actions.append(r.arena, .{ .kind = kind, .variant = variant }) catch return null;
        // The worker's timing rows are emitted at exit, which a watchdog kill bypasses.
        if (r.active_path) |path| {
            const label = std.fmt.allocPrint(r.arena, "{s} ({s}){s}{s}", .{
                @tagName(kind), @tagName(r.lane), if (variant == null) "" else ": ", variant orelse "",
            }) catch null;
            if (label) |text| Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = text }) catch {};
        }
        return .{ .r = r, .index = index, .start = .start(r.io, .children) };
    }

    fn timedTests(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, dev: bool, flags: []const []const u8, variant: ?[]const u8) !std.process.RunResult {
        const measured = r.startAction(if (variant == null) .test_default else .test_variant, variant);
        defer Action.finish(measured);
        return r.runTests(dir, env, dev, flags, measured);
    }

    // This build note has its own snapshots. Keep it out of the
    // portable program/test snapshots: it describes the build, not its result.
    fn withoutIoNote(r: Runner, text: []u8) ![]u8 {
        if (r.show_io_note) return text;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, io_backend.note_prefix)) continue;
            const before = text[0 .. @intFromPtr(line.ptr) - @intFromPtr(text.ptr)];
            // Site rows and the optional overflow row are indented. Keep the first
            // line after them (if any), not just the text after that line.
            for (0..io_backend.site_limit + 1) |_| {
                const rest = lines.rest();
                if (!std.mem.startsWith(u8, rest, "  ")) break;
                _ = lines.next();
            }
            return std.mem.concat(r.arena, u8, &.{ before, lines.rest() });
        }
        return text;
    }

    /// `text` without the line qemu-user writes as a signal ends the program it runs,
    /// `qemu: uncaught target signal 6 (Aborted) - core dumped`: the runner's, not the program's,
    /// which a native run doesn't write. Only where qemu-user writes it: at the end of what a run
    /// ended by that signal wrote (on the last line if the program didn't end it), the signal as
    /// `--run-written` reports it, 128 plus its number. Nothing else a runner adds is taken out.
    fn withoutRunnerNote(r: Runner, text: []u8, term: std.process.Child.Term) []u8 {
        if (r.exec_runner.len == 0) return text;
        const signal: u32 = switch (term) {
            .signal => |sig| @backingInt(sig),
            .exited => |code| if (code > 128) code - 128 else return text,
            else => return text,
        };
        const prefix = "qemu: uncaught target signal ";
        const at = std.mem.lastIndexOf(u8, text, prefix) orelse return text;
        const note = text[at + prefix.len ..];
        const digits = std.mem.indexOfNone(u8, note, "0123456789") orelse return text;
        const number = std.fmt.parseInt(u32, note[0..digits], 10) catch return text;
        if (number != signal or !std.mem.startsWith(u8, note[digits..], " (")) return text;
        return if (std.mem.indexOfScalar(u8, note, '\n') == note.len - 1) text[0..at] else text;
    }

    /// `text`, a `kova test` report, without the lines qemu-user wrote as a signal ended a
    /// test it ran, `qemu: uncaught target signal 6 (Aborted) - core dumped`, among what a
    /// failing test wrote: the runner's, not the test's.
    fn withoutRunnerNotes(r: Runner, text: []const u8) ![]const u8 {
        if (r.exec_runner.len == 0) return text;
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (qemuSignalNote(std.mem.trimStart(u8, line, " "))) continue;
            try out.appendSlice(r.arena, line);
            if (lines.peek() != null) try out.append(r.arena, '\n');
        }
        return out.items;
    }

    /// Whether `line` is qemu-user's whole note of a signal: `qemu: uncaught target signal`,
    /// its number, its name in parentheses, then nothing or ` - core dumped`.
    fn qemuSignalNote(line: []const u8) bool {
        const rest = std.mem.cutPrefix(u8, line, "qemu: uncaught target signal ") orelse return false;
        const digits = std.mem.indexOfNone(u8, rest, "0123456789") orelse return false;
        if (digits == 0 or !std.mem.startsWith(u8, rest[digits..], " (")) return false;
        return std.mem.endsWith(u8, rest, ")") or std.mem.endsWith(u8, rest, ") - core dumped");
    }

    fn scoring(r: Runner) bool {
        return if (r.trace) |t| t.mode == .scoreboard else false;
    }

    fn traceBegin(r: *Runner, args: []const []const u8) ![]const u8 {
        const path = try r.trace.?.begin(r.arena, r.io, args, r.kova);
        if (r.scoring()) {
            var dir = try Io.Dir.cwd().openDir(r.io, path, .{});
            defer dir.close(r.io);
            // Use the fixture line, not the expanded argv (which can contain scratch paths).
            const action = r.actions.?.getLast();
            const label = action.variant orelse if (action.kind != .format) @tagName(action.kind) else if (hasFlag(args[2..], "--release")) "default check" else if (hasFlag(args[2..], "--internal-format-probe")) "format probe" else "format check";
            try dir.writeFile(r.io, .{ .sub_path = "label", .data = label });
        }
        return path;
    }

    fn traceSkip(r: Runner, path: []const u8, reason: []const u8) !void {
        var dir = try Io.Dir.cwd().openDir(r.io, path, .{});
        defer dir.close(r.io);
        try dir.writeFile(r.io, .{ .sub_path = "skip", .data = reason });
    }

    fn lacksCommand(r: Runner, args: []const []const u8) bool {
        return r.scoring() and !trace.supports(r.trace.?.commands, args[1]);
    }

    // A trace skip is not a process result. The observation path does not judge it by this placeholder.
    const omitted: std.process.RunResult = .{ .term = .{ .exited = 125 }, .stdout = &.{}, .stderr = &.{} };

    /// Each run in the environment the runner gives it, locale included: `LC_ALL=C` (`pool.zig`)
    /// unless a line of `tests.txt` or `runs.txt` sets another, which reaches `kova` as a user's.
    pub fn run(r: *Runner, options: temp.RunOptions) !std.process.RunResult {
        var given = options;
        given.program = true;
        if (r.trace == null) return temp.run(r.arena, r.io, given);
        const path = try r.traceBegin(given.argv);
        if (r.lacksCommand(given.argv)) {
            try r.traceSkip(path, "candidate lacks command");
            return omitted;
        }
        var env: std.process.Environ.Map = undefined;
        given.environ_map = try r.traceEnv(path, given.argv, given.environ_map, &env);
        if (r.trace.?.mode == .emission and given.signals.len != 0 and given.environ_map != options.environ_map) {
            // A stop signal can end the launcher before it writes the result
            // dump. Observe the same compilation before launch, then exercise
            // the fixture's signal sequence without dump instrumentation.
            try env.put("KOVA_INTERNAL_RESULT_HASHES_ONLY", "1");
            const compiled = try temp.run(r.arena, r.io, .{
                .argv = given.argv,
                .cwd = given.cwd,
                .environ_map = &env,
                .program = true,
            });
            if (!compiled.term.success()) {
                try r.out.print("FAIL: emission before a signalled run ({f}):\n{s}{s}", .{ compiled.term, compiled.stdout, compiled.stderr });
                return error.EmissionProbeFailed;
            }
            given.environ_map = options.environ_map;
        }
        const result = try temp.run(r.arena, r.io, given);
        // A replay must name the actual installed binary. Compare the rest of
        // the command unchanged, including release, target and runtime flags.
        const command = if (given.argv.len >= 2 and std.mem.eql(u8, given.argv[0], r.kova)) given.argv[1] else "";
        const testing = std.mem.eql(u8, command, "test");
        const stdout = if (testing and !r.scoring()) try portableTestReplay(r.arena, result.stdout, r.kova, false, &.{}) else result.stdout;
        try trace.result(r.arena, r.io, path, result.term, stdout, result.stderr);
        if (given.cwd == .dir) {
            if (r.scoring()) {
                if (!std.mem.eql(u8, command, "build")) try r.traceWorkspace(path, given.cwd.dir);
            } else if (r.trace.?.mode == .command and
                ((std.mem.eql(u8, command, "check") and !hasFlag(given.argv[2..], "--internal-format-probe")) or
                    (testing and !hasFlag(given.argv[2..], "--release"))))
            {
                try trace.artifacts(r.arena, r.io, path, given.cwd.dir, .sources);
            }
        }
        return result;
    }

    fn traceEnv(r: *Runner, path: []const u8, args: []const []const u8, parent: ?*const std.process.Environ.Map, env: *std.process.Environ.Map) !?*const std.process.Environ.Map {
        // Result dumps can change diagnostics. The ordinary command pass never
        // enables them, even though it uses the same fixture actions.
        const mode = r.trace.?.mode;
        if (mode == .command or mode == .scoreboard or args.len < 2 or !std.mem.eql(u8, args[0], r.kova)) return parent;
        const command = args[1];
        const executes = std.mem.eql(u8, command, "test") or std.mem.eql(u8, command, "run");
        if (!executes and !(mode == .emission and std.mem.eql(u8, command, "build"))) return parent;
        env.* = try (parent orelse r.env).clone(r.arena);
        if (mode == .placement) {
            const dir = try std.fs.path.join(r.arena, &.{ path, "placement" });
            try Io.Dir.cwd().createDir(r.io, dir, .default_dir);
            try env.put("KOVA_INTERNAL_IMAGE_PLACEMENT", dir);
            return env;
        }
        try env.put("KOVA_INTERNAL_RESULT_HASHES", try std.fs.path.join(r.arena, &.{ path, "hashes" }));
        try env.put("KOVA_INTERNAL_RESULT_HASHES_ALL", "1");
        // Qualify symbols by image, without applying the prefix differential's cache rules.
        try env.put("KOVA_INTERNAL_STD_PACK_DIFF", "1");
        return env;
    }

    fn traceWorkspace(r: Runner, path: []const u8, sources: Io.Dir) !void {
        // The worker keeps compiler caches and fixture setup outside the program's TMPDIR.
        var scratch = try Io.Dir.cwd().openDir(r.io, r.env.get("TMPDIR").?, .{ .follow_symlinks = false });
        defer scratch.close(r.io);
        try trace.artifacts(r.arena, r.io, path, sources, .workspace);
        try trace.artifacts(r.arena, r.io, path, scratch, .scratch);
    }

    fn traceArtifacts(r: Runner, products: Io.Dir, sources: Io.Dir) !void {
        if (r.trace) |t| {
            if (t.mode == .command or t.mode == .scoreboard) try trace.artifacts(r.arena, r.io, t.last.?, products, .products);
            if (t.mode == .scoreboard) try r.traceWorkspace(t.last.?, sources);
        }
    }

    fn runTests(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, dev: bool, flags: []const []const u8, measured: ?Action) !std.process.RunResult {
        const original = try r.argv("test", dev, flags);
        const fix = if (!r.scoring() and measured != null and hasFlag(flags, "--fixes")) r.fixTimeArg(original, measured.?.index) catch null else null;
        const result_or_error = r.run(.{
            .argv = if (fix) |f| f.argv else original,
            .cwd = .{ .dir = dir },
            .environ_map = env,
        });
        if (fix) |f| r.actions.?.items[measured.?.index].fix_rechecks = timing.read(timing.Cost, r.arena, r.io, f.path);
        var result = try result_or_error;
        const release = !dev or hasFlag(flags, "--release");
        const runtime = r.laneRuntime(flags);
        // The flags the lane adds that a replay names, in its order: the sanitizer, then a
        // target other than this machine's.
        var injected: std.ArrayList([]const u8) = .empty;
        if (runtime) |flag| if (std.mem.startsWith(u8, flag, "--sanitize")) try injected.append(r.arena, flag);
        if (r.build_for) |t| if (!t.eql(host_target)) try injected.append(r.arena, try std.mem.concat(r.arena, u8, &.{ "--target=", t.name() }));
        if (!r.scoring()) {
            result.stdout = try portableTestReplay(r.arena, result.stdout, r.kova, release, injected.items);
            r.blocker = native_protocol.blocker(result.term, result.stderr, native_protocol.test_blocked);
        }
        return result;
    }

    fn fixTimeArg(r: *Runner, original: []const []const u8, action_index: usize) !?struct { argv: []const []const u8, path: []const u8 } {
        const base = r.time_path orelse return null;
        const arg = try std.fmt.allocPrint(r.arena, timing.fix_flag ++ "{s}.fix-{d}", .{ base, action_index });
        return .{
            .argv = try std.mem.concat(r.arena, []const u8, &.{ original[0 .. original.len - 1], &.{ arg, original[original.len - 1] } }),
            .path = arg[timing.fix_flag.len..],
        };
    }

    /// Whether this lane leaves `action` to the ordinary pass, which runs every action of a
    /// case once. An action whose own flags choose its runtime (a sanitizer, the checking
    /// heap) runs alike in every runtime lane. The checking-heap lane also executes actions
    /// explicitly requesting that heap so its census has an execution receipt. A C host
    /// always uses its own runtime (sanitized); the front-end checks (formatting,
    /// `kova doc`) don't depend on a lane. A left action's section of the snapshot stands in
    /// for its output (`snapshotSection`).
    fn leaves(r: *const Runner, action: enum { variant, run, host, front_end }, flags: []const []const u8) bool {
        return switch (r.lane) {
            .ordinary => false,
            .@"checked-heap" => action == .host or action == .front_end or
                (ownRuntime(flags) and !hasFlag(flags, native_protocol.checked_heap)),
            else => action == .host or action == .front_end or ownRuntime(flags),
        };
    }

    /// Whether `kova` here builds sanitized code for `build_for`, a target's lane: on a
    /// machine of that target alone, which runs it with no runner.
    fn sanitizesTarget(r: *const Runner) bool {
        return r.build_for != null and r.exec_runner.len == 0;
    }

    fn argv(r: *const Runner, command: []const u8, dev: bool, flags: []const []const u8) ![]const []const u8 {
        const release: []const []const u8 = if (dev or hasFlag(flags, "--release")) &.{} else &.{"--release"};
        const runtime: []const []const u8 = if (r.laneRuntime(flags)) |flag| &.{flag} else &.{};
        const internals: []const []const u8 = if (std.mem.eql(u8, command, "test")) r.internals else &.{native_protocol.report_run_fault};
        const target: []const []const u8 = if (std.mem.eql(u8, command, "test")) r.targetUnlessNamed(flags) else &.{r.target};
        return std.mem.concat(r.arena, []const u8, &.{ &.{ r.kova, command }, release, runtime, internals, flags, target });
    }

    /// The case target, as a command's last word, unless `flags` name a path of their own
    /// (a word that isn't a flag), as `src/cache --list` does.
    fn targetUnlessNamed(r: *const Runner, flags: []const []const u8) []const []const u8 {
        for (flags) |flag| if (!std.mem.startsWith(u8, flag, "-")) return &.{};
        return (&r.target)[0..1];
    }

    fn laneRuntime(r: *const Runner, flags: []const []const u8) ?[]const u8 {
        if (ownRuntime(flags)) return null;
        return switch (r.lane) {
            .@"checked-heap" => native_protocol.checked_heap,
            // `kova` makes sanitized code for this machine's own target alone: a line that
            // names another would only show its refusal, and keeps its ordinary runtime.
            .@"sanitized-runtime" => if (otherTarget(flags)) null else "--sanitize",
            else => null,
        };
    }
};

test "the watchdog's action marker describes only the live action" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var actions: std.ArrayList(ActionTiming) = .empty;
    var r: Runner = undefined;
    r.arena = arena.allocator();
    r.io = t.io;
    r.actions = &actions;
    r.lane = .ordinary;
    const root = try tmp.dir.realPathFileAlloc(r.io, ".", r.arena);
    r.active_path = try std.fs.path.join(r.arena, &.{ root, "active" });
    const first = r.startAction(.test_default, null);
    try t.expectEqualStrings("test_default (ordinary)", try tmp.dir.readFileAlloc(r.io, "active", r.arena, .unlimited));
    Runner.Action.finish(first);
    const second = r.startAction(.test_variant, "--sanitize=thread");
    try t.expectEqualStrings("test_variant (ordinary): --sanitize=thread", try tmp.dir.readFileAlloc(r.io, "active", r.arena, .unlimited));
    Runner.Action.finish(second);
    try t.expectError(error.FileNotFound, tmp.dir.access(r.io, "active", .{}));
}

test "withoutRunnerNote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Runner = undefined;
    r.exec_runner = "qemu-aarch64-static";
    const abrt: std.process.Child.Term = .{ .signal = .ABRT };
    const qemu = "qemu: uncaught target signal 6 (Aborted) - core dumped\n";
    const panicked = "panic: x at main.kova:2:14\n" ++ qemu;
    try std.testing.expectEqualStrings("panic: x at main.kova:2:14\n", r.withoutRunnerNote(try a.dupe(u8, panicked), abrt));
    try std.testing.expectEqualStrings("unended", r.withoutRunnerNote(try a.dupe(u8, "unended" ++ qemu), abrt));
    try std.testing.expectEqualStrings("", r.withoutRunnerNote(try a.dupe(u8, "qemu: uncaught target signal 11 (Segmentation fault)\n"), .{ .signal = .SEGV }));
    try std.testing.expectEqualStrings("", r.withoutRunnerNote(try a.dupe(u8, qemu), .{ .exited = 134 }));
    // The program's own text: not the last line, another signal than the one that ended the
    // run, or a run that exited without one.
    for ([_][]const u8{ qemu ++ "after\n", "no qemu: uncaught target signal here\n" }) |own| try std.testing.expectEqualStrings(own, r.withoutRunnerNote(try a.dupe(u8, own), abrt));
    try std.testing.expectEqualStrings(panicked, r.withoutRunnerNote(try a.dupe(u8, panicked), .{ .signal = .SEGV }));
    try std.testing.expectEqualStrings(panicked, r.withoutRunnerNote(try a.dupe(u8, panicked), .{ .exited = 1 }));
    try std.testing.expectEqualStrings(panicked, r.withoutRunnerNote(try a.dupe(u8, panicked), .{ .exited = 139 }));
    r.exec_runner = "";
    try std.testing.expectEqualStrings(panicked, r.withoutRunnerNote(try a.dupe(u8, panicked), abrt));
}

test "withoutRunnerNotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r: Runner = undefined;
    r.arena = arena.allocator();
    r.exec_runner = "qemu-aarch64-static";
    const report = "FAIL  a.test.kova \"x\"\n      panic: x at a.kova:1:1\n      qemu: uncaught target signal 6 (Aborted) - core dumped\n    replay: <kova> test\n1 test: 0 passed, 1 failed\n";
    try std.testing.expectEqualStrings("FAIL  a.test.kova \"x\"\n      panic: x at a.kova:1:1\n    replay: <kova> test\n1 test: 0 passed, 1 failed\n", try r.withoutRunnerNotes(report));
    const own = "      qemu: uncaught target signal here\n";
    try std.testing.expectEqualStrings(own, try r.withoutRunnerNotes(own));
    // A test's own line in the note's words, past what qemu-user writes, stays.
    const mimic = "      qemu: uncaught target signal (x) and more)\n";
    try std.testing.expectEqualStrings(mimic, try r.withoutRunnerNotes(mimic));
    try std.testing.expectEqualStrings("a\n", try r.withoutRunnerNotes("a\nqemu: uncaught target signal 11 (Segmentation fault)\n"));
    r.exec_runner = "";
    try std.testing.expectEqualStrings(report, try r.withoutRunnerNotes(report));
}

test "the census executes explicit checking-heap actions without injecting another runtime" {
    var r: Runner = undefined;
    r.lane = .@"checked-heap";
    try std.testing.expect(!r.leaves(.run, &.{native_protocol.checked_heap}));
    try std.testing.expect(!r.leaves(.variant, &.{native_protocol.checked_heap}));
    try std.testing.expect(r.leaves(.run, &.{"--sanitize"}));
    try std.testing.expect(r.leaves(.host, &.{}));
    try std.testing.expectEqual(@as(?[]const u8, null), r.laneRuntime(&.{native_protocol.checked_heap}));
}

/// Replace only a replay record's verified launcher and lane-injected flags, `injected` in
/// the order the record writes them. `<kova>` is not a shell word the compiler emits, so a
/// missing or wrong argument still differs.
fn portableTestReplay(a: Allocator, text: []u8, kova: []const u8, release: bool, injected: []const []const u8) ![]u8 {
    const record = "\n" ++ test_replay.prefix;
    if (std.mem.indexOf(u8, text, record) == null) return text;
    const mode = if (release) " --release" else "";
    var prefix: std.ArrayList(u8) = .empty;
    try prefix.print(a, record ++ "{f} test{s}", .{ test_replay.Arg{ .text = kova }, mode });
    for (injected) |flag| try prefix.print(a, " {s}", .{flag});
    try prefix.append(a, ' ');
    const stable = if (release) record ++ "<kova> test --release " else record ++ "<kova> test ";
    return std.mem.replaceOwned(u8, a, text, prefix.items, stable);
}

test portableTestReplay {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const captured = "FAIL  fixture\n      replay: '/bin/local kova' test --release --sanitize literal\n";
    const bad_launcher = test_replay.prefix ++ "kova test --release --sanitize --name='a test' --seed=17 replay.test.kova\n";
    const bad_runtime = test_replay.prefix ++ "'/bin/local kova' test --release --name='a test' --seed=17 replay.test.kova\n";
    const good = test_replay.prefix ++ "'/bin/local kova' test --release --sanitize --name='a test' --seed=17 replay.test.kova\n";
    const normalized = test_replay.prefix ++ "<kova> test --release --name='a test' --seed=17 replay.test.kova\n";
    const text = try a.dupe(u8, captured ++ bad_launcher ++ bad_runtime ++ good);
    try t.expectEqualStrings(captured ++ bad_launcher ++ bad_runtime ++ normalized, try portableTestReplay(a, text, "/bin/local kova", true, &.{"--sanitize"}));
    // A target's lane: a record without its `--target`, or with it before the sanitizer, differs.
    const no_target = test_replay.prefix ++ "'/bin/local kova' test --sanitize --name=a x.test.kova\n";
    const misordered = test_replay.prefix ++ "'/bin/local kova' test --target=linux-arm64 --sanitize --name=a x.test.kova\n";
    const targeted = test_replay.prefix ++ "'/bin/local kova' test --sanitize --target=linux-arm64 --name=a x.test.kova\n";
    const lane = try a.dupe(u8, captured ++ no_target ++ misordered ++ targeted);
    try t.expectEqualStrings(captured ++ no_target ++ misordered ++ test_replay.prefix ++ "<kova> test --name=a x.test.kova\n", try portableTestReplay(a, lane, "/bin/local kova", false, &.{ "--sanitize", "--target=linux-arm64" }));
}

/// Whether an action's own flags name a `--target` other than this machine's.
fn otherTarget(flags: []const []const u8) bool {
    for (flags) |flag| if (std.mem.cutPrefix(u8, flag, "--target=")) |name| {
        const t = Target.parse(name) orelse return true;
        if (!t.eql(host_target)) return true;
    };
    return false;
}

/// Whether an action's own flags choose its runtime: a sanitizer or the checking heap.
fn ownRuntime(flags: []const []const u8) bool {
    for (flags) |flag| if (std.mem.startsWith(u8, flag, "--sanitize") or std.mem.eql(u8, flag, native_protocol.checked_heap)) return true;
    return false;
}

/// The section of the snapshot that starts with `header`, the first at or after `cursor.*`,
/// which then moves past it: what a lane that leaves the action to the ordinary pass puts in
/// its place. Empty where there is none, so the comparison fails as the ordinary pass's does.
fn snapshotSection(expected: []const u8, cursor: *usize, header: []const u8) []const u8 {
    const start = std.mem.indexOfPos(u8, expected, cursor.*, header) orelse return "";
    cursor.* = sectionEnd(expected, start + 1);
    return expected[start..cursor.*];
}

test snapshotSection {
    const t = std.testing;
    const snapshot = "pass  a\nexit: 0\n\ntest: --seed=1\nexit: 0\n\ntest: --seed=1\nexit: 1\n\nrun: main\nexit: 0\n";
    var cursor: usize = 0;
    try t.expectEqualStrings("\ntest: --seed=1\nexit: 0\n", snapshotSection(snapshot, &cursor, "\ntest: --seed=1\n"));
    try t.expectEqualStrings("\ntest: --seed=1\nexit: 1\n", snapshotSection(snapshot, &cursor, "\ntest: --seed=1\n"));
    try t.expectEqualStrings("\nrun: main\nexit: 0\n", snapshotSection(snapshot, &cursor, "\nrun: main\n"));
    try t.expectEqualStrings("", snapshotSection(snapshot, &cursor, "\nrun: other\n"));
}

/// A line of `tests.txt`, read: its flags, `heap` made the checking heap's flag (at the end),
/// a first `check` or `dev` kept, and the case's environment with each `NAME=value` it adds.
const TestLine = struct {
    flags: []const []const u8,
    env: std.process.Environ.Map,
    heap: bool,
    /// A first word `check`: `kova check` with the flags after it, the front end alone, of
    /// the path among them or else the case target, in the copy: `--apply` writes the files.
    check: bool,
    /// A first word `build`: `kova build` with the flags after it (`buildLine`).
    build: bool,
    /// A first word `dev`: a development build, in the copy, with the flags after it.
    dev: bool,
};

/// Reads `line`; null when it is malformed, which `r.out` then says.
fn testLine(r: *Runner, case_env: *const std.process.Environ.Map, name: []const u8, line: []const u8) !?TestLine {
    const arena = r.arena;
    var flags: std.ArrayList([]const u8) = .empty;
    var env = try case_env.clone(arena);
    const words = runWords(arena, line) catch {
        try r.out.print("FAIL {s}: a line of tests.txt has a `'` it doesn't close\n\n", .{name});
        return null;
    };
    for (words) |w| if (w.variable()) {
        try env.put(w.text[0..w.eq.?], w.text[w.eq.? + 1 ..]);
    } else try flags.append(arena, w.text);
    // Translate `heap` before the optional `dev` marker.
    const heap = flags.items.len > 0 and std.mem.eql(u8, flags.items[0], "heap");
    if (heap) {
        _ = flags.orderedRemove(0);
        for (flags.items) |flag| if (std.mem.startsWith(u8, flag, "--sanitize")) {
            try r.out.print("FAIL {s}: use separate lines for the checking heap and sanitizers ({s})\n", .{ name, line });
            return null;
        };
        try flags.append(arena, native_protocol.checked_heap);
    }
    const first = if (flags.items.len > 0) flags.items[0] else "";
    return .{ .flags = flags.items, .env = env, .heap = heap, .check = std.mem.eql(u8, first, "check"), .build = std.mem.eql(u8, first, "build"), .dev = std.mem.eql(u8, first, "dev") };
}

const Outcome = enum { passed, failed, written, not_run };
const doc_header = "\ndoc:\n";

/// Doc output and a formatter case's rewrites (`checkRewrite`) are checked only in the
/// ordinary pass, not read as test or program output.
fn withoutDocSnapshot(snapshot: []const u8) []const u8 {
    var end = snapshot.len;
    for ([_][]const u8{ doc_header, format_header }) |header| {
        if (std.mem.indexOf(u8, snapshot, header)) |i| end = @min(end, i);
    }
    return snapshot[0..end];
}

/// The snapshot a case's run is compared with: the first of its overrides that applies to the
/// lane and target and exists, without its first line, the reason; else `expected.txt`'s
/// `text`. Null, with the failure printed, for an override without its reason.
fn snapshotOf(r: *Runner, case_dir: Io.Dir, name: []const u8, text: []const u8) !?struct { file: []const u8, reason: []const u8, text: []const u8 } {
    const target = r.build_for orelse host_target;
    for ([_]?[]const u8{
        if (r.lane == .@"sanitized-runtime") "expected-sanitized-runtime.txt" else null,
        // Where `kova` chooses the backend, an eligible program runs on epoll.
        if (io_backend.chooses(target)) "expected-epoll.txt" else null,
        if (target.os == .macos) "expected-macos.txt" else null,
    }) |candidate| {
        const file = candidate orelse continue;
        const override = case_dir.readFileAlloc(r.io, file, r.arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        const newline = std.mem.indexOfScalar(u8, override, '\n') orelse 0;
        if (newline <= 2 or !std.mem.startsWith(u8, override, "# ") or std.mem.trim(u8, override[2..newline], " \t\r").len == 0) {
            try r.out.print("FAIL {s}: {s} must start with `# ` and the reason for the difference\n\n", .{ name, file });
            return null;
        }
        return .{ .file = file, .reason = override[0 .. newline + 1], .text = override[newline + 1 ..] };
    }
    return .{ .file = "expected.txt", .reason = "", .text = text };
}

/// Runs the case `name` and compares its output with its snapshot, or with `--update`
/// writes the snapshot it compares with: `expected.txt`, or the override `snapshotOf` picks.
pub fn runCase(r: *Runner, dir: Io.Dir, name: []const u8) !Outcome {
    const arena = r.arena;
    const io = r.io;
    const out = r.out;
    var case_dir = try dir.openDir(io, name, .{ .iterate = true });
    defer case_dir.close(io);
    var expected_with_docs = case_dir.readFileAlloc(io, "expected.txt", arena, .unlimited) catch |err|
        if (r.update and err == error.FileNotFound) "" else return err;
    const host_fixture = hasHost(io, case_dir);
    if (r.lane != .ordinary and !hasExecutableAction(withoutDocSnapshot(expected_with_docs))) return .not_run;
    const snapshot = try snapshotOf(r, case_dir, name, expected_with_docs) orelse return .failed;
    const expected_file = snapshot.file;
    // An override's first line, its reason, which `--update` keeps.
    const reason = snapshot.reason;
    expected_with_docs = snapshot.text;
    // Where a program's backend is threads alone, `kova` notes no choice of it.
    if (r.show_io_note and !io_backend.chooses(r.build_for orelse host_target))
        expected_with_docs = try @import("checks.zig").withoutIoNotes(arena, expected_with_docs);
    const expected = withoutDocSnapshot(expected_with_docs);
    const case_env = switch (try caseEnv(arena, io, r.env, case_dir, r.tmp, name)) {
        .env => |e| e,
        .failed => |why| {
            try out.print("FAIL {s}: {s}\n", .{ name, why });
            return .failed;
        },
    };
    // A development build may write the case's files, so it runs in a copy, the program's
    // runs too; so do a `dev` line and a `check` line (`--apply`) in any case, all in one copy,
    // so a line sees what the lines before it wrote.
    var dev_copy: ?Io.Dir = null;
    defer if (dev_copy) |d| d.close(io);
    const dev = std.mem.startsWith(u8, name, "dev_");
    const run_dir = if (dev) try devCopy(r, case_dir, name, &dev_copy) else case_dir;
    r.internals = try internalsFlag(arena, io, case_dir);
    // `--fixes`: each fix that is an edit, applied and checked again, follows what it fixes.
    const result = try r.timedTests(run_dir, &case_env, dev, &.{"--fixes"}, null);
    const scoring = r.scoring();
    const ran_tests = if (scoring) try referenceTestSuccess(r, result.term.success()) else result.term.success();
    var actual: []const u8 = "";
    if (!scoring) {
        if (r.blocker != null) return .failed;
        if (result.stderr.len > 0) {
            try out.print("FAIL {s}: kova wrote to stderr:\n{s}\n", .{ name, result.stderr });
            return .failed;
        }
        if (result.term != .exited) {
            try out.print("FAIL {s}: kova test did not complete ({s}); expected.txt kept\n", .{ name, try status(arena, result.term) });
            return .failed;
        }
        if (try kindMismatch(arena, name, result.stdout)) |problem| {
            try out.print("FAIL {s}: {s}{s}\n{s}\n", .{ name, problem, if (r.update) "; its expected.txt was not written" else "", result.stdout });
            return .failed;
        }
        const shown = try stableDiagnostics(arena, name, try r.withoutIoNote(result.stdout)) orelse {
            try out.print("FAIL {s}: expected the C compiler's error before each Kova diagnostic:\n{s}\n", .{ name, result.stdout });
            return .failed;
        };
        actual = try std.fmt.allocPrint(arena, "{s}exit: {s}\n", .{ shown, try status(arena, result.term) });
    }
    // The tests run again with other flags, each with what it wrote and its status.
    if (case_dir.readFileAlloc(io, "tests.txt", arena, .unlimited)) |lines| {
        var cursor: usize = 0;
        var it_lines = std.mem.splitScalar(u8, lines, '\n');
        while (it_lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const header = try std.fmt.allocPrint(arena, "\ntest: {s}\n", .{line});
            const parsed = try testLine(r, &case_env, name, line) orelse return .failed;
            const flags = parsed.flags;
            const heap = parsed.heap;
            if (r.leaves(if (parsed.check or parsed.build) .front_end else .variant, flags)) {
                actual = try std.mem.concat(arena, u8, &.{ actual, snapshotSection(expected, &cursor, header) });
                continue;
            }
            const line_dir = if (parsed.dev or parsed.check) try devCopy(r, case_dir, name, &dev_copy) else run_dir;
            const again = if (parsed.check) checked: {
                const measured = r.startAction(.check, line);
                defer Runner.Action.finish(measured);
                const release: []const []const u8 = if (dev) &.{} else &.{"--release"};
                break :checked try r.run(.{
                    .argv = try std.mem.concat(arena, []const u8, &.{ &.{ r.kova, "check" }, release, flags[1..], r.targetUnlessNamed(flags[1..]) }),
                    .cwd = .{ .dir = line_dir },
                    .environ_map = &parsed.env,
                });
            } else if (parsed.build)
                try buildLine(r, run_dir, &parsed.env, dev, flags[1..], line)
            else
                try r.timedTests(line_dir, &parsed.env, dev or parsed.dev, flags[@intFromBool(parsed.dev)..], line);
            if (scoring) continue;
            if (r.blocker != null) return .failed;
            // The C compiler's errors as in the first run, whichever compiler wrote them.
            const again_out = try r.withoutIoNote(again.stdout);
            const shown_again = try stableDiagnostics(arena, name, again_out) orelse again_out;
            const text = try std.fmt.allocPrint(arena, "{s}{s}{s}exit: {s}\n", .{ header, shown_again, again.stderr, try status(arena, again.term) });
            if (heap and !again.term.success()) {
                try out.print("FAIL {s}: checking-heap test did not pass\n{s}", .{ name, text });
                return .failed;
            }
            actual = try std.mem.concat(arena, u8, &.{ actual, text });
        }
    } else |_| {}
    // A program's runs, each with what it wrote and its exit status.
    if (ran_tests) if (case_dir.readFileAlloc(io, "runs.txt", arena, .unlimited)) |runs| {
        const ran = programRuns(r, run_dir, &case_env, runs, dev, expected) catch |err| switch (err) {
            error.NativeDecline => return .failed,
            error.NativeProgramFault => {
                try out.print("FAIL {s}: native program crashed; expected.txt kept\n", .{name});
                return .failed;
            },
            error.UnclosedQuote => {
                try out.print("FAIL {s}: a line of runs.txt has a `'` it doesn't close\n\n", .{name});
                return .failed;
            },
            error.FlagAfterVariable => {
                try out.print("FAIL {s}: a line of runs.txt has a flag after a variable; put the flags of `kova run` first\n\n", .{name});
                return .failed;
            },
            error.BadRedirect => {
                try out.print("FAIL {s}: a line of runs.txt has a `|`, `>`, `<` or `&` that isn't `| head -n N` or `> PATH` at its end, or `< PATH` before it, or `& kill -INT`, `-TERM` or `-HUP` after all of them, with no `| head` or `>`, or `& tty PATH` at its end, alone\n\n", .{name});
                return .failed;
            },
            error.BadTtyStep => {
                try out.print("FAIL {s}: a line of the keys a run of runs.txt types (`& tty PATH`) isn't `MODE TEXT KEYS`, MODE one of `line`, `secret` and `raw`, KEYS escaped with `\\r`, `\\n`, `\\t`, `\\\\` or `\\xHH`\n\n", .{name});
                return .failed;
            },
            error.MissingStdin => {
                try out.print("FAIL {s}: a line of runs.txt has `< PATH` or `& tty PATH` with no file at PATH, from the case's directory\n\n", .{name});
                return .failed;
            },
            else => |e| return e,
        };
        actual = try std.fmt.allocPrint(arena, "{s}{s}", .{ actual, ran });
    } else |_| {};
    // A library's host program, under AddressSanitizer, or once for each line of
    // `host.txt`.
    if (host_fixture and ran_tests and r.leaves(.host, &.{})) {
        const library = std.mem.indexOf(u8, expected, "\nlibrary: ") orelse expected.len;
        actual = try std.mem.concat(arena, u8, &.{ actual, expected[library..] });
    } else if (host_fixture and ran_tests) switch (try hostRuns(r, case_dir, run_dir, &case_env, name)) {
        .shown => |text| actual = try std.mem.concat(arena, u8, &.{ actual, text }),
        .declined => |blocked| {
            r.blocker = blocked;
            return .failed;
        },
        .failed => return .failed,
    };
    if (scoring) {
        const tmp = try std.fs.path.join(arena, &.{ r.tmp, name });
        var changes: Io.Writer.Allocating = .init(arena);
        _ = try checkRewrite(r, case_dir, tmp, &case_env, null, dev or std.mem.startsWith(u8, name, "fmt_"), &changes);
        try r.trace.?.finish(io);
        return .passed;
    }
    if (r.leaves(.front_end, &.{}))
        return if (snapshotMatches(expected, actual)) .passed else mismatch(r, name, expected_file, expected, actual);
    if (case_dir.readFileAlloc(io, "expected-doc.txt", arena, .unlimited)) |wanted| {
        const measured = r.startAction(.doc, null);
        defer Runner.Action.finish(measured);
        const doc = try r.run(.{ .argv = &.{ r.kova, "doc", "--list" }, .cwd = .{ .dir = run_dir }, .environ_map = &case_env });
        if (!doc.term.success() or doc.stderr.len != 0 or !std.mem.eql(u8, wanted, doc.stdout)) {
            try out.print("FAIL {s}: kova doc --list (exit: {s})\n{s}--- expected-doc.txt\n+++ actual\n", .{ name, try status(arena, doc.term), doc.stderr });
            try writeDiff(arena, out, wanted, doc.stdout);
            try out.writeAll("\n");
            return .failed;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    if (case_dir.readFileAlloc(io, "docs.txt", arena, .unlimited)) |doc_lines| {
        const measured = r.startAction(.doc, "docs.txt");
        defer Runner.Action.finish(measured);
        var doc_actual: std.ArrayList(u8) = .empty;
        var it_lines = std.mem.splitScalar(u8, doc_lines, '\n');
        var first = true;
        while (it_lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const words = runWords(arena, line) catch {
                try out.print("FAIL {s}: a line of docs.txt has a `'` it doesn't close\n\n", .{name});
                return .failed;
            };
            const changes_dir = words.len >= 3 and std.mem.eql(u8, words[0].text, "cd") and std.mem.eql(u8, words[2].text, "&&");
            const doc_dir = if (changes_dir) try run_dir.openDir(io, words[1].text, .{}) else run_dir;
            defer if (changes_dir) doc_dir.close(io);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ r.kova, "doc" });
            for (words[if (changes_dir) 3 else 0..]) |w| try argv.append(arena, w.text);
            const doc = try r.run(.{ .argv = argv.items, .cwd = .{ .dir = doc_dir }, .environ_map = &case_env });
            if (!first) try doc_actual.append(arena, '\n');
            first = false;
            if (changes_dir) {
                try doc_actual.print(arena, "$ cd {f} && kova doc", .{test_replay.Arg{ .text = words[1].text }});
                for (words[3..]) |w| try doc_actual.print(arena, " {f}", .{test_replay.Arg{ .text = w.text }});
                try doc_actual.append(arena, '\n');
            } else try doc_actual.print(arena, "$ kova doc {s}\n", .{line});
            if (doc.stdout.len > 0) try doc_actual.appendSlice(arena, doc.stdout);
            if (doc.stderr.len > 0) {
                try doc_actual.appendSlice(arena, "stderr:\n");
                try doc_actual.appendSlice(arena, doc.stderr);
            }
            try doc_actual.print(arena, "exit: {s}\n", .{try status(arena, doc.term)});
        }
        const separate = case_dir.readFileAlloc(io, "expected-docs.txt", arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        if (separate) |wanted| {
            if (r.update) {
                try case_dir.writeFile(io, .{ .sub_path = "expected-docs.txt", .data = doc_actual.items });
            } else if (!std.mem.eql(u8, wanted, doc_actual.items)) {
                try out.print("FAIL {s}: kova doc (docs.txt)\n--- expected-docs.txt\n+++ actual\n", .{name});
                try writeDiff(arena, out, wanted, doc_actual.items);
                try out.writeAll("\n");
                return .failed;
            }
        } else {
            actual = try std.mem.concat(arena, u8, &.{ actual, doc_header, doc_actual.items });
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    const case_tmp = try std.fmt.allocPrint(arena, "{s}/{s}", .{ r.tmp, name });
    // Release diagnostics, without the reports of their fixes. Development tests may
    // rewrite their copy before testing, so their output is not a release oracle.
    const release_output = if (dev) null else result.stdout[0 .. std.mem.indexOf(u8, result.stdout, "\n\nfix of ") orelse result.stdout.len];
    var changes: Io.Writer.Allocating = .init(arena);
    if (try checkRewrite(r, case_dir, case_tmp, &case_env, release_output, dev or std.mem.startsWith(u8, name, "fmt_"), &changes)) |problem| {
        try out.print("FAIL {s}: {s}\n\n", .{ name, problem });
        return .failed;
    }
    actual = try std.mem.concat(arena, u8, &.{ actual, changes.written() });
    if (r.trace) |t| try t.finish(io);
    if (r.update) {
        try case_dir.writeFile(io, .{ .sub_path = expected_file, .data = try std.mem.concat(arena, u8, &.{ reason, actual }) });
        return .written;
    }
    return if (snapshotMatches(expected_with_docs, actual)) .passed else mismatch(r, name, expected_file, expected_with_docs, actual);
}

/// The reference's default test decides whether ordinary runs and C hosts are applicable.
/// A missing or different candidate test must not make those actions disappear.
fn referenceTestSuccess(r: *Runner, success: bool) !bool {
    const t = r.trace.?;
    if (t.reference) |root| {
        var dir = try Io.Dir.cwd().openDir(r.io, root, .{});
        defer dir.close(r.io);
        const value = try dir.readFileAlloc(r.io, "run-eligible", r.arena, .limited(2));
        return std.mem.eql(u8, value, "1");
    }
    var dir = try Io.Dir.cwd().openDir(r.io, t.root, .{});
    defer dir.close(r.io);
    try dir.writeFile(r.io, .{ .sub_path = "run-eligible", .data = if (success) "1" else "0" });
    return success;
}

fn mismatch(r: *Runner, name: []const u8, expected_file: []const u8, expected: []const u8, actual: []const u8) !Outcome {
    try r.out.print("FAIL {s}\n--- {s}\n+++ actual\n", .{ name, expected_file });
    try writeDiff(r.arena, r.out, expected, actual);
    try r.out.writeAll("\n");
    return .failed;
}

/// `--mode=release-compile`: the release compilations of the ordinary pass, and nothing else
/// it does, to find native declines and compiler crashes cheaply. The default
/// `kova test --release` must end as the snapshot's first section does, with nothing on
/// stderr: the same summary line (tests passed and failed, or errors) and exit status; its
/// tests run: the summary can distinguish a crash from an expected failure even when the
/// exit status is the same. After a successful test run, `kova build --release` builds a
/// case whose runs.txt names a program not rejected in the snapshot, or
/// whose library a C host runs on in the snapshot. Not here: tests.txt variants, fixes, program and host
/// runs, snapshot comparison, and `dev_` cases (their builds are development builds).
pub fn runCompileCase(r: *Runner, dir: Io.Dir, name: []const u8) !Outcome {
    const a = r.arena;
    const io = r.io;
    if (std.mem.startsWith(u8, name, "dev_")) return .not_run;
    var case_dir = try dir.openDir(io, name, .{});
    defer case_dir.close(io);
    const expected = withoutDocSnapshot(try case_dir.readFileAlloc(io, "expected.txt", a, .unlimited));
    const env = switch (try caseEnv(a, io, r.env, case_dir, r.tmp, name)) {
        .env => |e| e,
        .failed => |why| {
            try r.out.print("FAIL {s}: {s}\n", .{ name, why });
            return .failed;
        },
    };
    r.internals = try internalsFlag(a, io, case_dir);
    const tested = try r.timedTests(case_dir, &env, false, &.{}, null);
    if (r.blocker != null) return .failed;
    const want = defaultTest(expected) orelse {
        try r.out.print("FAIL {s}: expected.txt's first section doesn't end with `exit: `\n\n", .{name});
        return .failed;
    };
    const got = try status(a, tested.term);
    const summary = lastLine(tested.stdout);
    if (tested.stderr.len != 0 or !std.mem.eql(u8, want.exit, got) or !std.mem.eql(u8, want.summary, summary)) {
        const crashed = tested.stderr.len != 0 or tested.term != .exited;
        try r.out.print("FAIL {s}: kova test --release {s} (`{s}`, exit: {s}; snapshot: `{s}`, exit: {s})\n{s}{s}\n", .{
            name, if (crashed) "crashed or wrote to stderr" else "ended otherwise than its snapshot", summary, got, want.summary, want.exit, tested.stdout, tested.stderr,
        });
        return .failed;
    }
    if (!std.mem.eql(u8, got, "0") or !try buildsSomething(r, case_dir, expected)) return .passed;
    const measured = r.startAction(.build, null);
    defer Runner.Action.finish(measured);
    const output = try std.fs.path.join(a, &.{ r.tmp, "release-build" });
    try Io.Dir.cwd().createDirPath(io, output);
    const source = try case_dir.realPathFileAlloc(io, r.target, a);
    var built = try r.run(.{
        .argv = &.{ r.kova, "build", "--out-dir=.", "--release", source },
        .cwd = .{ .path = output },
        .environ_map = &env,
    });
    built.stderr = withoutPackageBanner(built.stderr, source);
    if (native_protocol.blocker(built.term, built.stderr, native_protocol.build_blocked)) |line| {
        r.blocker = line;
        return .failed;
    }
    if (!built.term.success()) {
        try r.out.print("FAIL {s}: kova build --release (exit: {s})\n{s}{s}\n", .{ name, try status(a, built.term), built.stdout, built.stderr });
        return .failed;
    }
    return .passed;
}

/// `--mode=check`: `kova check` of each case, its front end alone (no code generation, nothing
/// run), to sweep the full set of cases fast after a checker or `std` change. It must end as the
/// default test of the snapshot the ordinary pass compares with (`snapshotOf`: a target's C
/// headers can change the errors) began: where that shows errors, with the same count (`3 errors`)
/// and exit 1, else with exit 0; nothing on stderr. Errors only a build finds, as the C
/// compiler's and the linker's (`buildOnly`), may be missing whole. `dev_` cases check a
/// development build, in a copy that must not need rewriting. Not here: a case whose tests see `std`'s internals
/// (`internals.txt`), which `kova check` doesn't take.
pub fn runCheckCase(r: *Runner, dir: Io.Dir, name: []const u8) !Outcome {
    const a = r.arena;
    const io = r.io;
    var case_dir = try dir.openDir(io, name, .{ .iterate = true });
    defer case_dir.close(io);
    const prefix_diff = r.env.get("KOVA_INTERNAL_STD_PREFIX_DIFF");
    if (prefix_diff == null and try caseFile(io, case_dir, "internals.txt")) return .not_run;
    const snapshot = try snapshotOf(r, case_dir, name, try case_dir.readFileAlloc(io, "expected.txt", a, .unlimited)) orelse return .failed;
    const expected = withoutDocSnapshot(snapshot.text);
    const want = defaultTest(expected) orelse {
        try r.out.print("FAIL {s}: {s}'s first section doesn't end with `exit: `\n\n", .{ name, snapshot.file });
        return .failed;
    };
    const env = switch (try caseEnv(a, io, r.env, case_dir, r.tmp, name)) {
        .env => |e| e,
        .failed => |why| {
            try r.out.print("FAIL {s}: {s}\n", .{ name, why });
            return .failed;
        },
    };
    var copy: ?Io.Dir = null;
    defer if (copy) |d| d.close(io);
    if (prefix_diff) |mode| return verifyPrefix(r, case_dir, name, &env, mode);
    if (env.contains("KOVA_INTERNAL_CHECK_CACHE")) return verifyCache(r, try devCopy(r, case_dir, name, &copy), name, &env, "check");
    if (env.contains("KOVA_INTERNAL_FRAGMENT_CACHE") or env.contains("KOVA_INTERNAL_STD_PACK_DIFF")) {
        const dir_copy = try devCopy(r, case_dir, name, &copy);
        for ([_][]const u8{ "build", "run", "test" }) |command| {
            if (try verifyCache(r, dir_copy, name, &env, command) != .passed) return .failed;
        }
        return .passed;
    }
    const dev = std.mem.startsWith(u8, name, "dev_");
    const run_dir = if (dev) try devCopy(r, case_dir, name, &copy) else case_dir;
    const checked = checked: {
        const measured = r.startAction(.check, null);
        defer Runner.Action.finish(measured);
        const release: []const []const u8 = if (dev) &.{} else &.{"--release"};
        break :checked try r.run(.{
            .argv = try std.mem.concat(a, []const u8, &.{ &.{ r.kova, "check" }, release, &.{r.target} }),
            .cwd = .{ .dir = run_dir },
            .environ_map = &env,
        });
    };
    if (dev) if (rewriteNotice(checked.stdout)) |notice| {
        try r.out.print("FAIL {s}: development case fixtures must not need a rewrite (kova check: {s})\n\n", .{ name, notice });
        return .failed;
    };
    const errors = errorCount(want.summary);
    const got = try status(a, checked.term);
    const summary = lastLine(checked.stdout);
    const same = if (errors)
        std.mem.eql(u8, got, "1") and std.mem.eql(u8, summary, want.summary) or
            std.mem.eql(u8, got, "0") and checked.stdout.len == 0 and buildOnly(expected[0..sectionEnd(expected, 0)])
    else
        std.mem.eql(u8, got, "0");
    if (checked.stderr.len != 0 or !same) {
        try r.out.print("FAIL {s}: kova check ended otherwise than the snapshot's default test began (`{s}`, exit: {s}; snapshot: `{s}`, exit: {s})\n{s}{s}\n", .{
            name, summary, got, want.summary, want.exit, checked.stdout, checked.stderr,
        });
        return .failed;
    }
    return .passed;
}

/// How one side of the comparison finds std's declarations, and the path its
/// check must report: the installed image, or, without it, the same rows
/// produced into the machine cache and mapped, or in memory with no cache.
const PrefixSide = enum {
    image,
    cached,
    memory,

    fn marker(side: PrefixSide) []const u8 {
        return switch (side) {
            inline else => |s| "std-" ++ @tagName(s),
        };
    }

    fn set(side: PrefixSide, vars: *std.process.Environ.Map) !void {
        if (side == .cached or side == .memory) try vars.put("KOVA_INTERNAL_NO_STD_PREFIX_IMAGE", "1") else _ = vars.swapRemove("KOVA_INTERNAL_NO_STD_PREFIX_IMAGE");
    }
};

/// Release never opens the body store or the packs. A development test pair
/// gets its own case limit: running every cache setting together can exceed it.
fn verifyPrefix(r: *Runner, original: Io.Dir, name: []const u8, env: *const std.process.Environ.Map, mode: []const u8) !Outcome {
    const release = std.mem.eql(u8, mode, "release");
    const test_cache = std.mem.cutPrefix(u8, mode, "test-");
    const commands: []const []const u8 = if (release) &.{ "check", "build", "test" } else if (test_cache != null) &.{"test"} else &.{mode};
    const Cache = enum { off, populate, verify, reuse };
    const caches: []const Cache = if (release) &.{.off} else if (test_cache) |key| &.{std.meta.stringToEnum(Cache, key) orelse return error.InvalidCacheMode} else std.enums.values(Cache);
    const a = r.arena;
    const path = ".prefix-results";
    const tmp = try std.fs.path.join(a, &.{ r.tmp, "prefix-tmp" });
    var vars = try env.clone(a);
    try vars.put("TMPDIR", tmp);
    try vars.put("KOVA_INTERNAL_RESULT_HASHES", path);
    try vars.put("KOVA_INTERNAL_RESULT_HASHES_ALL", "1");
    for (commands) |command| {
        const tests = std.mem.eql(u8, command, "test");
        const internals = if (tests) try internalsFlag(a, r.io, original) else &.{};
        // Execute tests (caseEnv disables pass reuse), but don't link programs.
        try vars.put("KOVA_INTERNAL_RESULT_HASHES_ONLY", if (tests) "0" else "1");
        for (caches) |cache| {
            try vars.put("KOVA_CACHE", if (cache == .off) "0" else "1");
            try vars.put("KOVA_CACHE_VERIFY", if (cache == .verify) "1" else "0");
            // The installed image against the same rows produced without it.
            const sides: [2]PrefixSide = .{ .image, if (cache == .off) .memory else .cached };
            const argv = try std.mem.concat(a, []const u8, &.{ &.{ r.kova, command }, if (release) &.{"--release"} else &.{}, internals, if (tests and cache == .off) &.{"--fixes"} else &.{}, &.{r.target} });
            const label = try std.fmt.allocPrint(a, "{s} {s} {t}", .{ name, command, cache });
            var scratch = std.heap.ArenaAllocator.init(@import("../arena_backing.zig").allocator);
            defer scratch.deinit();
            var trial = r.*;
            trial.arena = scratch.allocator();
            var results: [2]std.process.RunResult = undefined;
            var dumps: [2][]const u8 = undefined;
            for (&results, &dumps, 0..) |*got, *dump, side| {
                // Tests can leave files in TMPDIR as well as rewrite the package.
                try Io.Dir.cwd().createDir(r.io, tmp, .fromMode(0o700));
                var copy: ?Io.Dir = null;
                const dir = try devCopy(&trial, original, name, &copy);
                defer dir.close(r.io);
                try sides[side].set(&vars);
                const measured = r.startAction(if (tests) .test_default else if (std.mem.eql(u8, command, "check")) .check else .build, command);
                defer Runner.Action.finish(measured);
                got.* = try trial.run(.{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &vars });
                if (got.term != .exited or got.term.exited > 1) {
                    try r.out.print("FAIL {s}: {t} {s}\n{s}{s}\n", .{ label, sides[side], try status(a, got.term), got.stdout, got.stderr });
                    return .failed;
                }
                dump.* = try dir.readFileAlloc(r.io, path, trial.arena, .unlimited);
                try Io.Dir.cwd().deleteTree(r.io, try dir.realPathFileAlloc(r.io, ".", trial.arena));
                try Io.Dir.cwd().deleteTree(r.io, tmp);
            }
            const first, const second = results;
            // Stack-overflow tests can exhaust the stack at different recursion depths.
            const same_output = if (tests) snapshotMatches(first.stdout, second.stdout) else std.mem.eql(u8, first.stdout, second.stdout);
            if (first.term.exited != second.term.exited or !same_output or !std.mem.eql(u8, first.stderr, second.stderr)) {
                try r.out.print("FAIL {s}: {t} exit {d}, {t} exit {d}\n", .{ label, sides[0], first.term.exited, sides[1], second.term.exited });
                try writeDiff(a, r.out, first.stdout, second.stdout);
                try writeDiff(a, r.out, first.stderr, second.stderr);
                return .failed;
            }
            const store: ?[]const u8 = switch (cache) {
                .off => null,
                .verify => "cache-verify",
                .populate, .reuse => "cache-on",
            };
            if (!try comparePrefix(r.out, label, dumps, .{
                // The installed image is of the library without internals, and
                // the body store isn't used with them.
                .sides = if (internals.len != 0) .{ sides[1], sides[1] } else sides,
                .store = if (internals.len != 0) null else store,
                .success = first.term.exited == 0,
                .test_output = if (tests) first.stdout else null,
            })) return .failed;
        }
    }
    return .passed;
}

const PrefixRun = struct {
    /// The path each side's checks must report.
    sides: [2]PrefixSide = .{ .image, .memory },
    store: ?[]const u8 = null,
    success: bool = true,
    test_output: ?[]const u8 = null,
};

/// Each trip through the checker must report its side's path on both sides.
/// A command can stop earlier (e.g. at a missing manifest).
fn comparePrefix(out: *Io.Writer, label: []const u8, dumps: [2][]const u8, run: PrefixRun) !bool {
    const store = run.store;
    const left_hit = std.mem.cutPrefix(u8, dumps[0], "body-hit\n");
    const right_hit = std.mem.cutPrefix(u8, dumps[1], "body-hit\n");
    var lefts = std.mem.tokenizeScalar(u8, left_hit orelse dumps[0], '\n');
    var rights = std.mem.tokenizeScalar(u8, right_hit orelse dumps[1], '\n');
    var fragments: usize = 0;
    var roots: usize = 0;
    var used: usize = 0;
    var packed_count: usize = 0;
    var opened: usize = 0;
    while (true) {
        const left = lefts.next() orelse "";
        const right = rights.next() orelse "";
        if (left.len == 0 and right.len == 0) break;
        if (std.mem.eql(u8, left, run.sides[0].marker()) and std.mem.eql(u8, right, run.sides[1].marker())) {
            used += 1;
            continue;
        }
        const path = std.meta.stringToEnum(PrefixSide, if (std.mem.startsWith(u8, left, "std-")) left["std-".len..] else "");
        if (!std.mem.eql(u8, left, right) or path != null) {
            try out.print("FAIL {s}: different results or wrong std path\n{t}: {s}\n{t}: {s}\n", .{ label, run.sides[0], left, run.sides[1], right });
            return false;
        }
        if (std.mem.startsWith(u8, right, "cache-")) {
            if (store == null or !std.mem.eql(u8, store.?, right)) {
                try out.print("FAIL {s}: unexpected {s}\n", .{ label, right });
                return false;
            }
            opened += 1;
        }
        if (std.mem.startsWith(u8, right, "root\t")) roots += 1;
        if (std.mem.startsWith(u8, right, "frag\t")) {
            fragments += 1;
            if (std.mem.indexOf(u8, right, "\tpack:") != null) packed_count += 1;
        }
    }
    if (store != null and opened != used) {
        try out.print("FAIL {s}: expected {s} for {d} checks, got {d}\n", .{ label, store.?, used, opened });
        return false;
    }
    const tests = if (run.test_output) |text| testSummary(text) else null;
    if (run.success and run.test_output != null and (tests == null or tests.?.total != roots)) {
        try out.print("FAIL {s}: expected test results for {d} roots, got `{s}`\n", .{ label, roots, lastLine(run.test_output.?) });
        return false;
    }
    // A package with no source files can succeed with zero tests and no check.
    if (run.success and used == 0 and (tests == null or roots != 0)) {
        try out.print("FAIL {s}: no std comparison\n", .{label});
        return false;
    }
    const warm = left_hit != null and right_hit != null;
    try out.print("std prefix matched: {s} used={d} packed={d} fragments={d} tests={d} warm={d}\n", .{ label, used, packed_count, fragments, if (tests) |t| t.total else 0, @intFromBool(warm) });
    return true;
}

test "prefix comparison rejects silent fallback, missing cache use and changed results" {
    var buffer: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    const image = "cache-on\nedit\t1\nstd-image\n";
    const cached = "cache-on\nedit\t1\nstd-cached\n";
    const on: PrefixRun = .{ .store = "cache-on", .sides = .{ .image, .cached } };
    try std.testing.expect(try comparePrefix(&out, "ok", .{ image, cached }, on));
    try std.testing.expect(!try comparePrefix(&out, "verify", .{ image, cached }, .{ .store = "cache-verify", .sides = on.sides }));
    try std.testing.expect(!try comparePrefix(&out, "repair", .{ image, "cache-on\nedit\t2\nstd-cached\n" }, on));
    // The image missed and the same rows were produced without it.
    try std.testing.expect(!try comparePrefix(&out, "image miss", .{ cached, cached }, on));
    // Without the cache, the rows were produced in memory, not mapped from it.
    try std.testing.expect(!try comparePrefix(&out, "cache off", .{ "std-image", "std-cached" }, .{}));
    try std.testing.expect(try comparePrefix(&out, "internals", .{ "std-memory", "std-memory" }, .{ .sides = .{ .memory, .memory } }));
    // A result line that starts as a path does isn't one.
    try std.testing.expect(try comparePrefix(&out, "c uses", .{ "std-image\nstd-c\t1:math\n", "std-memory\nstd-c\t1:math\n" }, .{}));
    try std.testing.expect(!try comparePrefix(&out, "empty", .{ "", "" }, .{}));
    try std.testing.expect(try comparePrefix(&out, "manifest", .{ "", "" }, .{ .success = false }));
    try std.testing.expect(!try comparePrefix(&out, "no execution", .{ image, cached }, .{ .store = "cache-on", .sides = on.sides, .test_output = "" }));
}

/// Prime a disposable copy, so formatting and typed-local insertion precede
/// both sides of each comparison. Stop image builds at the fragments: no user code runs.
fn verifyCache(r: *Runner, dir: Io.Dir, name: []const u8, env: *const std.process.Environ.Map, command: []const u8) !Outcome {
    var vars = try env.clone(r.arena);
    const fragments = !std.mem.eql(u8, command, "check");
    const path = ".fragment-results";
    if (fragments) {
        try vars.put("KOVA_INTERNAL_RESULT_HASHES", path);
        try vars.put("KOVA_INTERNAL_RESULT_HASHES_ONLY", "1");
    }
    const pack = vars.contains("KOVA_INTERNAL_STD_PACK_DIFF");
    if (pack) {
        try vars.put("KOVA_INTERNAL_RESULT_HASHES_ALL", "1");
        try vars.put("KOVA_INTERNAL_NO_STD_PACK", "1");
    }
    const Pass = enum { prime, cold, verify, reuse, source, pack };
    const passes: []const Pass = if (pack) &.{ .prime, .source, .pack } else &.{ .prime, .cold, .verify, .reuse };
    const a = @import("../arena_backing.zig").allocator;
    var source: ?[]u8 = null;
    defer if (source) |bytes| a.free(bytes);
    var expected: ?std.process.RunResult = null;
    var digest: [32]u8 = undefined;
    for (passes) |pass| {
        try vars.put("KOVA_CACHE", if (pack or pass == .cold) "0" else "1");
        try vars.put("KOVA_CACHE_VERIFY", if (pass == .verify) "1" else "0");
        if (pass == .pack) _ = vars.swapRemove("KOVA_INTERNAL_NO_STD_PACK");
        const measured = r.startAction(if (fragments) .build else .check, command);
        defer Runner.Action.finish(measured);
        const got = try r.run(.{ .argv = &.{ r.kova, command, r.target }, .cwd = .{ .dir = dir }, .environ_map = &vars });
        if (got.term != .exited or got.term.exited > 1) {
            try r.out.print("FAIL {s}: {t} {s}: {s}\n{s}{s}\n", .{ name, pass, command, try status(r.arena, got.term), got.stdout, got.stderr });
            return .failed;
        }
        if (pass == .prime) {
            if (fragments) try dir.deleteFile(r.io, path);
            continue;
        }
        if (fragments) {
            const dump = try dir.readFileAlloc(r.io, path, a, .unlimited);
            if (pass == .source) source = dump;
            defer if (pass != .source) a.free(dump);
            try dir.deleteFile(r.io, path);
            if (pass == .pack) {
                if (!try comparePack(r.out, name, command, source.?, dump)) return .failed;
            } else if (!pack) {
                // Reuse must replay the world the earlier passes wrote: a
                // sweep whose fragments all missed compared nothing.
                if (pass == .reuse and got.term.exited == 0 and keyedFragments(dump) and !replayed(dump)) {
                    try r.out.print("FAIL {s}: reuse {s} replayed nothing from the store\n", .{ name, command });
                    return .failed;
                }
                const actual = fragmentDigest(dump);
                if (expected != null and !std.mem.eql(u8, &digest, &actual)) {
                    try r.out.print("FAIL {s}: {t} {s} fragments differ from cold\n", .{ name, pass, command });
                    return .failed;
                }
                digest = actual;
            }
        }
        if (expected) |cold| {
            if (cold.term.exited != got.term.exited or !std.mem.eql(u8, cold.stdout, got.stdout) or !std.mem.eql(u8, cold.stderr, got.stderr)) {
                try r.out.print("FAIL {s}: {t} {s} (exit {d}):\n{s}{s}\n{t} {s} (exit {d}):\n{s}{s}\n", .{ name, passes[1], command, cold.term.exited, cold.stdout, cold.stderr, pass, command, got.term.exited, got.stdout, got.stderr });
                return .failed;
            }
        } else expected = got;
    }
    return .passed;
}

/// A fragment row with a body or recipe key, not a pack symbol or raw name.
fn keyedFragments(dump: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, dump, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "frag\t")) {
        var fields = std.mem.splitScalar(u8, line, '\t');
        for (0..3) |_| _ = fields.next();
        const key = fields.next() orelse continue;
        if (std.mem.indexOfScalar(u8, key, ':') == null) return true;
    };
    return false;
}

/// A fragment hit of an exact package world, or, where a build kept no
/// world (a diagnostic retry), a hit of the body store's own records.
fn replayed(dump: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, dump, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "store\t")) return true;
        const row = std.mem.cutPrefix(u8, line, "world\texact\t") orelse continue;
        const fragments = row[(std.mem.indexOfScalar(u8, row, '\t') orelse continue) + 1 ..];
        if ((std.fmt.parseInt(u32, fragments, 10) catch 0) != 0) return true;
    }
    return false;
}

test "a reuse pass must replay fragments" {
    try std.testing.expect(keyedFragments("frag\thosted\tkova|main\tab12\t1\t2\t3\t4\t5\n"));
    try std.testing.expect(!keyedFragments("frag\thosted\tkova|main\tpack:hosted:kova|main\t1\t2\t3\t4\t5\n"));
    try std.testing.expect(replayed("cpu\t1\t2\nworld\texact\t3\t4\n"));
    try std.testing.expect(replayed("store\t21\nworld\tnew\t0\t0\n"));
    try std.testing.expect(!replayed("world\texact\t3\t0\nworld\tcarried\t0\t9\n"));
}

fn fragmentDigest(dump: []const u8) [32]u8 {
    var h: std.crypto.hash.Blake3 = .init(.{});
    var lines = std.mem.tokenizeScalar(u8, dump, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "frag\t")) {
        h.update(line);
        h.update("\n");
    };
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

/// The source build can emit helpers no fixup reaches. Only definitions taken
/// from the pack need a match, including ones with no body-store key.
fn comparePack(out: *Io.Writer, name: []const u8, command: []const u8, source: []const u8, installed: []const u8) !bool {
    const a = @import("../arena_backing.zig").allocator;
    var results: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer results.deinit(a);
    const Form = enum { hosted, written };
    var hits: std.enums.EnumArray(Form, usize) = .initFill(0);
    for ([_][]const u8{ source, installed }, 0..) |dump, side| {
        var lines = std.mem.tokenizeScalar(u8, dump, '\n');
        while (lines.next()) |line| {
            const row = std.mem.cutPrefix(u8, line, "frag\t") orelse continue;
            var fields = std.mem.splitScalar(u8, row, '\t');
            const form = fields.first();
            _ = fields.next() orelse return error.InvalidFragmentRow;
            const symbol = row[0 .. row.len - fields.rest().len - 1]; // form and qualified name
            const key = fields.next() orelse return error.InvalidFragmentRow;
            const hashes = fields.rest(); // combined, code, data, fixups, PC
            if (std.mem.countScalar(u8, hashes, '\t') != 4) return error.InvalidFragmentRow;
            const from_pack = std.mem.startsWith(u8, key, "pack:");
            if (side == 0) {
                if (from_pack) return error.UnexpectedPackHit;
                const slot = try results.getOrPut(a, symbol);
                if (slot.found_existing) return error.DuplicateSourceFragment;
                slot.value_ptr.* = hashes;
            } else if (from_pack) {
                const want = if (results.fetchRemove(symbol)) |entry| entry.value else "missing";
                if (!std.mem.eql(u8, want, hashes)) {
                    try out.print("FAIL {s}: {s} {s} (combined, code, data, fixups, PC)\nsource: {s}\npack:   {s}\n", .{ name, command, symbol, want, hashes });
                    return false;
                }
                const image = std.meta.stringToEnum(Form, form) orelse return error.InvalidPackForm;
                hits.getPtr(image).* += 1;
            }
        }
    }
    try out.print("std pack matched: {s} {s} hosted={d} written={d}\n", .{ name, command, hits.get(.hosted), hits.get(.written) });
    return true;
}

test "packed definitions match by form and symbol, not cache key or source reach" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const source = "frag\thosted\thelper\traw:helper\t1\t2\t3\t4\t5\n" ++
        "frag\twritten\tf\traw:f\t6\t7\t8\t9\t0\n";
    const hit = "frag\twritten\tf\tpack:f\t6\t7\t8\t9\t0\n";
    try std.testing.expect(try comparePack(&out.writer, "example", "build", source, hit));
    try std.testing.expectEqualStrings("std pack matched: example build hosted=0 written=1\n", out.written());
    for ([_][]const u8{
        "frag\thosted\tf\tpack:f\t6\t7\t8\t9\t0\n",
        "frag\twritten\tg\tpack:g\t6\t7\t8\t9\t0\n",
        "frag\twritten\tf\tpack:f\t6\t7\t8\t9\t1\n",
    }) |wrong| try std.testing.expect(!try comparePack(&out.writer, "example", "build", source, wrong));
    // A package build can emit several programs. One matching source definition
    // must not cover two hits or mask another definition with different bytes.
    try std.testing.expect(!try comparePack(&out.writer, "example", "build", source, hit ++ hit));
    const other = "frag\twritten\tf\traw:f\t1\t2\t3\t4\t5\n";
    try std.testing.expectError(error.DuplicateSourceFragment, comparePack(&out.writer, "example", "build", other ++ source, hit ++ hit));
    const second = "frag\twritten\t2:f\traw:f\t1\t2\t3\t4\t5\n";
    const second_hit = "frag\twritten\t2:f\tpack:f\t1\t2\t3\t4\t5\n";
    try std.testing.expect(try comparePack(&out.writer, "example", "build", source ++ second, hit ++ second_hit));
    try std.testing.expectError(error.UnexpectedPackHit, comparePack(&out.writer, "example", "build", hit, hit));
}

/// Whether a summary line counts errors, as `1 error` and `3 errors, 1 warning` do.
fn errorCount(summary: []const u8) bool {
    const space = std.mem.indexOfScalar(u8, summary, ' ') orelse return false;
    _ = std.fmt.parseInt(usize, summary[0..space], 10) catch return false;
    const noun = summary[space + 1 .. std.mem.indexOfScalar(u8, summary, ',') orelse summary.len];
    return std.mem.eql(u8, noun, "error") or std.mem.eql(u8, noun, "errors");
}

test errorCount {
    try std.testing.expect(errorCount("1 error"));
    try std.testing.expect(errorCount("12 errors"));
    try std.testing.expect(errorCount("3 errors, 1 warning"));
    try std.testing.expect(!errorCount("4 tests: 4 passed, 0 failed"));
    try std.testing.expect(!errorCount("1 warning"));
    try std.testing.expect(!errorCount("x errors"));
}

/// Whether every error `section` shows is one only a build finds: the C compiler's on a
/// header or source, the linker's, C and Kova disagreeing on what was linked, or a C name
/// the link shares with kova's runtime, which a build reads from the compiled objects and
/// the runtime it links.
fn buildOnly(section: []const u8) bool {
    var rest = section;
    var any = false;
    while (std.mem.indexOf(u8, rest, "error[")) |i| {
        rest = rest[i + "error[".len ..];
        const code = rest[0 .. std.mem.indexOfScalar(u8, rest, ']') orelse return false];
        for ([_][]const u8{ "c-header", "c-source", "c-lib", "c-link", "c-left-out", "c-disagree", "c-name" }) |c| {
            if (std.mem.eql(u8, code, c)) break;
        } else return false;
        any = true;
    }
    return any;
}

test buildOnly {
    try std.testing.expect(buildOnly("a.kova:1:1: error[c-link]: x\nb.kova:2:1: error[c-lib]: y\n\n2 errors\n"));
    try std.testing.expect(!buildOnly("a.kova:1:1: error[c-link]: x\nb.kova:2:1: error[unknown-type]: y\n"));
    try std.testing.expect(!buildOnly("1 test: 1 passed, 0 failed\n"));
    try std.testing.expect(buildOnly("c.h:4:6: error[c-name]: x\nkova.toml:5:12: error[c-name]: y\n\n2 errors\n"));
    try std.testing.expect(!buildOnly("c.h:4:6: error[c-name]: x\na.kova:2:1: error[unknown-type]: y\n"));
}

/// What the snapshot gives the default `kova test`, in its first section (up to the first
/// section of anything else): the last line kova wrote before its fixes' reports, its
/// summary, and the exit status after them.
fn defaultTest(expected: []const u8) ?struct { summary: []const u8, exit: []const u8 } {
    var end = expected.len;
    for ([_][]const u8{ "\ntest: ", "\nrun: ", "\nlibrary: " }) |next| {
        if (std.mem.indexOf(u8, expected, next)) |i| end = @min(end, i);
    }
    const section = std.mem.trimEnd(u8, expected[0..end], "\n");
    const exit_line = if (std.mem.lastIndexOfScalar(u8, section, '\n')) |i| i + 1 else 0;
    const shown = section[0 .. std.mem.indexOf(u8, section, "\n\nfix of ") orelse exit_line];
    return .{
        .summary = lastLine(shown),
        .exit = std.mem.cutPrefix(u8, section[exit_line..], "exit: ") orelse return null,
    };
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    return trimmed[if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0..];
}

test defaultTest {
    const t = std.testing;
    const passing = defaultTest("pass  a\n1 test: 1 passed, 0 failed\nexit: 0\n").?;
    try t.expectEqualStrings("1 test: 1 passed, 0 failed", passing.summary);
    try t.expectEqualStrings("0", passing.exit);
    const fixed = defaultTest("error[E1]: x\n\n1 error\n\nfix of x\nok\nexit: 1\n\ntest: --seed=1\nexit: 0\n").?;
    try t.expectEqualStrings("1 error", fixed.summary);
    try t.expectEqualStrings("1", fixed.exit);
    try t.expectEqualStrings("125", defaultTest("1 test\nexit: 125\n\nrun: main\nexit: 0\n").?.exit);
    try t.expectEqual(null, defaultTest("pass  a\n"));
    try t.expectEqualStrings("2 tests: 1 passed, 1 failed", lastLine("FAIL  b\n2 tests: 1 passed, 1 failed\n"));
}

/// Whether the snapshot shows a C host run on the case's library, or the case's runs.txt has
/// a program the snapshot doesn't show rejected.
fn buildsSomething(r: *Runner, case_dir: Io.Dir, expected: []const u8) !bool {
    if (hasHost(r.io, case_dir)) if (std.mem.indexOf(u8, expected, "\nlibrary: ")) |start| {
        if (std.mem.indexOf(u8, expected[start..sectionEnd(expected, start + 1)], "\nhost:\n") != null) return true;
    };
    const runs = case_dir.readFileAlloc(r.io, "runs.txt", r.arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    var lines = std.mem.splitScalar(u8, runs, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const header = try std.fmt.allocPrint(r.arena, "\nrun: {s}\n", .{line});
        const start = std.mem.indexOf(u8, expected, header) orelse return true;
        if (!rejectedProgramOracle(expected[start..sectionEnd(expected, start + 1)])) return true;
    }
    return false;
}

/// Only the snapshot's program sections, `run:`, belong to this lane, and, for another target,
/// the sections of its tests, the default `kova test` and each line of `tests.txt` that
/// applies (`targetVariants`), where they show tests that ran, and, where the target is this
/// machine's, its C hosts: a case without any states nothing that runs, so the lane runs none
/// rather than invent what one should give.
pub fn runWrittenCase(r: *Runner, dir: Io.Dir, name: []const u8) !Outcome {
    const a = r.arena;
    const io = r.io;
    var case_dir = try dir.openDir(io, name, .{ .iterate = true });
    defer case_dir.close(io);
    const expected_txt = try case_dir.readFileAlloc(io, "expected.txt", a, .unlimited);
    const chosen = (try snapshotOf(r, case_dir, name, expected_txt) orelse return .failed).text;
    // Where a program's backend is threads alone, `kova` notes no choice of it, as in `runCase`.
    const snapshot = withoutDocSnapshot(if (r.show_io_note and !io_backend.chooses(r.build_for orelse host_target))
        try @import("checks.zig").withoutIoNotes(a, chosen)
    else
        chosen);
    const tests = if (r.build_for != null) defaultTestSection(snapshot) else null;
    const variants = if (r.build_for != null) try targetVariants(r, case_dir, snapshot) else &.{};
    const run_start = std.mem.indexOf(u8, snapshot, "\nrun: ");
    const library_start = std.mem.indexOf(u8, snapshot, "\nlibrary: ");
    const hosts = r.build_for != null and hasHost(io, case_dir) and
        std.mem.indexOf(u8, snapshot[library_start orelse snapshot.len ..], "\nhost:\n") != null;
    if (tests == null and variants.len == 0 and run_start == null and !hosts) return .not_run;
    const dev = std.mem.startsWith(u8, name, "dev_");
    const env = switch (try caseEnv(a, io, r.env, case_dir, r.tmp, name)) {
        .env => |e| e,
        .failed => |why| {
            try r.out.print("FAIL {s}: {s}\n", .{ name, why });
            return .failed;
        },
    };
    var copy: ?Io.Dir = null;
    defer if (copy) |d| d.close(io);
    const run_dir = if (dev) try devCopy(r, case_dir, name, &copy) else case_dir;
    r.internals = try internalsFlag(a, io, case_dir);
    if (tests) |wanted| if (!try writtenTests(r, run_dir, &env, dev, name, &.{"--fixes"}, null, wanted)) return .failed;
    for (variants) |v| {
        if (v.sanitized and !r.sanitizesTarget()) {
            r.written_detail.actions.skipped += 1;
            continue;
        }
        const parsed = try testLine(r, &env, name, v.line) orelse return .failed;
        const line_dir = if (parsed.dev) try devCopy(r, case_dir, name, &copy) else run_dir;
        if (!try writtenTests(r, line_dir, &parsed.env, dev or parsed.dev, name, parsed.flags[@intFromBool(parsed.dev)..], v.line, v.section)) return .failed;
    }
    if (run_start) |start| {
        const runs = case_dir.readFileAlloc(io, "runs.txt", a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return error.MissingRunsFile,
            else => |e| return e,
        };
        const expected = snapshot[start .. std.mem.indexOfPos(u8, snapshot, start, "\nlibrary: ") orelse snapshot.len];
        const actual = try programRuns(r, run_dir, &env, runs, dev, expected);
        if (!snapshotMatches(expected, actual)) {
            try r.out.print("FAIL {s}\n--- expected program runs\n+++ written program runs\n", .{name});
            try writeDiff(a, r.out, expected, actual);
            try r.out.writeByte('\n');
            return .failed;
        }
        if (r.written_detail.actions.failed != 0) {
            try r.out.print("FAIL {s}: written program build or execution failed\n", .{name});
            return .failed;
        }
    }
    // A host's library is built with a sanitizer, and the host by this machine's C compiler.
    if (hosts and !r.sanitizesTarget()) {
        r.written_detail.actions.skipped += 1;
    } else if (hosts) {
        const expected = snapshot[library_start.?..];
        r.written_detail.actions.failed += 1;
        switch (try hostRuns(r, case_dir, run_dir, &env, name)) {
            .shown => |actual| if (!snapshotMatches(expected, actual)) {
                try r.out.print("FAIL {s}\n--- expected C hosts\n+++ written C hosts\n", .{name});
                try writeDiff(a, r.out, expected, actual);
                try r.out.writeByte('\n');
                return .failed;
            },
            .declined => |why| {
                r.written_detail.actions.failed -= 1;
                r.written_detail.decline(why);
                return .passed;
            },
            .failed => return .failed,
        }
        r.written_detail.actions.failed -= 1;
        r.written_detail.actions.passed += 1;
    }
    return .passed;
}

/// A line of `tests.txt` the lane for another target runs, its section of the snapshot, and
/// whether it asks for a sanitizer, which runs only where the compiler makes sanitized code.
const Variant = struct { line: []const u8, section: []const u8, sanitized: bool };

/// The lines of the case's `tests.txt` that apply to another target, each with its section,
/// where it shows tests that ran: not a `check` or `build` line, which runs with the case's
/// tests on the machine the cases run on.
fn targetVariants(r: *Runner, case_dir: Io.Dir, snapshot: []const u8) ![]const Variant {
    const lines = case_dir.readFileAlloc(r.io, "tests.txt", r.arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    var found: std.ArrayList(Variant) = .empty;
    var cursor: usize = 0;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const section = snapshotSection(snapshot, &cursor, try std.fmt.allocPrint(r.arena, "\ntest: {s}\n", .{line}));
        // Its flags as `testLine` reads them: a first `check` or `build` after the variables.
        var flags: std.ArrayList([]const u8) = .empty;
        for (runWords(r.arena, line) catch continue) |w| if (!w.variable()) try flags.append(r.arena, w.text);
        const first = if (flags.items.len > 0) flags.items[0] else "";
        if (std.mem.eql(u8, first, "check") or std.mem.eql(u8, first, "build") or !showsTests(section)) continue;
        const sanitized = for (flags.items) |flag| {
            if (std.mem.startsWith(u8, flag, "--sanitize")) break true;
        } else false;
        try found.append(r.arena, .{ .line = line, .section = section, .sanitized = sanitized });
    }
    return found.items;
}

test targetVariants {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tests.txt", .data = "--seed=7\n# a comment\ncheck --target=macos-arm64\nbuild --target=linux-arm64\n--sanitize\nheap\n--list\nA=1 check\n--seed=7\n" });
    var r: Runner = undefined;
    r.arena = arena.allocator();
    r.io = io;
    const snapshot = "pass  a\n1 test: 1 passed, 0 failed\nexit: 0\n\ntest: --seed=7\n1 test: 1 passed, 0 failed\nexit: 0\n" ++
        "\ntest: check --target=macos-arm64\n1 test: 1 passed, 0 failed\nexit: 0\n\ntest: build --target=linux-arm64\n1 test: 1 passed, 0 failed\nexit: 0\n" ++
        "\ntest: --sanitize\n1 test: 1 passed, 0 failed\nexit: 0\n" ++
        "\ntest: heap\n1 test: 1 passed, 0 failed\nexit: 0\n\ntest: --list\na\nexit: 0\n\ntest: A=1 check\n1 test: 1 passed, 0 failed\nexit: 0\n" ++
        "\ntest: --seed=7\nFAIL  a\n1 test: 0 passed, 1 failed\nexit: 1\n";
    const found = try targetVariants(&r, tmp.dir, snapshot);
    try t.expectEqual(4, found.len);
    try t.expectEqualStrings("\ntest: --seed=7\n1 test: 1 passed, 0 failed\nexit: 0\n", found[0].section);
    try t.expect(found[1].sanitized and !found[0].sanitized);
    try t.expectEqualStrings("heap", found[2].line);
    try t.expectEqualStrings("\ntest: --seed=7\nFAIL  a\n1 test: 0 passed, 1 failed\nexit: 1\n", found[3].section);
}

/// The snapshot's first section, what the default `kova test` gives (its fixes' reports
/// included), where it shows at least one test that ran.
fn defaultTestSection(expected: []const u8) ?[]const u8 {
    var end = expected.len;
    for ([_][]const u8{ "\ntest: ", "\nrun: ", "\nlibrary: " }) |next| {
        if (std.mem.indexOf(u8, expected, next)) |i| end = @min(end, i);
    }
    const section = expected[0..end];
    return if (showsTests(section)) section else null;
}

/// Whether a section of the snapshot shows at least one test that ran: its summary before
/// its exit status counts one.
fn showsTests(section: []const u8) bool {
    const exit = std.mem.lastIndexOf(u8, section, "\nexit: ") orelse return false;
    const summary = testSummary(section[0..exit]) orelse return false;
    return summary.total != 0;
}

test defaultTestSection {
    const t = std.testing;
    try t.expectEqualStrings("pass  a\n1 test: 1 passed, 0 failed\nexit: 0\n", defaultTestSection("pass  a\n1 test: 1 passed, 0 failed\nexit: 0\n\nrun: main\nexit: 0\n").?);
    try t.expectEqual(null, defaultTestSection("a.kova:1:1: error[x]: y\n\n1 error\nexit: 1\n"));
    try t.expectEqual(null, defaultTestSection("0 tests: 0 passed, 0 failed\nexit: 0\n"));
}

/// A `kova test` of a case built for the lane's target and run through its runner, as the
/// ordinary pass runs it, with `flags`: the default (`variant` null) against the snapshot's
/// first section, or the line `variant` of `tests.txt` against its section; `wanted` is the
/// section. A build that stops at a limit the compiler names for the target is "not yet"; any
/// other difference fails the case. Whether it didn't fail.
fn writtenTests(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, dev: bool, name: []const u8, flags: []const []const u8, variant: ?[]const u8, wanted: []const u8) !bool {
    const a = r.arena;
    r.written_detail.actions.failed += 1;
    const target = try std.mem.concat(a, u8, &.{ "--target=", r.build_for.?.name() });
    const result = try r.timedTests(dir, env, dev, try std.mem.concat(a, []const u8, &.{ flags, &.{target} }), variant);
    // As the ordinary pass.
    const stdout = try r.withoutIoNote(result.stdout);
    const shown = try stableDiagnostics(a, name, stdout) orelse stdout;
    const written = try r.withoutRunnerNotes(try std.mem.concat(a, u8, &.{ shown, result.stderr }));
    if (targetRefusal(result.term, written)) |why| {
        r.written_detail.actions.failed -= 1;
        r.written_detail.decline(why);
        return true;
    }
    const header = if (variant) |line| try std.fmt.allocPrint(a, "\ntest: {s}\n", .{line}) else "";
    const actual = try std.fmt.allocPrint(a, "{s}{s}exit: {s}\n", .{ header, written, try status(a, result.term) });
    if (!snapshotMatches(wanted, actual)) {
        try r.out.print("FAIL {s}\n--- expected tests\n+++ written tests\n", .{name});
        try writeDiff(a, r.out, wanted, actual);
        try r.out.writeByte('\n');
        return false;
    }
    r.written_detail.actions.failed -= 1;
    r.written_detail.actions.passed += 1;
    return true;
}

const WrittenExe = struct { path: []const u8, diagnostics: []const u8 };

const WrittenBuild = union(enum) { executable: WrittenExe, declined: []const u8, failed: std.process.RunResult };

fn buildWritten(r: *Runner, src: Io.Dir, env: *const std.process.Environ.Map, flags: []const []const u8, release: bool) !WrittenBuild {
    const a = r.arena;
    const io = r.io;
    const cwd = Io.Dir.cwd();
    const counts = r.written_detail.actions;
    const output = try std.fs.path.join(a, &.{ r.tmp, try std.fmt.allocPrint(a, "written-{d}", .{counts.passed + counts.failed + counts.declined}) });
    try cwd.createDir(io, output, .default_dir);
    var action_dir = try cwd.openDir(io, output, .{});
    defer action_dir.close(io);
    try action_dir.createDir(io, "output", .default_dir);
    var dest = try action_dir.openDir(io, "output", .{ .iterate = true });
    defer dest.close(io);
    // From the directory `kova run` runs in, so a relative path the run names, as a `$CC`
    // of `./vendor/cc`, finds the same file.
    const out_dir = try std.mem.concat(a, u8, &.{ "--out-dir=", try dest.realPathFileAlloc(io, ".", a) });
    const tier: []const []const u8 = if (release and !hasFlag(flags, "--release")) &.{"--release"} else &.{};
    const target: []const []const u8 = if (r.build_for) |t| &.{try std.mem.concat(a, u8, &.{ "--target=", t.name() })} else &.{};
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ r.kova, "build", out_dir }, tier, target, flags, &.{r.target} });
    const result = try r.run(.{ .argv = argv, .cwd = .{ .dir = src }, .environ_map = env });
    if (writtenBlocker(result.term, result.stderr)) |why| return .{ .declined = why };
    if (r.build_for != null) if (targetRefusal(result.term, result.stderr)) |why| return .{ .declined = why };
    if (!result.term.success()) return .{ .failed = result };
    var it = dest.iterate();
    const entry = (try it.next(io)) orelse return error.MissingWrittenExecutable;
    if (entry.kind != .file) return error.MissingWrittenExecutable;
    const path = try dest.realPathFileAlloc(io, entry.name, a);
    if (try it.next(io) != null) return error.MultipleWrittenOutputs;
    // How an x86-64 Linux image links; one for another target is the compiler's own.
    if (r.build_for == null and host_target.eql(.x86_64_linux)) switch (try elf_written.link(io, path)) {
        .musl => r.written_detail.actions.musl += 1,
        .glibc => r.written_detail.actions.glibc_linked += 1,
    };
    // Replay build diagnostics inside the launch so tty scripts also see them on the terminal.
    const diagnostics = if (result.stderr.len == 0) "" else diag: {
        const rel = "build.stderr";
        try action_dir.writeFile(io, .{ .sub_path = rel, .data = result.stderr });
        break :diag try action_dir.realPathFileAlloc(io, rel, a);
    };
    return .{ .executable = .{ .path = path, .diagnostics = diagnostics } };
}

/// A `build` line of `tests.txt`: `kova build`, `--release` but in a `dev_` case, with the
/// line's flags, of the path among them from the case's directory, else of the case target,
/// run in an empty folder of its own with `--out-dir=.`, so what it prints is each output's
/// name and the case's directory gets no `kova-out/`.
fn buildLine(r: *Runner, run_dir: Io.Dir, env: *const std.process.Environ.Map, dev: bool, flags: []const []const u8, line: []const u8) !std.process.RunResult {
    const a = r.arena;
    const io = r.io;
    const measured = r.startAction(.build, line);
    defer Runner.Action.finish(measured);
    var path = r.target;
    var options: std.ArrayList([]const u8) = .empty;
    for (flags) |flag| if (std.mem.startsWith(u8, flag, "-")) try options.append(a, flag) else {
        path = flag;
    };
    const package = try run_dir.realPathFileAlloc(io, ".", a);
    const source = try std.fs.path.join(a, &.{ package, path });
    const output = try std.fs.path.join(a, &.{ r.tmp, try std.fmt.allocPrint(a, "build-{x}", .{std.hash.Wyhash.hash(0, line)}) });
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, output) catch {};
    try cwd.createDirPath(io, output);
    var dest = try cwd.openDir(io, output, .{});
    defer dest.close(io);
    const release: []const []const u8 = if (dev) &.{} else &.{"--release"};
    var result = try r.run(.{
        .argv = try std.mem.concat(a, []const u8, &.{ &.{ r.kova, "build", "--out-dir=." }, release, options.items, &.{source} }),
        .cwd = .{ .dir = dest },
        .environ_map = env,
    });
    try r.traceArtifacts(dest, run_dir);
    result.stderr = withoutPackageBanner(result.stderr, package);
    return result;
}

/// These builds use a separate output directory, unlike the hosted commands they're
/// compared with. Omit only the banner for the package we explicitly built.
fn withoutPackageBanner(stderr: []u8, source: []const u8) []u8 {
    if (!std.mem.startsWith(u8, stderr, "package ")) return stderr;
    const nl = std.mem.indexOfScalar(u8, stderr, '\n') orelse return stderr;
    if (nl < source.len + " at ".len or !std.mem.endsWith(u8, stderr[0..nl], source)) return stderr;
    if (!std.mem.eql(u8, stderr[nl - source.len - " at ".len .. nl - source.len], " at ")) return stderr;
    return stderr[nl + 1 ..];
}

fn hasFlag(flags: []const []const u8, name: []const u8) bool {
    for (flags) |flag| if (std.mem.eql(u8, flag, name)) return true;
    return false;
}

/// Why a build for another target is "not yet": the compiler ended it (exit 1), though the
/// snapshot shows the program built for the host, and its first error is one of a limit it
/// names as its own (`target_limits`): the line. Any other first error, as a type or a link
/// error only this target gets, a crash or another status is a failure.
fn targetRefusal(term: std.process.Child.Term, stderr: []const u8) ?[]const u8 {
    if (term != .exited or term.exited != 1) return null;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    const first = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "error[") != null) break line;
    } else return null;
    for (target_limits) |limit| {
        if (std.mem.indexOf(u8, first, limit[0]) != null and std.mem.endsWith(u8, first, limit[1])) return first;
    }
    return null;
}

/// The errors of a build for another target that are the compiler's limits there, not the
/// program's, each a part of the line and its end: a construct it doesn't build for the target
/// yet, a size past what the target's code addresses, and a C header not found, as a C
/// library's is where its headers aren't provided for the target yet (not any other C error).
const target_limits = [_][2][]const u8{
    .{ "error[not-supported]: ", "" },
    .{ "error[target-limit]: ", "" },
    .{ "error[c-header]: '", "' not found" },
};

test targetRefusal {
    const gap = "error[not-supported]: `main` uses floats, which the compiler doesn't build for linux-arm64 yet";
    try std.testing.expectEqualStrings(gap, targetRefusal(.{ .exited = 1 }, "warning: x\n" ++ gap ++ "\n1 error\n").?);
    const header = "c.h:2:10: error[c-header]: 'stdlib.h' not found";
    try std.testing.expectEqualStrings(header, targetRefusal(.{ .exited = 1 }, header ++ "\nsrc/main.kova:21:13: error[handle-pointer]: x\n").?);
    // Another first error, even before a limit; no error; a crash.
    try std.testing.expectEqual(null, targetRefusal(.{ .exited = 1 }, "src/main.kova:3:5: error[type-mismatch]: x\n" ++ gap ++ "\n"));
    try std.testing.expectEqual(null, targetRefusal(.{ .exited = 1 }, "error[native-link]: x\n"));
    try std.testing.expectEqual(null, targetRefusal(.{ .exited = 1 }, "c.h:3:1: error[c-header]: expected ';' after declaration\n"));
    try std.testing.expectEqual(null, targetRefusal(.{ .exited = 1 }, "error: no `kova.toml` at or above `.`\n"));
    try std.testing.expectEqual(null, targetRefusal(.{ .exited = 134 }, gap));
    try std.testing.expectEqual(null, targetRefusal(.{ .signal = .SEGV }, gap));
}

fn writtenBlocker(term: std.process.Child.Term, stderr: []const u8) ?[]const u8 {
    const line = native_protocol.blocker(term, stderr, native_protocol.build_blocked) orelse return null;
    return if (std.mem.startsWith(u8, line, native_protocol.build_blocked)) line[native_protocol.build_blocked.len..] else line;
}

test writtenBlocker {
    const declined: std.process.Child.Term = .{ .exited = native_protocol.decline_status };
    const report = "warning\n" ++ native_protocol.build_blocked ++ "no native body (detail)\n";
    try std.testing.expectEqualStrings("no native body (detail)", writtenBlocker(declined, report).?);
    try std.testing.expectEqual(null, writtenBlocker(.{ .exited = 0 }, report));
    try std.testing.expectEqual(null, writtenBlocker(.{ .exited = 1 }, report));
    try std.testing.expectEqual(null, writtenBlocker(.{ .signal = .SEGV }, report));
    try std.testing.expectEqual(null, writtenBlocker(declined, ""));
    try std.testing.expectEqual(null, writtenBlocker(declined, native_protocol.build_blocked ++ "\n"));
    try std.testing.expectEqual(null, writtenBlocker(declined, "linked a library\n"));
}

/// What precedes a written program's path in `--run-written` and `--exec-written` where a
/// runner runs it: the runner's words, as `KOVA_INTERNAL_RUNNER` gives them.
const runner_flag = "--runner=";

/// Match kova run's signal scope: scripted TERM targets the supervisor,
/// while Ctrl-C on a terminal can reach both processes.
pub fn launchWritten(a: Allocator, io: Io, diagnostics: []const u8, args: []const [:0]const u8) !u8 {
    var buffer: [4096]u8 = undefined;
    var report: Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
    const scope: temp.SignalScope = .init();
    defer scope.deinit(&report.interface);
    if (diagnostics.len != 0) {
        const text = try Io.Dir.cwd().readFileAlloc(io, diagnostics, a, .unlimited);
        try report.interface.writeAll(text);
        try report.interface.flush();
    }
    const line = try lifeline.ofThisProcess(io);
    const self = try std.process.executablePathAlloc(io, a);
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ self, "--exec-written", try std.fmt.allocPrint(a, "{f}", .{line}) }, args });
    try temp.checkInterrupted();
    const guard = line.file();
    var child = try std.process.spawn(io, .{ .argv = argv, .inherit_files = if (guard) |*f| f[0..1] else &.{} });
    defer child.kill(io);
    const slot = temp.track(&child, false);
    defer temp.untrack(slot);
    return switch (try child.wait(io)) {
        .exited => |code| normal: {
            temp.forget();
            break :normal code;
        },
        .signal, .stopped => |sig| signalled: {
            // Don't collapse a fault into an ordinary numeric exit status.
            if (native_protocol.hardFault(sig)) try process.raiseDefault(sig);
            break :signalled 128 +| @as(u8, @truncate(@backingInt(sig)));
        },
        .unknown => 1,
    };
}

/// A timed-out supervisor is killed even if the program ignores TERM. Don't
/// leave that program holding the runner's pipes or terminal open.
pub fn execWritten(a: Allocator, io: Io, lifeline_arg: []const u8, args_and_runner: []const [:0]const u8) !u8 {
    lifeline.hold(try .parse(lifeline_arg)) catch |err| return switch (err) {
        error.ParentExited => error.WrittenSupervisorExited,
        else => |e| e,
    };
    // A program for another target runs as its runner's argument, found on the `PATH`.
    if (std.mem.cutPrefix(u8, args_and_runner[0], runner_flag)) |words| {
        var runner: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, words, " \t\n");
        while (it.next()) |word| try runner.append(a, word);
        const path = args_and_runner[1];
        const argv = try std.mem.concat(a, []const u8, &.{ &.{std.fs.path.basename(path)}, args_and_runner[2..] });
        return std.process.replace(io, .{ .argv = try launch.runnerArgs(a, runner.items, path, argv) });
    }
    const args = args_and_runner;
    const path = args[0];
    const argv = try a.alloc([]const u8, args.len);
    argv[0] = std.fs.path.basename(path);
    for (args[1..], argv[1..]) |arg, *v| v.* = arg;
    return std.process.replace(io, .{ .argv = argv, .exe = .{ .explicit = .{ .dir = .cwd(), .path = path } } });
}

fn checkNativeRun(r: *Runner, term: std.process.Child.Term, text: []const u8) !void {
    if (r.written_lane or r.scoring()) return;
    if (native_protocol.blocker(term, text, native_protocol.run_blocked)) |line| {
        r.blocker = line;
        return error.NativeDecline;
    }
    if (native_protocol.runFault(term, text)) return error.NativeProgramFault;
}

/// Credits a written run whose section, `out` from `start`, is the snapshot's `wanted`.
fn writtenRan(r: *Runner, out: *std.ArrayList(u8), start: usize, wanted: []const u8, term: std.process.Child.Term) !void {
    const actual = out.items[start..];
    if (term == .signal and native_protocol.hardFault(term.signal)) return r.out.print("written program crashed: {s}\n", .{try status(r.arena, term)});
    if (snapshotMatches(wanted, actual)) {
        r.written_detail.actions.failed -= 1;
        r.written_detail.actions.passed += 1;
    }
}

/// Each `runs.txt` command runs with `kova run` or the freshly built executable.
/// Skips and declines reproduce their sections without earning execution credit.
/// A line is a command line, split into words (see `runWords`): any
/// flags of `kova run` (see `Runner.argv`), any `NAME=value` that adds a variable to the
/// environment of the run, the program's name, which `kova run` gives it, and the arguments.
/// An empty line, or one that starts with `#`, is no run. `# cwd-symlink: NAME`
/// declares a fixture shared by all program lanes.
fn programRuns(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, runs: []const u8, dev: bool, expected: []const u8) ![]const u8 {
    const arena = r.arena;
    const io = r.io;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, runs, '\n');
    var prior_decline: ?[]const u8 = null;
    var written_oracle = expected;
    var cursor: usize = 0;
    run: while (lines.next()) |line| {
        const cwd_link = "# cwd-symlink: ";
        if (std.mem.startsWith(u8, line, cwd_link)) {
            const name = line[cwd_link.len..];
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadCwdSymlink;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return error.BadCwdSymlink;
            const cwd = try dir.realPathFileAlloc(io, ".", arena);
            const path = try std.fs.path.join(arena, &.{ env.get("TMPDIR") orelse r.tmp, name });
            Io.Dir.cwd().symLink(io, cwd, path, .{ .is_directory = true }) catch |err| switch (err) {
                // The ordinary test may already have made this link.
                error.PathAlreadyExists => {
                    const target = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
                    if (!std.mem.eql(u8, target, cwd)) return error.BadCwdSymlink;
                },
                else => |e| return e,
            };
            continue;
        }
        if (line.len == 0 or line[0] == '#') continue;
        const header = try std.fmt.allocPrint(arena, "\nrun: {s}\n", .{line});
        // The flags of `kova run`, the variables, then the program's name, which `kova run`
        // gives it, then the arguments, then where stdout goes.
        var words = try runWords(arena, line);
        var flags: std.ArrayList([]const u8) = .empty;
        for (words[0..try runFlags(words)]) |w| try flags.append(arena, w.text);
        words = words[flags.items.len..];
        if (!r.written_lane and r.leaves(.run, flags.items)) {
            try out.appendSlice(arena, snapshotSection(expected, &cursor, header));
            continue;
        }
        // A write to `/dev/full`, which Linux has and macOS hasn't: left to the snapshot there.
        const no_full = words.len >= 2 and std.mem.eql(u8, words[words.len - 2].text, ">") and
            std.mem.eql(u8, words[words.len - 1].text, "/dev/full") and
            if (Io.Dir.cwd().access(io, "/dev/full", .{})) |_| false else |_| true;
        if (!r.written_lane and no_full) {
            if (r.scoring()) {
                const measured = r.startAction(.run, line);
                defer Runner.Action.finish(measured);
                try r.traceSkip(try r.traceBegin(&.{ r.kova, "run" }), "host lacks /dev/full");
                continue;
            }
            r.unbuilt = true;
            try out.appendSlice(arena, snapshotSection(expected, &cursor, header));
            continue;
        }
        const wanted = if (r.written_lane) action: {
            // The same command can appear twice with different expectations.
            // Do not search ahead in a stale or reordered snapshot.
            if (!std.mem.startsWith(u8, written_oracle, header)) {
                r.written_detail.actions.failed += 1;
                return error.MissingRunSnapshot;
            }
            const end = sectionEnd(written_oracle, 1);
            const text = written_oracle[0..end];
            written_oracle = written_oracle[end..];
            break :action text;
        } else "";
        if (r.written_lane) {
            // A sanitized program is system-linked: a target's lane runs it where it makes one.
            if (rejectedProgramOracle(wanted) or no_full or !r.sanitizesTarget() and for (flags.items) |flag| {
                if (std.mem.startsWith(u8, flag, "--sanitize")) break true;
            } else false) {
                r.written_detail.actions.skipped += 1;
                try out.appendSlice(arena, wanted);
                continue;
            }
            // Charge the action before build or I/O, so a timeout still counts.
            r.written_detail.actions.failed += 1;
        }
        const measured = r.startAction(.run, line);
        defer Runner.Action.finish(measured);
        var run_env = try env.clone(arena);
        var args: std.ArrayList([]const u8) = .empty;
        var named = false;
        // `$TMPDIR` is the case's temporary directory, which a program may write in.
        if (env.get("TMPDIR")) |tmp| for (words) |*w| {
            w.text = try std.mem.replaceOwned(u8, arena, w.text, "$TMPDIR", tmp);
        };
        // What a person types at the run's own terminal, at the end of the line.
        var steps: ?[]const TtyStep = null;
        if (words.len >= 3 and std.mem.eql(u8, words[words.len - 3].text, "&") and std.mem.eql(u8, words[words.len - 2].text, "tty")) {
            const keys = dir.readFileAlloc(io, words[words.len - 1].text, arena, .unlimited) catch return error.MissingStdin;
            steps = try ttySteps(arena, keys);
            words = words[0 .. words.len - 3];
        }
        // The signals sent as the program writes lines, from the end of the line.
        var signals: std.ArrayList(process.Signal) = .empty;
        while (words.len >= 3 and std.mem.eql(u8, words[words.len - 3].text, "&") and std.mem.eql(u8, words[words.len - 2].text, "kill")) : (words = words[0 .. words.len - 3]) {
            const name = words[words.len - 1].text;
            const sig: process.Signal = if (std.mem.eql(u8, name, "-INT")) .INT else if (std.mem.eql(u8, name, "-TERM")) .TERM else if (std.mem.eql(u8, name, "-HUP")) .HUP else return error.BadRedirect;
            try signals.insert(arena, 0, sig);
        }
        var stdout: @FieldType(temp.RunOptions, "stdout") = .pipe;
        var file: ?Io.File = null;
        var redirected: ?[]const u8 = null;
        defer if (file) |f| f.close(io);
        var stdin: ?Io.File = null;
        var missing_input = false;
        defer if (stdin) |f| f.close(io);
        if (words.len >= 4 and std.mem.eql(u8, words[words.len - 4].text, "|") and std.mem.eql(u8, words[words.len - 3].text, "head") and std.mem.eql(u8, words[words.len - 2].text, "-n")) {
            stdout = .{ .head = std.fmt.parseInt(usize, words[words.len - 1].text, 10) catch return error.BadRedirect };
            words = words[0 .. words.len - 4];
        } else if (words.len >= 2 and std.mem.eql(u8, words[words.len - 2].text, ">")) {
            const path = words[words.len - 1].text;
            file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
            if (r.scoring() and !std.mem.eql(u8, path, "/dev/full")) redirected = path;
            stdout = .{ .file = file.? };
            words = words[0 .. words.len - 2];
        }
        if (words.len >= 2 and std.mem.eql(u8, words[words.len - 2].text, "<")) {
            const path = words[words.len - 1].text;
            stdin = dir.openFile(io, path, .{}) catch |err| missing: {
                if (r.scoring() and r.trace.?.reference != null and err == error.FileNotFound) {
                    missing_input = true;
                    break :missing null;
                }
                // A declined program did not write its scratch output. The
                // consumer can't run with equivalent input (and we must not
                // run its producer with C to fabricate that prerequisite).
                if (prior_decline != null and err == error.FileNotFound and
                    std.mem.startsWith(u8, path, r.tmp) and path.len > r.tmp.len and std.fs.path.isSep(path[r.tmp.len]))
                {
                    r.written_detail.actions.failed -= 1;
                    r.written_detail.actions.skipped += 1;
                    try out.appendSlice(arena, wanted);
                    continue :run;
                }
                return error.MissingStdin;
            };
            words = words[0 .. words.len - 2];
        }
        if (signals.items.len > 0 and stdout != .pipe) return error.BadRedirect;
        for (words) |w| if (std.mem.eql(u8, w.text, "|") or std.mem.eql(u8, w.text, ">") or std.mem.eql(u8, w.text, "<") or std.mem.eql(u8, w.text, "&")) return error.BadRedirect;
        for (words) |w| {
            if (!named and w.eq != null) {
                const key = w.text[0..w.eq.?];
                const value = w.text[w.eq.? + 1 ..];
                try run_env.put(key, value);
            } else if (!named) {
                named = true;
            } else try args.append(arena, w.text);
        }
        const start = out.items.len;
        const prefix: []const []const u8 = if (!r.written_lane) try r.argv("run", dev, flags.items) else switch (try buildWritten(r, dir, &run_env, flags.items, !dev or hasFlag(flags.items, "--release"))) {
            .declined => |reason| {
                r.written_detail.actions.failed -= 1;
                r.written_detail.decline(reason);
                prior_decline = prior_decline orelse reason;
                try out.appendSlice(arena, wanted);
                continue;
            },
            .failed => |result| {
                try out.appendSlice(arena, header);
                try out.appendSlice(arena, "build failed:\n");
                try runOutput(arena, &out, env, result);
                continue;
            },
            .executable => |exe| try std.mem.concat(arena, []const u8, &.{
                &.{ try std.process.executablePathAlloc(io, arena), "--run-written", exe.diagnostics },
                if (r.exec_runner.len != 0) &.{try std.mem.concat(arena, u8, &.{ runner_flag, r.exec_runner })} else &.{},
                &.{exe.path},
            }),
        };
        const separator: []const []const u8 = if (!r.written_lane and args.items.len > 0) &.{"--"} else &.{};
        const argv = try std.mem.concat(arena, []const u8, &.{ prefix, separator, args.items });
        if (r.lacksCommand(argv) or missing_input) {
            try r.traceSkip(try r.traceBegin(argv), if (r.lacksCommand(argv)) "candidate lacks command" else "missing input from a prior action");
            continue;
        }
        if (steps) |typed| {
            if (signals.items.len > 0 or stdout != .pipe or stdin != null) return error.BadRedirect;
            var traced_env: std.process.Environ.Map = undefined;
            const path = if (r.trace != null) try r.traceBegin(argv) else null;
            const use_env = if (path) |p| (try r.traceEnv(p, argv, &run_env, &traced_env)).? else &run_env;
            const ran = try ttyRun(r, argv, dir, use_env, typed);
            if (path) |p| {
                try trace.result(arena, io, p, ran.term, ran.shown, "");
                if (r.scoring()) {
                    try r.traceWorkspace(p, dir);
                    var receipt = try Io.Dir.cwd().openDir(io, p, .{});
                    defer receipt.close(io);
                    const state = try std.fmt.allocPrint(arena, "{d} steps typed; terminal restored: {}", .{ ran.typed, ran.restored });
                    try receipt.writeFile(io, .{ .sub_path = "tty", .data = state });
                }
            }
            if (r.scoring()) continue;
            try out.appendSlice(arena, header);
            const normalized = r.withoutRunnerNote(try std.mem.replaceOwned(u8, arena, ran.shown, "\r\n", "\n"), ran.term);
            try checkNativeRun(r, ran.term, normalized);
            const shown = try r.withoutIoNote(normalized);
            if (shown.len > 0) {
                try out.appendSlice(arena, "terminal:\n");
                try linesOf(arena, &out, env, shown);
            }
            for (typed[ran.typed..]) |step| try out.print(arena, "not typed: {s}\n", .{step.line});
            try out.print(arena, "mode: {s}\nexit: {s}\n", .{ if (ran.restored) "as found" else "changed", try status(arena, ran.term) });
            if (r.written_lane) try writtenRan(r, &out, start, wanted, ran.term);
            continue;
        }
        const result = try r.run(.{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &run_env, .stdout = stdout, .stdin = stdin, .signals = signals.items });
        if (r.scoring()) {
            if (redirected) |file_path| {
                const cwd = Io.Dir.cwd();
                if ((try cwd.statFile(io, file_path, .{})).kind != .file) return error.UnexpectedRedirect;
                var receipt = try cwd.openDir(io, r.trace.?.last.?, .{});
                defer receipt.close(io);
                try cwd.copyFile(file_path, receipt, "redirect", io, .{});
            }
            continue;
        }
        try out.appendSlice(arena, header);
        var shown = result;
        try checkNativeRun(r, result.term, result.stderr);
        shown.stderr = try sanitizerCut(arena, try r.withoutIoNote(r.withoutRunnerNote(shown.stderr, result.term)));
        try runOutput(arena, &out, env, shown);
        if (r.written_lane) try writtenRan(r, &out, start, wanted, result.term);
    }
    return out.items;
}

/// A run's pseudo-terminal's size: neither 80 by 24, which a program might print without
/// asking.
const tty_columns = 100;

const tty_rows = 30;

/// How a run on a pseudo-terminal went: what the terminal showed, how many steps were typed,
/// whether its mode at the end is the one it started with.
const TtyRun = struct { term: std.process.Child.Term, shown: []const u8, typed: usize, restored: bool };

/// Runs `argv` with a pseudo-terminal of its own as its standard streams and controlling
/// terminal (`ctty`), types each of `steps` as its time comes, and reads what the terminal
/// shows until every holder of the terminal's side closes it.
fn ttyRun(r: *Runner, argv: []const []const u8, dir: Io.Dir, env: *const std.process.Environ.Map, steps: []const TtyStep) !TtyRun {
    const arena = r.arena;
    const io = r.io;
    const pty: Pty = try .open(io, tty_rows, tty_columns);
    defer pty.close(io);
    var first: Pty.Mode = undefined;
    var child = child: {
        defer pty.side.close(io);
        first = try pty.mode();
        const wrapped = try std.mem.concat(arena, []const u8, &.{ &.{ try std.process.executablePathAlloc(io, arena), "--ctty" }, argv });
        break :child try std.process.spawn(io, .{ .argv = wrapped, .cwd = .{ .dir = dir }, .environ_map = env, .stdin = .{ .file = pty.side }, .stdout = .{ .file = pty.side }, .stderr = .{ .file = pty.side } });
    };
    defer child.kill(io);
    const slot = temp.track(&child, true);
    defer temp.untrack(slot);
    var shown: std.ArrayList(u8) = .empty;
    var typed: usize = 0;
    // Where the next step looks for its text from.
    var from: usize = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        if (try pty.read(&buf, 10)) |n| {
            // Every holder of the program's side has closed it.
            if (n == 0) break;
            try shown.appendSlice(arena, buf[0..n]);
        }
        if (typed == steps.len) continue;
        const step = steps[typed];
        const at = std.mem.indexOfPos(u8, shown.items, from, step.text) orelse continue;
        const mode = try pty.mode();
        const now: TtyMode = if (!mode.lines()) .raw else if (mode.echo()) .line else .secret;
        if (now != step.mode) continue;
        pty.write(step.keys);
        from = at + step.text.len;
        typed += 1;
    }
    const term = try child.wait(io);
    return .{ .term = term, .shown = shown.items, .typed = typed, .restored = first.same(try pty.mode()) };
}

/// What a host's build and run showed, and why the case fails, if it does: a host that
/// didn't compile, or a library with a global symbol the header doesn't name, or one it
/// names missing. A library that didn't build is what `kova build` reported.
const Host = struct {
    text: []const u8,
    failed: ?[]const u8 = null,
    declined: ?[]const u8 = null,
};

/// The case's C host under AddressSanitizer, or once for each line of `host.txt`, each
/// sanitizer a run of its own, so a case can split its runs into another case: what
/// they showed, for the snapshot; the first build's blocker; or `failed`, which `r.out` then
/// says why.
fn hostRuns(r: *Runner, case_dir: Io.Dir, run_dir: Io.Dir, env: *const std.process.Environ.Map, name: []const u8) !union(enum) { shown: []const u8, declined: []const u8, failed } {
    const arena = r.arena;
    const text = case_dir.readFileAlloc(r.io, "host.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    const lines = switch (try hostLines(arena, text)) {
        .runs => |runs| runs,
        .wrong => |why| {
            try r.out.print("FAIL {s}: {s}\n\n", .{ name, why });
            return .failed;
        },
    };
    var shown: []const u8 = "";
    for (lines) |line| {
        const thread = std.mem.eql(u8, line, "--sanitize=thread");
        const host = host: {
            const measured = r.startAction(.host, if (thread) line else null);
            defer Runner.Action.finish(measured);
            break :host try hostRun(r, run_dir, env, name, thread);
        };
        if (host.declined) |blocked| return .{ .declined = blocked };
        shown = try std.mem.concat(arena, u8, &.{ shown, host.text });
        if (host.failed) |problem| if (!std.mem.startsWith(u8, name, "err_")) {
            try r.out.print("FAIL {s}: {s}\n{s}\n", .{ name, problem, host.text });
            return .failed;
        };
    }
    return .{ .shown = shown };
}

/// The host's runs `host.txt` names, `--sanitize` alone without one; or what is wrong with
/// it: no run, a line that is no run, or a run named twice.
fn hostLines(arena: Allocator, text: ?[]const u8) !union(enum) { runs: []const []const u8, wrong: []const u8 } {
    const given = text orelse return .{ .runs = &.{"--sanitize"} };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, given, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        if (!std.mem.eql(u8, line, "--sanitize") and !std.mem.eql(u8, line, "--sanitize=thread"))
            return .{ .wrong = try std.fmt.allocPrint(arena, "a line of host.txt is `--sanitize`, `--sanitize=thread`, or a comment after `#`, and `{s}` is none of them", .{line}) };
        for (lines.items) |seen| if (std.mem.eql(u8, seen, line))
            return .{ .wrong = try std.fmt.allocPrint(arena, "host.txt names `{s}` twice: delete one, as each run shows the same", .{line}) };
        try lines.append(arena, line);
    }
    if (lines.items.len == 0) return .{ .wrong = "host.txt names no run: add a line `--sanitize` or `--sanitize=thread`, or delete the file to run the host under `--sanitize`" };
    return .{ .runs = lines.items };
}

test hostLines {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = (try hostLines(arena, null)).runs;
    try t.expectEqual(1, none.len);
    try t.expectEqualStrings("--sanitize", none[0]);
    const both = (try hostLines(arena, "# why\n--sanitize=thread\n\n--sanitize\n")).runs;
    try t.expectEqual(2, both.len);
    try t.expectEqualStrings("--sanitize=thread", both[0]);
    try t.expectEqualStrings("--sanitize", both[1]);
    try t.expect(std.mem.startsWith(u8, (try hostLines(arena, "")).wrong, "host.txt names no run: "));
    try t.expect(std.mem.startsWith(u8, (try hostLines(arena, "# only a comment\n")).wrong, "host.txt names no run: "));
    try t.expectEqualStrings("a line of host.txt is `--sanitize`, `--sanitize=thread`, or a comment after `#`, and `--sanitize=address` is none of them", (try hostLines(arena, "--sanitize=address\n")).wrong);
    try t.expectEqualStrings("host.txt names `--sanitize` twice: delete one, as each run shows the same", (try hostLines(arena, "--sanitize\n--sanitize=thread\n--sanitize\n")).wrong);
}

fn hasHost(io: Io, dir: Io.Dir) bool {
    dir.access(io, "host.c", .{}) catch return false;
    return true;
}

/// A sanitizer can exit 1, and a failed build tool's stderr can appear on kova's stdout.
fn libraryBuildSanitizerFault(stdout: []const u8, stderr: []const u8) bool {
    for ([_][]const u8{ stdout, stderr }) |text| {
        for ([_][]const u8{
            "ERROR: AddressSanitizer",
            "ERROR: LeakSanitizer",
            "AddressSanitizer:DEADLYSIGNAL",
            "WARNING: ThreadSanitizer",
            "FATAL: ThreadSanitizer",
            ": runtime error: ",
        }) |marker| if (std.mem.indexOf(u8, text, marker) != null) return true;
    }
    return false;
}

test libraryBuildSanitizerFault {
    const expect = std.testing.expect;
    const rejected = "error: no exports\n";
    try expect(!libraryBuildSanitizerFault(rejected, ""));
    try expect(libraryBuildSanitizerFault(rejected, "==42==ERROR: AddressSanitizer: heap-use-after-free\n"));
    try expect(libraryBuildSanitizerFault("compiler.c:3:5: runtime error: signed integer overflow\n", ""));
}

/// Builds the library of the case in `dir`, compiles its `host.c` against it and runs it
/// (see the file's header), under ThreadSanitizer if `thread`, else AddressSanitizer, and gives what each step showed, for
/// `expected.txt`. A step that fails ends it, with what it wrote. On macOS the shared library
/// is `lib<name>.dylib`, which what it shows names as Linux's `lib<name>.so`, so one snapshot
/// holds both; and `nm` shows each C name with the `_` Mach-O gives it, which `globalSymbols`
/// leaves out.
fn hostRun(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, name: []const u8, thread: bool) !Host {
    const shown = try hostRunShown(r, dir, env, name, thread);
    if (@import("../host/target.zig").target.os != .macos) return shown;
    return .{ .text = try std.mem.replaceOwned(u8, r.arena, shown.text, ".dylib", ".so"), .failed = shown.failed, .declined = shown.declined };
}

fn hostRunShown(r: *Runner, dir: Io.Dir, env: *const std.process.Environ.Map, name: []const u8, thread: bool) !Host {
    const arena = r.arena;
    const io = r.io;
    var out: std.ArrayList(u8) = .empty;
    const case_path = try dir.realPathFileAlloc(io, r.target, arena);
    const lib_path = try std.fmt.allocPrint(arena, "{s}/{s}-library{s}", .{ r.tmp, name, if (thread) "-thread" else "" });
    try Io.Dir.cwd().createDirPath(io, lib_path);
    var lib = try Io.Dir.cwd().openDir(io, lib_path, .{ .iterate = true });
    defer lib.close(io);
    const sanitize: []const u8 = if (thread) "--sanitize=thread" else "--sanitize";
    var built = try r.run(.{ .argv = try std.mem.concat(arena, []const u8, &.{&.{ r.kova, "build", "--out-dir=.", "--release", sanitize, case_path }}), .cwd = .{ .dir = lib }, .environ_map = env });
    try r.traceArtifacts(lib, dir);
    if (r.scoring()) return .{ .text = "" }; // The C toolchain and host are not compiler commands.
    built.stderr = withoutPackageBanner(built.stderr, case_path);
    if (native_protocol.blocker(built.term, built.stderr, native_protocol.build_blocked)) |line|
        return .{ .text = "", .declined = line };
    if (libraryBuildSanitizerFault(built.stdout, built.stderr)) {
        try runOutput(arena, &out, env, built);
        return .{ .text = out.items, .failed = "sanitizer reported a fault during the library build" };
    }
    var files: std.ArrayList([]const u8) = .empty;
    var it = lib.iterate();
    while (try it.next(io)) |e| try files.append(arena, try arena.dupe(u8, e.name));
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    try out.print(arena, "\nlibrary: {s}{s}\n", .{ if (thread) "--sanitize=thread\n" else "", if (files.items.len == 0) "(no file)" else try std.mem.join(arena, " ", files.items) });
    const h = for (files.items) |f| {
        if (std.mem.endsWith(u8, f, ".h")) break f;
    } else null;
    if (!built.term.success() or h == null) {
        // Snapshot a rejected build or a Kova-only library with no products.
        try runOutput(arena, &out, env, built);
        const no_products = built.term.success() and files.items.len == 0 and built.stdout.len == 0;
        const rejected = built.term == .exited and built.term.exited == 1;
        return .{ .text = out.items, .failed = if (no_products or rejected) null else "library build did not produce a header" };
    }
    const header = try lib.readFileAlloc(io, h.?, arena, .unlimited);
    // A run under ThreadSanitizer shows the header and the symbols once, in the first.
    if (!thread) {
        try out.print(arena, "{s}:\n", .{h.?});
        try linesOf(arena, &out, env, header);
    }
    const stem = h.?[0 .. h.?.len - ".h".len];
    const archive = try std.fmt.allocPrint(arena, "{s}/lib{s}.a", .{ lib_path, stem });
    var failed: ?[]const u8 = null;
    if (!thread) {
        const host_os = @import("../host/target.zig").target.os;
        const shared = try std.fmt.allocPrint(arena, "lib{s}.{s}", .{ stem, @import("../precompiled.zig").sharedSuffix(host_os) });
        const symbols = try globalSymbols(r, &out, &.{ "nm", "-g", "--defined-only", archive }) orelse return .{ .text = out.items, .failed = "`nm` failed on the library" };
        // A Mach-O dynamic library's exports are its global symbols: it has no table of its own.
        const dynamic = try globalSymbols(r, &out, &.{ "nm", if (host_os == .macos) "-g" else "-D", "--defined-only", try std.fmt.allocPrint(arena, "{s}/{s}", .{ lib_path, shared }) }) orelse return .{ .text = out.items, .failed = "`nm` failed on the library" };
        try out.print(arena, "symbols: {s}\n", .{symbols});
        if (!std.mem.eql(u8, symbols, dynamic)) {
            try out.print(arena, "{s}'s symbols: {s}\n", .{ shared, dynamic });
            failed = "the .a's global symbols and the .so's differ";
        } else if (!std.mem.eql(u8, symbols, try headerFunctions(arena, header))) failed = "the library's global symbols aren't the functions its header declares";
    }
    var argv: std.ArrayList([]const u8) = .empty;
    const compiler = @import("../system_cc.zig").clangCompiler(env.get("CC"), thread);
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    while (words.next()) |w| try argv.append(arena, w);
    const host = try std.fmt.allocPrint(arena, "{s}/host", .{lib_path});
    // What the header says a program links with the `.a`: `-lm`, and the libraries of the
    // package's `[c]`.
    const with = linkFlags(arena, header, stem) catch return .{ .text = out.items, .failed = "the header has no line `// Link lib<name>.a with …, or lib<name>.so.`" };
    try argv.appendSlice(arena, if (thread) &cflags.sanitize_thread else &cflags.sanitize_address);
    try argv.appendSlice(arena, &.{ "-I", lib_path, "host.c", archive });
    try argv.appendSlice(arena, with);
    try argv.appendSlice(arena, &.{ "-o", host });
    try argv.appendSlice(arena, &.{ "-Wall", "-Wextra", "-Werror" });
    const cc = try r.run(.{ .argv = argv.items, .cwd = .{ .dir = dir }, .environ_map = env });
    if (!cc.term.success()) {
        try out.appendSlice(arena, "host.c: the C compiler failed\n");
        try runOutput(arena, &out, env, cc);
        return .{ .text = out.items, .failed = "host.c doesn't compile" };
    }
    // A report ends the host by `exit(1)`, as on Linux, not Apple's default `abort()`, so one
    // snapshot holds both. A Kova program's runtime sets that itself (`native_asan.h`), a
    // library's leaves it to its host.
    var host_env = try env.clone(arena);
    if (host_env.get("ASAN_OPTIONS") == null) try host_env.put("ASAN_OPTIONS", "abort_on_error=0");
    var ran = try r.run(.{ .argv = &.{host}, .cwd = .{ .dir = dir }, .environ_map = &host_env });
    ran.stderr = try sanitizerCut(arena, ran.stderr);
    try out.appendSlice(arena, "host:\n");
    try runOutput(arena, &out, env, ran);
    return .{ .text = out.items, .failed = failed };
}

/// The flags the library `stem`'s `header` says a program links its `.a` with, in its line
/// `// Link lib<stem>.a with -lm -lz, or lib<stem>.so.`
fn linkFlags(arena: Allocator, header: []const u8, stem: []const u8) ![]const []const u8 {
    const start = try std.fmt.allocPrint(arena, "// Link lib{s}.a with ", .{stem});
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, start)) continue;
        const end = std.mem.indexOf(u8, line, ", or ") orelse return error.NoLinkLine;
        var flags: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, line[start.len..end], ' ');
        while (words.next()) |w| try flags.append(arena, w);
        return flags.items;
    }
    return error.NoLinkLine;
}

test linkFlags {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const flags = try linkFlags(arena_state.allocator(), "// x.h\n// Link libx.a with -lm -lz, or libx.so.\n", "x");
    try std.testing.expectEqual(2, flags.len);
    try std.testing.expectEqualStrings("-lz", flags[1]);
    try std.testing.expectError(error.NoLinkLine, linkFlags(arena_state.allocator(), "// y.h\n", "y"));
}

/// The names of the global symbols `nm` lists with `argv`, sorted, joined by a space, but
/// those AddressSanitizer or the linker adds (`addedSymbol`); null when it fails, which `out` then shows.
fn globalSymbols(r: *Runner, out: *std.ArrayList(u8), argv: []const []const u8) !?[]const u8 {
    const arena = r.arena;
    const ran = r.run(.{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => {
            try out.appendSlice(arena, "there is no `nm`, which lists the library's symbols: install binutils\n");
            return null;
        },
        else => return err,
    };
    if (!ran.term.success()) {
        try out.print(arena, "`{s}` failed:\n{s}", .{ try std.mem.join(arena, " ", argv), ran.stderr });
        return null;
    }
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, ran.stdout, '\n');
    // `0000000000002010 T cache_new`; an archive's member's name, `cache.o:`, has one word.
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        var last: []const u8 = "";
        var count: usize = 0;
        while (words.next()) |w| : (count += 1) last = w;
        // Mach-O's C names start with `_`.
        const c_name = if (@import("../host/target.zig").target.os == .macos and std.mem.startsWith(u8, last, "_")) last[1..] else last;
        if (count >= 2 and !addedSymbol(c_name)) try names.append(arena, c_name);
    }
    return try sortedJoin(arena, names.items);
}

/// Whether `name` is a global symbol a sanitizer or the linker adds, not the library: Clang's
/// AddressSanitizer gives a `-fPIC` object `___asan_globals_registered`, and GNU ld a shared
/// library a `__start_` and a `__stop_` symbol for each section a C identifier names that
/// they are used for, hidden or not: `__start_asan_globals`, or a C source's linker set's
/// (`tests/cases/c-abi/c_library_sections`). An `export fn` so named would be dropped too, and fail the
/// case, as the header still declares it.
fn addedSymbol(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "__start_") or std.mem.startsWith(u8, name, "__stop_")) return true;
    return std.mem.startsWith(u8, name, "__") and std.mem.indexOf(u8, name, "san_") != null;
}

/// The names of the functions `header` declares, sorted, joined by a space: of each line
/// that ends in `);`, the word before the first `(`.
fn headerFunctions(arena: Allocator, header: []const u8) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const code = if (std.mem.indexOf(u8, line, "/*")) |k| std.mem.trimEnd(u8, line[0..k], " ") else line;
        if (!std.mem.endsWith(u8, code, ");") or std.mem.startsWith(u8, code, "//")) continue;
        const open = std.mem.indexOfScalar(u8, code, '(') orelse continue;
        const before = std.mem.trimEnd(u8, code[0..open], " ");
        const start = if (std.mem.lastIndexOfAny(u8, before, " *")) |k| k + 1 else 0;
        try names.append(arena, before[start..]);
    }
    return sortedJoin(arena, names.items);
}

fn sortedJoin(arena: Allocator, names: [][]const u8) ![]const u8 {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return std.mem.join(arena, " ", names);
}

test headerFunctions {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const header = "// x.h\ntypedef struct Cache Cache;\nCache *cache_new(size_t cap); /* NULL if there is none */\n\nint32_t add(int32_t a, int32_t b);\nvoid cache_free(Cache *cache);\n";
    try std.testing.expectEqualStrings("add cache_free cache_new", try headerFunctions(arena, header));
}

/// `text`, a host's or a run's stderr, with a report of AddressSanitizer cut to the line that names the
/// fault, as `AddressSanitizer: attempting double-free`: the rest, its addresses, stacks
/// and process, differs on each run.
fn sanitizerCut(arena: Allocator, text: []u8) ![]u8 {
    const marker = "ERROR: AddressSanitizer: ";
    const k = std.mem.indexOf(u8, text, marker) orelse return text;
    // The report starts at the line of `=` above the one that names it.
    var start = if (std.mem.lastIndexOfScalar(u8, text[0..k], '\n')) |n| n + 1 else 0;
    if (start > 0) {
        const above = if (std.mem.lastIndexOfScalar(u8, text[0 .. start - 1], '\n')) |n| n + 1 else 0;
        if (std.mem.trim(u8, text[above .. start - 1], "=").len == 0) start = above;
    }
    const rest = text[k + marker.len ..];
    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    const fault = line[0 .. std.mem.indexOf(u8, line, " on ") orelse line.len];
    return std.mem.concat(arena, u8, &.{ text[0..start], "AddressSanitizer: ", fault, " (the rest of its report differs on each run)\n" });
}

test sanitizerCut {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = "before\n=====\n==12==ERROR: AddressSanitizer: attempting double-free on 0x7b in thread T0:\n    #0 0x4a\nSUMMARY: x\n==12==ABORTING\n";
    try std.testing.expectEqualStrings("before\nAddressSanitizer: attempting double-free (the rest of its report differs on each run)\n", try sanitizerCut(arena, try arena.dupe(u8, report)));
    try std.testing.expectEqualStrings("quiet\n", try sanitizerCut(arena, try arena.dupe(u8, "quiet\n")));
}

/// The copy of the case `name` a development build and a `check` line of `tests.txt` run in,
/// `<tmp>/dev-copy/<name>`, made at its first use in `copy`: a development build and
/// `kova check --apply` may write the case's files.
fn devCopy(r: *Runner, case_dir: Io.Dir, name: []const u8, copy: *?Io.Dir) !Io.Dir {
    if (copy.*) |d| return d;
    const copies = try std.fs.path.join(r.arena, &.{ r.tmp, "dev-copy" });
    try Io.Dir.cwd().createDirPath(r.io, copies);
    const path = try std.fs.path.join(r.arena, &.{ copies, name });
    _ = try copyCase(r.arena, r.io, case_dir, path, r.trace != null);
    copy.* = try Io.Dir.cwd().openDir(r.io, path, .{});
    return copy.*.?;
}

test "a development copy keeps its case's directory name" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cases/calc");
    try tmp.dir.writeFile(io, .{ .sub_path = "cases/calc/calc.kova", .data = "" });
    var r: Runner = undefined;
    r.arena = arena_state.allocator();
    r.io = io;
    r.tmp = try tmp.dir.realPathFileAlloc(io, ".", r.arena);
    var case_dir = try tmp.dir.openDir(io, "cases/calc", .{});
    defer case_dir.close(io);
    var copy: ?Io.Dir = null;
    const made = try devCopy(&r, case_dir, "calc", &copy);
    defer made.close(io);
    const path = try made.realPathFileAlloc(io, ".", r.arena);
    try std.testing.expectEqualStrings("calc", std.fs.path.basename(path));
    try made.access(io, "calc.kova", .{});
    // Asked again, it is the same copy.
    try std.testing.expectEqual(made.handle, (try devCopy(&r, case_dir, "calc", &copy)).handle);
}

const Copy = struct { names: []const []const u8, texts: []const []const u8 };

/// Copies a case, every file of it, to a new directory `tmp`, and returns the names and texts
/// of its `.kova` files, each named by its path, as `src/text/words.kova`. The data files a case's
/// tests and runs read, as `sample.txt` or `pages/`, are copied too, so a `dev_` case sees
/// what a release build in the case's own directory does.
fn copyCase(arena: Allocator, io: Io, case_dir: Io.Dir, tmp: []const u8, keep_mtime: bool) !Copy {
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, tmp, .default_dir);
    var dir = try cwd.openDir(io, tmp, .{});
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    try copyDir(arena, io, case_dir, dir, "", false, keep_mtime, &names, &texts);
    return .{ .names = names.items, .texts = texts.items };
}

/// Copies the files in `rel` below `from` to the same path below `to`, then those of each
/// directory in it, adding each `.kova` file's path and text outside of testdata/.
fn copyDir(arena: Allocator, io: Io, from: Io.Dir, to: Io.Dir, rel: []const u8, fixture_dir: bool, keep_mtime: bool, names: *std.ArrayList([]const u8), texts: *std.ArrayList([]const u8)) !void {
    var dir = try from.openDir(io, if (rel.len == 0) "." else rel, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = if (rel.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, entry.name });
        const fixture = fixture_dir or std.mem.eql(u8, entry.name, "testdata");
        if (entry.kind == .directory) {
            try to.createDir(io, path, .default_dir);
            try copyDir(arena, io, from, to, path, fixture, keep_mtime, names, texts);
            continue;
        }
        if (fixture and entry.kind == .sym_link) {
            var target: [Io.Dir.max_path_bytes]u8 = undefined;
            const len = try from.readLink(io, path, &target);
            try to.symLink(io, target[0..len], path, .{});
            continue;
        }
        // Other links are copied as the files they name, so the copy lacks nothing the case reads.
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const x = !fixture and std.mem.endsWith(u8, entry.name, ".kova");
        const text = try from.readFileAlloc(io, path, arena, .unlimited);
        try to.writeFile(io, .{ .sub_path = path, .data = text });
        // A C source or header in the copy can expose its mtime via __TIMESTAMP__.
        if (keep_mtime) try to.setTimestamps(io, path, .{ .modify_timestamp = .init((try from.statFile(io, path, .{})).mtime) });
        if (!x) continue;
        try names.append(arena, path);
        try texts.append(arena, text);
    }
}

/// Check that the first pass rewrites exactly the files flagged by `kova test --release`,
/// or nothing in a development case (no release output). The second pass rewrites nothing.
/// Development and formatter cases exercise real writes; other cases use in-memory writes.
/// With real writes, `changes` gets a section for each file the first pass rewrote, by name:
/// `format: <name>` and the rewrite's diff, which `error[format]` shows only the start of.
fn checkRewrite(r: *Runner, case_dir: Io.Dir, tmp: []const u8, env: *const std.process.Environ.Map, release_output: ?[]const u8, real_writes: bool, changes: *Io.Writer.Allocating) !?[]const u8 {
    const measured = r.startAction(.format, null);
    defer Runner.Action.finish(measured);
    const arena = r.arena;
    const io = r.io;
    const copy = try copyCase(arena, io, case_dir, tmp, r.trace != null);
    var dir = try Io.Dir.cwd().openDir(io, tmp, .{});
    defer dir.close(io);

    const args: []const []const u8 = if (real_writes) &.{ r.kova, "check", r.target } else &.{ r.kova, "check", "--internal-format-probe", r.target };
    if (r.scoring()) {
        const options: temp.RunOptions = .{ .argv = args, .cwd = .{ .dir = dir }, .environ_map = env };
        // The in-memory formatter probe is not a type check. Also run the ordinary
        // check used by the check lane for fixtures that do not need a dev check.
        if (!std.mem.startsWith(u8, std.fs.path.basename(tmp), "dev_") and !try caseFile(io, case_dir, "internals.txt")) {
            var release = options;
            release.argv = &.{ r.kova, "check", "--release", r.target };
            _ = try r.run(release);
        }
        _ = try r.run(options);
        if (real_writes) _ = try r.run(options);
        return null;
    }
    const first = try r.run(.{ .argv = args, .cwd = .{ .dir = dir }, .environ_map = env });
    if (first.stderr.len > 0) return try std.fmt.allocPrint(arena, "kova check wrote to stderr:\n{s}", .{first.stderr});
    if (!real_writes and !first.term.success()) {
        if (first.stdout.len > 0) return std.mem.trimEnd(u8, first.stdout, "\n");
        return try std.fmt.allocPrint(arena, "format probe failed (exit: {s})", .{try status(arena, first.term)});
    }
    const formatted: [][]const u8 = if (real_writes) try arena.alloc([]const u8, copy.names.len) else &.{};
    var listed_paths: usize = 0;
    for (copy.names, copy.texts, 0..) |name, original, k| {
        const listed = if (real_writes)
            hasLine(first.stdout, try std.fmt.allocPrint(arena, "formatted  {s}", .{name})) or hasLine(first.stdout, try std.fmt.allocPrint(arena, "typed  {s}", .{name}))
        else
            hasLine(first.stdout, name);
        if (real_writes) {
            formatted[k] = try dir.readFileAlloc(io, name, arena, .unlimited);
            const changed = !std.mem.eql(u8, original, formatted[k]);
            if (changed != listed) return try std.fmt.allocPrint(arena, "kova check {s} {s} but {s} it", .{ if (changed) "rewrote" else "didn't rewrite", name, if (listed) "listed" else "didn't list" });
        }
        listed_paths += @intFromBool(listed);
        if (release_output) |output| {
            const flagged = hasRewriteError(output, name);
            if (listed != flagged) return try std.fmt.allocPrint(arena, "kova check {s} {s}, but kova test --release {s} it", .{ if (listed) "rewrote" else "didn't rewrite", name, if (flagged) "reported" else "didn't report" });
        } else if (listed) {
            return try std.fmt.allocPrint(arena, "kova check rewrote {s}; development case fixtures must not need a rewrite", .{name});
        }
    }
    if (!real_writes) {
        // The probe emits one newline-terminated record per rewritten fixture file.
        // Do not accept extra or duplicate names that the file-by-file comparison missed.
        if ((first.stdout.len > 0 and !std.mem.endsWith(u8, first.stdout, "\n")) or
            std.mem.countScalar(u8, first.stdout, '\n') != listed_paths) return "format probe listed unexpected rewrite paths";
        return null;
    }

    const order = try arena.alloc(usize, copy.names.len);
    for (order, 0..) |*o, k| o.* = k;
    std.mem.sort(usize, order, copy.names, struct {
        fn less(names: []const []const u8, a: usize, b: usize) bool {
            return std.mem.lessThan(u8, names[a], names[b]);
        }
    }.less);
    for (order) |k| {
        if (std.mem.eql(u8, copy.texts[k], formatted[k])) continue;
        try changes.writer.print("{s}{s}\n", .{ format_header, copy.names[k] });
        const start = changes.written().len;
        try diff.writeHunks(&changes.writer, try diff.diff(arena, copy.texts[k], formatted[k]), 2, "    ");
        if (changes.written().len == start) try changes.writer.writeAll("    (only the line endings differ)\n");
    }

    const second = try r.run(.{ .argv = &.{ r.kova, "check", r.target }, .cwd = .{ .dir = dir }, .environ_map = env });
    if (rewriteNotice(second.stdout) != null) return "a second kova check rewrote a file";
    for (copy.names, formatted) |name, text| {
        const again = try dir.readFileAlloc(io, name, arena, .unlimited);
        if (!std.mem.eql(u8, text, again)) return try std.fmt.allocPrint(arena, "a second kova check changed {s}", .{name});
    }
    return null;
}

fn hasLine(text: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.eql(u8, l, line)) return true;
    }
    return false;
}

/// Whether `output` has an `error[format]` or an `error[untyped-local]` for the file `name`.
fn hasRewriteError(output: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, name) and l.len > name.len and l[name.len] == ':' and
            (std.mem.indexOf(u8, l, ": error[format]: ") != null or std.mem.indexOf(u8, l, ": error[untyped-local]: ") != null)) return true;
    }
    return false;
}
