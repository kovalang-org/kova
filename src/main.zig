//! The `kova` command: parse flags and dispatch to the package driver.
//! Commands report errors to stderr when stdout is reserved for program output or public names.
//! Batch checks include diagnostics in their stdout records and report outside the protocol on stderr.
//!
//! Subjects:
//! - `driver/std_units.zig` — Embed std sources and load the modules reached by a build.
//! - `driver/package_io.zig` — Read package sources and replace source files and build products
//!   whole.
//! - `driver/diagnose.zig` — Format, parse and check packages.
//! - `driver/doc.zig` — Look up and export API documentation (`kova doc`).
//! - `driver/doc_search.zig` — Ranked offline documentation search.
//! - `driver/doc_topics.zig` — Embedded Markdown topics (`docs/*.md`), frontmatter, and section slugs.
//! - `driver/fixes.zig` — Apply diagnostic edits and recheck them in isolation.
//! - `driver/c_build.zig` — Read C headers and build C objects and support code for system linking.
//! - `driver/link_report.zig` — Explain missing C inputs and linker failures.
//! - `driver/native_build.zig` — Build, link and launch native executables.
//! - `driver/programs.zig` — Run and build package programs.
//! - `driver/library.zig` — Write native C libraries and their public headers.
//! - `driver/elf_keep.zig` — Make each symbol a library's object defines local but its exports.
//! - `driver/run_tests.zig` — Run native tests and report verdicts, including expected panics.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("diag.zig");
const native_hosted = @import("host/hosted.zig");
const core_route = @import("core/route.zig");
const api = @import("api.zig");
const io_failure = @import("io_failure.zig");
const Scratch = @import("scratch_arena.zig");

const NativeRuntime = @import("driver/c_build.zig").NativeRuntime;
const Formatting = @import("driver/diagnose.zig").Formatting;
const Found = @import("driver/diagnose.zig").Found;
const checkBatch = @import("driver/diagnose.zig").checkBatch;
const diagnoseStd = @import("driver/diagnose.zig").diagnoseStd;
const formatProbe = @import("driver/diagnose.zig").formatProbe;
const grammar = @import("driver/cli.zig");
const target = @import("driver/target.zig");
const ProgramBuild = @import("driver/programs.zig").Build;
const test_selection = @import("driver/test_selection.zig");
const driver_doc = @import("driver/doc.zig");
const FixReports = @import("driver/fixes.zig").FixReports;
const applyFixes = @import("driver/fixes.zig").applyFixes;
const compile = @import("driver/fixes.zig").compile;
const linux_cli = @import("driver/native_build.zig").linux_cli;
const usesProgramC = @import("driver/native_build.zig").usesProgramC;
const carried_texts = @import("driver/std_units.zig").carried_texts;
const readStd = @import("driver/std_units.zig").readStd;

test {
    _ = @import("api.zig");
    _ = @import("c_cache.zig");
    _ = @import("c_exports.zig");
    _ = @import("c_header.zig");
    _ = @import("c_header_table.zig");
    _ = @import("c_header_cache.zig");
    _ = @import("c_symbols.zig");
    _ = @import("ast.zig");
    _ = @import("checked.zig");
    _ = @import("core/verify.zig");
    _ = @import("core/index.zig");
    _ = @import("mir/block_order.zig");
    _ = @import("core/fragment_cache.zig");
    _ = @import("core/opt/simplify.zig");
    _ = @import("core/opt/pipeline.zig");
    _ = @import("core/opt_policy.zig");
    _ = @import("core/route.zig");
    _ = @import("mir/allocate.zig");
    _ = @import("mir/emit.zig");
    _ = @import("mir/emit_arm64.zig");
    _ = @import("driver/backend_test.zig");
    _ = @import("driver/specialise_test.zig");
    _ = @import("core/occurrence.zig");
    _ = @import("core/action_audit.zig");
    _ = @import("core/values.zig");
    _ = @import("core/abi.zig");
    _ = @import("core/llvm.zig");
    _ = @import("target.zig");
    _ = @import("checker.zig");
    _ = @import("instances.zig");
    _ = @import("diag.zig");
    _ = @import("lexer.zig");
    _ = @import("doc.zig");
    _ = @import("format.zig");
    _ = @import("package.zig");
    _ = @import("deps.zig");
    _ = @import("host/temp.zig");
    _ = @import("host/launch.zig");
    _ = @import("host/crash_note.zig");
    // host: the macOS SDK's tests, which only a Mac can run.
    if (@import("builtin").os.tag == .macos) _ = @import("host/target.zig").sdk_tests;
    _ = @import("objects.zig");
    _ = @import("store.zig");
    _ = @import("body_store.zig");
    _ = @import("package_store.zig");
    _ = @import("std_c.zig");
    _ = @import("apply.zig");
    _ = @import("io_failure.zig");
    _ = @import("std_reach.zig");
    _ = @import("std_index.zig");
    _ = @import("parser/names.zig");
    _ = @import("driver/doc.zig");
    _ = @import("driver/doc_search.zig");
    _ = @import("driver/doc_topics.zig");
}

const launch = @import("host/launch.zig");

/// Whether `kova` enters before Zig's `Io.Threaded` starts, to dispatch its helpers and
/// capture its launch state first: where it relays written programs (Linux and macOS) or
/// loads images in memory.
const early_main = launch.relays or native_hosted.native_target != null;
pub const main = if (early_main) earlyMain else cliMain;

pub const std_options: std.Options = .{
    // Every build, a release one too (`crashReported`); `earlyMain` attaches its own.
    .enable_segfault_handler = !early_main or @import("builtin").is_test,
    // On Linux the runtime installs its own alternate stacks. Zig's unused
    // static TLS signal buffer would also subtract 256 KiB from every
    // pthread stack in the exec helper, unlike a written Kova executable.
    .signal_stack_size = if (linux_cli and !@import("builtin").is_test) null else 1 << 18,
};

fn earlyMain(init: std.process.Init.Minimal) !u8 {
    const helper = @import("host/platform/helper.zig");
    const command = if (init.args.vector.len > 1) std.mem.span(init.args.vector[1]) else "";
    const eq = std.mem.eql;
    const lifeline = @import("host/lifeline.zig");
    if (eq(u8, command, lifeline.guard_flag)) {
        var buf: [8][:0]const u8 = undefined;
        const n = @min(init.args.vector.len, buf.len);
        for (init.args.vector[0..n], buf[0..n]) |arg, *b| b.* = std.mem.span(arg);
        lifeline.guardMain(buf[0..n]);
    }
    const native_helper = native_hosted.native_target != null and eq(u8, command, helper.flag);
    const qemu = launch.qemu_relays and eq(u8, command, launch.qemu_flag);
    if (native_helper or qemu or (launch.relays and eq(u8, command, launch.file_flag))) {
        // No compiler allocator (and no Debug unwind setup) in these helpers.
        // Also skip Threaded.init so its signal handlers cannot affect the handoff.
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const args = try init.args.toSlice(a);
        if (native_helper) helper.main(args);
        if (qemu) try launch.execQemu(a, args, init.environ);
        if (launch.relays) try launch.execFile(a, args, init.environ.block);
        unreachable;
    }

    // No allocation stack traces: on x86-64 a Debug build captures them by unwinding through the
    // DWARF call frame information, whose first use parses and sorts every entry of the whole
    // binary: about 0.09 s of CPU in each process, more than a `kova check` of a small package
    // spends checking. Leaks and double frees are still caught, without where the block came from.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
    const use_safe = switch (@import("builtin").mode) {
        .debug, .safe => true,
        else => false,
    };
    const gpa = if (use_safe) safe.allocator() else if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    defer if (use_safe) {
        _ = safe.deinit();
    };
    var arena: Scratch = .{ .backing = gpa };
    defer arena.deinit();
    const a = arena.allocator();
    const args = try init.args.toSlice(a);
    const user_launch = eq(u8, command, "run") or eq(u8, command, "test") or eq(u8, command, "--internal-llvm-tests");
    try launch.capture(a, user_launch);
    if (eq(u8, command, "test")) @import("host/process.zig").quietCrashes();
    // The compiler's process alone, not the helpers above: the runtime of the program a
    // helper loads owns its signals.
    std.debug.attachSegfaultHandler();

    const child_env = if (user_launch or eq(u8, command, "--internal-llvm")) try launch.programEnv(a, init.environ) else init.environ;
    var threaded: Io.Threaded = .init(gpa, .{ .argv0 = .init(init.args), .environ = child_env });
    defer threaded.deinit();
    var env = try init.environ.createMap(gpa);
    defer env.deinit();
    return cli(threaded.io(), arena.allocator(), &env, args);
}

/// A crash of the compiler says first that it is a bug in kova and where to report it,
/// then what Zig says of it: a panic, and a fault (SIGSEGV, SIGBUS, SIGILL, SIGFPE), the
/// form most compiler bugs take in a release `kova`, built without safety checks.
pub const panic = std.debug.FullPanic(panicReported);

fn panicReported(message: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    crashReported();
    std.debug.defaultPanic(message, first_trace_addr orelse @returnAddress());
}

/// Zig's fault handler, attached where `std_options` and `earlyMain` say, calls this.
pub const debug = struct {
    pub fn handleSegfault(addr: ?usize, name: []const u8, context: ?std.debug.CpuContextPtr) noreturn {
        crashReported();
        std.debug.defaultHandleSegfault(addr, name, context);
    }
};

var crash_reported: std.atomic.Value(bool) = .init(false);

/// Writes `bug_report.crashLine` to stderr, once a process: a fault while a panic prints its
/// trace calls this again.
fn crashReported() void {
    if (crash_reported.swap(true, .monotonic)) return;
    @import("host/process.zig").writeStderrInSignal(@import("bug_report.zig").crashLine(@import("build_options").version));
}

test "a panic and a fault of the compiler say where to report it, before Zig's message" {
    const line = comptime @import("bug_report.zig").crashLine(@import("build_options").version);
    var out: [4096]u8 = undefined;
    const process = @import("host/process.zig");
    const panicked = try process.abortOutput(struct {
        fn run() void {
            panicReported("forced", null);
        }
    }.run, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectStringStartsWith(panicked, line ++ "thread ");
    try std.testing.expect(std.mem.indexOf(u8, panicked, " panic: forced\n") != null);
    const faulted = try process.abortOutput(struct {
        fn run() void {
            debug.handleSegfault(0x10, "Segmentation fault", null);
        }
    }.run, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(line ++ "Segmentation fault at address 0x10\n", faulted);
}

fn cliMain(init: std.process.Init) !u8 {
    var arena: Scratch = .{ .backing = init.gpa };
    defer arena.deinit();
    return cli(init.io, arena.allocator(), init.environ_map, try init.minimal.args.toSlice(arena.allocator()));
}

/// The command on a stack of the compiler's choosing, not the one it inherited: a Debug
/// compiler's frames take some 600 KiB to check even a small program, more than a
/// `ulimit -s` of 256 KiB gives. The stack limit itself is left as it came, for the
/// programs and tests the command starts.
fn cli(io: Io, arena: Allocator, env: *std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    @import("host/process.zig").pinMallocThresholds();
    // The C compiler, the linker and `ar` say what kova reads of them in English.
    try @import("host/temp.zig").toolsSee(arena, env);
    return @import("host/fresh_stack.zig").callOrHere(cliHere, .{ io, arena, env, args });
}

fn cliHere(io: Io, arena: Allocator, env: *std.process.Environ.Map, args: []const [:0]const u8) u8 {
    // Streaming, at the shared offset: a file the shell opened for a group of commands
    // holds what came before; a positional writer would overwrite it from offset 0.
    var buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    var err_buffer: [4096]u8 = undefined;
    var stderr_writer: Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);

    if (comptime @import("build_options").graph_kernel) return runGraphRecordingCli(arena, io, env, &stdout_writer, &stderr_writer, args);
    return runAfterGraph(arena, io, env, &stdout_writer, &stderr_writer, args);
}

// Skipping a tape request still runs the next enabled recorder.
const runAfterGraph = if (enable_mir_kernel) runMirRecordingCli else runAfterMir;
const runAfterMir = if (enable_checker_kernel) runCheckerRecordingCli else runCli;

fn runGraphRecordingCli(arena: Allocator, io: Io, env: *std.process.Environ.Map, stdout: *Io.File.Writer, stderr: *Io.File.Writer, args: []const [:0]const u8) u8 {
    const recorder = @import("core/opt/kernel_trace.zig");
    const path = if (isCheckBatch(args)) null else env.get(recorder.env_name);
    const dest = path orelse return runAfterGraph(arena, io, env, stdout, stderr, args);
    var graph_trace: recorder.Trace = .init(std.heap.page_allocator, std.mem.eql(u8, env.get(recorder.mode_env) orelse "", "transport"));
    defer graph_trace.deinit();
    recorder.active = &graph_trace;
    defer recorder.active = null;
    const result = runAfterGraph(arena, io, env, stdout, stderr, args);
    if (result == 0) graph_trace.write(io, dest) catch {};
    return result;
}

pub const enable_mir_kernel = @import("build_options").mir_kernel;
pub const enable_checker_kernel = @import("build_options").checker_kernel;

fn runMirRecordingCli(arena: Allocator, io: Io, env: *std.process.Environ.Map, stdout: *Io.File.Writer, stderr: *Io.File.Writer, args: []const [:0]const u8) u8 {
    const recorder = @import("core/mir_tape.zig");
    const path = if (isCheckBatch(args)) null else env.get(recorder.env_name);
    const dest = path orelse return runAfterMir(arena, io, env, stdout, stderr, args);
    var kernel: recorder.Trace = .{};
    defer kernel.deinit();
    recorder.active = &kernel;
    defer recorder.active = null;
    const result = runAfterMir(arena, io, env, stdout, stderr, args);
    if (result == 0) kernel.write(io, dest) catch {};
    return result;
}

fn runCheckerRecordingCli(arena: Allocator, io: Io, env: *std.process.Environ.Map, stdout: *Io.File.Writer, stderr: *Io.File.Writer, args: []const [:0]const u8) u8 {
    const recorder = @import("checker/kernel_trace.zig");
    const path = if (isCheckBatch(args)) null else env.get(recorder.env_name);
    const dest = path orelse return runCli(arena, io, env, stdout, stderr, args);
    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer memory.deinit();
    var kernel: recorder.Trace = .init(memory.allocator());
    recorder.active = &kernel;
    defer recorder.active = null;
    const result = runCli(arena, io, env, stdout, stderr, args);
    kernel.write(io, dest) catch {};
    return result;
}

fn runCli(arena: Allocator, io: Io, env: *std.process.Environ.Map, stdout: *Io.File.Writer, stderr: *Io.File.Writer, args: []const [:0]const u8) u8 {
    const out = &stdout.interface;
    const err_out = &stderr.interface;
    const batch = isCheckBatch(args);
    const instances = @import("instances.zig");
    var census: instances.Census = .{};
    // Batch stdout is a per-row protocol; the optional process-wide census
    // would accumulate across rows and add an unrelated stderr trailer.
    instances.census = if (!batch and env.contains("KOVA_INTERNAL_INSTANCE_CENSUS")) &census else null;
    defer instances.census = null;
    const hashes = @import("result_hashes.zig");
    const path = if (batch) null else env.get(hashes.env_name);
    const contain = !batch and std.mem.eql(u8, env.get("KOVA_INTERNAL_CONTAIN") orelse "", "1");
    const verify = !batch and std.mem.eql(u8, env.get("KOVA_CACHE_VERIFY") orelse "", "1");
    var dump: hashes.State = .{
        .a = arena,
        .dumping = path != null,
        .prefix_diff = env.contains(hashes.prefix_diff_env),
        .only = path != null and std.mem.eql(u8, env.get(hashes.only_env) orelse "", "1"),
        .audit = contain,
    };
    if (path != null or contain or verify) hashes.active = &dump;
    @import("parser.zig").collect_identifiers = contain;
    defer hashes.active = null;
    defer @import("parser.zig").collect_identifiers = false;
    const checked_bodies = @import("checker/body_receipt.zig");
    const receipt_path = if (batch) null else env.get(checked_bodies.env_name);
    var code = if (receipt_path) |dest| observe: {
        var receipt: checked_bodies.Dump = .{ .a = arena };
        checked_bodies.active = &receipt;
        defer checked_bodies.active = null;
        const result = runWithCoreGraphs(arena, io, env, out, err_out, args, batch);
        // A failed observation must not replace the command's result.
        receipt.write(io, dest) catch {};
        break :observe result;
    } else runWithCoreGraphs(arena, io, env, out, err_out, args, batch);
    if (path) |dest| dump.write(io, dest) catch {
        // Only dump-only mode makes the dump itself the command's result.
        if (dump.only) {
            err_out.print("error: could not write {s}\n", .{dest}) catch {};
            code = 1;
        }
    };
    if (dump.audit and dump.outside != 0) {
        err_out.print("body keys: {d} of {d} declaration reads outside the key\n", .{ dump.outside, dump.reads }) catch {};
        code = 2;
    }
    if (instances.census != null) {
        for (std.enums.values(instances.Census.Kind)) |kind| {
            const c = census.counts.get(kind);
            err_out.print("checked specialization {t}: {d} visited, {d} rewritten\n", .{ kind, c.visited, c.rewritten }) catch return 1;
        }
    }
    if (stdout.err == null) out.flush() catch {};
    if (stderr.err != null) return 1;
    if (stdout.err) |err| {
        err_out.print("error: could not write to stdout: {s}\n", .{@errorName(err)}) catch return 1;
        code = 1;
    }
    err_out.flush() catch return 1;
    return code;
}

inline fn runWithCoreGraphs(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, args: []const [:0]const u8, batch: bool) u8 {
    if (!batch) if (env.get(@import("core/graph_receipt.zig").env_name)) |path| {
        return recordCoreGraphs(arena, io, env, out, err_out, args, path);
    };
    return runReported(arena, io, env, out, err_out, args);
}

noinline fn recordCoreGraphs(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, args: []const [:0]const u8, path: []const u8) u8 {
    // Publish only a complete file at a new path, never overwrite a build
    // output or change the command's exit status if the receipt fails.
    var file = Io.Dir.cwd().createFileAtomic(io, path, .{}) catch return runReported(arena, io, env, out, err_out, args);
    defer file.deinit(io);
    var scratch: @import("scratch_arena.zig") = .{};
    defer scratch.deinit();
    var buf: [16384]u8 = undefined;
    var stream = file.file.writerStreaming(io, &buf);
    const graphs = @import("core/graph_receipt.zig");
    var raw_file: ?Io.File.Atomic = if (env.get(graphs.rows_env_name)) |raw_path|
        if (!std.mem.eql(u8, raw_path, path)) Io.Dir.cwd().createFileAtomic(io, raw_path, .{}) catch null else null
    else
        null;
    defer if (raw_file) |*f| f.deinit(io);
    var raw_buf: [16384]u8 = undefined;
    var raw_stream = if (raw_file) |f| f.file.writerStreaming(io, &raw_buf) else undefined;
    var raw: graphs.RawRows = .{ .w = &raw_stream.interface, .tape = .{ .a = @import("arena_backing.zig").allocator } };
    defer raw.tape.deinit();
    if (raw_file != null) raw.start();
    var receipt: graphs.Dump = .{
        .w = &stream.interface,
        .keys = .{ .a = scratch.allocator() },
        .raw = if (raw_file != null) &raw else null,
    };
    receipt.start();
    const result = runReported(arena, io, env, out, err_out, args);
    receipt.stop() catch return result;
    file.link(io) catch return result;
    if (raw_file) |*f| {
        raw.stop() catch return result;
        f.link(io) catch {};
    }
    return result;
}

/// `run`, and the error that ends it, if any, written where its command reports: a file it
/// can't read or write as `io_failure` words it. `WriteFailed`, a stream that failed, isn't
/// written (see `runCli`).
pub fn runReported(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, args: []const [:0]const u8) u8 {
    io_failure.reset();
    return run(arena, io, env, out, err_out, args) catch |err| {
        if (err == error.WriteFailed) return 1;
        const command = if (args.len > 1) args[1] else "";
        const report = if (isCheckBatch(args) or keepsStdout(args)) err_out else out;
        // Don't suggest `--release` if it was already used or an explicit edit failed.
        const writes = for (args) |a| {
            if (std.mem.eql(u8, a, "--")) break true;
            if (std.mem.eql(u8, a, "--release") or std.mem.startsWith(u8, a, "--apply=")) break false;
        } else true;
        io_failure.write(report, err, if (writes and !std.mem.eql(u8, command, "add")) command else null) catch {};
        return 1;
    };
}

test "a failed stdout write is reported on stderr, during the command or at flush" {
    if (!@import("host/target.zig").linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(arena.allocator());
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full = Io.Dir.cwd().openFile(io, "/dev/full", .{ .mode = .write_only }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer full.close(io);
    for ([_]usize{ 0, grammar.usage.len }) |size| {
        const file = try tmp.dir.createFile(io, "stderr", .{});
        defer file.close(io);
        var out_buf: [grammar.usage.len]u8 = undefined;
        var err_buf: [128]u8 = undefined;
        var out: Io.File.Writer = .initStreaming(full, io, out_buf[0..size]);
        var err_out: Io.File.Writer = .initStreaming(file, io, &err_buf);
        try std.testing.expectEqual(1, runCli(arena.allocator(), io, &env, &out, &err_out, &.{ "kova", "--help" }));
        const message = try tmp.dir.readFileAlloc(io, "stderr", arena.allocator(), .limited(128));
        try std.testing.expectEqualStrings("error: could not write to stdout: NoSpaceLeft\n", message);
    }
    var out: Io.File.Writer = .initStreaming(full, io, &.{});
    var err_out: Io.File.Writer = .initStreaming(full, io, &.{});
    try std.testing.expectEqual(1, runCli(arena.allocator(), io, &env, &out, &err_out, &.{ "kova", "--help" }));
}

/// Whether `command` keeps stdout for the program or the public names, and reports on
/// stderr.
fn keepsStdout(args: []const [:0]const u8) bool {
    if (args.len < 2) return false;
    const eq = std.mem.eql;
    const command = args[1];
    for ([_][]const u8{ "run", "init", "add", "build", "--internal-llvm", api.command }) |c| if (eq(u8, command, c)) return true;
    if (eq(u8, command, "test")) for (args[2..]) |arg| {
        if (eq(u8, arg, "--list")) return true;
    };
    return false;
}

/// The commit `kova` was built from, which the install writes beside it, `kova-runtime/commit`
/// (`build.zig`, `installCommit`): its first 12 hex digits, and whether tracked files differed
/// from it. Null where the file is missing or empty, as in a build outside a Git checkout.
fn sourceCommit(arena: Allocator, io: Io) ?struct { sha: []const u8, modified: bool } {
    const exe = std.process.executablePathAlloc(io, arena) catch return null;
    const path = std.fs.path.join(arena, &.{ std.fs.path.dirname(exe) orelse return null, "kova-runtime", "commit" }) catch return null;
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256)) catch return null;
    var words = std.mem.tokenizeAny(u8, text, " \n");
    const sha = words.next() orelse return null;
    if (sha.len < 12) return null;
    for (sha) |ch| if (!std.ascii.isHex(ch)) return null;
    const next = words.next() orelse "";
    return .{ .sha = sha[0..12], .modified = std.mem.eql(u8, next, "modified") };
}

fn isCheckBatch(args: []const [:0]const u8) bool {
    return args.len >= 3 and std.mem.eql(u8, args[1], "check") and std.mem.eql(u8, args[2], "--internal-check-batch");
}

fn showUsage(writer: *Io.Writer, cmd: ?grammar.Command, status: u8) !u8 {
    try writer.writeAll(if (cmd == .doc) driver_doc.doc_usage else if (cmd == .build) grammar.build_usage else grammar.usage);
    return status;
}

pub fn run(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, args: []const [:0]const u8) !u8 {
    const eq = std.mem.eql;
    if (args.len < 2) return showUsage(err_out, null, 2);
    const leading_help = grammar.isHelpFlag(args[1]) or eq(u8, args[1], "help");
    const cmd_at: usize = if (leading_help) 2 else 1;
    if (args.len == cmd_at) return showUsage(out, null, 0);

    const audit_options = @import("result_hashes.zig");
    const fragments = @import("driver/fragment_hashes.zig");
    var image_audit: fragments.State = .{
        .all_fragments = env.contains(audit_options.all_env),
        .qualify_images = env.contains(audit_options.pack_diff_env) or env.contains(audit_options.prefix_diff_env),
    };
    const prior_image = fragments.active;
    fragments.active = &image_audit;
    defer fragments.active = prior_image;

    const std_units = @import("driver/std_units.zig");
    std_units.images = .{ .installed = true, .cache = @import("body_store.zig").enabledByEnv(env) };
    const word = args[cmd_at];
    if (eq(u8, word, "--internal-std-pack")) return @import("driver/std_pack.zig").write(arena, io, env, err_out, args[cmd_at + 1 ..]);
    if (eq(u8, word, "--internal-std-prefix-image")) return @import("driver/std_units.zig").writePrefixImage(arena, io, env, args[cmd_at + 1 ..]);
    const llvm_program = eq(u8, word, "--internal-llvm");
    const llvm_tests = eq(u8, word, "--internal-llvm-tests");
    const cmd = if (llvm_program) .build else if (llvm_tests) .@"test" else grammar.command(word, err_out) catch |err| switch (err) {
        error.BadUsage => return showUsage(err_out, null, 2),
        else => |e| return e,
    };
    const words = args[cmd_at + 1 ..];
    const wants_help = leading_help or for (words) |arg| {
        if (eq(u8, arg, "--")) break false;
        if (grammar.isHelpFlag(arg)) break true;
    } else false;
    if (wants_help) return showUsage(out, cmd, 0);

    const command = @tagName(cmd);
    const llvm_ir = if (llvm_program or llvm_tests) env.get("KOVA_INTERNAL_LLVM_IR") orelse "" else null;
    if (llvm_ir) |path| if (path.len == 0) {
        try err_out.writeAll("error[llvm-oracle]: set KOVA_INTERNAL_LLVM_IR to the output .ll path\n");
        return 2;
    };
    if (isCheckBatch(args)) {
        if (args.len < 4) {
            try err_out.writeAll("error: `--internal-check-batch` needs at least one target\n");
            return 2;
        }
        return checkBatch(arena, io, env, out, args[3..]);
    }
    if (cmd == .check and args.len == 4 and eq(u8, args[2], "--internal-format-probe")) {
        const resolved = (try target.resolve(arena, io, err_out, args[3], "check")) orelse return 1;
        return formatProbe(arena, io, env, out, resolved);
    }
    const opts = grammar.parse(arena, cmd, words, err_out) catch |err| switch (err) {
        error.MissingArgument => return showUsage(err_out, cmd, 2),
        error.BadUsage => return 2,
        else => |e| return e,
    };
    // With the cache off, a library the install doesn't cover is produced in memory.
    if (opts.fresh) std_units.images.cache = false;
    if (cmd == .init) return @import("driver/init.zig").run(arena, io, out, err_out, opts.path orelse ".", opts.package_name);
    if (cmd == .add) return @import("driver/add.zig").run(arena, io, env, out, err_out, opts.dependency.?);
    if (cmd == .doc) return driver_doc.run(arena, io, env, out, err_out, opts, try Io.Dir.cwd().realPathFileAlloc(io, ".", arena));
    if (cmd == .version) {
        try out.writeAll("kova " ++ @import("build_options").version);
        if (sourceCommit(arena, io)) |c| try out.print(" (commit {s}{s})", .{ c.sha, if (c.modified) ", modified" else "" });
        try out.writeAll("\n");
        return 0;
    }
    const host_target = @import("host/target.zig").target;
    const build_for = opts.buildTarget();
    // A program for another target runs here only through the runner the case lanes name.
    if ((cmd == .run or cmd == .@"test") and !build_for.eql(host_target) and env.get(core_route.runner_env) == null) {
        if (cmd == .run) {
            try err_out.print("error: `kova run` runs the program on this machine, a `{f}` one, and a program for `{f}` doesn't run here: build it with `kova build --target={f}` and run it on a `{f}` machine\n", .{ host_target, build_for, build_for, build_for });
        } else try err_out.print("error: `kova test` runs the tests on this machine, a `{f}` one, and tests for `{f}` don't run here: run `kova test` on a `{f}` machine; `kova check --target={f}` checks them here\n", .{ host_target, build_for, build_for, build_for });
        return 2;
    }
    // A sanitized program links with the sanitizer's runtime and the C library of the machine
    // that builds it.
    if (opts.sanitize != .none and !build_for.eql(host_target)) {
        try err_out.print("error: `kova {s}` makes sanitized code for `{f}` on a `{f}` machine alone, as it links with that machine's sanitizer runtime and C library: build it on one, or leave out the sanitizer flag\n", .{ command, build_for, build_for });
        return 2;
    }
    const report = if (keepsStdout(args)) err_out else out;
    const release = opts.release;
    const runtime: NativeRuntime = if (opts.checked_heap) .checked_heap else if (opts.sanitize != .none) .{ .sanitized = opts.sanitize } else .plain;
    const input = opts.path orelse ".";
    const hashes = @import("result_hashes.zig");
    const prior = hashes.active;
    var local: hashes.State = .{ .a = arena };
    // Reports inspect full checked bodies or measure work that a hit skips.
    const inspect = llvm_ir != null or opts.spill_path != null or env.contains("KOVA_INTERNAL_OPT") or
        env.contains("KOVA_INTERNAL_OPT_REPORT") or env.contains("KOVA_INTERNAL_BACKEND_REPORT") or
        env.contains("KOVA_INTERNAL_INSTANCE_CENSUS");
    var db = @import("body_store.zig").Store.forBuild(arena, io, env, inspect or release or opts.fresh or opts.codes != null or opts.internals.items.len != 0 or runtime == .sanitized);
    defer db.close();
    if (db.handle != null) {
        const state = prior orelse &local;
        hashes.active = state;
        state.store_handle = &db;
        state.audit = state.audit or db.verify;
        state.summaries_only = cmd == .check and !state.audit;
        @import("checker/world.zig").stale_exterior = env.contains("KOVA_INTERNAL_STALE_WORLD");
        // A test control: check one body in N for containment (1: all).
        const sample = env.get("KOVA_INTERNAL_CONTAIN_SAMPLE");
        if (sample) |n| state.sample = std.fmt.parseInt(u32, n, 10) catch state.sample;
        state.no_roots = sample != null and eq(u8, env.get("KOVA_INTERNAL_CONTAIN_NO_ROOTS") orelse "", "1");
        state.heads = @import("store.zig").Store.open(io, env);
        // A package world needs no identifier list except for a full audit.
        if (state.audit or opts.std_dir != null) @import("parser.zig").collect_identifiers = true;
    } else if (prior) |state| {
        // Verification has no work without a store.
        if (!state.dumping and !state.audit) hashes.active = null;
    }
    defer {
        if (hashes.active) |state| state.closeWorld() catch {};
        if (env.contains("KOVA_INTERNAL_CACHE_STATS")) {
            const stats = db.stats();
            std.debug.print("{s} cache: linked={} gets={d} hits={d} written={d}\n", .{ if (cmd == .check) "check" else "fragment", @import("cache_options").body_store, stats.gets - db.spans.gets, stats.hits - db.spans.hits, stats.written - db.spans.written });
            // One line each for every check's world: a build of `cmd/` programs opens several.
            if (hashes.active) |state| for (state.worlds.items) |w| {
                std.debug.print("package world: {s} summaries {d} hit {d} written, fragments {d} hit {d} written\n", .{ w.describe(), w.hits.get(.summary), w.puts.get(.summary), w.hits.get(.fragment), w.puts.get(.fragment) });
                if (w.old != null) std.debug.print("package delta: {d} of {d} bodies carried, {d} spellings changed; fine keys: {d} carries checked, {d} unchanged not carried\n", .{ w.delta.carried, w.delta.bodies, w.delta.spellings, w.checked, w.conservative });
            };
        }
        if (prior) |state| {
            const stats = db.stats();
            state.store_hits += stats.hits - db.spans.hits;
            if (state.prefix_diff) state.body_hit = state.store_hits != 0 or state.world_hits != 0;
            state.store_handle = null;
            state.heads = null;
            state.world = null;
            state.worlds.clearRetainingCapacity();
        }
        hashes.active = prior;
    }
    const dump = hashes.active;
    const override = opts.std_dir orelse if (dump != null and dump.?.dumping) env.get("KOVA_INTERNAL_STD") else null;
    const std_texts = if (override) |d| try readStd(arena, io, d) else &carried_texts;
    if (dump) |s| if (override != null) {
        if (opts.std_dir == null) @import("parser.zig").collect_identifiers = true;
        var b = @import("store.zig").KeyBuilder.init(@import("cache_options").compiler, "std", "1");
        for (std_texts) |text| b.add(text);
        s.std_key = b.finish();
    };
    // `--std=<dir>` naming the directory checked: `std`'s own source is what is checked.
    const of_std = if (opts.std_dir) |d| eq(u8, try Io.Dir.cwd().realPathFileAlloc(io, d, arena), Io.Dir.cwd().realPathFileAlloc(io, input, arena) catch "") else false;
    if (of_std and opts.fixes) {
        try err_out.writeAll("error: `--fixes` cannot check std's own sources\n");
        return 2;
    }
    const resolved: target.Target = if (of_std) .{ .dir = input, .kind = .std_source } else (try target.resolve(arena, io, err_out, opts.path, command)) orelse return 1;
    const dir = resolved.dir;
    const standalone = if (resolved.kind == .standalone) resolved.kind.standalone else null;
    const cwd = if (resolved.kind == .package or cmd == .@"test") try Io.Dir.cwd().realPathFileAlloc(io, ".", arena) else "";
    if (resolved.kind == .package) try resolved.kind.package.announce(io, arena, err_out, cwd);
    if (opts.codes) |named| return applyFixes(io, env, out, resolved, opts.buildTarget(), named, release, of_std, std_texts, opts.internals.items);
    if (of_std) {
        const d = (try diagnoseStd(arena, io, env, opts.buildTarget(), out, dir, if (release) .report else .write, release, &.{})) orelse return 1;
        if (d.diags.len == 0) return 0;
        try diag.render(out, d.diags);
        for (d.diags) |x| if (release or !x.warning) return 1;
        return 0;
    }
    var selection: ?test_selection.Selection = null;
    if (cmd == .@"test" and (resolved.test_scope != .all or opts.test_name != null or opts.list_tests)) {
        selection = (try test_selection.discover(arena, io, resolved, out, err_out, input, opts.test_name, opts.list_tests)) orelse return 1;
        if (opts.list_tests) return 0;
    }
    const Installed = @import("std_pack.zig").Installed;
    var installed: Installed = if (cmd != .check and !env.contains("KOVA_INTERNAL_NO_STD_PACK") and !inspect and !release and runtime == .plain and override == null and opts.internals.items.len == 0 and build_for.eql(host_target))
        Installed.open(arena, io, cmd == .build)
    else
        .{};
    defer installed.close(io);
    const pack = if (installed.packs.get(.written) != null and (cmd == .build or installed.packs.get(.hosted) != null)) &installed else null;
    const formatting: Formatting = if (release) .report else .write;
    if (cmd == .run or cmd == .build) return (ProgramBuild{
        .io = io,
        .env = env,
        .out = out,
        .report = report,
        .opts = opts,
        .runtime = runtime,
        .target = resolved,
        .std_texts = std_texts,
        .pack = pack,
        .llvm_ir = llvm_ir,
    }).run(arena, cmd == .build);
    var found: Found = .{
        .pack = pack,
        .standalone = standalone,
        .programs = resolved.programs,
        .layout_scope = resolved.layout_scope,
        .target = opts.buildTarget(),
        .selection = selection,
        .testing = cmd == .@"test",
        .allow_empty = cmd == .@"test" and resolved.kind == .package,
        .link = if (runtime == .sanitized) .forced else .automatic,
    };
    defer found.dep_pins.deinit(io);
    // `check` prints what it finds and builds nothing, so it asks for no C.
    const fix_reports: ?FixReports = if (opts.fixes) .{ .errors = err_out, .time_path = opts.fix_times } else null;
    const result = try compile(arena, io, env, report, dir, formatting, release, &found, cmd != .check, opts.internals.items, std_texts, fix_reports);
    try @import("deps.zig").printOverrides(err_out, found.dependencies);
    const compiled = result orelse return 1;
    if (cmd == .check) return 0;
    const module = compiled.module orelse {
        // A package may have no source files and therefore no tests.
        std.debug.assert(cmd == .@"test" and found.allow_empty);
        try out.writeAll("0 tests: 0 passed, 0 failed\n");
        return 0;
    };
    var receipt: core_route.Receipt = .{};
    defer receipt.finish(arena, io, env) catch @panic("cannot write backend route report");
    if (cmd == .@"test") {
        return core_route.image(arena, io, env, err_out, .{
            .action = .tests,
            .target = opts.buildTarget(),
            .input = dir,
            .llvm_ir = llvm_ir,
            .module = module,
            .packages = compiled.packages,
            .release = release,
            .runtime = runtime,
            .system_link = usesProgramC(module, found.c) or runtime == .sanitized,
            .tests = .{
                .out = out,
                .package = if (found.standalone != null) null else found.name orelse "",
                .link = found.c,
                .seed = opts.seed,
                .fresh = opts.fresh or opts.internals.items.len != 0,
                .timeout = opts.test_timeout,
                .fragments = opts.fragments,
                .replay = .{
                    .exe = args[0],
                    .paths = .{ .cwd = cwd, .dir = dir, .env = env },
                    .release = release,
                    .sanitize = opts.sanitize,
                    .target = opts.buildTarget(),
                },
                .selection = if (selection) |s| .{ .total = s.total, .path = input } else null,
            },
        }, &receipt);
    }
    unreachable;
}

test {
    _ = @import("scratch_arena.zig");
    _ = @import("result_hashes.zig");
    _ = @import("driver/fragment_hashes.zig");
    _ = @import("thread_owner.zig");
    _ = @import("driver/std_units.zig");
    _ = @import("std_prefix_image.zig");
    _ = @import("driver/package_io.zig");
    _ = @import("driver/build_outputs.zig");
    _ = @import("driver/diagnose.zig");
    _ = @import("driver/fixes.zig");
    _ = @import("driver/c_build.zig");
    _ = @import("driver/elf_keep.zig");
    _ = @import("driver/link_report.zig");
    _ = @import("driver/native_build.zig");
    _ = @import("driver/run_tests.zig");
    _ = target;
}
