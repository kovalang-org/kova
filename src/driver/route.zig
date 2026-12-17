//! Builds, links and runs a whole image. What core can't build yet (a gap) is
//! found before emission or execution and reported as the user's error.
const std = @import("std");
const C = @import("../checked.zig");
const native = @import("native_build.zig");
const spill_report = @import("../mir/spill_report.zig");
const runtime = @import("c_build.zig").NativeRuntime;
const targets = @import("../native/machine.zig");
const Task = @import("../core/task_record.zig");
const plan = @import("../core/plan.zig");
const hosted = @import("../host/hosted.zig");
const host = @import("../host/target.zig");
const Target = @import("../target.zig").Target;
const Action = @import("core_fixture.zig").Action;
const test_driver = @import("run_tests.zig");
const TestRequest = struct {
    out: *Io.Writer,
    /// The name of the package the tests are of, null for a standalone file.
    package: ?[]const u8,
    link: @import("../package.zig").CBuild,
    seed: ?u64,
    fresh: bool,
    timeout: ?u32,
    fragments: bool,
    replay: @import("test_replay.zig").Invocation,
    selection: ?test_driver.SelectionSummary,
};
const A = std.mem.Allocator;
const Io = std.Io;

pub const Request = struct {
    action: Action,
    /// What the image is for; one `codegen` takes (the driver refuses the rest).
    target: Target,
    input: []const u8,
    llvm_ir: ?[]const u8 = null,
    module: C.Module,
    packages: @import("../package.zig").PackageRows = .{},
    release: bool,
    /// The manifest's `checks`: false only for a release program or library.
    checks: bool = true,
    runtime: runtime,
    library: ?@import("../package.zig").CBuild = null,
    output: ?@import("build_outputs.zig").Outputs = null,
    name: []const u8 = "",
    symbols: bool = false,
    spill_path: ?[]const u8 = null,
    args: []const [:0]const u8 = &.{},
    report_fault: bool = false,
    tests: ?TestRequest = null,
    c: ?@import("../package.zig").CBuild = null,
    system_link: bool = false,
};

/// Optional executor outcomes, for the report (`KOVA_INTERNAL_BACKEND_REPORT`).
pub const Receipt = struct {
    report: ?Report = null,
    built: ?bool = null,
    exit_status: ?u8 = null,
    decline: ?[]const u8 = null,
    test_results: ?[]test_driver.RootResult = null,

    const Report = struct { request: Request, plan: plan.Plan, machine: ?targets.Machine };

    /// Records how the program ended and writes the report at once: when the program ends
    /// by a signal `kova` forwarded, `kova` ends by it too as the scope that ran it closes.
    pub fn programFinished(receipt: *Receipt, a: A, io: Io, env: *const std.process.Environ.Map, term: std.process.Child.Term, faults: ?*Io.Writer) !u8 {
        receipt.built = true;
        const status = try native.programStatus(term, faults);
        receipt.exit_status = status;
        try receipt.finish(a, io, env);
        return status;
    }

    /// Writes the report once; later calls do nothing.
    pub fn finish(receipt: *Receipt, a: A, io: Io, env: *const std.process.Environ.Map) !void {
        const report = receipt.report orelse return;
        receipt.report = null;
        const r = report.request;
        const p = report.plan;
        var requested: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        var nonempty: std.ArrayList(bool) = .empty;
        for (p.roots) |root| {
            const f = p.module.functionAt(root).*;
            try requested.append(a, f.name);
            try keys.append(a, try bodyKey(a, f));
            try nonempty.append(a, f.body.stmts.len != 0);
        }
        const Reached = struct { key: []const u8, covered: bool };
        var reached: std.ArrayList(Reached) = .empty;
        var recipes: std.ArrayList([]const u8) = .empty;
        var unresolved = p.unresolved;
        for (p.checkedEntries()) |entry| {
            const f = p.module.functionAt(entry.function).*;
            const key = try bodyKey(a, f);
            if (f.identity == null) try unresolved.append(a, .{ .entry = key, .occurrence = null, .reason = "checked body has no symbolic identity" });
            if (f.endianIntrinsic()) |endian| {
                try recipes.append(a, try std.fmt.allocPrint(a, "endian:{s}:{s}", .{ @tagName(endian.integer), @tagName(endian.operation) }));
            } else if (f.runtime != null) {
                try recipes.append(a, try std.fmt.allocPrint(a, "runtime:{s}", .{key}));
            } else if (!f.generic and !f.dispatch) try reached.append(a, .{ .key = key, .covered = entry.covered });
        }
        for (p.passes.items) |pass| try recipes.append(a, if (pass.path) |path|
            try std.fmt.allocPrint(a, "pass:{s}:{d}", .{ path, @backingInt(pass.facts.site) })
        else
            try lexicalKey(a, p, "pass", pass.function, @backingInt(pass.facts.site)));
        var tasks: usize = 0;
        for (p.tasks.items) |task| for (std.enums.values(Task.Callback)) |role| {
            if (!task.hasCallback(role, p.module.typeDecls())) continue;
            const key = try lexicalKey(a, p, "task", task.parent, @backingInt(task.occurrence.site));
            try recipes.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ key, @tagName(role) }));
            tasks += 1;
        };
        for (p.exports.items) |entry| try recipes.append(a, try std.fmt.allocPrint(a, "export:{s}", .{try bodyKey(a, p.module.functionAt(entry.function).*)}));
        for (p.callbacks.items) |entry| try recipes.append(a, try std.fmt.allocPrint(a, "callback:{s}", .{entry.key}));
        for (p.key_recipes.items) |entry| {
            const body = entry.body orelse continue;
            const key = try std.fmt.allocPrint(a, "key:{s}:{s}", .{ @tagName(body.operation), try p.typeKey(entry.ty) });
            if (entry.ty.namedIndex()) |i| if (p.module.typeAt(i).identity == null) {
                try unresolved.append(a, .{ .entry = key, .occurrence = null, .reason = "key type has no symbolic identity" });
            };
            try recipes.append(a, key);
        }
        for (p.clone_recipes.items) |entry| {
            const body = entry.body orelse continue;
            try recipes.append(a, try std.fmt.allocPrint(a, "clone:{s}", .{try p.typeKey(body.stored.source)}));
        }
        if (p.cleanupCount() != 0) try recipes.appendSlice(a, &.{ "cleanup:run", "cleanup:push" });
        try recipes.appendSlice(a, p.discovery_recipes.keys());
        if (r.action == .tests) {
            for (keys.items) |key| try recipes.append(a, try std.fmt.allocPrint(a, "test:{s}", .{key}));
        } else if (r.library == null and p.roots.len != 0) try recipes.appendSlice(a, &.{ "startup", "main wrapper" });

        var admitted: std.ArrayList([]const u8) = .empty;
        var executed: ?[]?bool = null;
        if (receipt.test_results) |rows| {
            executed = try a.alloc(?bool, rows.len);
            for (rows, requested.items, executed.?) |result, name, *passed| {
                passed.* = switch (result) {
                    .pass, .expected_panic => true,
                    .fail => false,
                    else => null,
                };
                if (result != .not_started) try admitted.append(a, name);
            }
        } else if (receipt.built == true) try admitted.appendSlice(a, requested.items);
        const root_adapters = if (p.tests) p.roots.len else if (!p.library and p.roots.len != 0) @as(usize, 2) else 0;
        try writeReport(a, io, env.get("KOVA_INTERNAL_BACKEND_REPORT").?, .{
            .version = @as(u32, 3),
            .input = Io.Dir.cwd().realPathFileAlloc(io, r.input, a) catch r.input,
            .action = r.action,
            .tier = if (r.release) "release" else "dev",
            .target = report.machine,
            .link = if (r.library != null) "library" else if (r.system_link) "system" else if (p.hosted()) "hosted" else "written",
            .runtime = r.runtime,
            .requested_roots = requested.items,
            .root_keys = keys.items,
            .nonempty_roots = nonempty.items,
            .admitted_roots = admitted.items,
            .checked_entries = p.checkedEntries().len,
            .covered_checked_entries = p.covered,
            .reached = reached.items,
            .recipes = recipes.items,
            .closure_complete = p.complete and unresolved.items.len == 0,
            .unresolved = unresolved.items,
            .generated_entries = root_adapters + tasks + p.handoff_entries + p.display_entries.items.len + p.walkCount() + p.key_recipes.items.len + p.clone_recipes.items.len + p.cleanupCount() + p.passes.items.len + p.closures.items.len + p.exports.items.len + p.callbacks.items.len,
            .gaps = p.gaps.items,
            .built = receipt.built,
            .exit_status = receipt.exit_status,
            .decline = receipt.decline,
            .test_executions = executed,
            .root_results = receipt.test_results,
        });
    }
};

fn bodyKey(a: A, f: C.Function) ![]const u8 {
    return f.identity orelse try std.fmt.allocPrint(a, "unknown:{s}:{s}:{s}", .{ f.file, f.owner orelse "", f.name });
}

fn lexicalKey(a: A, p: plan.Plan, kind: []const u8, function: u32, site: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}:{s}:{d}", .{ kind, try bodyKey(a, p.module.functionAt(function).*), site });
}

const Optimise = @import("../core/opt_policy.zig").Config;

/// What an image's bodies are optimised with: `KOVA_INTERNAL_OPT`'s passes and
/// switches (`opt`), else the tier's default; operators splice only where the
/// image traces frames on the plain runtime.
fn optimiser(release: bool, library: bool, rt: runtime, opt: ?[]const u8) error{UnknownPass}!Optimise {
    const sanitized = rt.sanitizer() != .none;
    var c: Optimise = if (release) .release else .development(native.traces(release, library) and rt != .checked_heap and !sanitized);
    if (opt) |text| try c.parse(text);
    return c.image(release, sanitized);
}

test "a plain development build compiles std's bodies as its prebuilt pack does" {
    // The packs are taken only by a development build on the plain runtime
    // with no override: a std body there must be the pack's bytes.
    try std.testing.expectEqual(plan.pack_optimise, try optimiser(false, false, .plain, null));
}

/// The machine of an image for `t` loaded in `kova`'s process, if the host can load one.
fn hostedMachine(t: Target) ?targets.Machine {
    const m = hosted.native_target orelse return null;
    return if (m.target.eql(t)) m else null;
}

/// The machine of an image of `r` the system's C driver links, if the host can link one: for
/// the host, beside its C library, any image; for another Linux, a program or its tests, built by
/// Clang and linked with the bundle's musl, as a written one links it; for macOS, a program
/// or its tests, beside `libSystem`, and on a Mac a library or a sanitized image too
/// (`compileNativeCc`). A sanitized image is the host's alone (`main` refuses another target).
fn systemMachine(r: Request) ?targets.Machine {
    if (targets.Machine.hostGnu(r.target)) |m| return m;
    if ((r.runtime == .sanitized or r.library != null) and !r.target.eql(host.target)) return null;
    return targets.Machine.system(r.target) orelse targets.Machine.written(r.target, host.writes(r.target));
}

/// Builds the image `r` asks for and links, runs or tests it; the status `kova` ends with.
pub fn image(a: A, io: Io, env: *std.process.Environ.Map, stderr: *Io.Writer, r: Request, receipt: *Receipt) !u8 {
    const sanitizer = r.runtime.sanitizer();
    const written = targets.Machine.written(r.target, host.writes(r.target));
    var machine = if (r.library != null or r.system_link) systemMachine(r) else if (r.action == .tests) hostedMachine(r.target) else written;
    // Tests for a target this host doesn't load are one written executable, run as a program is.
    const written_tests = r.action == .tests and machine == null and !r.system_link and written != null;
    if (written_tests) machine = written;
    // Linked by the target's own C compiler beside its C library, as for the host.
    if (r.library != null and machine == null and !r.target.eql(host.target)) {
        try stderr.print("error[not-supported]: a C library for {f} builds on a {f} machine, with its C compiler and C library: build it there; kova here builds programs for {f}\n", .{ r.target, r.target, r.target });
        return 1;
    }
    const admitted = machine != null;
    const roots: []const u32 = if (r.action != .tests and r.module.main != null) &.{r.module.main.?} else &.{};
    const heap = r.runtime == .checked_heap;
    const V = @import("../core/values.zig");
    var layouts: V.Layouts = try .init(a, r.module.typeDecls());
    layouts.error_traces = native.traces(r.release, r.library != null);
    const outer = V.Layouts.active;
    V.Layouts.active = &layouts;
    defer V.Layouts.active = outer;
    // Decide before discovery so disabled specialisation does not collect
    // callback lanes in the plan.
    const opt_text = env.get("KOVA_INTERNAL_OPT");
    var optimise = optimiser(r.release, r.library != null, r.runtime, opt_text) catch {
        try stderr.print("error: KOVA_INTERNAL_OPT: `{s}` is not `off` or a comma-separated list of passes, rules and switches\n", .{opt_text.?});
        return 1;
    };
    // On arm64, reducing the trip tests doesn't pay: the wider loops can
    // take almost twice the cycles even where they retire fewer instructions.
    if (opt_text == null and r.target.arch != .x86_64) optimise.unroll = false;
    optimise.report = env.get("KOVA_INTERNAL_OPT_REPORT") != null;
    optimise.out_of_line = env.get("KOVA_INTERNAL_OUT_OF_LINE");
    // `image` builds for a target `kova` makes code for, each with a convention.
    const convention = @import("../core/abi.zig").ofTarget(r.target).?;
    const planning = @import("planning.zig");
    const inputs = planning.inputs();
    var p: plan.Plan = if (r.library != null)
        try plan.scanLibrary(a, r.module, inputs, convention, machine != null, heap, sanitizer, optimise)
    else if (r.tests != null)
        try plan.scanTests(a, r.module, inputs, convention, if (written_tests) .written else if (machine == null) .target else .allowed, r.system_link, heap, sanitizer, optimise)
    else
        try plan.scan(a, r.module, inputs, convention, roots, if (machine != null) .allowed else .unsupported_image, r.system_link, heap, sanitizer, optimise);
    // The image form is planned before admission; no hosted root runs first.
    if (p.written_tests) machine = written;
    // `kova run` loads a program in memory, as it does tests, unless it reads its own file.
    if (r.action == .run and !r.system_link and r.llvm_ir == null and !p.own_file) if (hostedMachine(r.target)) |host_machine| {
        p.hosted_program = true;
        machine = host_machine;
    };
    const handoff = try handoffEligible(&p, r.target);
    try p.planCHandoff(handoff);
    p.trace = layouts.error_traces;
    p.release = r.release;
    p.checks = r.checks;
    if (@import("../seam_wire.zig").active) |sink| if (machine) |m| {
        if (r.llvm_ir == null) record: {
            if (inputs.summaries) |summaries| if (summaries.count() != 0) {
                @import("warm_fixture.zig").record(sink.*, r.module, planning.replay().cache.?, r.tests != null) catch |err| {
                    @import("../seam_wire.zig").failed(sink.*, "warm.failed", err);
                    break :record;
                };
            };
            @import("core_fixture.zig").record(sink, r.module, .{
                .machine = m,
                .action = r.action,
                .admission = if (r.library != null) .{ .library = admitted } else if (r.tests != null)
                    .{ .tests = if (written_tests) .written else if (!admitted) .target else .allowed }
                else
                    .{ .program = if (admitted) .allowed else .unsupported_image },
                .route = if (p.hosted()) .hosted else if (p.system_link) .system else .written,
                .optimise = optimise,
                .handoff = handoff,
                .system_link = r.system_link,
                .hosted_program = p.hosted_program,
                .checked_heap = heap,
                .sanitizer = sanitizer,
                .trace = p.trace,
                .release = r.release,
                .checks = r.checks,
            }) catch |err| @import("../seam_wire.zig").failed(sink.*, "core.failed", err);
        }
    };
    const graphs = @import("../core/graph_receipt.zig");
    const plan_receipt = @import("plan_receipt.zig");
    var graph_scratch: @import("../scratch_arena.zig") = undefined;
    var graph_lane: graphs.Lane = undefined;
    const recording = graphs.active != null;
    if (graphs.active) |d| {
        graph_scratch = .{};
        const graph_allocator = graph_scratch.allocator();
        const route_name = if (r.llvm_ir != null) "llvm" else if (p.hosted()) "hosted" else if (p.system_link) "system" else "written";
        graph_lane.start(d, graph_allocator);
        plan_receipt.header(&graph_lane, &p, r.target, r.action, route_name) catch {
            d.failed = true;
        };
    }
    defer if (recording) {
        graph_lane.stop();
        graph_scratch.deinit();
    };
    var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var spills: Io.Writer.Allocating = .init(tmp);
    var test_batch: ?@import("../core/fragment_cache.zig").TestBatch = null;
    // A frame past the target's displacements shows only once its slots are
    // laid out: it is a gap like the pre-scan's, found before any link or run.
    const emitted: ?native.CoreCode = if (p.gaps.items.len == 0 and r.llvm_ir == null) emitted: {
        if (r.spill_path != null) spill_report.active = &spills.writer;
        defer spill_report.active = null;
        const built = try @import("../core/build.zig").fragments(tmp, &p, machine.?, &test_batch, planning.replay());
        switch (built) {
            .fragments => |f| {
                if (env.contains("KOVA_INTERNAL_STD_PACK_STATS")) {
                    var hits: usize = 0;
                    var operators: usize = 0;
                    for (f) |fragment| hits += @intFromBool(fragment.from_pack);
                    for (p.operators.items) |entry| operators += @intFromBool(p.module.functionAt(p.entries.items[@backingInt(entry)].function).in_std);
                    try stderr.print("std pack: {s} linked={d}/{d} std operator graphs={d}\n", .{ if (p.hosted()) "hosted" else "written", hits, f.len, operators });
                }
                const hashes = @import("../result_hashes.zig");
                if (hashes.active) |dump| {
                    const hashes_image = @import("fragment_hashes.zig");
                    try hashes_image.noteFragments(hashes_image.active.?, &p, f);
                    // Stop at the fragments: the dump's alone, as nothing is linked or run.
                    if (dump.only) return 0;
                }
                break :emitted f;
            },
            .gap => |gap| {
                try p.gaps.append(p.a, gap);
                break :emitted null;
            },
            .frame_limit, .unsupported => {
                const name = if (built == .frame_limit) built.frame_limit else built.unsupported.name;
                var entry: Io.Writer.Allocating = .init(a);
                try @import("../image/elf_names.zig").write(&entry.writer, name);
                // The body's function, or the one an anonymous function is in; else its symbol.
                const same = struct {
                    fn f(x: @import("../image/image.zig").Name, y: @import("../image/image.zig").Name) bool {
                        return std.mem.eql(u8, x.scope, y.scope) and std.mem.eql(u8, x.spelling, y.spelling);
                    }
                }.f;
                const reason = if (built == .frame_limit) plan.frame_limit else try std.mem.concat(a, u8, &.{ plan.target_gap, built.unsupported.what });
                var gap: plan.Gap = .{ .entry = entry.written(), .occurrence = null, .reason = reason };
                for (p.entries.items) |e| if (same(e.name, name)) {
                    gap.function = e.function;
                };
                for (p.closures.items) |c| if (same(c.name, name) and c.binding == .lexical) {
                    gap.function = c.binding.lexical.function;
                    gap.anonymous = true;
                };
                try p.gaps.append(p.a, gap);
                break :emitted null;
            },
        }
    } else null;
    if (env.get("KOVA_INTERNAL_BACKEND_REPORT") != null) {
        // scan() borrows the caller's one-main root slice. The receipt outlives it.
        if (r.library == null and r.action != .tests) p.roots = try a.dupe(u32, p.roots);
        receipt.report = .{ .request = r, .plan = p, .machine = machine };
        if (r.action == .tests and p.gaps.items.len == 0) {
            receipt.test_results = try a.alloc(test_driver.RootResult, r.module.tests.len);
            @memset(receipt.test_results.?, .not_started);
        }
    }
    if (p.gaps.items.len != 0) {
        if (graphs.lane) |l| plan_receipt.gap(l, p.gaps.items[0], p.module.typeDecls());
        try writeGap(stderr, &p, p.gaps.items[0], r.target);
        return 1;
    }
    const oracle = if (r.llvm_ir) |path|
        (try @import("core_oracle.zig").compile(tmp, io, env, stderr, &p, machine.?, path)) orelse return 1
    else
        null;
    const core_code: native.CoreCode = if (oracle) |o| o.fragments else emitted.?;
    if (r.library) |c| {
        const status = try @import("library.zig").buildLibrary(a, io, env, stderr, r.module, r.packages, c, r.release, r.runtime, r.name, core_code, r.output.?);
        receipt.built = status == 0;
        return status;
    }
    if (r.tests) |test_request| {
        // Tests are system-linked exactly when they have C or a sanitizer.
        std.debug.assert(r.system_link == (r.runtime == .sanitized or native.usesProgramC(r.module, test_request.link)));
        const core: test_driver.CoreTests = .{
            .target = r.target,
            .code = if (r.system_link) .{ .system = core_code } else if (p.written_tests) .{ .written = .{
                .machine = machine.?,
                .fragments = core_code,
            } } else .{ .hosted = .{
                .machine = machine.?,
                .fragments = core_code,
                .entries = if (oracle) |o| o.tests else null,
                .batch = if (test_batch) |*b| b else null,
            } },
            .built = &receipt.built,
            .runner = if (r.system_link or p.written_tests) try runnerOf(a, env, r.target) else &.{},
        };
        const fresh = test_request.fresh or p.test_raw_pointers;
        const status = try test_driver.runWithCore(tmp, io, env, test_request.out, r.module, r.packages, r.input, test_request.package, test_request.link, r.release, r.runtime, test_request.seed, fresh, stderr, test_request.fragments, test_request.timeout, test_request.replay, test_request.selection, core, receipt.test_results);
        receipt.exit_status = status;
        return status;
    }
    if (r.system_link) {
        const runner: []const []const u8 = if (r.action == .run) try runnerOf(a, env, r.target) else &.{};
        const pkg = @import("package_io.zig");
        const dir = try pkg.tempDir(a, io, env);
        defer dir.deinit(io, stderr);
        const product = try pkg.productDir(a, io, dir.path);
        const path = try std.fs.path.join(a, &.{ product, r.name });
        var build: @import("../objects.zig").BuildDir = .{ .path = dir.path };
        switch (try native.compileNativeCc(a, io, env, stderr, r.module, r.packages, r.c.?, r.release, &build, path, r.target, .program, r.runtime, core_code)) {
            .built => receipt.built = true,
            .failed => {
                receipt.built = false;
                return 1;
            },
            .declined => @panic("core: an admitted system-linked program could not be linked"),
        }
        if (r.action == .build) {
            try pkg.writeOutput(a, io, r.output.?.files[0].staged, .{ .made = path }, .executable_file);
            return 0;
        }
        const term = try native.runExecutable(a, io, stderr, product, path, r.name, r.args, runner);
        return try receipt.programFinished(a, io, env, term, if (r.report_fault) stderr else null);
    }
    const eligibility = try @import("../io_backend.zig").select(tmp, r.module, .program, r.target);
    if (r.action == .build) {
        const status = try link(tmp, io, env, stderr, machine.?, core_code, r.output.?.files[0].staged, r, eligibility, .prefer_mapped, receipt);
        if (status == 0) if (r.spill_path) |path| {
            if (!try native.writeSpillReport(io, stderr, path, &spills)) return 1;
        };
        return status;
    }
    if (p.hosted_program) {
        const argv = if (p.root_args != null) words: {
            const words = try tmp.alloc([]const u8, r.args.len + 1);
            words[0] = r.name;
            for (r.args, words[1..]) |arg, *word| word.* = arg;
            break :words words;
        } else &.{};
        // As with a written program, report diagnostics before starting main.
        try @import("c_build.zig").writeIoNote(stderr, eligibility, r.packages);
        try stderr.flush();
        receipt.built = true;
        const signals: @import("../host/temp.zig").SignalScope = .init();
        defer signals.deinit(stderr);
        const program: targets.Program = .{ .target = machine.?, .image = .{ .fragments = core_code, .entry = .{ .fragment = 0, .symbol = 0 } } };
        const term = try hosted.launchProgram(tmp, io, program, .{ .status = p.mainStatus(), .argv = argv, .backend = eligibility.runtimeBackend() }, if (r.release) .release else .dev, r.runtime == .checked_heap);
        return try receipt.programFinished(a, io, env, term, if (r.report_fault) stderr else null);
    }
    const runner = try runnerOf(tmp, env, r.target);
    const dir = try @import("package_io.zig").tempDir(a, io, env);
    defer dir.deinit(io, stderr);
    const path = try std.fs.path.join(tmp, &.{ dir.path, r.name });
    const status = try link(tmp, io, env, stderr, machine.?, core_code, path, r, eligibility, .copy, receipt);
    if (status != 0) return status;
    const term = try native.runExecutable(tmp, io, stderr, dir.path, path, r.name, r.args, runner);
    return try receipt.programFinished(a, io, env, term, if (r.report_fault) stderr else null);
}

/// The command that runs a program for another target here, before its path, as
/// `qemu-aarch64-static`: the case lanes' alone, so not documented; Go's
/// `go_$GOOS_$GOARCH_exec` is the same. `main` refuses `run` and `test` for another target
/// without it.
pub const runner_env = "KOVA_INTERNAL_RUNNER";

/// The words of the command that runs a program for `target` here, before its path: none
/// for the host; for another target, `runner_env`'s.
fn runnerOf(a: A, env: *const std.process.Environ.Map, target: Target) ![]const []const u8 {
    if (target.eql(host.target)) return &.{};
    const words = env.get(runner_env).?;
    var runner: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, words, " \t\n");
    while (it.next()) |word| try runner.append(a, word);
    return runner.items;
}

/// What a gap's reason is about, in the writer's words: core's own labels stay
/// in the report. The first entry whose words the reason holds names it; a
/// reason none names is about how a value moves, which core follows by facts
/// the checker records (`value fact absent`, `drop of a binding without an owner home`).
const constructs = [_]struct { []const u8, []const u8 }{
    .{ "task", "a task (`spawn`), what it captures or what it returns" },
    .{ "C ", "a call between Kova and C" },
    .{ "foreign", "a call between Kova and C" },
    .{ "c_pointer_call", "a call between Kova and C" },
    .{ "OS binding", "a call between Kova and C" },
    .{ "ptr_read", "a read of C memory through a pointer" },
    .{ "callback", "a function value" },
    .{ "function address", "a function value" },
    .{ "indirect call", "a call through a function value" },
    .{ "dyn ", "an interface value" },
    .{ "witness", "an interface value" },
    .{ "interface", "an interface value" },
    .{ "equality", "`==` on these values" },
    .{ "ordering", "an ordering of these values" },
    .{ "hash", "a hash of these values, as a `Map` key or a `Set` item" },
    .{ "clone", "`.clone()` of these values" },
    .{ "decimal parse", "a number parsed from text" },
    .{ "format", "a value formatted as text" },
    .{ "run copy", "a copy from one slice into another" },
    .{ "iterat", "a `for` loop or an iterator" },
    .{ "item-run", "a `for` loop or an iterator" },
    .{ "run ", "a `for` loop or an iterator" },
    .{ "match subject", "a `match`" },
    .{ "lock", "a `lock`" },
    .{ "numeric conversion", "a numeric conversion" },
    .{ "opcode", "an operator on these operands" },
    .{ "binary", "an operator on these operands" },
    .{ "startup", "this form of `main`" },
    .{ "root entry", "this form of `main`" },
    .{ "test", "this form of test" },
    .{ "array fill", "`[N]T.filled(…)`" },
    .{ "array", "an array" },
    .{ "borrow", "a borrow" },
    .{ "error projection", "an error union" },
    .{ "value layout", "a value of this type" },
    .{ "library", "a C library" },
    .{ "image", "this kind of build on this machine" },
    .{ "std", "a function of `std`" },
    .{ "signature", "this function's signature" },
    .{ "entry", "this function's signature" },
};

/// Reports what keeps the image from being built: a limit of the target, or a
/// construct core can't build yet, with the function it is in, where known.
fn writeGap(out: *Io.Writer, p: *const plan.Plan, gap: plan.Gap, target: Target) !void {
    // A gap of a whole entry (its signature) names the function: the one by that name.
    const whole = std.mem.eql(u8, gap.entry, "image") or std.mem.eql(u8, gap.entry, "tests");
    const index = gap.function orelse if (whole) null else named: {
        var found: ?u32 = null;
        for (p.module.localFunctions(), p.module.firstLocal()..) |fun, i| if (!fun.generic and std.mem.eql(u8, fun.name, gap.entry)) {
            if (found != null) break :named null;
            found = @intCast(i);
        };
        break :named found;
    };
    const f: ?C.Function = if (index) |i| p.module.functionAt(i).* else null;
    if (gap.at orelse if (f) |fun| fun.loc else null) |loc| try out.print("{s}:{d}:{d}: ", .{ loc.file, loc.line, loc.col });
    const Name = struct {
        f: ?C.Function,
        entry: []const u8,
        test_root: bool,
        anonymous: bool,
        whole: bool,
        pub fn format(n: @This(), w: *Io.Writer) Io.Writer.Error!void {
            if (n.anonymous) try w.writeAll("an anonymous function in ");
            const fun = n.f orelse return if (n.whole) w.writeAll("this build") else w.print("`{s}`", .{n.entry});
            if (n.test_root) return w.print("test \"{s}\"", .{fun.name});
            if (fun.owner) |owner| return w.print("`{s}.{s}`", .{ owner, fun.name });
            try w.print("`{s}`", .{fun.name});
        }
    };
    const name: Name = .{ .f = f, .entry = gap.entry, .anonymous = gap.anonymous, .whole = whole, .test_root = p.tests and index != null and std.mem.indexOfScalar(u32, p.roots, index.?) != null };
    if (gap.record) |record| {
        // Not the compiler's limit: no way of passing it is right for both compilers.
        const decl = p.module.typeAt(record.namedIndex().?).*;
        const spelling = if (decl.c_record) |r| r.spelling else decl.name;
        const code = "c-by-value";
        if (gap.passed) |i| {
            const passed: Name = .{ .f = p.module.functionAt(i).*, .entry = "", .anonymous = false, .whole = false, .test_root = false };
            try out.print("error[{s}]: {f} {s} `{s}` by value, and {f} passes {f} to C", .{ code, passed, if (gap.returned) "returns" else "takes", decl.name, name, passed });
        } else try out.print("error[{s}]: {f} passes `{s}` by value between Kova and C", .{ code, name, decl.name });
        // The two disputes `sysv.classify` and `aapcs64.shape` find.
        const why = if (p.convention == .aapcs64)
            "GCC counts a union's zero-width bit-field in it as a member, so to GCC it is no homogeneous float aggregate; Clang ignores the bit-field"
        else
            "GCC counts an unnamed bit-field in it as an integer, Clang ignores it";
        return out.print(", but GCC and Clang pass C's `{s}` differently on {f} ({s}), so no one way is right: pass it by its address instead, `mut` in Kova and `{s} *` in C, or change the C type\n", .{ spelling, target, why, spelling });
    }
    if (std.mem.startsWith(u8, gap.reason, plan.target_gap))
        return out.print("error[not-supported]: {f} uses {s}, which the compiler doesn't build for {f} yet; the program is valid, and the limit is the compiler's\n", .{ name, gap.reason[plan.target_gap.len..], target });
    if (std.mem.eql(u8, gap.reason, plan.frame_limit))
        return out.print("error[target-limit]: {f} needs a stack frame of more than 2 GiB, past what {s} code addresses in one frame: keep its large values off the stack, as in a `List`\n", .{ name, target.arch.text() });
    if (std.mem.eql(u8, gap.reason, plan.value_limit) or (f != null and tooLarge(p.module.typeDecls(), f.?)))
        return out.print("error[target-limit]: {f} has a value of more than 2 GiB, past what {s} code addresses in one value: keep large data in a `List`\n", .{ name, target.arch.text() });
    const construct = for (constructs) |c| {
        if (std.mem.indexOf(u8, gap.reason, c[0]) != null) break c[1];
    } else "a move, borrow or drop of a value";
    try out.print("error[not-supported]: {f} uses {s} in a form the compiler doesn't build yet: write it another way; the program is valid, and the limit is the compiler's\n", .{ name, construct });
}

/// Whether a parameter or the result of `f` is too large for the target: its
/// signature has no layout.
fn tooLarge(types: C.Decls, f: C.Function) bool {
    if (f.ret) |ret| if (C.sizeOf(types, ret) > @import("../core/values.zig").max_extent) return true;
    for (f.body.locals[0..f.params]) |local| if (C.sizeOf(types, local.type) > @import("../core/values.zig").max_extent) return true;
    return false;
}

/// Links a written program: a missing install declines, and a built program
/// notes its threaded I/O.
fn link(a: A, io: Io, env: *const std.process.Environ.Map, stderr: *Io.Writer, machine: targets.Machine, fragments: []const @import("../image/image.zig").Fragment, path: []const u8, r: Request, eligibility: @import("../io_backend.zig").Eligibility, storage: @import("../native/static_link.zig").Storage, receipt: *Receipt) !u8 {
    switch (try native.linkNativeExecutable(a, io, env, stderr, machine, fragments, path, r.release, eligibility.runtimeBackend(), r.runtime == .checked_heap, r.symbols, storage)) {
        .built => {
            receipt.built = true;
            try @import("c_build.zig").writeIoNote(stderr, eligibility, r.packages);
            return 0;
        },
        .failed => {
            receipt.built = false;
            return 1;
        },
        .declined => |reason| {
            receipt.decline = reason.text; // a constant: the receipt outlives this scope
            const report = @import("../native/report.zig");
            try report.writeBlocked(stderr, if (r.action == .build) .build else .run, reason);
            return report.decline_status;
        },
    }
}

fn writeReport(a: A, io: Io, dir: []const u8, record: anytype) !void {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const path = try std.fmt.allocPrint(a, "{s}/{x}.jsonl", .{ dir, &nonce });
    const file = try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var stream: Io.File.Writer = .initStreaming(file, io, &buf);
    try std.json.Stringify.value(record, .{}, &stream.interface);
    try stream.interface.writeByte('\n');
    try stream.interface.flush();
}

/// A C wrapper reached from real I/O may need to leave an epoll worker.
/// Plain programs and simulated/test-only execution never enter that scheduler.
fn handoffEligible(p: *const plan.Plan, target: Target) !bool {
    if (!p.system_link or p.library) return false;
    const real_io = p.root_io != null or for (p.test_input) |input| {
        if (input == .real) break true;
    } else false;
    if (!real_io) return false;
    return try @import("../io_backend.zig").select(p.a, p.module, if (p.tests) .tests else .program, target) == .eligible;
}
