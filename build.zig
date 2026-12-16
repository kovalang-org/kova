const std = @import("std");

// The store runs in the compiler, not in the programs it builds. Only the
// GNU/Linux and Apple ABIs have prebuilt libraries (vendor/kstash/VENDOR.md).
fn bodyStoreArchive(b: *std.Build, target: std.Target) !?std.Build.LazyPath {
    const platform: []const u8 = if (@import("src/precompiled.zig").supported(target))
        if (target.cpu.arch == .aarch64) "linux-arm64" else "linux-x86_64"
    else if (target.os.tag == .macos and target.cpu.arch == .aarch64)
        "macos-arm64"
    else
        return null;
    const path = b.fmt("vendor/kstash/{s}/libkstash.a", .{platform});
    b.root.access(b.graph.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            // Zig can't track a missing file. Look again on the next build.
            b.graph.poisonCache();
            return null;
        },
        else => return err,
    };
    return b.path(path);
}

fn addAro(b: *std.Build, module: *std.Build.Module, optimize: std.lang.Optimize) void {
    const aro = b.createModule(.{
        .root_source_file = b.path("vendor/aro/aro.zig"),
        .target = module.resolved_target,
        .optimize = optimize,
    });
    aro.addImport("build_options", b.createModule(.{ .root_source_file = b.path("vendor/aro/build_options.zig") }));
    aro.addImport("system_defaults", b.createModule(.{ .root_source_file = b.path("vendor/aro/system_defaults.zig") }));
    module.addImport("aro", aro);
    module.addImport("aro_headers", b.createModule(.{ .root_source_file = b.path("vendor/aro/builtin_headers.zig") }));
}

const cread_header = "vendor/aro/kova_cread.h";

fn cReader(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Step.Compile {
    // A Debug build of Aro reads a header ten times slower.
    const mode = if (optimize == .debug) .safe else optimize;
    const module = b.createModule(.{
        .root_source_file = b.path("src/c_header_shim.zig"),
        .target = target,
        .optimize = mode,
        // Zig's DWARF records the checkout and cache paths, including in compiler-rt.
        .strip = true,
        .link_libc = true,
        .pic = true,
    });
    const binding = b.addTranslateC(.{ .root_source_file = b.path(cread_header), .target = target, .optimize = mode });
    module.addImport("cread_c", binding.createModule());
    addAro(b, module, mode);
    const lib = b.addLibrary(.{ .name = "kova_cread", .root_module = module, .linkage = .static });
    lib.bundle_compiler_rt = true;
    return lib;
}

/// The seam fixtures' wire schema, printed by reflection over their row types for other
/// implementations: `fixture-schema` writes the committed copy, `fixture-schema-check` fails when
/// it differs.
fn fixtureSchema(b: *std.Build, compiler: *std.Build.Module) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/fixture_schema.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    _ = compiler;
    const exe = b.addExecutable(.{ .name = "kova-fixture-schema", .root_module = module });
    const committed = "tools/selfhost/fixture-schema.txt";
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "fixture-schema", "Write tools/selfhost/fixture-schema.txt from the seam fixtures' row types", &.{committed} },
        .{ "fixture-schema-check", "Fail when tools/selfhost/fixture-schema.txt differs from the seam fixtures' row types", &.{ "--check", committed } },
    }) |s| {
        const run = b.addRunArtifact(exe);
        run.addArgs(s[2]);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        b.step(s[0], s[1]).dependOn(&run.step);
    }
}

fn linkCReader(module: *std.Build.Module, reader: *std.Build.Step.Compile) void {
    module.addImport("cread_c", reader.root_module.import_table.get("cread_c").?);
    module.linkLibrary(reader);
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const verify_lowered = b.option(bool, "verify-lowered", "Run the additional Debug lowered-IR checks in any build") orelse false;
    const graph_kernel = b.option(bool, "internal-graph-kernel", "Build the core graph pilot recorder") orelse false;
    const mir_kernel = b.option(bool, "internal-mir-kernel", "Build the MIR storage pilot recorder") orelse false;
    const checker_kernel = b.option(bool, "internal-checker-kernel", "Build the checker storage pilot recorder") orelse false;

    const kstash = b.option(std.Build.LazyPath, "kstash", "Override the vendored libkstash.a (kstash.h beside it)") orelse try bodyStoreArchive(b, target.result);
    const kova = b.addExecutable(.{
        .name = "kova",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            // The C reader, kstash and the hosted runtime libraries use libc.
            .link_libc = true,
            .target = target,
            .optimize = optimize,
        }),
    });
    const build_options = b.addOptions();
    const version = @import("build.zig.zon").version;
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(bool, "verify_lowered", verify_lowered);
    build_options.addOption(bool, "force_threaded_io", false);
    build_options.addOption(bool, "checker_kernel", checker_kernel);
    build_options.addOption(bool, "graph_kernel", graph_kernel);
    build_options.addOption(bool, "mir_kernel", mir_kernel);
    kova.root_module.addOptions("build_options", build_options);
    const cache_options = b.addOptions();
    cache_options.addOption(bool, "body_store", kstash != null);
    if (kstash) |archive| {
        const header = b.addTranslateC(.{
            .root_source_file = archive.dirname().path(b, "kstash.h"),
            .target = target,
            .optimize = optimize,
        });
        const binding = header.createModule();
        binding.addObjectFile(archive);
        kova.root_module.addImport("kstash_c", binding);
    }
    const compiler = try compilerIdentity(b, target, optimize, verify_lowered, kstash);
    cache_options.addOption([32]u8, "compiler", compiler);
    kova.root_module.addOptions("cache_options", cache_options);
    const std_files = b.addOptions();
    const lists = try stdFiles(b);
    std_files.addOption([]const []const u8, "names", lists[0]);
    std_files.addOption([]const []const u8, "c_names", lists[1]);
    // The modules of `std` with C, each by its directory, `crypto`: those that hold a `c.h`
    // (`std_c.zig`, `modules`; `cases.zig`, `probes`).
    var c_modules: std.ArrayList([]const u8) = .empty;
    for (lists[1]) |n| if (std.mem.eql(u8, std.fs.path.basename(n), "c.h")) try c_modules.append(b.allocator, std.fs.path.dirname(n).?);
    std_files.addOption([]const []const u8, "c_modules", c_modules.items);
    kova.root_module.addOptions("std_files", std_files);
    const reader = cReader(b, target, optimize);
    linkCReader(kova.root_module, reader);
    const reader_step = b.step("c-reader", "Install the C header reader library and its C header");
    // Zig's GNU archives also store cache paths as member names. Darwin
    // archives already use basenames and deterministic headers.
    const reader_archive = if (target.result.os.tag == .linux)
        renamed(b, staticArchiveTool(b), reader)
    else
        reader.getEmittedBin();
    const reader_lib = b.addInstallLibFile(reader_archive, reader.out_filename);
    const c_table_fixture = b.addExecutable(.{ .name = "c-table-fixture", .root_module = b.createModule(.{
        .root_source_file = b.path("src/c_table_fixture.zig"),
        .target = target,
        .optimize = .Debug,
    }) });
    linkCReader(c_table_fixture.root_module, reader);
    b.step("c-table-fixture", "Install the Zig side of the C table parity fixture")
        .dependOn(&b.addInstallArtifact(c_table_fixture, .{}).step);
    const reader_header = b.addInstallHeaderFile(b.path(cread_header), "kova_cread.h");
    reader_step.dependOn(&reader_lib.step);
    reader_step.dependOn(&reader_header.step);
    b.getInstallStep().dependOn(reader_step);
    installPilot(b, target, reader_archive, kstash);
    const tables = b.addExecutable(.{ .name = "kova-std-c-tables", .root_module = b.createModule(.{
        .root_source_file = b.path("src/std_c_tables_gen.zig"),
        .target = b.graph.host,
        .strip = true,
    }) });
    linkCReader(tables.root_module, if (target.query.isNative()) reader else cReader(b, b.graph.host, optimize));
    // Each `c.h` of `std`, with the module's `.kova` files, whose `c::` names it evaluates.
    const read_tables = b.addRunArtifact(tables);
    const std_c_tables = read_tables.addOutputFileArg("std-c-tables.bin");
    for (c_modules.items) |dir| {
        read_tables.addArgs(&.{ "--module", b.fmt("std/{s}/c.h", .{dir}) });
        read_tables.addFileArg(b.path(b.fmt("lib/std/{s}/c.h", .{dir})));
        for (lists[0]) |n| if (std.mem.eql(u8, std.fs.path.dirname(n) orelse "", dir)) read_tables.addFileArg(b.path(b.fmt("lib/std/{s}", .{n})));
    }
    kova.root_module.addAnonymousImport("std_c_tables", .{ .root_source_file = std_c_tables });
    const doc_topics = try docTopicsModule(b);
    kova.root_module.addImport("doc_topics", doc_topics);
    // The generator's @embedFile inputs track text changes; the directory
    // dependencies in stdFiles/docTopicsModule track additions and removals.
    const indexer = b.addExecutable(.{ .name = "kova-doc-index", .root_module = b.createModule(.{
        .root_source_file = b.path("src/doc_index_gen.zig"),
        .target = b.graph.host,
        .strip = true,
    }) });
    indexer.root_module.addOptions("std_files", std_files);
    for (lists) |names| for (names) |name| {
        const key = b.fmt("std/{s}", .{name});
        const file: std.Build.Module.CreateOptions = .{ .root_source_file = b.path(b.fmt("lib/{s}", .{key})) };
        kova.root_module.addAnonymousImport(key, file);
        indexer.root_module.addAnonymousImport(key, file);
    };
    var runtime = try b.root.openDir(b.graph.io, "lib/runtime", .{ .iterate = true });
    defer runtime.close(b.graph.io);
    b.dependOnDirectoryContents(b.path("lib/runtime"));
    var runtime_files = try runtime.walk(b.allocator);
    defer runtime_files.deinit();
    while (try runtime_files.next(b.graph.io)) |file| switch (file.kind) {
        .directory => b.dependOnDirectoryContents(b.path(b.fmt("lib/runtime/{s}", .{file.path}))),
        .file => {
            const key = b.fmt("runtime/{s}", .{file.path});
            kova.root_module.addAnonymousImport(key, .{ .root_source_file = b.path(b.fmt("lib/{s}", .{key})) });
        },
        else => {},
    };
    indexer.root_module.addImport("doc_topics", doc_topics);
    const index = b.addRunArtifact(indexer);
    kova.root_module.addAnonymousImport("doc_search_index", .{ .root_source_file = index.addOutputFileArg("doc-search.bin") });
    // Where `std`'s bodies are, so a build reads those it checks alone (`src/std_index.zig`).
    kova.root_module.addAnonymousImport("std_index", .{ .root_source_file = index.addOutputFileArg("std-index.bin") });
    b.installArtifact(kova);
    // Run the new compiler only on its own platform. An explicit OS target
    // (including release archives) cannot assume the build machine's headers.
    const precompiled = @import("src/precompiled.zig");
    const host = b.graph.host.result;
    const platform = target.result;
    if (platform.os.tag == host.os.tag and platform.cpu.arch == host.cpu.arch and
        (precompiled.supported(platform) or (platform.os.tag == .macos and platform.cpu.arch == .aarch64)))
    {
        for ([_][]const u8{ "hosted", "written" }) |form| {
            const pack = b.addRunArtifact(kova);
            pack.addArgs(&.{ "--internal-std-pack", form });
            installStdFile(b, pack, b.fmt("std-{s}.pack", .{form}));
        }
        const image = b.addRunArtifact(kova);
        image.addArg("--internal-std-prefix-image");
        installStdFile(b, image, "std-prefix.image");
    }
    installCommit(b, kova);
    try precompileSupport(b, target, c_modules.items, cache_options, compiler);
    try crossSupport(b, c_modules.items);

    // A file's `slow_tests`: end-to-end tests of a second or more each, which `test` leaves
    // out (`test_options.slow`) and `test-slow` runs alone, a second test build of the same
    // root that names only them.
    const test_step = b.step("test-units", "Run the unit tests, all but the slow ones");
    // A test's name starts with its file's path under src/, as `core.verify.test.…`; Zig analyses only the tests a
    // filter keeps, and only the code they reach, so `-Dunit-filter=core.` builds in a fraction of the time.
    const unit_filters = b.option([]const []const u8, "unit-filter", "Run only the unit tests whose names contain one of these (repeatable)") orelse &.{};
    const all_tests = b.step("test", "Run the fast unit tests and check the documentation examples");
    all_tests.dependOn(test_step);
    const docs_step = b.step("check-docs", "Compile and run the documentation examples and checker fixtures");
    // Only the docs step runs Python tests that need a real compiler.
    for ([_][]const u8{ "tools/check_docs.py", "tools/check_docs_integration.py" }) |script| {
        const check_docs = b.addSystemCommand(&.{ "python3", "-B" });
        check_docs.addFileArg(b.path(script));
        check_docs.step.dependOn(b.getInstallStep());
        check_docs.addFileArg2(b.graph.path(.install_bin, "kova"), .{ .make_absolute = true });
        check_docs.has_side_effects = true;
        docs_step.dependOn(&check_docs.step);
    }
    all_tests.dependOn(docs_step);
    const slow_step = b.step("test-slow", "Run the slow end-to-end unit tests that `test` leaves out");
    const no_slow = b.addOptions();
    no_slow.addOption(bool, "slow", false);
    const slow = b.addOptions();
    slow.addOption(bool, "slow", true);
    const slow_module = b.createModule(.{
        .root_source_file = kova.root_module.root_source_file,
        .link_libc = kova.root_module.link_libc,
        .target = target,
        .optimize = optimize,
    });
    for (kova.root_module.import_table.keys(), kova.root_module.import_table.values()) |name, m| slow_module.addImport(name, m);
    slow_module.linkLibrary(reader);
    slow_module.addOptions("test_options", slow);
    kova.root_module.addOptions("test_options", no_slow);
    for ([_]struct { *std.Build.Step, *std.Build.Step.Compile }{
        .{ test_step, b.addTest(.{ .root_module = kova.root_module, .filters = unit_filters }) },
        // `-Dunit-filter` names `test-slow`'s tests in place of every `slow_tests.` one, so
        // `-Dunit-filter=slow_tests.test.NAME` runs one slow test alone.
        .{ slow_step, b.addTest(.{ .root_module = slow_module, .filters = if (unit_filters.len != 0) unit_filters else &.{"slow_tests."} }) },
    }) |t| {
        const run_unit_tests = b.addRunArtifact(t[1]);
        // The public-name snapshot test reads the source tree and API.txt, not embedded copies.
        run_unit_tests.setCwd(b.path("."));
        run_unit_tests.has_side_effects = true;
        t[0].dependOn(&run_unit_tests.step);
    }
    fixtureSchema(b, kova.root_module);

    const seeds = b.option([]const u8, "seeds", "Inclusive seed range A..B for difftest");
    const failures = b.option([]const u8, "difftest-output", "Directory for saved difftest failures (default: difftest-failures)");
    const diff_kova = b.option([]const u8, "difftest-kova", "Use an already installed kova and its runtime for difftest");
    const diff_expected = b.option([]const u8, "difftest-expected", "Recorded difftest results (JSONL) every seed must match");
    const run_diff = b.addSystemCommand(&.{"python3"});
    run_diff.addFileArg(b.path("tools/difftest.py"));
    if (diff_kova) |installed| {
        run_diff.addArg(installed);
    } else {
        // Native test children need the runtime libraries beside the installed kova.
        run_diff.step.dependOn(b.getInstallStep());
        run_diff.addFileArg2(b.graph.path(.install_bin, "kova"), .{ .make_absolute = true });
    }
    if (seeds) |range| run_diff.addArg(b.fmt("--seeds={s}", .{range}));
    if (failures) |dir| run_diff.addArg(b.fmt("--output={s}", .{dir}));
    if (diff_expected) |path| run_diff.addArg(b.fmt("--expected={s}", .{path}));
    run_diff.has_side_effects = true;
    b.step("difftest", "Compare both native tiers on seeded programs against recorded results").dependOn(&run_diff.step);
    const filter = b.option([]const u8, "filter", "Comma-separated name filters (case name substrings or =whole names, native probe prefixes)");
    const jobs = b.option(usize, "jobs", "Maximum concurrent cases or native probes (default: CPU count for case runs, 2 for probes)");

    const update = b.option(bool, "update", "Rewrite each case's expected.txt") orelse false;
    const check_only = b.option(bool, "check-only", "`cases` runs only `kova check` on each case, as a host that runs no program yet can") orelse false;
    const runner = b.addExecutable(.{
        .name = "cases",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cases.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // Skip Zig's startup stack-limit raise on Linux. Children inherit the user's limit,
    // so a program behaves the same under `kova run` as from the shell. On macOS the main
    // thread's stack is the executable's own (`LC_MAIN`), 16 MiB by Zig's default: 0 gives
    // the user's limit there too, which a program loaded in memory finds its stack by.
    if (target.result.os.tag == .linux or target.result.os.tag == .macos) {
        kova.stack_size = 0;
        runner.stack_size = 0;
    }
    // `temp.zig`'s slow test runs in `kova`'s `test-slow` alone.
    runner.root_module.addOptions("test_options", no_slow);
    // Reuse compiled test binaries, not their verdicts.
    const run_cases_tests = b.addRunArtifact(b.addTest(.{ .root_module = runner.root_module }));
    run_cases_tests.has_side_effects = true;
    test_step.dependOn(&run_cases_tests.step);
    const archive_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/static_archive.zig"),
        .target = b.graph.host,
    }) });
    const run_archive_tests = b.addRunArtifact(archive_tests);
    run_archive_tests.has_side_effects = true;
    test_step.dependOn(&run_archive_tests.step);

    const doc_links = b.addSystemCommand(&.{"python3"});
    doc_links.addFileArg(b.path("tools/doc_links.py"));
    doc_links.addArg("--check");
    doc_links.has_side_effects = true;
    test_step.dependOn(&doc_links.step);

    const check_src_map = b.addSystemCommand(&.{"python3"});
    check_src_map.addFileArg(b.path("tools/src_map.py"));
    check_src_map.addArg("--check");
    check_src_map.has_side_effects = true; // Reads the current source tree.
    test_step.dependOn(&check_src_map.step);

    // Only test steps install this compiler. Both variants use the same runtime bundles.
    const threads_module = b.createModule(.{
        .root_source_file = kova.root_module.root_source_file,
        .link_libc = kova.root_module.link_libc,
        .target = target,
        .optimize = optimize,
    });
    const threads_options = b.addOptions();
    threads_options.addOption([]const u8, "version", version);
    threads_options.addOption(bool, "verify_lowered", verify_lowered);
    threads_options.addOption(bool, "force_threaded_io", true);
    threads_options.addOption(bool, "checker_kernel", false);
    threads_options.addOption(bool, "graph_kernel", false);
    threads_options.addOption(bool, "mir_kernel", false);
    for (kova.root_module.import_table.keys(), kova.root_module.import_table.values()) |name, m| {
        if (!std.mem.eql(u8, name, "build_options")) threads_module.addImport(name, m);
    }
    threads_module.linkLibrary(reader);
    threads_module.addOptions("build_options", threads_options);
    const threads_kova = b.addExecutable(.{ .name = "kova-threads", .root_module = threads_module });
    if (target.result.os.tag == .linux or target.result.os.tag == .macos) threads_kova.stack_size = 0;
    const install_threads = b.step("kova-threads", "Install the compiler fixture for threaded I/O tests");
    install_threads.dependOn(b.getInstallStep());
    install_threads.dependOn(&b.addInstallArtifact(threads_kova, .{}).step);

    const install_runner = b.step("cases-runner", "Install the standalone case runner (used by tools/test.py)");
    install_runner.dependOn(&b.addInstallArtifact(runner, .{}).step);
    const probe_timings = b.option([]const u8, "probe-timings", "Native probe timings TSV (default: zig-out/native-probes.tsv)");
    const probe_list = b.option(bool, "probe-list", "List native probes without installing kova or running them") orelse false;
    const probe_tier = b.option(enum { fast, full }, "probe-tier", "Native probes to run: fast leaves out those marked `# tier: full` and the epoll rows `# fast:` doesn't name (default: full)") orelse .full;
    const probes_step = b.step("native-probes", "Run the x86-64 Linux native backend regression probes");
    // The probes' programs and expectations are x86-64's.
    const x86_probes = b.graph.host.result.cpu.arch == .x86_64 and target.result.cpu.arch == .x86_64;
    const hosted_probes = x86_probes and precompiled.supported(b.graph.host.result) and precompiled.supported(target.result);
    if (x86_probes and precompiled.Static.supported(b.graph.host.result) and precompiled.Static.supported(target.result)) {
        // The hosted DSOs and static link inputs must sit next to the installed kova.
        const launch =
            \\if ! command -v python3 >/dev/null; then
            \\    echo 'native-probes: skipped (missing python3)'
            \\    exit 0
            \\fi
            \\exec python3 "$@"
        ;
        const probes = b.addSystemCommand(&.{ "/bin/sh", "-c", launch, "native-probes" });
        probes.setCwd(b.path("."));
        probes.addFileArg(b.path("tests/probes/run.py"));
        if (probe_list) {
            probes.addArg("--list");
        } else {
            probes.addFileArg2(b.graph.path(.install_bin, "kova"), .{ .make_absolute = true });
            probes.addFileArg2(.zig_exe, .{ .make_absolute = true });
            probes.step.dependOn(b.getInstallStep());
            // The epoll case smoke tests find the runner beside their kova.
            if (hosted_probes) {
                probes.step.dependOn(install_threads);
                var prefixes = std.mem.splitScalar(u8, filter orelse "epoll", ',');
                while (prefixes.next()) |prefix| {
                    if (std.mem.startsWith(u8, "epoll", prefix) or std.mem.startsWith(u8, prefix, "epoll-")) {
                        probes.step.dependOn(install_runner);
                        break;
                    }
                }
            }
        }
        if (!hosted_probes) probes.addArg("--static-only");
        if (filter) |f| probes.addArg(b.fmt("--filter={s}", .{f}));
        probes.addArg(b.fmt("--tier={t}", .{probe_tier}));
        if (jobs) |j| probes.addArg(b.fmt("--jobs={d}", .{j}));
        if (probe_timings) |path| probes.addArg(b.fmt("--timings={s}", .{path}));
        probes.has_side_effects = true;
        probes_step.dependOn(&probes.step);
    } else {
        const note = "native-probes: skipped (requires an x86-64 Linux glibc or musl host and target)";
        const skip = b.addSystemCommand(if (b.graph.host.result.os.tag == .windows)
            &.{ "cmd.exe", "/d", "/c", "echo", note }
        else
            &.{ "echo", note });
        skip.has_side_effects = true;
        probes_step.dependOn(&skip.step);
    }

    const run_cases = b.addRunArtifact(runner);
    run_cases.step.dependOn(b.getInstallStep());
    run_cases.addFileArg2(b.graph.path(.install_bin, "kova"), .{ .make_absolute = true });
    run_cases.addDirectoryArg(b.path("tests/cases"));
    if (update) run_cases.addArg("--update");
    if (filter) |f| run_cases.addArg(b.fmt("--filter={s}", .{f}));
    if (jobs) |j| run_cases.addArg(b.fmt("--jobs={d}", .{j}));
    if (check_only) run_cases.addArg("--mode=check");
    run_cases.has_side_effects = true;
    const cases_step = b.step("cases", "Run every case against its expected.txt");
    cases_step.dependOn(&run_cases.step);

    // The outside suites of `std::crypto`, `std::x509` and `std::tls`, opt-in: each a script
    // of `tools/tls_suites/` that fetches its pinned data once into `$XDG_CACHE_HOME/kova/suites/`
    // and compares what `kova`'s `std` makes of it with `<suite>.expected`.
    const suite = b.option([]const u8, "suite", "Run only this one of the TLS suites: wycheproof, x509, limbo, openssl, bogo, fuzz; or live, never run by default");
    const fuzz_minutes = b.option(u32, "fuzz-minutes", "The fuzz suite's run, in minutes a target (default: 12 s a target)");
    const suites_step = b.step("tls-suites", "Run the outside suites of std::crypto, std::x509 and std::tls (needs python3, go, openssl, curl; the network once)");
    // `live` reaches sites on the internet, so it runs only when named.
    const suites = [_]struct { name: []const u8, script: []const u8, named_only: bool = false }{
        .{ .name = "wycheproof", .script = "wycheproof.sh" },
        .{ .name = "x509", .script = "x509_diff.sh" },
        .{ .name = "limbo", .script = "limbo.sh" },
        .{ .name = "openssl", .script = "openssl.sh" },
        .{ .name = "bogo", .script = "bogo.sh" },
        .{ .name = "fuzz", .script = "fuzz.sh" },
        .{ .name = "live", .script = "live.sh", .named_only = true },
    };
    var known = false;
    for (suites) |s| if (if (suite) |named| std.mem.eql(u8, named, s.name) else !s.named_only) {
        known = true;
        const run_suite = b.addSystemCommand(&.{"bash"});
        run_suite.addFileArg(b.path(b.fmt("tools/tls_suites/{s}", .{s.script})));
        run_suite.addArtifactArg(kova);
        // `-Dupdate=true` rewrites a generated `<suite>.expected`, wycheproof's or bogo's; x509's and
        // limbo's are written by hand.
        if (update and (std.mem.eql(u8, s.name, "wycheproof") or std.mem.eql(u8, s.name, "bogo"))) run_suite.addArg("--update");
        if (fuzz_minutes) |m| if (std.mem.eql(u8, s.name, "fuzz")) run_suite.addArg(b.fmt("--minutes={d}", .{m}));
        run_suite.has_side_effects = true;
        suites_step.dependOn(&run_suite.step);
    };
    if (!known) suites_step.dependOn(&b.addFail(b.fmt("-Dsuite={s} names no TLS suite: wycheproof, x509, limbo, openssl, bogo, fuzz, live", .{suite.?})).step);
}

fn installPilot(b: *std.Build, target: std.Build.ResolvedTarget, reader: std.Build.LazyPath, kstash: ?std.Build.LazyPath) void {
    const step = b.step("install-pilot", "Check the staged install of a compiler-shaped program (Linux with GCC)");
    const out = b.option([]const u8, "install-pilot-out", "Fresh directory for the install pilot's receipts and installs");
    const seed = b.option([]const u8, "install-pilot-seed", "Existing Kova install prefix (default: zig-out)") orelse "zig-out";
    if (out == null or kstash == null or !target.query.isNative() or target.result.os.tag != .linux) {
        step.dependOn(&b.addFail("install-pilot needs native Linux, libkstash.a, and -Dinstall-pilot-out").step);
        return;
    }
    const run = b.addSystemCommand(&.{ "python3", "-B" });
    run.addFileArg(b.path("bench/install_pilot.py"));
    run.addArgs(&.{ out.?, seed });
    run.addFileArg(reader);
    run.addFileArg(b.path(cread_header));
    run.addFileArg(kstash.?);
    run.addFileArg(kstash.?.dirname().path(b, "kstash.h"));
    run.addFileArg(.zig_exe);
    // This is a convergence check, not an artifact cache. The seed is an existing
    // install, not the output of this step (or an implicit reinstall).
    run.has_side_effects = true;
    step.dependOn(&run.step);
}

/// `kova-runtime/commit`, which `kova version` prints (`src/main.zig`, `sourceCommit`): the
/// commit being built and, on a second line, `modified` when tracked files differ from it;
/// empty where the build root isn't the top of a Git checkout. A file beside the compiler
/// rather than a build option, so that a commit, which changes no source, doesn't rebuild `kova`.
/// Read once `kova` has compiled: a failed compile, which leaves the last `kova` installed, then
/// leaves its commit too.
fn installCommit(b: *std.Build, kova: *std.Build.Step.Compile) void {
    if (b.graph.host.result.os.tag == .windows) return;
    const git = b.addSystemCommand(&.{
        "sh", "-c",
        \\top=$(git rev-parse --show-prefix 2>/dev/null) && [ -z "$top" ] || exit 0
        \\git rev-parse HEAD 2>/dev/null && { git diff --quiet HEAD -- 2>/dev/null || echo modified; } || true
        ,
    });
    git.setName("read the commit");
    git.setCwd(b.path("."));
    git.has_side_effects = true;
    git.step.dependOn(&kova.step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(git.captureStdOut(.{}), "kova-runtime/commit").step);
}

/// The paths of `std`'s source files under `lib/std`, as `list.kova` and `http/body.kova`, sorted:
/// `src/driver/std_units.zig` embeds each, so a file added to `std` needs no edit here or there. Then, apart,
/// those of `std`'s C, its `kova.toml` and each `.c`, `.h` and `.S` (Vale's assembly), which `std_c.zig` embeds.
/// `zig build` reuses a cached configure unless an input it was told of changed: each directory
/// walked is one (`dependOnDirectoryContents` isn't recursive), so a file added, removed or
/// renamed under `lib/std` redoes the configure. A file's text is an input of `kova`'s compile
/// through `@embedFile`, not of this list.
fn stdFiles(b: *std.Build) ![2][]const []const u8 {
    const io = b.graph.io;
    var dir = try b.root.openDir(io, "lib/std", .{ .iterate = true });
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path("lib/std"));
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    var lists: [2]std.ArrayList([]const u8) = .{ .empty, .empty };
    while (try walker.next(io)) |e| switch (e.kind) {
        .directory => b.dependOnDirectoryContents(b.path(b.fmt("lib/std/{s}", .{e.path}))),
        .file => {
            // `.inc`: mlkem-native's table, which a source includes.
            const c = std.mem.endsWith(u8, e.path, ".c") or std.mem.endsWith(u8, e.path, ".h") or std.mem.endsWith(u8, e.path, ".S") or std.mem.endsWith(u8, e.path, ".inc") or std.mem.eql(u8, e.path, "kova.toml");
            if (c or std.mem.endsWith(u8, e.path, ".kova")) try lists[@intFromBool(c)].append(b.allocator, b.dupe(e.path));
        },
        else => {},
    };
    for (&lists) |*l| std.mem.sort([]const u8, l.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    return .{ lists[0].items, lists[1].items };
}

/// Discovers `docs/*.md` and exposes them via a generated Zig module using `@embedFile`.
/// Because `docs/` sits outside `src/`, copying them into a `WriteFile` step keeps
/// `@embedFile` within the generated module's root while tracking every file's content hash.
fn docTopicsModule(b: *std.Build) !*std.Build.Module {
    const io = b.graph.io;
    var dir = try b.root.openDir(io, "docs", .{ .iterate = true });
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path("docs"));
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".md")) {
            try names.append(b.allocator, b.dupe(e.name));
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);

    const wf = b.addWriteFiles();
    var src: std.Io.Writer.Allocating = .init(b.allocator);
    try src.writer.writeAll(
        \\pub const RawDoc = struct {
        \\    file: []const u8,
        \\    text: []const u8,
        \\};
        \\pub const files: []const RawDoc = &.{
        \\
    );
    for (names.items) |name| {
        const sub = b.fmt("docs/{s}", .{name});
        _ = wf.addCopyFile(b.path(b.fmt("docs/{s}", .{name})), sub);
        try src.writer.print("    .{{ .file = \"{f}\", .text = @embedFile(\"{f}\") }},\n", .{
            std.zig.fmtString(name), std.zig.fmtString(sub),
        });
    }
    try src.writer.writeAll("};\n");
    const root_file = wf.add("topics_data.zig", src.written());
    return b.createModule(.{ .root_source_file = root_file });
}

fn installStdFile(b: *std.Build, run: *std.Build.Step.Run, name: []const u8) void {
    const output = run.addOutputFileArg(name);
    b.getInstallStep().dependOn(&b.addInstallBinFile(output, b.fmt("kova-runtime/{s}", .{name})).step);
}

// Content identity, not the checkout path, Git HEAD, or a manually bumped version.
// The configure cache stat-validates these inputs; no hashing of the running binary.
fn compilerIdentity(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, verify_lowered: bool, kstash: ?std.Build.LazyPath) ![32]u8 {
    const io = b.graph.io;
    var key = @import("src/store.zig").KeyBuilder.init(@splat(0), "compiler build", "1");
    const query = std.Target.Query.fromTarget(&target.result);
    key.add(@import("builtin").zig_version_string);
    key.add(@tagName(optimize));
    key.add(if (verify_lowered) "verify-lowered" else "");
    key.add(try query.zigTriple(b.allocator));
    key.add(try query.serializeCpuAlloc(b.allocator));
    key.add(@tagName(target.result.ofmt));
    key.add(target.result.dynamic_linker.get() orelse "");
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(b.allocator, &.{ "build.zig", "build.zig.zon" });
    for ([_][]const u8{ "src", "lib", "vendor/aro" }) |root| {
        const dir = try b.root.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walk = try dir.walk(b.allocator);
        defer walk.deinit();
        b.dependOnDirectoryContents(b.path(root));
        while (try walk.next(io)) |e| {
            const path = b.fmt("{s}/{s}", .{ root, e.path });
            switch (e.kind) {
                .directory => b.dependOnDirectoryContents(b.path(path)),
                .file => try paths.append(b.allocator, path),
                else => {},
            }
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    const dir = try b.root.openDir(io, ".", .{});
    defer dir.close(io);
    // Hash only the selected store, not the checkout or override path.
    if (kstash) |archive| {
        for ([_]std.Build.LazyPath{ archive, archive.dirname().path(b, "kstash.h") }) |input| {
            b.dependOnFileContents(input);
            const bytes = switch (input) {
                .src_path => |p| try dir.readFileAlloc(io, p.sub_path, b.allocator, .unlimited),
                .cwd_relative => |p| try std.Io.Dir.cwd().readFileAlloc(io, p, b.allocator, .unlimited),
                else => unreachable,
            };
            defer b.allocator.free(bytes);
            key.add(bytes);
        }
    }
    for (paths.items) |path| {
        b.dependOnFileContents(b.path(path));
        const bytes = try dir.readFileAlloc(io, path, b.allocator, .unlimited);
        defer b.allocator.free(bytes);
        key.add(path);
        key.add(bytes);
    }
    return key.finish();
}

/// Bundle hosted PIC objects and separate static link inputs for pure executables.
/// The hosted dev DSO also supplies the test runtime path. Every install that writes
/// executables carries the inputs of each OS it writes for (`precompiled.writes`):
/// a Linux `kova` macOS's archives, a macOS one Linux's static bundles.
fn precompileSupport(b: *std.Build, requested: std.Build.ResolvedTarget, modules: []const []const u8, options: *std.Build.Step.Options, compiler: [32]u8) !void {
    const precompiled = @import("src/precompiled.zig");
    const bundles = b.step("static-inputs", "Install the static link inputs");
    b.getInstallStep().dependOn(bundles);
    const host = requested.result;
    if (host.os.tag == .macos and host.cpu.arch == .aarch64) {
        try darwinSupport(b, modules, options, bundles);
    } else if (precompiled.writes(host, .macos)) {
        const std_dir = try b.root.openDir(b.graph.io, "lib/std", .{});
        defer std_dir.close(b.graph.io);
        try darwinArchives(b, try stdSupportSources(b, std_dir, modules), false, bundles);
    }
    if (precompiled.supported(host)) {
        const target = gnuTarget(b, requested.result.cpu.arch);
        const std_dir = try b.root.openDir(b.graph.io, "lib/std", .{});
        defer std_dir.close(b.graph.io);
        const groups = try stdSupportSources(b, std_dir, modules);
        const generated = b.addWriteFiles();
        for (std.enums.values(precompiled.Runtime)) |mode| {
            for (std.enums.values(precompiled.IoBackend)) |backend| {
                for ([_]bool{ false, true }) |checked_heap| {
                    const lib = try gnuSharedRuntime(b, target, mode, backend, checked_heap);
                    b.getInstallStep().dependOn(&b.addInstallBinFile(lib.getEmittedBin(), try mode.path(b.allocator, "", backend, .linux, checked_heap)).step);
                    if (mode == .dev and backend == .auto and !checked_heap) options.addOptionPath("native_test_runtime", lib.getEmittedBin());
                }
            }
        }
        for (modules, groups) |name, group| {
            const lib = try stdShared(b, target, name, group, generated);
            b.getInstallStep().dependOn(&b.addInstallBinFile(lib.getEmittedBin(), try precompiled.stdPath(b.allocator, "", name, .linux)).step);
        }
        const arch: precompiled.Arch = if (host.cpu.arch == .x86_64) .x86_64 else .arm64;
        for (std.enums.values(precompiled.Runtime)) |mode| for (std.enums.values(precompiled.IoBackend)) |backend| for (std.enums.values(precompiled.Variant)) |variant| {
            if (variant == .library and backend != .threads) continue;
            const obj = try gnuRuntime(b, target, mode, backend, variant);
            b.getInstallStep().dependOn(&b.addInstallBinFile(obj.getEmittedBin(), precompiled.gnu.runtime(arch, mode, backend, variant)).step);
        };
    }
    if (!precompiled.writes(host, .linux)) return;
    linuxBundles(b, bundles);

    const tool = b.addExecutable(.{ .name = "runtime-index", .root_module = b.createModule(.{
        .root_source_file = b.path("src/runtime_index_gen.zig"),
        .target = b.graph.host,
        .strip = true,
    }) });
    const Machine = @import("src/native/machine.zig").Machine;
    for ([_]Machine{ .x86_64_linux_musl, .arm64_linux_musl, .arm64_macos_system }) |machine| {
        const mac = machine.target.os == .macos;
        for (std.enums.values(precompiled.Runtime)) |mode| for (std.enums.values(precompiled.IoBackend)) |backend| {
            if (mac and backend != .threads) continue;
            const run = b.addRunArtifact(tool);
            run.step.dependOn(bundles);
            run.addDirectoryArg(b.graph.path(.install_bin, ""));
            run.addArgs(&.{ machine.target.name(), @tagName(mode), @tagName(backend), b.fmt("{x}", .{&compiler}) });
            const files = @import("src/native/static_link.zig").inputs(machine, mode, backend, false);
            for (files.slice()) |path| run.addFileInput(b.graph.path(.install_bin, path));
            const path = try precompiled.runtimeIndex(b.allocator, machine.target, mode, backend);
            const output = run.addOutputFileArg(std.fs.path.basename(path));
            b.getInstallStep().dependOn(&b.addInstallBinFile(output, path).step);
        };
    }
}

/// The static musl bundle of each Linux architecture, `kova-runtime/<arch>-linux-musl/`, and
/// the C headers each links for, which Zig builds and carries on any host.
fn linuxBundles(b: *std.Build, bundles: *std.Build.Step) void {
    const precompiled = @import("src/precompiled.zig");
    // Zig's global cache already holds the toolchain builds, not the application
    // archives. Give only the static bundle a shared local cache and stable
    // source paths. The inner build validates inputs even on a warm outer build.
    const worker = b.addRunFile(.zig_exe);
    worker.step.name = "build pinned static runtime";
    worker.rename_step_with_output_arg = false;
    worker.has_side_effects = true;
    worker.addArg("build");
    worker.addDirectoryArg2(.zig_lib, .{ .prefix = "--zig-lib=", .make_absolute = true });
    worker.addArgs(&.{ "-j2", "--build-file" });
    worker.addFileArg2(b.path("build_runtime.zig"), .{ .make_absolute = true });
    worker.addArg("--cache-dir");
    worker.addDirectoryArg2(b.graph.path(.global_cache, "kova-static-runtime"), .{ .make_absolute = true });
    worker.addDirectoryArg2(.zig_lib, .{ .prefix = "-Dzig-lib-path=", .make_absolute = true });
    worker.addArg("--prefix");
    const out = worker.addOutputDirectoryArg2("static-runtime", .{ .make_absolute = true });
    const bin = out.path(b, "bin");
    const seal = if (b.graph.host.result.os.tag == .linux) blk: {
        const tool = b.addExecutable(.{ .name = "seal-static-runtime", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/seal_static_runtime.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }) });
        const run = b.addRunArtifact(tool);
        run.has_side_effects = true;
        bundles.dependOn(&run.step);
        break :blk run;
    } else null;
    for (std.enums.values(precompiled.Arch)) |arch| for (std.enums.values(precompiled.Static)) |input| {
        const path = input.installed(arch);
        // Zig's InstallFile uses Dir.updateFile: copy to a new inode and rename,
        // never update the bytes of an existing installed file.
        const install = b.addInstallBinFile(bin.path(b, path), path);
        bundles.dependOn(&install.step);
        if (seal) |run| switch (input) {
            .musl_copyright, .zig_license, .heap_license => {},
            else => {
                run.step.dependOn(&install.step);
                run.addFileArg2(b.graph.path(.install_bin, path), .{ .make_absolute = true });
            },
        };
    };
    // The C headers of each Linux a bundle links for, musl's and Linux's own, as Zig carries
    // them: `c.h` is read and C compiled with them for that Linux when it isn't the host.
    const zig_lib: std.Build.LazyPath = .zig_lib;
    var installed: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (std.enums.values(precompiled.Arch)) |arch| for (precompiled.linuxIncludes(arch)) |path| {
        if ((installed.getOrPut(b.allocator, path) catch @panic("OOM")).found_existing) continue;
        b.getInstallStep().dependOn(&b.addInstallDirectory(.{
            .source_dir = zig_lib.path(b, b.fmt("libc/include/{s}", .{std.fs.path.basename(path)})),
            .install_dir = .bin,
            .install_subdir = path,
        }).step);
    };
}

/// The runtime a system link for the host's Linux takes in `mode`, on `backend`, for `variant`
/// (`precompiled.gnu`): one relocatable object with the runtime and its private heap.
/// The checking heap keeps its original backing; a library's frames are never traced.
fn gnuRuntime(b: *std.Build, target: std.Build.ResolvedTarget, mode: @import("src/precompiled.zig").Runtime, backend: @import("src/precompiled.zig").IoBackend, variant: @import("src/precompiled.zig").Variant) !*std.Build.Step.Compile {
    const m = supportModule(b, target);
    try addRuntimeC(b, m, mode, mode == .dev and variant != .library, .checkout(b, "runtime"), backend, false);
    if (variant != .checked_heap) addPrivateHeap(b, m);
    switch (variant) {
        .program => {},
        .checked_heap => m.addCMacro("KOVA_LINK_CHECKED_HEAP", "1"),
        .library => m.addCMacro("KOVA_LIBRARY", "1"),
    }
    return b.addObject(.{ .name = b.fmt("{s}{s}", .{ mode.name(backend), variant.suffix() }), .root_module = m });
}

/// What the hosted shared objects are built for: the machine's baseline CPU and the oldest
/// glibc they support.
fn gnuTarget(b: *std.Build, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .linux,
        .abi = .gnu,
        .cpu_model = .baseline,
        .glibc_version = .{ .major = 2, .minor = 34, .patch = 0 },
    });
}

fn muslTarget(b: *std.Build, arch: @import("src/precompiled.zig").Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = zigArch(arch),
        .os_tag = .linux,
        .abi = .musl,
        .cpu_model = .baseline,
    });
}

/// Entry point of the separately cached static runtime build.
pub fn buildStaticRuntime(b: *std.Build) !void {
    const zig_version = @import("builtin").zig_version_string;
    if (!std.mem.eql(u8, zig_version, "0.17.1")) {
        b.getInstallStep().dependOn(&b.addFail(b.fmt(
            "the static runtime bundle is pinned to Zig 0.17.1 (found {s}); revalidate the debug rewrite before changing the pin",
            .{zig_version},
        )).step);
        return;
    }
    const precompiled = @import("src/precompiled.zig");
    const zig_lib_path = b.option([]const u8, "zig-lib-path", "Path to the pinned Zig lib directory") orelse
        return error.MissingZigLibPath;
    const musl_sources = try muslSources(b, zig_lib_path);

    const lists = try stdFiles(b);
    var modules: std.ArrayList([]const u8) = .empty;
    for (lists[1]) |name| if (std.mem.eql(u8, std.fs.path.basename(name), "c.h"))
        try modules.append(b.allocator, std.fs.path.dirname(name).?);
    const io = b.graph.io;
    const std_dir = try b.root.openDir(io, "lib/std", .{});
    defer std_dir.close(io);
    const groups = try stdSupportSources(b, std_dir, modules.items);

    // WriteFile embeds hash destination names and bytes, not checkout paths.
    // Keep the two snapshots separate so changing runtime C cannot rebuild std C.
    const runtime_dir = try b.root.openDir(io, "lib/runtime", .{ .iterate = true });
    defer runtime_dir.close(io);
    b.dependOnDirectoryContents(b.path("lib/runtime"));
    var walk = try runtime_dir.walk(b.allocator);
    defer walk.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    while (try walk.next(io)) |entry| switch (entry.kind) {
        .directory => b.dependOnDirectoryContents(b.path(b.fmt("lib/runtime/{s}", .{entry.path}))),
        .file => try names.append(b.allocator, b.dupe(entry.path)),
        else => {},
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, z: []const u8) bool {
            return std.mem.order(u8, a, z) == .lt;
        }
    }.less);
    const runtime: CTree = try .snapshot(b, runtime_dir, "runtime", names.items);
    const std_c: CTree = try .snapshot(b, std_dir, "std", lists[1]);

    // build-lib names each member by its object's path in the cache: the tool keeps the
    // basename alone, so no archive holds the builder's directories.
    const rename = staticArchiveTool(b);
    const install = b.getInstallStep();
    for (std.enums.values(precompiled.Arch)) |arch| {
        const target = muslTarget(b, arch);
        bundleMusl(b, arch, musl_sources);
        install.dependOn(&b.addInstallBinFile(heapArchive(b, target), precompiled.Static.heap.installed(arch)).step);
        install.dependOn(&b.addInstallBinFile(b.path("vendor/mimalloc/LICENSE"), precompiled.Static.heap_license.installed(arch)).step);
        for (std.enums.values(precompiled.Runtime)) |mode| {
            for (std.enums.values(precompiled.IoBackend)) |backend| {
                const lib = try muslRuntime(b, target, mode, backend, runtime);
                install.dependOn(&b.addInstallBinFile(renamed(b, rename, lib), mode.staticInput(backend).installed(arch)).step);
            }
        }
        install.dependOn(&b.addInstallBinFile(renamed(b, rename, stdArchive(b, target, groups, std_c)), precompiled.Static.std_c.installed(arch)).step);
    }
}

fn staticArchiveTool(b: *std.Build) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "static-archive", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/static_archive.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    }) });
}

/// `lib`'s archive with its members renamed by `tool` (`tools/static_archive.zig`).
fn renamed(b: *std.Build, tool: *std.Build.Step.Compile, lib: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addFileArg(lib.getEmittedBin());
    return run.addOutputFileArg(b.fmt("lib{s}.a", .{lib.name}));
}

fn zigArch(arch: @import("src/precompiled.zig").Arch) std.Target.Cpu.Arch {
    return switch (arch) {
        .x86_64 => .x86_64,
        .arm64 => .aarch64,
    };
}

/// A pure Linux executable's runtime archive, linked with the bundled heap.
fn muslRuntime(b: *std.Build, target: std.Build.ResolvedTarget, mode: @import("src/precompiled.zig").Runtime, backend: @import("src/precompiled.zig").IoBackend, root: CTree) !*std.Build.Step.Compile {
    const m = muslModule(b, target);
    try addRuntimeC(b, m, mode, mode == .dev, root, backend, true);
    return b.addLibrary(.{ .name = mode.name(backend), .root_module = m, .linkage = .static });
}

/// The in-memory runtime beside glibc. The checking heap keeps its libc backing.
fn gnuSharedRuntime(b: *std.Build, target: std.Build.ResolvedTarget, mode: @import("src/precompiled.zig").Runtime, backend: @import("src/precompiled.zig").IoBackend, checked_heap: bool) !*std.Build.Step.Compile {
    const m = supportModule(b, target);
    try addRuntimeC(b, m, mode, mode == .dev, .checkout(b, "runtime"), backend, false);
    if (!checked_heap) addPrivateHeap(b, m);
    // Generated code binds libm's rounding functions and fma through this object, even
    // where the runtime itself uses none and the linker would otherwise drop libm.
    m.linkSystemLibrary("m", .{ .use_pkg_config = .no, .needed = true });
    return b.addLibrary(.{ .name = mode.name(backend), .root_module = m, .linkage = .dynamic });
}

/// One `std` module's C as a shared object, which exports its `c.h`'s functions alone.
fn stdShared(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, group: StdSupportSources, generated: *std.Build.Step.WriteFile) !*std.Build.Step.Compile {
    const id = try std.mem.replaceOwned(u8, b.allocator, name, "/", "_");
    const m = supportModule(b, target);
    const lib = b.addLibrary(.{ .name = b.fmt("kova-std-{s}", .{id}), .root_module = m, .linkage = .dynamic });
    group.add(b, m, if (target.result.os.tag == .macos) .macos(b, "std") else .checkout(b, "std"));
    // `c.h`'s functions are the only C with default visibility (the names header);
    // the version script also keeps the assembly's globals in. Mach-O takes no version
    // script, and the module has no assembly there.
    if (target.result.os.tag != .macos)
        lib.setVersionScript(generated.add(b.fmt("{s}.map", .{id}), b.fmt("{{ global: kova_{s}_*; local: *; }};\n", .{id})));
    return lib;
}

/// Every `std` module's C as one archive, as the static bundle links it.
fn stdArchive(b: *std.Build, target: std.Build.ResolvedTarget, groups: []const StdSupportSources, root: CTree) *std.Build.Step.Compile {
    const m = if (target.result.os.tag == .macos) supportModule(b, target) else muslModule(b, target);
    for (groups) |group| group.add(b, m, root);
    return b.addLibrary(.{ .name = "kova-std", .root_module = m, .linkage = .static });
}

/// The support C built for other targets from any host, apart from `install`: `zig build
/// cross-c` writes under `zig-out/cross/<triple>/`
/// - for `aarch64-linux-gnu`, the hosted shared objects (an arm64 `kova` installs its own): the
///   runtimes and a `std` module each. The static bundle for `aarch64-linux-musl` is installed
///   beside x86-64's (`buildStaticRuntime`);
/// - for `aarch64-macos` (`macosTarget`), the thread backend's runtimes, dev and
///   release, each as an archive and a dynamic library, with the bundled heap of its own
///   (`addPrivateHeap`), and `std`'s C as one archive and a dynamic library per module. Each
///   exports `kova_` names alone, by visibility at compile time.
fn crossSupport(b: *std.Build, modules: []const []const u8) !void {
    const precompiled = @import("src/precompiled.zig");
    const step = b.step("cross-c", "Cross-build the runtime and std C for arm64 Linux and arm64 macOS");
    const std_dir = try b.root.openDir(b.graph.io, "lib/std", .{});
    defer std_dir.close(b.graph.io);
    const groups = try stdSupportSources(b, std_dir, modules);
    const generated = b.addWriteFiles();
    const linux = gnuTarget(b, .aarch64);
    const dir = "cross/aarch64-linux-gnu";
    for (std.enums.values(precompiled.Runtime)) |mode| {
        for (std.enums.values(precompiled.IoBackend)) |backend| {
            const lib = try gnuSharedRuntime(b, linux, mode, backend, false);
            step.dependOn(&b.addInstallFile(lib.getEmittedBin(), b.fmt("{s}/lib{s}.so", .{ dir, mode.name(backend) })).step);
        }
    }
    for (modules, groups) |name, group| {
        const lib = try stdShared(b, linux, name, group, generated);
        step.dependOn(&b.addInstallFile(lib.getEmittedBin(), b.fmt("{s}/std/{s}.so", .{ dir, name })).step);
    }

    const macos = macosTarget(b);
    const mac_dir = "cross/aarch64-macos";
    for (std.enums.values(precompiled.Runtime)) |mode| {
        for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
            const lib = try darwinRuntime(b, mode, linkage, .program);
            const ext = if (linkage == .static) "a" else "dylib";
            step.dependOn(&b.addInstallFile(lib.getEmittedBin(), b.fmt("{s}/lib{s}.{s}", .{ mac_dir, mode.name(.threads), ext })).step);
        }
    }
    for (modules, groups) |name, group| {
        const lib = try stdShared(b, macos, name, group, generated);
        step.dependOn(&b.addInstallFile(lib.getEmittedBin(), b.fmt("{s}/std/{s}.dylib", .{ mac_dir, name })).step);
    }
    step.dependOn(&b.addInstallFile(stdArchive(b, macos, groups, .macos(b, "std")).getEmittedBin(), b.fmt("{s}/libkova-std.a", .{mac_dir})).step);
}

/// The thread backend's runtime in `mode` for macOS, with the bundled heap of its own
/// (`addPrivateHeap`): a program's; with the checking heap over it on from its first
/// allocation (`KOVA_LINK_CHECKED_HEAP`); or a C library's, with no start-up and no traced
/// frames (`KOVA_LIBRARY`); each as Linux's system link takes it (`gnuRuntime`).
fn darwinRuntime(b: *std.Build, mode: @import("src/precompiled.zig").Runtime, linkage: std.builtin.LinkMode, variant: @import("src/precompiled.zig").Variant) !*std.Build.Step.Compile {
    const m = supportModule(b, macosTarget(b));
    // A library's frames are never traced, in development too, as on Linux (`gnuRuntime`).
    try addRuntimeC(b, m, mode, mode == .dev and variant != .library, .macos(b, "runtime"), .threads, false);
    addPrivateHeap(b, m);
    switch (variant) {
        .program => {},
        .checked_heap => m.addCMacro("KOVA_LINK_CHECKED_HEAP", "1"),
        .library => m.addCMacro("KOVA_LIBRARY", "1"),
    }
    return b.addLibrary(.{ .name = b.fmt("{s}{s}", .{ mode.name(.threads), variant.suffix() }), .root_module = m, .linkage = linkage });
}

/// What a `kova` for macOS installs: the archives Apple's linker links into a program beside
/// `libSystem`, the runtime of each mode, plain and with the checking heap, and `std`'s C
/// (`precompiled.darwin`); and the dynamic libraries an image loaded in memory binds, the
/// runtime of each mode and a `std` module each, which export `kova_` names alone, by
/// visibility at compile time.
fn darwinSupport(b: *std.Build, modules: []const []const u8, options: *std.Build.Step.Options, bundles: *std.Build.Step) !void {
    const precompiled = @import("src/precompiled.zig");
    const std_dir = try b.root.openDir(b.graph.io, "lib/std", .{});
    defer std_dir.close(b.graph.io);
    const groups = try stdSupportSources(b, std_dir, modules);
    const install = b.getInstallStep();
    for (std.enums.values(precompiled.Runtime)) |mode| {
        const lib = try darwinRuntime(b, mode, .dynamic, .program);
        install.dependOn(&b.addInstallBinFile(lib.getEmittedBin(), try mode.path(b.allocator, "", .threads, .macos, false)).step);
        if (mode == .dev) options.addOptionPath("native_test_runtime", lib.getEmittedBin());
    }
    const generated = b.addWriteFiles();
    for (modules, groups) |name, group| {
        const lib = try stdShared(b, macosTarget(b), name, group, generated);
        install.dependOn(&b.addInstallBinFile(lib.getEmittedBin(), try precompiled.stdPath(b.allocator, "", name, .macos)).step);
    }
    try darwinArchives(b, groups, true, bundles);
}

/// The archives a program for macOS links, which every install carries (`precompiled.darwin`):
/// the runtime of each mode and `std`'s C, which Kova's linker writes a pure program with on any
/// host; and with `on_mac`, each runtime with the checking heap on from its first allocation,
/// which Apple's linker links into a program with C under the checking heap, and each built
/// for a C library, which a library joins.
fn darwinArchives(b: *std.Build, groups: []const StdSupportSources, on_mac: bool, install: *std.Build.Step) !void {
    const precompiled = @import("src/precompiled.zig");
    for (std.enums.values(precompiled.Runtime)) |mode| for (std.enums.values(precompiled.Variant)) |variant| {
        if (variant != .program and !on_mac) continue;
        const lib = try darwinRuntime(b, mode, .static, variant);
        install.dependOn(&b.addInstallBinFile(lib.getEmittedBin(), precompiled.darwin.runtime(mode, variant)).step);
    };
    install.dependOn(&b.addInstallBinFile(stdArchive(b, macosTarget(b), groups, .macos(b, "std")).getEmittedBin(), precompiled.darwin.std_c).step);
}

/// The runtime's own heap (`lib/runtime/os/posix/heap.h`): mimalloc compiled hidden, with
/// `kova_names.h` renaming its symbols into `kova__*`. It does not override the C allocator.
fn addPrivateHeap(b: *std.Build, m: *std.Build.Module) void {
    const root = b.path("vendor/mimalloc");
    const target = m.resolved_target.?.result;
    // Its thread-locals keep the C compiler's dynamic model for position-independent code, as
    // the runtime's do: a C library's shared object stays loadable by `dlopen`, and an
    // executable's link relaxes them to its own. Not x86-64's TLS descriptors
    // (`-mtls-dialect=gnu2`), whose access to a library's own thread-locals names the
    // linker-defined `_TLS_MODULE_BASE_`, which Zig's linker doesn't define, so a host linking
    // the `.a` with it fails.
    const platform: []const []const u8 = switch (target.os.tag) {
        .macos => &.{"-Werror=unguarded-availability"},
        .linux => &.{"-DMI_KOVA_LOCAL_THP=1"},
        else => unreachable,
    };
    if (target.os.tag == .linux) m.addCMacro("KOVA_LINK_PRIVATE_HEAP", "1");
    m.addIncludePath(root.path(b, "include"));
    m.addCSourceFile(.{
        .file = root.path(b, "src/static.c"),
        .flags = std.mem.concat(b.allocator, []const u8, &.{ &.{
            "-include",                   b.root.joinString(b.allocator, "vendor/mimalloc/kova_names.h") catch @panic("OOM"),
            "-O2",                        "-fvisibility=hidden",
            "-ffunction-sections",        "-fdata-sections",
            "-DNDEBUG",                   "-Wno-builtin-macro-redefined",
            "-D__DATE__=\"Jan  1 1970\"", "-D__TIME__=\"00:00:00\"",
        }, platform }) catch @panic("OOM"),
    });
}

/// arm64 macOS from the oldest Kova supports (`target.macos_min`).
fn macosTarget(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
        .os_version_min = .{ .semver = @import("src/target.zig").macos_min_version },
    });
}

/// One static replacement for the complete libc allocation family. Build the
/// patched amalgamation (vendor/mimalloc/README.kova.md) with its default purge
/// and transparent huge-page policy. Hosted C continues to use its own allocator.
fn heapArchive(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const Static = @import("src/precompiled.zig").Static;
    const root = b.path("vendor/mimalloc");
    const m = muslModule(b, target);
    m.addCMacro("MI_KOVA_LAZY_INIT", "1");
    m.addIncludePath(root.path(b, "include"));
    m.addCSourceFile(.{
        .file = root.path(b, "src/static.c"),
        .flags = &.{
            "-O2",                  "-fno-pie", "-ftls-model=local-exec",       "-ffunction-sections",        "-fdata-sections",
            "-DMI_MALLOC_OVERRIDE", "-DNDEBUG",
            // The verbose version banner is part of the resulting ELF bytes.
            "-Wno-builtin-macro-redefined", "-D__DATE__=\"Jan  1 1970\"", "-D__TIME__=\"00:00:00\"",
        },
    });
    const obj = b.addObject(.{ .name = "kova-heap", .root_module = m });
    // build-lib embeds cache paths in member names. The pinned ar keeps just
    // the basename and writes deterministic member headers and symbol index.
    const pack = b.addRunFile(.zig_exe);
    pack.addArgs(&.{ "ar", "rcsD" });
    const lib = pack.addOutputFileArg(Static.heap.file());
    pack.addArtifactArg(obj);
    return lib;
}

/// A tree of shipped C, `lib/<name>`, and the flags that name its files in what it builds by
/// their path under `lib/` (`std/crypto/hacl/Hacl_RSAPSS.c`): `__FILE__`, as vendored C
/// prints in its abort messages, and debug information then hold no directory of the machine
/// that built it, so a program's bytes don't depend on where `kova` was built.
const CTree = struct {
    root: std.Build.LazyPath,
    flags: []const []const u8 = &.{},

    /// The checkout's own, whose path the flags replace: Zig gives the C compiler a source's
    /// path from the working directory where that is the build root (`lib/std/…`), else
    /// absolute.
    fn checkout(b: *std.Build, name: []const u8) CTree {
        const sub = b.fmt("lib/{s}", .{name});
        const dir = b.root.joinString(b.allocator, sub) catch @panic("OOM");
        return .{ .root = b.path(sub), .flags = b.allocator.dupe([]const u8, &.{
            b.fmt("-ffile-prefix-map={s}={s}", .{ dir, name }),
            b.fmt("-ffile-prefix-map={s}={s}", .{ sub, name }),
        }) catch @panic("OOM") };
    }

    /// The checkout's own, built for macOS (`macosTarget`): a use of a function newer than the
    /// deployment target is an error, where the C compiler only warns. Such a function can't be
    /// named even behind a test of the running system, linked weakly: Apple's linker, on a Mac
    /// whose SDK predates the function, refuses the name.
    fn macos(b: *std.Build, name: []const u8) CTree {
        const tree = checkout(b, name);
        return .{ .root = tree.root, .flags = std.mem.concat(b.allocator, []const u8, &.{ tree.flags, &.{"-Werror=unguarded-availability"} }) catch @panic("OOM") };
    }

    /// A copy of `paths` of `dir` (`lib/<name>`), whose directory is named by a hash of
    /// their bytes, so the static bundle's shared cache finds it from any checkout. No flag
    /// can name that directory, which exists only once the build runs, so each copied C file
    /// names itself in a first line, `#line 1 "<name>/<path>"`, which keeps its line numbers.
    fn snapshot(b: *std.Build, dir: std.Io.Dir, name: []const u8, paths: []const []const u8) !CTree {
        const files = b.addWriteFiles();
        for (paths) |path| {
            b.dependOnFileContents(b.path(b.fmt("lib/{s}/{s}", .{ name, path })));
            const bytes = try dir.readFileAlloc(b.graph.io, path, b.allocator, .unlimited);
            const c = for ([_][]const u8{ ".c", ".h", ".S", ".inc" }) |ext| {
                if (std.mem.endsWith(u8, path, ext)) break true;
            } else false;
            _ = files.add(path, if (c) b.fmt("#line 1 \"{s}/{s}\"\n{s}", .{ name, path, bytes }) else bytes);
        }
        return .{ .root = files.getDirectory() };
    }
};

fn muslModule(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    return b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .pic = false, .strip = true });
}

fn addRuntimeC(b: *std.Build, m: *std.Build.Module, mode: @import("src/precompiled.zig").Runtime, traced: bool, root: CTree, backend: @import("src/precompiled.zig").IoBackend, bundled_heap: bool) !void {
    const cflags = @import("src/cflags.zig");
    const optimized: []const []const u8 = if (mode == .dev) &cflags.unoptimized else &cflags.release;
    const flags = try std.mem.concat(b.allocator, []const u8, &.{ if (traced) &.{"-DKOVA_TRACE=1"} else &.{}, optimized });
    // The pure Linux bundle supplies the whole allocation family (`heap_growth.h`).
    const heap: []const []const u8 = if (bundled_heap) &.{"-DKOVA_BUNDLED_HEAP=1"} else &.{};
    m.addCSourceFile(.{
        .file = root.root.path(b, "object.c"),
        .flags = try std.mem.concat(b.allocator, []const u8, &.{ flags, root.flags, if (backend == .auto) &.{"-DKOVA_INTERNAL_IO_AUTO=1"} else &.{}, heap, &.{
            "-pthread",            "-fvisibility=hidden",
            "-ffunction-sections", "-fdata-sections",
            cflags.standard,       cflags.no_errno,
            cflags.no_psabi,
        } }),
    });
}

const StdSupportSources = struct {
    inputs: std.ArrayList([]const u8) = .empty,
    dirs: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// The flag of the module's names header (`cflags.stdNames`).
    names: []const u8 = "",

    fn add(group: StdSupportSources, b: *std.Build, m: *std.Build.Module, tree: CTree) void {
        const cflags = @import("src/cflags.zig");
        for (group.dirs.keys()) |dir| m.addIncludePath(tree.root.path(b, dir));
        m.addCSourceFiles(.{
            .root = tree.root,
            .files = group.inputs.items,
            .flags = std.mem.concat(b.allocator, []const u8, &.{ &cflags.std_c, tree.flags, &.{ "-pthread", group.names } }) catch @panic("OOM"),
        });
    }
};

fn stdSupportSources(b: *std.Build, dir: std.Io.Dir, modules: []const []const u8) ![]StdSupportSources {
    b.dependOnFileContents(b.path("lib/std/kova.toml"));
    const text = try dir.readFileAlloc(b.graph.io, "kova.toml", b.allocator, .limited(1024 * 1024));
    const sources = try @import("src/package.zig").cSources(b.allocator, text);
    const groups = try b.allocator.alloc(StdSupportSources, modules.len);
    @memset(groups, .{});
    for (sources) |source| {
        const i = stdModuleOf(modules, source) orelse return error.UnlistedStdCModule;
        try groups[i].inputs.append(b.allocator, source);
        // Match std_c.zig: each directory containing a source of this module.
        try groups[i].dirs.put(b.allocator, std.fs.path.dirname(source).?, {});
    }
    for (groups, modules) |*group, module| {
        if (group.inputs.items.len == 0) return error.MissingStdCModuleSources;
        // Match std_c.zig: the module's directory, where its names header is, last.
        try group.dirs.put(b.allocator, module, {});
        group.names = try @import("src/cflags.zig").stdNames(b.allocator, module);
    }
    return groups;
}

fn supportModule(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    return b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .pic = true, .strip = true });
}

fn stdModuleOf(modules: []const []const u8, source: []const u8) ?usize {
    var best: ?usize = null;
    for (modules, 0..) |name, i| {
        if (source.len > name.len and source[name.len] == '/' and std.mem.startsWith(u8, source, name) and
            (best == null or name.len > modules[best.?].len)) best = i;
    }
    return best;
}

/// Zig has no export-libc command. Use a seed link to let the pinned compiler
/// select/build its own libc, CRT and compiler-rt, then install declared copies.
fn bundleMusl(b: *std.Build, arch: @import("src/precompiled.zig").Arch, sources: []const std.Build.LazyPath) void {
    const Static = @import("src/precompiled.zig").Static;
    const collect = b.addExecutable(.{ .name = "collect-musl", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/collect_musl.zig"),
        .target = b.graph.host,
        .optimize = .fast,
    }) });
    const run = b.addRunArtifact(collect);
    run.addFileArg2(.zig_exe, .{ .make_absolute = true });
    run.addArg(b.fmt("{s}-linux-musl", .{arch.triple()}));
    run.addDirectoryArg2(.zig_lib, .{ .make_absolute = true });
    // The seed's own cache: see tools/collect_musl.zig.
    run.addDirectoryArg2(b.graph.path(.global_cache, "kova-musl-seed"), .{ .make_absolute = true });
    const out = run.addOutputDirectoryArg2("musl", .{ .make_absolute = true });
    for (sources) |source| run.addFileInput(source);
    const zig_lib: std.Build.LazyPath = .zig_lib;
    for (std.enums.values(Static)) |input| {
        const source = switch (input) {
            .musl_copyright => zig_lib.path(b, "libc/musl/COPYRIGHT"),
            .zig_license => zig_lib.path(b, "../LICENSE"),
            .libc, .crt1, .zigc, .compiler_rt => out.path(b, input.file()),
            .runtime_dev, .runtime_release, .runtime_dev_threads, .runtime_release_threads, .std_c, .heap, .heap_license => continue,
        };
        b.getInstallStep().dependOn(&b.addInstallBinFile(source, input.installed(arch)).step);
    }
}

// The seed's verbose link tells us the inputs it selected, but a Run step
// cannot discover their source closure from a directory argument alone.
// Each arch's seed reads them all: the musl headers of both (a few hundred files) are cheaper
// to track than to list per arch.
fn muslSources(b: *std.Build, lib_path: []const u8) ![]const std.Build.LazyPath {
    const zig_lib: std.Build.LazyPath = .zig_lib;
    var files: std.ArrayList(std.Build.LazyPath) = .empty;
    for ([_][]const u8{ "c.zig", "compiler_rt.zig" }) |path| try files.append(b.allocator, zig_lib.path(b, path));
    const io = b.graph.io;
    const lib = try std.Io.Dir.cwd().openDir(io, lib_path, .{});
    defer lib.close(io);
    for ([_][]const u8{
        "c",                          "compiler_rt",                     "std",                            "include",
        "libc/musl",                  "libc/include/generic-musl",       "libc/include/any-linux-any",     "libc/include/x86_64-linux-musl",
        "libc/include/x86-linux-any", "libc/include/aarch64-linux-musl", "libc/include/aarch64-linux-any",
    }) |root| {
        const path = zig_lib.path(b, root);
        const dir = try lib.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        b.dependOnDirectoryContents(path);
        var walk = try dir.walk(b.allocator);
        defer walk.deinit();
        while (try walk.next(io)) |e| switch (e.kind) {
            .directory => b.dependOnDirectoryContents(path.path(b, e.path)),
            .file, .sym_link => try files.append(b.allocator, path.path(b, e.path)),
            else => {},
        };
    }
    return files.items;
}
