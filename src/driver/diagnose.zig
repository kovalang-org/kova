//! Format, parse and check packages.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const arena_backing = @import("../arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const deps = @import("../deps.zig");
const parser = @import("../parser.zig");
const lexer = @import("../lexer.zig");
const checker = @import("../checker.zig");
const format = @import("../format.zig");
const diff = @import("../diff.zig");
const C = @import("../checked.zig");
const package = @import("../package.zig");
const std_c = @import("../std_c.zig");
const std_c_slots = @import("../std_c_slots.zig");
const io_failure = @import("../io_failure.zig");
const store = @import("../store.zig");
const compiler = @import("cache_options").compiler;
const target = @import("target.zig");
const c_build = @import("c_build.zig");
const readHeaders = c_build.readHeaders;
const hasProgramExports = @import("native_build.zig").hasProgramExports;
const usesProgramC = @import("native_build.zig").usesProgramC;
const Replaced = @import("package_io.zig").Replaced;
const RewriteProbe = @import("package_io.zig").RewriteProbe;
const isDep = @import("package_io.zig").isDep;
const noFiles = @import("package_io.zig").noFiles;
const openPackage = @import("package_io.zig").openPackage;
const test_selection = @import("test_selection.zig");
const Selection = test_selection.Selection;
const SelectedRoots = @import("package_io.zig").SelectedRoots;
const PackageEntry = @import("package_io.zig").PackageEntry;
const readSelectedUnits = @import("package_io.zig").readSelectedUnits;
const readIndexedUnits = @import("package_io.zig").readIndexedUnits;
const Spans = @import("spans.zig").Cache;
const replacedEdit = @import("package_io.zig").replacedEdit;
const replacedText = @import("package_io.zig").replacedText;
const writeRewrite = @import("package_io.zig").writeRewrite;
const writeSource = @import("package_io.zig").writeSource;
const StdC = @import("std_units.zig").StdC;
const StdInputs = @import("std_units.zig").StdInputs;
const StdTexts = @import("std_units.zig").StdTexts;
const StdUnits = @import("std_units.zig").StdUnits;
const carried_texts = @import("std_units.zig").carried_texts;
const inStd = @import("std_units.zig").inStd;
const markReach = @import("std_units.zig").markReach;
const ownMarks = @import("std_units.zig").ownMarks;
const readStd = @import("std_units.zig").readStd;
const stdCMissing = @import("std_units.zig").stdCMissing;
const stdError = @import("std_units.zig").stdError;
const std_files = @import("std_units.zig").std_files;
const std_modules = @import("std_units.zig").std_modules;

/// What `compile` does about formatting.
pub const Formatting = enum {
    /// Do not format (checker fixtures).
    off,
    /// Rewrite each file that isn't formatted.
    write,
    /// Write nothing; report each file that isn't formatted.
    report,
};

/// One request byte (newline) and one flushed JSON line per target, in order.
/// The caller starts each row's deadline before permitting it to begin.
pub fn checkBatch(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, paths: []const []const u8) !u8 {
    const home = try Io.Dir.cwd().openDir(io, ".", .{});
    defer home.close(io);
    var inputs: StdInputs = .{ .arena = arena };
    var row_arena: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer row_arena.deinit();
    var buf: [1]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    for (paths, 0..) |path, index| {
        if (try stdin.interface.takeByte() != '\n') return 2;
        try checkBatchRow(row_arena.allocator(), io, env, out, home, path, index, &inputs);
        // Keep bounded capacity, not the objects allocated in it.
        _ = row_arena.reset(.{ .retain_with_limit = 64 * 1024 * 1024 });
        try out.writeByte('\n');
        try out.flush();
    }
    return 0;
}

fn checkBatchRow(a: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, home: Io.Dir, path: []const u8, index: usize, inputs: *StdInputs) !void {
    io_failure.reset();
    defer io_failure.reset();
    var log: Io.Writer.Allocating = .init(a);
    // Match the separate checks' working directories, including for Aro and
    // subprocesses. Each row finishes its I/O before we restore the batch's cwd.
    const checked = checkBatchTarget(a, io, env, &log.writer, path, inputs);
    try std.process.setCurrentDir(io, home);
    const result = checked catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        try io_failure.write(&log.writer, err, "check");
        break :blk null;
    };
    var codes: std.ArrayList([]const u8) = .empty;
    if (result) |d| {
        if (d.diags.len != 0) try diag.render(&log.writer, d.diags);
        for (d.diags) |x| if (!x.warning) try codes.append(a, x.name);
    }
    const status: u8 = if (result == null or result.?.files.len == 0 or codes.items.len != 0) 1 else 0;
    try std.json.Stringify.value(.{
        .index = index,
        .status = status,
        .codes = codes.items,
        .output = log.written(),
    }, .{}, out);
}

fn checkBatchTarget(a: Allocator, io: Io, env: *const std.process.Environ.Map, log: *Io.Writer, input: []const u8, inputs: *StdInputs) !?Diagnosed {
    const path = std.fs.path;
    const stat = try io_failure.at(.{ .read_package = input }, Io.Dir.cwd().statFile(io, input, .{}));
    const folder = stat.kind == .directory;
    try std.process.setCurrentPath(io, if (folder) input else path.dirname(input) orelse ".");
    const resolved = (try target.resolve(a, io, log, if (folder) "." else path.basename(input), "check")) orelse return null;
    var found = foundTarget(resolved);
    defer found.dep_pins.deinit(io);
    return diagnoseWith(a, io, env, log, resolved.dir, .write, false, &found, &.{}, false, &.{}, &carried_texts, .{ .std_inputs = inputs, .batch = true });
}

fn foundTarget(resolved: target.Target) Found {
    return .{
        .standalone = if (resolved.kind == .standalone) resolved.kind.standalone else null,
        .programs = resolved.programs,
        .layout_scope = resolved.layout_scope,
    };
}

/// What `compile` finds of the packages besides the module: the name `kova.toml` gives,
/// if there is one, and what the `[c]` of each package of the build asks for.
pub const Found = struct {
    pack: ?*const @import("../std_pack.zig").Installed = null,
    name: ?[]const u8 = null,
    standalone: ?[]const u8 = null,
    programs: package.Programs = .all,
    selection: ?Selection = null,
    layout_scope: ?package.LayoutScope = null,
    package_entry: PackageEntry = .none,
    allow_empty: bool = false,
    program_tests: bool = true,
    testing: bool = false,
    c: package.CBuild = .{},
    /// The built package's `[release]` `checks`.
    checks: bool = true,
    dep_pins: deps.Pins = .{},
    dependencies: []const deps.Found = &.{},
    link: enum { automatic, written, forced } = .automatic,
    /// What the check or build is for.
    target: @import("../target.zig").Target = @import("../host/target.zig").target,

    pub fn external(f: Found, module: C.Module) bool {
        if (f.link == .forced or usesProgramC(module, f.c)) return true;
        return f.link == .written and hasProgramExports(module);
    }
};

/// What `diagnose` gives: the module, null where an error among `diags` stops the build or
/// where no C was asked for and none made, what it shows, sorted, and the package's own
/// files, its dependencies' included.
pub const Diagnosed = struct {
    module: ?C.Module,
    diags: []diag.Diagnostic,
    files: []const *const diag.Source,
    packages: package.PackageRows = .{},
    /// The files the parser found an error in: it drops the declaration the error is in.
    unparsed: []const []const u8 = &.{},
};

test "std's public names match API.txt" {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var actual: Io.Writer.Allocating = .init(arena);
    var report: Io.Writer.Allocating = .init(arena);
    const code = try listDocsAt(arena, io, &env, &actual.writer, &report.writer, try Io.Dir.cwd().realPathFileAlloc(io, "lib/std", arena));
    if (code != 0) std.debug.print("{s}", .{report.written()});
    try std.testing.expectEqual(@as(u8, 0), code);
    const expected = Io.Dir.cwd().readFileAlloc(io, "lib/std/API.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (std.mem.eql(u8, expected, actual.written())) return;
    std.debug.print("The standard library API snapshot is stale or missing. The development API check prints the regeneration command.\n", .{});
    if (expected.len > 0) {
        var hunks: Io.Writer.Allocating = .init(arena);
        try diff.writeHunks(&hunks.writer, try diff.diff(arena, expected, actual.written()), 2, "  ");
        std.debug.print("{s}", .{hunks.written()});
    }
    return error.TestExpectedEqual;
}

test "public-name command uses package paths, formats signatures, and lists only pub names" {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/edge/inside");
    const sources = .{
        .{ "kova.toml", "name = \"probe\"\nversion = \"0.1.0\"\npublic = [\"edge\"]\n" },
        .{ "src/z.kova", "pub fn a(x:u8) u8 { return x }\n" },
        .{ "src/a.test.kova", "pub fn test_helper() {}\n" },
        .{ "src/edge/inside/inner.kova", "pub fn local_to_package() {}\n" },
        .{
            "src/edge/edge.kova",
            \\// A comment above a declaration.
            \\pub struct Boxed<T> {
            \\    hidden: u8,
            \\    pub value:T,
            \\}
            \\pub enum Kind {
            \\    Zebra { val: u32, tag: String, },
            \\    Alpha,
            \\}
            \\pub interface View {
            \\    fn (v:Self).view() u32
            \\}
            \\fn private() {}
            \\pub const LABEL: String = "a  //  b"
            \\// The value in the box.
            \\#also_mut
            \\pub fn (v: Boxed<T>).get() T in v { return v.value }
            \\pub iterator (v: Boxed<T>).items() T in v { yield v.value }
            \\pub fn Boxed<T>.new(
            \\    v: T, // Another comment.
            \\) (Boxed<T>) { return Boxed<T>{ value: v, hidden: 0 } }
            \\pub fn a() {}
            \\pub export fn z() {}
            \\
        },
    };
    inline for (sources) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var report: Io.Writer.Allocating = .init(arena);
    const code = try listDocsAt(arena, io, &env, &out.writer, &report.writer, path);
    try std.testing.expectEqualStrings("", report.written());
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings(
        \\probe: pub fn a(x: u8) u8
        \\probe::edge: pub struct Boxed<T>
        \\// The value in the box.
        \\probe::edge: pub fn (v: Boxed<T>).get() T in v
        \\probe::edge: pub fn (v: mut Boxed<T>)->get() mut T in v
        \\probe::edge: pub iterator (v: Boxed<T>).items() T in v
        \\probe::edge: pub fn Boxed<T>.new(v: T) Boxed<T>
        \\probe::edge: Boxed: pub value: T
        \\probe::edge: pub enum Kind
        \\probe::edge: Kind: Alpha
        \\probe::edge: Kind: Zebra { val: u32, tag: String }
        \\probe::edge: pub const LABEL: String = "a  //  b"
        \\probe::edge: pub interface View
        \\probe::edge: View: fn (v: Self).view() u32
        \\probe::edge: pub fn a()
        \\probe::edge: pub export fn z()
        \\probe::edge::inside: pub fn local_to_package()
        \\
    , out.written());
    try std.testing.expectEqualStrings(sources[4][1], try tmp.dir.readFileAlloc(io, sources[4][0], arena, .unlimited));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/bad.kova", .data = "pub fn broken(\n" });
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try listDocsAt(arena, io, &env, &out.writer, &report.writer, path));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "error[syntax]:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "src/bad.kova:") != null);

    try tmp.dir.createDirPath(io, "empty/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "empty/kova.toml", .data = "name = \"empty\"\nversion = \"0.1.0\"\n" });
    const empty = try std.fs.path.join(arena, &.{ path, "empty" });
    report.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try listDocsAt(arena, io, &env, &out.writer, &report.writer, empty));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "error: there are no `.kova` files in `{s}`\n", .{empty}), report.written());
}

fn listDocsAt(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, cwd: []const u8) !u8 {
    return @import("doc.zig").run(arena, io, env, out, err_out, .{ .doc_mode = .list }, cwd);
}

/// `compile`'s work up to what it prints: the errors and warnings, for an error a
/// development build makes a warning too, in `diags`, not printed. A warning is one still
/// with `release`, which `compile` makes an error. Null when there is
/// nothing to check, said on `out`. `c`: whether the module's C is wanted, where a check
/// for errors made none. `internals`: the modules of `std` whose code the package's test
/// files see as its own files do (`diag.Source.internals`), and whose panics name their own
/// lines (`diag.Source.own_lines`), from `--internals=`. Where the check finds no error, the
/// types the package's own `let`s and `var`s don't show (`checker.Typed`) are written as
/// `formatting` says: `.write` without `release` writes them (`writeTypes`), else each is an
/// error with its edit. `replaced`: files checked with the text given in place of theirs,
/// which writes and reports no type.
pub fn diagnose(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, path: []const u8, formatting: Formatting, release: bool, found: *Found, replaced: []const Replaced, c: bool, internals: []const []const u8, std_texts: *const StdTexts) !?Diagnosed {
    return diagnoseWith(arena, io, env, out, path, formatting, release, found, replaced, c, internals, std_texts, .{});
}

fn checkProgramMains(arena: Allocator, units: []const checker.Unit, unparsed: []const []const u8, diags: *diag.List) !void {
    var programs: std.StringArrayHashMapUnmanaged(bool) = .empty;
    for (units) |unit| {
        if (!unit.src.isProgram() or @import("../target.zig").isTest(unit.src.name)) continue;
        const e = try programs.getOrPut(arena, unit.src.module);
        if (!e.found_existing) e.value_ptr.* = false;
        if (e.value_ptr.*) continue;
        for (unparsed) |file| if (std.mem.eql(u8, file, unit.src.name)) {
            e.value_ptr.* = true;
            break;
        };
        // The checker diagnoses a misplaced or wrongly declared `main` on its line.
        for (unit.file.decls) |d| if (d == .func and d.func.owner == null and d.func.local == null and std.mem.eql(u8, d.func.name.text, "main")) {
            e.value_ptr.* = true;
            break;
        };
    }
    for (programs.keys(), programs.values()) |cmd, has_main| if (!has_main) {
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, cmd, cmd);
        try package.missingMain(diags, src, cmd);
    };
}

const DiagnoseOptions = struct {
    batch: bool = false,
    rewrite: ?*RewriteProbe = null,
    std_inputs: ?*StdInputs = null,
};

pub fn diagnoseWith(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, path: []const u8, formatting: Formatting, release: bool, found: *Found, replaced: []const Replaced, c: bool, internals: []const []const u8, std_texts: *const StdTexts, options: DiagnoseOptions) !?Diagnosed {
    const rewrite = options.rewrite;
    var facts_count: @import("../facts_census.zig").Census = .{};
    const census_path = env.get("KOVA_INTERNAL_FACTS_CENSUS");
    const facts_census = if (census_path != null) &facts_count else null;
    defer if (census_path) |report| writeFactsCensus(arena, io, report, path, facts_count) catch @panic("cannot write facts census");
    const dir = try openPackage(io, path);
    defer dir.close(io);

    var diags: diag.List = .{ .arena = arena };
    const build: deps.BuildDeps = .{ .env = env, .pins = &found.dep_pins, .found = &found.dependencies };
    var span_cache = if (!release and replaced.len == 0 and rewrite == null) try Spans.init(arena) else null;
    const spans = if (span_cache) |*s| s else null;
    const count_bodies = env.contains("KOVA_INTERNAL_CACHE_STATS") or env.contains("KOVA_INTERNAL_STD_PREFIX_DIFF");
    const initial_stats = if (count_bodies and spans != null) spans.?.db.stats() else undefined;
    var layout: package.Layout = .{};
    const deferred_layout = if (found.layout_scope != null) &layout else null;
    var package_rows: package.PackageRows = .{};
    const read = if (deferred_layout != null or found.programs.focused() or found.selection != null) selected: {
        const roots: SelectedRoots = .{
            .tests = found.selection,
            .spans = spans,
            .sources = if (found.programs.focused()) null else found.layout_scope,
            .package_entry = found.package_entry,
            .with_tests = found.program_tests,
        };
        if (found.standalone) |stem| {
            const files = try io_failure.at(.{ .read_package = path }, package.standaloneFiles(arena, io, dir, stem));
            break :selected try readSelectedUnits(arena, io, dir, files, &package_rows, roots, &layout, replaced, rewrite, internals);
        }
        var local = try io_failure.at(.{ .read_package = path }, package.localFiles(arena, io, dir, path, &diags, found.programs, deferred_layout));
        const own = try readSelectedUnits(arena, io, dir, local.files.items, &package_rows, roots, &layout, replaced, rewrite, internals);
        const manifest = local.manifest orelse break :selected own;
        // Source targets for check/build/run still validate the package's dependency graph.
        // Only their layout diagnostics and the source files they check are narrowed.
        const package_deps = roots.sources != null and !found.testing;
        if (manifest.requires.len == 0 or (!own.needs_deps and !package_deps)) break :selected own;
        if (!try deps.addDependencies(arena, io, build, manifest, &diags, &local.files, deferred_layout)) {
            if (found.layout_scope) |scope| try layout.report(scope, &diags);
            try noFiles(out, path, &diags);
            return null;
        }
        if (!own.needs_deps) break :selected own;
        break :selected try readSelectedUnits(arena, io, dir, local.files.items, &package_rows, roots, &layout, replaced, rewrite, internals);
    } else all: {
        const files = try io_failure.at(.{ .read_package = path }, if (found.standalone) |stem|
            package.standaloneFiles(arena, io, dir, stem)
        else
            deps.selectedFiles(arena, io, dir, path, build, &diags, found.programs));
        break :all try readIndexedUnits(arena, io, dir, files, &package_rows, replaced, rewrite, internals, false, spans);
    };
    if (found.layout_scope) |scope| try layout.report(scope, &diags);
    var units = read.units;
    if (units.len == 0) {
        if (found.allow_empty and found.selection == null and diags.items.items.len == 0)
            return .{ .module = null, .diags = &.{}, .files = &.{} };
        // A bad manifest may stop file discovery. Keep its codes for the batch record.
        if (options.batch and diags.items.items.len > 0)
            return .{ .module = null, .diags = diags.items.items, .files = &.{} };
        try noFiles(out, path, &diags);
        return null;
    }
    // A no-op first pass already checked these exact inputs for type insertions. Still
    // parse and format again, but don't run the checker again on identical text.
    const format_only = if (rewrite) |r| r.second and r.writes.count() == 0 else false;
    // Only reached packages contribute C inputs.
    var packages: std.ArrayList(*const package.Package) = .empty;
    for (units) |unit| if (package_rows.get(unit.src.package)) |p| {
        if (!p.dep and found.name == null) found.name = p.name;
        if (!p.dep) found.checks = p.checks;
        if (std.mem.indexOfScalar(*const package.Package, packages.items, p) == null) try packages.append(arena, p);
    };
    found.c = try io_failure.at(.{ .read_package = path }, package.cBuild(arena, io, packages.items, path));
    const declared = read.declared;
    var unparsed: std.ArrayList([]const u8) = .empty;
    var reach_arena: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer reach_arena.deinit();
    var fmt_arena: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer fmt_arena.deinit();
    var formatted: Formatted = .open(arena, io, env, formatting, if (found.standalone != null) .standalone else .{ .package = found.name orelse "" });
    defer formatted.close();
    formatted.spans = spans;
    var typed: checker.Typed = .{ .arena = arena };
    for (units, read.lexed) |*unit, input| {
        const src = unit.src;
        const name = src.name;
        // A module that declares a habit isn't formatted, and a dependency's files are its author's.
        const may_format = formatting != .off and declared.count() == 0 and !isDep(src);
        // The formatter needs the whole tree. A declared habit changes how every
        // file is parsed, so it too requires the original tokens.
        var lexed = input;
        if (spans) |s| if (s.lookup(src)) |entry| {
            const digest = if (may_format) formatted.digestOf(src) else null;
            if (declared.count() == 0 and (digest == null or formatted.has(digest.?))) {
                unit.file = try parser.parseSkipping(arena, src, input.tokens, entry, &diags, false);
                if (digest) |d| {
                    try formatted.found.append(arena, d);
                    unit.typed = &typed;
                }
                continue;
            }
            lexed = try lexer.tokenize(arena, src.text);
        };
        const before = diags.items.items.len;
        const projected = if (found.selection) |s| try s.project(arena, src, lexed.tokens) else null;
        if (projected) |tokens| {
            var selected_tokens = tokens;
            if (may_format) {
                // Rewriting uses the complete file, never the projected tree. Leave a file with
                // any syntax error alone, including an error in a test this build doesn't use.
                var quiet: diag.List = .{ .arena = arena };
                unit.file = try parser.parseIn(arena, src, lexed.tokens, &quiet, declared);
                if (quiet.items.items.len == 0) {
                    try formatUnit(arena, io, out, dir, path, name, &diags, unit, formatting, lexed, &fmt_arena, &formatted, rewrite);
                    if (unit.src != src) selected_tokens = (try found.selection.?.project(arena, unit.src, (try lexer.tokenize(arena, unit.src.text)).tokens)).?;
                    unit.typed = &typed;
                }
            }
            const before_parse = diags.items.items.len;
            unit.file = try test_selection.parseProjected(arena, unit.src, selected_tokens, &diags, declared);
            if (diags.items.items.len != before_parse) try unparsed.append(arena, name);
        } else {
            unit.file = try parser.parseIn(arena, src, lexed.tokens, &diags, declared);
            if (diags.items.items.len != before) {
                try unparsed.append(arena, name);
            } else if (spans) |s| {
                if (declared.count() == 0) try s.record(reach_arena.allocator(), arena, src, &unit.file);
            }
            if (diags.items.items.len == before and may_format) {
                try formatUnit(arena, io, out, dir, path, name, &diags, unit, formatting, lexed, &fmt_arena, &formatted, rewrite);
                // The types its `let`s and `var`s don't show, of a file the build may write, or
                // that a fix's edit wrote.
                if (replaced.len == 0 or replacedEdit(replaced, name) != null) unit.typed = &typed;
            }
        }
        if (release) for (unit.file.debug_prints) |at| {
            // A dependency's code is its author's: the fix is another version.
            const fix = if (isDep(src)) try diags.print("`{s}` is a dependency, whose code is its author's: depend on a version of `{s}` without `debug_print`", .{ package_rows.get(src.package).?.name, package_rows.get(src.package).?.name }) else "remove the `debug_print` line";
            try diags.add(src, at, "debug-print-release", "`debug_print` is for development builds: a release build rejects it, rather than erase it and behave differently from the build that was tested", fix);
        };
    }
    if (spans) |s| {
        if (env.contains("KOVA_INTERNAL_SPAN_STATS")) std.debug.print("span hits: stat={d} content={d}\n", .{ s.stat_hits, s.content_hits });
        if (count_bodies) {
            const now = s.db.stats();
            s.db.spans.gets += now.gets - initial_stats.gets;
            s.db.spans.hits += now.hits - initial_stats.hits;
            s.db.spans.written += now.written - initial_stats.written;
        }
    }
    if (format_only) return null;
    try checkProgramMains(arena, units, unparsed.items, &diags);
    if (found.standalone != null) {
        var imports_c = false;
        for (units) |unit| for (unit.file.imports) |imp| {
            if (!std.mem.eql(u8, imp.path, "c")) continue;
            imports_c = true;
            try diags.add(unit.src, imp.start, "standalone-c", "a standalone file cannot import `c`", "move it into the package's `cmd/<name>/` to use its `c.h`, or run `kova init` to make a package with its own `c.h`");
        };
        if (imports_c) {
            const sources = try arena.alloc(*const diag.Source, units.len);
            for (units, sources) |u, *src| src.* = u.src;
            diag.sort(diags.items.items);
            return .{ .module = null, .diags = diag.dropHidden(diags.items.items), .files = sources, .unparsed = unparsed.items };
        }
    } else {
        // A check for another target leaves out the modules whose C needs its system headers.
        const left = try c_build.headerless(arena, units, package_rows, try readHeaders(arena, io, env, found.target, path, units, package_rows, &diags, !c));
        try c_build.writeLeftOut(out, found.target, left);
        units = left.units;
    }
    const library = found.name orelse found.standalone orelse std.fs.path.basename(try Io.Dir.cwd().realPathFileAlloc(io, path, arena));
    // Every check sees `std` as one closed library, mapped or produced once
    // (`StdUnits.closed`). The first stops at its first error: a build with one
    // is checked again for its errors alone, whose fixes may name any function
    // of `std` (`checker.Purpose`). Each check is of trees of its own
    // (`reparsed`), over the C read once (`readHeaders`, `StdC`).
    var std_c_read: StdC = .{ .io = io, .env = env, .target = found.target, .texts = std_texts };
    const before = try arena.dupe(diag.Diagnostic, diags.items.items);
    var reached: StdUnits = .{ .inputs = options.std_inputs, .c = &std_c_read, .internals = internals };
    // In a census, demand the same concrete bodies while checking that a
    // build would demand. No code is generated by `check`.
    var checking: checker.CheckOptions = .{
        .purpose = .fast,
        .packages = package_rows,
        .require_std = true,
        .target = found.target,
        .main_roots = if (found.testing) (if (found.programs.focused()) .none else .root) else if (found.programs.focused()) .commands else .all,
        .every = release,
        .emit = c or facts_census != null,
        .export_facts = c,
        .facts_census = facts_census,
    };
    try reached.checkingInput(arena, &diags, units, &checking);
    // A `--std` whose declarations have an error leaves nothing to check the package against.
    const lib = checking.std_prefix orelse {
        diag.sort(diags.items.items);
        const sources = try arena.alloc(*const diag.Source, units.len);
        for (units, sources) |u, *src| src.* = u.src;
        return .{ .module = null, .diags = diag.dropHidden(diags.items.items), .files = sources, .unparsed = unparsed.items };
    };
    // Package C needs a system link. Mark validation also needs the
    // checker's conservative call edges, not just code relocations.
    const can_pack = found.pack != null and found.c.sources.len == 0 and found.c.libs.len == 0 and !ownMarks(units) and for (units) |u| {
        if (u.c != null) break false;
    } else true;
    if (can_pack) {
        if (found.pack.?.matchesHeaders(&lib.table.leaves.?.headers)) checking.pack = found.pack;
    }
    // Only std reach needs the package's name uses. A retry reparses its own trees.
    if (spans != null) {
        for (units) |*unit| unit.file.name_uses = null;
        _ = reach_arena.reset(.free_all);
    }
    const timer = @import("../facts_census.zig").cpuNow;
    const check_start = if (facts_census != null) timer() else 0;
    var module = try checkWithFixture(arena, units, std_modules, &diags, checking, library);
    const hashes = @import("../result_hashes.zig");
    const dumping = if (hashes.active) |s| s.dumping else false;
    if (hashes.active) |s| if (s.prefix_diff) {
        try s.lines.append(s.a, switch (reached.origin) {
            inline else => |o| "std-" ++ @tagName(o),
        });
        if (s.store_handle) |db| try s.lines.append(s.a, if (db.verify) "cache-verify" else "cache-on");
    };
    const erred = checker.hasError(diags.items.items[before.len..]);
    // The check for errors skips `std` bodies not needed for instances or marks.
    // A complete check below recovers any errors in `std` itself that it missed.
    const std_erred = erred and stdError(diags.items.items[before.len..]);
    // Removing a mark needs no further names. If these are the only errors,
    // there's no need to retry with all of `std` in scope.
    const reach_error = reach: {
        var marks = false;
        for (diags.items.items[before.len..]) |d| {
            if (d.warning) continue;
            if (!markReach(d)) break :reach false;
            marks = true;
        }
        break :reach marks;
    };
    // The types are written where nothing but formatting is wrong: a type the check gives
    // beside an error may be the error's.
    // A fix checked again (`checkFixes`) has its own types' check, below.
    const rechecked = for (replaced) |r| {
        if (r.edit.len > 0) break true;
    } else false;
    const typing = typed.entries.items.len > 0 and !erred and replaced.len == 0 and for (before) |d| {
        if (!d.warning and !std.mem.eql(u8, d.name, "format") and !std.mem.eql(u8, d.name, "debug-print-release")) break false;
    } else true;
    if (erred and !reach_error) {
        diags.items.clearRetainingCapacity();
        try diags.items.appendSlice(arena, before);
        module = null;
        checking.purpose = .errors;
        checking.emit = false;
        checking.export_facts = false;
        checking.std_link = &.{};
        // Collecting local types affects diagnostics and fix admission. The
        // dump observes this retry; only a fix trial needs its insertions.
        const own = try reparsed(arena, units, declared, rechecked, found.selection);
        _ = try checkWithFixture(arena, own, std_modules, &diags, checking, library);
        // The check for errors would hide the error the first check found, so a debug build stops.
        if (std.debug.runtime_safety and !std_erred and !checker.hasError(diags.items.items[before.len..]))
            @panic("a build has an error its check for errors doesn't find, and none in `std`'s own source");

        // An error can stop the fast check before a body with a pending
        // insertion. Recover those candidates without changing the retry's
        // diagnostics or the keys and audit results of either ordinary check.
        if (dumping and !rechecked and for (units) |unit| {
            if (unit.typed != null) break true;
        } else false) {
            const saved = hashes.active;
            hashes.active = null;
            defer hashes.active = saved;
            const receipts = @import("../checker/body_receipt.zig");
            const receipt = receipts.active;
            receipts.active = null;
            defer receipts.active = receipt;
            const instances = @import("../instances.zig");
            const census = instances.census;
            instances.census = null;
            defer instances.census = census;
            var probe = checking;
            probe.facts_census = null;
            var ignored: diag.List = .{ .arena = arena };
            try ignored.items.appendSlice(arena, before);
            const typed_units = try reparsed(arena, units, declared, true, found.selection);
            _ = try checker.check(arena, typed_units, std_modules, &ignored, probe, library);
        }
    }
    if (dumping) for (try typed.edits(arena)) |e| try hashes.noteTyped(e.src, e.pieces);
    // A mark or instance can expose some library errors without finding all
    // of them or knowing which are unreached. Let the complete check decide
    // whether they prevent a development build.
    const recover_std = std_erred and !reach_error;
    const emit_again = c and erred and !release and for (diags.items.items) |d| {
        if (recover_std and inStd(d)) continue;
        if (!d.warning and d.unreached == null) break false;
    } else true;
    if (emit_again or recover_std) {
        var found_again: diag.List = .{ .arena = arena };
        var again: StdUnits = .{ .inputs = options.std_inputs, .c = &std_c_read, .internals = internals };
        const own = try reparsed(arena, units, declared, false, found.selection);
        checking.purpose = .complete;
        checking.emit = emit_again;
        checking.export_facts = checking.emit;
        try again.checkingInput(arena, &found_again, own, &checking);
        const made = try checkWithFixture(arena, own, std_modules, &found_again, checking, library);
        // Keep the build's own errors from the check whose fixes may name all of `std`.
        if (stdError(found_again.items.items)) {
            // The all-library check can see additional declaration errors.
            // Preserve them, but take reachability from the complete check.
            const end = diags.items.items.len;
            for (found_again.items.items) |d| if (inStd(d)) {
                for (diags.items.items[before.len..end]) |*old| {
                    if (old.line != d.line or old.col != d.col or !std.mem.eql(u8, old.file, d.file) or !std.mem.eql(u8, old.name, d.name)) continue;
                    old.unreached = d.unreached;
                    break;
                } else try diags.items.append(arena, d);
            };
        } else if (std.debug.runtime_safety) for (found_again.items.items) |d| {
            if (!d.warning and d.unreached == null) @panic("a development build's check for its C has an error the check for its errors didn't, or not in a function nothing reaches");
        };
        if (emit_again) module = made;
    }
    if (facts_census) |counts| counts.profile.check_cpu_ns += timer() - check_start;
    // Only a system-cc build materializes std's C. Pure native builds use shipped objects.
    if (c and module != null and found.external(module.?)) if (std.mem.indexOfScalar(bool, &std_c.called(module.?), true)) |m| if (try std_c.treePath(arena, env, m) == null) {
        const named = try std.mem.replaceOwned(u8, arena, std_c_slots.modules[m], "/", "::");
        try stdCMissing(arena, &diags, units, StdUnits.stdModule(try std.mem.concat(arena, u8, &.{ "std::", named })).?);
        module = null;
    };
    // A dependency's warnings are its author's, and so is an error a development build
    // makes a warning: only what stops the build is shown.
    var kept: usize = 0;
    for (diags.items.items) |d| {
        // A partial test build cannot establish that a module declaration or import is unused.
        if (found.selection != null and d.warning and unusedAcrossTests(d.name)) continue;
        const quiet = d.warning or (!release and d.unreached != null);
        const dep = quiet and for (units) |u| {
            if (std.mem.eql(u8, u.src.name, d.file)) break isDep(u.src);
        } else false;
        if (dep) continue;
        diags.items.items[kept] = d;
        kept += 1;
    }
    diags.items.shrinkRetainingCapacity(kept);
    const all = diags.items.items;
    if (!release) for (all) |*d| {
        if (d.unreached != null) d.warning = true;
    };
    diag.sort(all);
    const sources = try arena.alloc(*const diag.Source, units.len);
    for (units, sources) |u, *s| s.* = u.src;
    const checked: Diagnosed = .{ .module = module, .packages = package_rows, .diags = diag.dropHidden(all), .files = sources, .unparsed = unparsed.items };
    // A fix checked again: each `let` its edit wrote without its type is an error, as a
    // release build's, whatever else the file has wrong.
    if (rechecked and typed.entries.items.len > 0) {
        for (replaced) |r| if (r.edit.len > 0) try typed.editedDiagnostics(&diags, r.file, r.edit);
        diag.sort(diags.items.items);
        var shown = checked;
        shown.diags = diag.dropHidden(diags.items.items);
        return shown;
    }
    if (!typing) return checked;
    if (formatting == .write and !release) {
        const Package = struct {
            arena: Allocator,
            io: Io,
            env: *const std.process.Environ.Map,
            path: []const u8,
            dir: Io.Dir,
            found: *Found,
            c: bool,
            internals: []const []const u8,
            std_texts: *const StdTexts,
            options: DiagnoseOptions,

            pub fn check(p: @This(), a: Allocator, out_: *Io.Writer, texts: []const Replaced) anyerror!?Diagnosed {
                return diagnoseWith(a, p.io, p.env, out_, p.path, .off, false, p.found, texts, p.c, p.internals, p.std_texts, p.options);
            }

            pub fn write(p: @This(), name: []const u8, text: []const u8) !void {
                try writeRewrite(p.arena, p.io, p.dir, p.path, name, name, text, p.options.rewrite);
            }
        };
        return writeTypes(arena, out, &typed, declared, checked, Package{ .arena = arena, .io = io, .env = env, .path = path, .dir = dir, .found = found, .c = c, .internals = internals, .std_texts = std_texts, .options = options });
    }
    try typed.diagnostics(&diags);
    diag.sort(diags.items.items);
    var shown = checked;
    shown.diags = diag.dropHidden(diags.items.items);
    return shown;
}

pub fn unusedAcrossTests(code: []const u8) bool {
    for ([_][]const u8{ "unused-function", "unused-type", "unused-constant", "unused-import" }) |name|
        if (std.mem.eql(u8, name, code)) return true;
    return false;
}

/// A development build's types (`checker.Typed`), after a check `first` that found no error:
/// each file with them written and formatted is checked, and where that finds no error
/// either, written and listed, `typed  main.kova`, and that check given, so every place it
/// reports is in the text written. Else nothing is written, and the files get an error: a bug
/// in kova. `package`: `check(arena, out, texts)` checks it with `texts`, `write(name, text)`.
fn writeTypes(arena: Allocator, out: *Io.Writer, typed: *const checker.Typed, declared: parser.Habits, first: Diagnosed, package_: anytype) !?Diagnosed {
    const edits = try typed.edits(arena);
    const texts = try arena.alloc(Replaced, edits.len);
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const failed = for (edits, texts) |e, *t| {
        const src = try arena.create(diag.Source);
        src.* = e.src.*;
        const text: diag.Source = try .init(arena, e.src.name, try diag.applyEdit(arena, e.src.text, e.pieces));
        src.text = text.text;
        src.line_starts = text.line_starts;
        var reported: diag.List = .{ .arena = arena };
        const lexed = try lexer.tokenize(arena, src.text);
        const tree = if (src.in_std) try parser.parseStd(arena, src, &reported) else try parser.parseIn(arena, src, lexed.tokens, &reported, declared);
        if (reported.items.items.len > 0) break true;
        t.* = .{ .file = e.src.name, .text = switch (try format.formatChecked(arena, src, tree, if (src.in_std) null else lexed, scratch.allocator())) {
            .unchanged => src.text,
            .changed => |new| new.src.text,
            .bug => break true,
        } };
    } else false;
    if (!failed) {
        var discard: Io.Writer.Discarding = .init(&.{});
        if (try package_.check(arena, &discard.writer, texts)) |again| {
            const clean = for (again.diags) |d| {
                if (!d.warning or d.unreached != null) break false;
            } else true;
            if (clean) {
                for (texts) |t| {
                    try package_.write(t.file, t.text);
                    try out.print("typed  {s}\n", .{t.file});
                }
                return again;
            }
        }
    }
    var diags: diag.List = .{ .arena = arena };
    try diags.items.appendSlice(arena, first.diags);
    for (edits) |e| try diags.add(e.src, 0, "typed-locals-bug", "writing the types of this file's `let`s and `var`s gave a file that failed its own check, so it was left as it is", bug_report.report ++ "; the file is checked as it is");
    diag.sort(diags.items.items);
    var shown = first;
    shown.diags = diags.items.items;
    return shown;
}

/// List exactly the files whose bytes a developing `kova check` would change.
/// Language errors don't stop the probe: the case runner checks them separately.
pub fn formatProbe(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, resolved: target.Target) !u8 {
    const path = resolved.dir;
    var rewrite: RewriteProbe = .{};
    var discard: Io.Writer.Discarding = .init(&.{});
    const initial = foundTarget(resolved);
    var found = initial;
    defer found.dep_pins.deinit(io);
    _ = try diagnoseWith(arena, io, env, &discard.writer, path, .write, false, &found, &.{}, false, &.{}, &carried_texts, .{ .rewrite = &rewrite });
    if (rewrite.writes.count() != 0) {
        const dir = try openPackage(io, path);
        defer dir.close(io);
        var it = rewrite.writes.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const original = try io_failure.at(.{ .read_source = name }, dir.readFileAlloc(io, name, arena, .unlimited));
            if (std.mem.eql(u8, original, entry.value_ptr.*)) {
                try out.print("kova check didn't rewrite {s} but listed it\n", .{name});
                return 1;
            }
        }
    }
    rewrite.second = true;
    // Keep dependency pins and the pending sweep through both passes.
    const pins = found.dep_pins;
    found = initial;
    found.dep_pins = pins;
    _ = diagnoseWith(arena, io, env, &discard.writer, path, .write, false, &found, &.{}, false, &.{}, &carried_texts, .{ .rewrite = &rewrite }) catch |err| switch (err) {
        error.SecondRewrite => {
            try out.writeAll("a second kova check rewrote a file\n");
            return 1;
        },
        else => return err,
    };
    var names = rewrite.writes.keyIterator();
    while (names.next()) |name| try out.print("{s}\n", .{name.*});
    return 0;
}

test "format probe checks both passes without writing the case" {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"probe\"\nversion = \"0.1.0\"\n" });
    const text = "fn  main() {}\n";
    const untyped = "fn number() u32 {\n    return 1\n}\n\npub fn result() u32 {\n    let n = number()\n    return n\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.kova", .data = text });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/number.kova", .data = untyped });
    const env: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(0, try formatProbe(arena, io, &env, &out.writer, .{ .dir = path, .kind = .{ .package = .{ .dir = path } } }));
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    const first = lines.next() orelse "";
    const second = lines.next() orelse "";
    const main_first = std.mem.eql(u8, first, "src/main.kova");
    try std.testing.expectEqualStrings("src/main.kova", if (main_first) first else second);
    try std.testing.expectEqualStrings("src/number.kova", if (main_first) second else first);
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqualStrings(text, try tmp.dir.readFileAlloc(io, "src/main.kova", arena, .unlimited));
    try std.testing.expectEqualStrings(untyped, try tmp.dir.readFileAlloc(io, "src/number.kova", arena, .unlimited));

    // Plant a non-idempotent first-pass result over clean disk bytes. A second
    // pass that rereads disk instead of the overlay will miss this rewrite.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.kova", .data = "fn main() {}\n" });
    try tmp.dir.deleteFile(io, "src/number.kova");
    var rewrite: RewriteProbe = .{ .second = true };
    try rewrite.writes.put(arena, "src/main.kova", text);
    var found: Found = .{};
    try std.testing.expectError(error.SecondRewrite, diagnoseWith(arena, io, &env, &out.writer, path, .write, false, &found, &.{}, false, &.{}, &carried_texts, .{ .rewrite = &rewrite }));
}

pub fn testFormattedDigests(comptime run: anytype) !void {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "p/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/kova.toml", .data = "name = \"probe\"\nversion = \"0.1.0\"\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "p" });
    const formatted_text = "pub fn a() u32 {\n    return 1\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "p/src/a.kova", .data = formatted_text });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(arena, &.{ root, "cache" }));
    const a: diag.Source = try .init(arena, "src/a.kova", formatted_text);
    const b: diag.Source = try .init(arena, "src/b.kova", "pub fn  b() {}\n");
    const args = &.{ "kova", "check", try arena.dupeSentinel(u8, path, 0) };
    for (0..2) |_| {
        try tmp.dir.writeFile(io, .{ .sub_path = "p/src/b.kova", .data = b.text });
        var out: Io.Writer.Allocating = .init(arena);
        var report: Io.Writer.Allocating = .init(arena);
        try std.testing.expectEqual(0, try run(arena, io, &env, &out.writer, &report.writer, args));
        // The file not formatted is formatted every time, the other's digest kept.
        try std.testing.expectEqualStrings("formatted  src/b.kova\n", out.written());
        var known: Formatted = .open(arena, io, &env, .write, .{ .package = "probe" });
        defer known.close();
        try std.testing.expect(known.has(Formatted.digest(&a)));
        try std.testing.expect(!known.has(Formatted.digest(&b)));
    }
    var off: Formatted = .open(arena, io, &env, .off, .{ .package = "probe" });
    defer off.close();
    try std.testing.expect(off.store == null);
}

pub fn testFormattedCheckouts(comptime run: anytype) !void {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(arena, &.{ root, "cache" }));
    for ([_][]const u8{ "p", "q" }) |dir| {
        try tmp.dir.createDirPath(io, try std.fs.path.join(arena, &.{ dir, "src" }));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir, "kova.toml" }), .data = "name = \"probe\"\nversion = \"0.1.0\"\n" });
        for ([_][]const u8{ "a", "b", "c" }) |name| {
            const file = try std.fmt.allocPrint(arena, "{s}/src/{s}.kova", .{ dir, name });
            try tmp.dir.writeFile(io, .{ .sub_path = file, .data = try std.fmt.allocPrint(arena, "pub fn {s}() u32 {{\n    return 1\n}}\n", .{name}) });
        }
    }
    const p = try std.fs.path.join(arena, &.{ root, "p" });
    const q = try std.fs.path.join(arena, &.{ root, "q" });
    try checkedQuietly(run, arena, &env, p);
    // The set's entry in the store, backdated before each build: a build that writes it dates it now.
    var set: Formatted = .open(arena, io, &env, .write, .{ .package = "probe" });
    set.close();
    const hex = std.fmt.bytesToHex(set.set, .lower);
    const entry = try std.fmt.allocPrint(arena, "cache/kova/store-v1/{s}/{s}", .{ hex[0..2], hex[2..] });
    const writes = struct {
        fn writes(a: Allocator, d: Io.Dir, e: *std.process.Environ.Map, file: []const u8, at: []const u8) !bool {
            try d.setTimestamps(std.testing.io, file, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
            try checkedQuietly(run, a, e, at);
            return (try d.statFile(std.testing.io, file, .{})).mtime.nanoseconds != 0;
        }
    }.writes;
    // Another checkout of the same texts finds them all formatted.
    try std.testing.expect(!try writes(arena, tmp.dir, &env, entry, q));
    // Checkouts that differ in a file each write the set once, then neither writes again.
    try tmp.dir.writeFile(io, .{ .sub_path = "p/src/b.kova", .data = "pub fn b() u32 {\n    return 2\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "q/src/c.kova", .data = "pub fn c() u32 {\n    return 3\n}\n" });
    try std.testing.expect(try writes(arena, tmp.dir, &env, entry, p));
    try std.testing.expect(try writes(arena, tmp.dir, &env, entry, q));
    try std.testing.expect(!try writes(arena, tmp.dir, &env, entry, p));
    try std.testing.expect(!try writes(arena, tmp.dir, &env, entry, q));
}

/// `kova check` of the package at `path`, which passes and formats no file.
fn checkedQuietly(comptime run: anytype, arena: Allocator, env: *std.process.Environ.Map, path: []const u8) !void {
    var out: Io.Writer.Allocating = .init(arena);
    var report: Io.Writer.Allocating = .init(arena);
    const args = &.{ "kova", "check", try arena.dupeSentinel(u8, path, 0) };
    try std.testing.expectEqual(0, try run(arena, std.testing.io, env, &out.writer, &report.writer, args));
    try std.testing.expectEqualStrings("", out.written());
}

test "a set past its cap starts again from this build's digests" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const digests: [5]store.Key = .{ @splat(1), @splat(2), @splat(3), @splat(4), @splat(5) };
    var found = [_]store.Key{ digests[4], digests[1], digests[4] };
    const known = [_]store.Key{ digests[0], digests[1], digests[2], digests[3] };
    const all = try Formatted.merge(state.allocator(), &known, &found, 8);
    try std.testing.expectEqualSlices(store.Key, &digests, all);
    try std.testing.expectEqualSlices(store.Key, &digests, try Formatted.merge(state.allocator(), &known, &found, 5));
    const capped = try Formatted.merge(state.allocator(), &known, &found, 4);
    try std.testing.expectEqualSlices(store.Key, &.{ digests[1], digests[4] }, capped);
}

/// The texts this compiler found already formatted, so a build doesn't print again a file it
/// printed unchanged before. Whether a file that parsed is in its formatted form depends
/// only on its text and how it parses (`std`'s own source, or not): a module with a habit
/// isn't formatted at all. Each text is known by its digest, so a digest says the same of
/// its text in any directory, and the set can be out of date but never wrong. The machine
/// store keeps a set per `Owner`, never per directory: a fresh checkout or copy of a package
/// finds the texts another one formatted. A build reads its set once and writes it once,
/// where a file was new to it, as the union of what the store had and what it found, so
/// checkouts with different edits settle: once each has built, none writes again. Two
/// builds writing at once may lose one's digests, which its next build writes again.
/// Only that outcome is kept; a missing or unusable store formats every file.
const Formatted = struct {
    store: ?store.Store = null,
    arena: Allocator = undefined,
    set: store.Key = undefined,
    /// The digests the store had, sorted.
    known: []const store.Key = &.{},
    /// The digests of this build's files found formatted, and whether one isn't `known`.
    found: std.ArrayList(store.Key) = .empty,
    new: bool = false,
    /// The build's span index, which hashes each file it reads.
    spans: ?*const Spans = null,

    /// Whose texts a set holds: a package's, by its name, every standalone file's (which
    /// has no name to tell one script from another), or `std`'s own source.
    const Owner = union(enum) { package: []const u8, standalone, std };

    /// The most digests a set keeps (1 MiB): room for the files of several checkouts of a
    /// large package and their recent edits, read whole by every build. The texts of old
    /// edits stay until a write would pass it; that write keeps only its own build's, so
    /// each other checkout formats its files once more, and writes its own back.
    const cap = 1 << 15;

    fn open(arena: Allocator, io: Io, env: *const std.process.Environ.Map, formatting: Formatting, owner: Owner) Formatted {
        if (formatting == .off) return .{};
        const s = store.Store.open(io, env) orelse return .{};
        var k = store.KeyBuilder.init(compiler, "formatted texts", "2");
        k.add(@tagName(owner));
        if (owner == .package) k.add(owner.package);
        const set = k.finish();
        const bytes = s.get(arena, set, cap * @sizeOf(store.Key)) orelse "";
        const known = std.mem.bytesAsSlice(store.Key, bytes[0 .. bytes.len - bytes.len % @sizeOf(store.Key)]);
        return .{ .store = s, .arena = arena, .set = set, .known = known };
    }

    fn digest(src: *const diag.Source) store.Key {
        return @import("spans.zig").textDigest(src);
    }

    /// The digest the span index already took, else the text hashed now.
    fn digestOf(f: *const Formatted, src: *const diag.Source) store.Key {
        return if (f.spans) |s| s.digest(src) orelse digest(src) else digest(src);
    }

    fn has(f: *const Formatted, d: store.Key) bool {
        return std.sort.binarySearch(store.Key, f.known, d, order) != null;
    }

    fn order(x: store.Key, y: store.Key) std.math.Order {
        return std.mem.order(u8, &x, &y);
    }

    fn less(_: void, x: store.Key, y: store.Key) bool {
        return order(x, y) == .lt;
    }

    /// Writes the set where a file was new to it.
    fn close(f: *Formatted) void {
        const s = f.store orelse return;
        defer s.close();
        if (!f.new) return;
        const set = merge(f.arena, f.known, f.found.items, cap) catch return;
        s.put(f.set, std.mem.sliceAsBytes(set));
    }

    /// The sorted union of `known`, sorted, and `found`, sorted here, if it has at most
    /// `most` digests, else `found`'s alone (at most `most` of them). Starting again, not
    /// dropping some of `known`'s, keeps two checkouts from dropping each other's every build.
    fn merge(arena: Allocator, known: []const store.Key, found: []store.Key, most: usize) ![]const store.Key {
        std.mem.sort(store.Key, found, {}, less);
        var n: usize = 0;
        for (found) |d| {
            if (n > 0 and order(found[n - 1], d) == .eq) continue;
            found[n] = d;
            n += 1;
        }
        const mine = found[0..n];
        var out: std.ArrayList(store.Key) = try .initCapacity(arena, mine.len + known.len);
        var i: usize = 0;
        for (known) |d| {
            while (i < mine.len and order(mine[i], d) == .lt) : (i += 1) out.appendAssumeCapacity(mine[i]);
            if (i < mine.len and order(mine[i], d) == .eq) continue;
            out.appendAssumeCapacity(d);
        }
        out.appendSliceAssumeCapacity(mine[i..]);
        return if (out.items.len <= most) out.items else mine[0..@min(n, most)];
    }
};

/// Formats `unit`, a file that parsed, as `formatting` says: a file `.write` rewrites is
/// `sub_path` in `dir`, the directory `path`, and `unit` is then its new text's.
fn formatUnit(arena: Allocator, io: Io, out: *Io.Writer, dir: Io.Dir, path: []const u8, sub_path: []const u8, diags: *diag.List, unit: *checker.Unit, formatting: Formatting, lexed: ?lexer.Lexed, scratch: *std.heap.ArenaAllocator, formatted: *Formatted, rewrite: ?*RewriteProbe) !void {
    defer _ = scratch.reset(.retain_capacity);
    const src = unit.src;
    const digest = if (formatted.store != null) d: {
        const d = formatted.digestOf(src);
        if (formatted.has(d)) return formatted.found.append(arena, d);
        break :d d;
    } else null;
    switch (try format.formatChecked(arena, src, unit.file, lexed, scratch.allocator())) {
        .unchanged => if (digest) |d| {
            try formatted.found.append(arena, d);
            formatted.new = true;
        },
        .bug => try diags.add(src, 0, "formatter-bug", "the formatter's text for this file failed its own check, so the file was left as it is", bug_report.report ++ "; the file is checked as it is"),
        .changed => |new| switch (formatting) {
            .off => unreachable,
            .report => try reportUnformatted(arena, diags, src, new.src.text),
            .write => {
                try @import("../result_hashes.zig").noteFormatted(src, unit.file, new.src, new.file);
                try writeRewrite(arena, io, dir, path, sub_path, src.name, new.src.text, rewrite);
                try out.print("formatted  {s}\n", .{src.name});
                unit.* = .{ .src = new.src, .file = new.file, .c = unit.c };
            },
        },
    }
}

/// The build's own files `units`, as the first check had them, for another: each parsed again,
/// its errors already reported, and each `c.h` a new one, holding none of what a check added
/// to the first, over the C read once (`readHeaders`). With `typed`, for a fix checked again
/// (`checkFixes`), its locals' types go where the first's do (`Unit.typed`), so a body only
/// this check reaches has them too.
fn reparsed(arena: Allocator, units: []const checker.Unit, declared: parser.Habits, typed: bool, selection: ?Selection) ![]checker.Unit {
    var reported: diag.List = .{ .arena = arena };
    var firsts: std.ArrayList(*C.Header) = .empty;
    var news: std.ArrayList(*C.Header) = .empty;
    const out = try arena.alloc(checker.Unit, units.len);
    for (units, out) |u, *o| {
        const tokens = (try lexer.tokenize(arena, u.src.text)).tokens;
        const projected = if (selection) |s| try s.project(arena, u.src, tokens) else null;
        const file = if (projected) |selected| try test_selection.parseProjected(arena, u.src, selected, &reported, declared) else try parser.parseIn(arena, u.src, tokens, &reported, declared);
        o.* = .{ .src = u.src, .file = file, .typed = if (typed) u.typed else null };
        const h = u.c orelse continue;
        const k = std.mem.indexOfScalar(*C.Header, firsts.items, h) orelse k: {
            const new = try arena.create(C.Header);
            new.* = h.fresh();
            try firsts.append(arena, h);
            try news.append(arena, new);
            break :k news.items.len - 1;
        };
        o.c = news.items[k];
    }
    return out;
}

fn writeFactsCensus(a: Allocator, io: Io, report: []const u8, path: []const u8, counts: @import("../facts_census.zig").Census) !void {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const file = try std.fmt.allocPrint(a, "{s}/{d}-{x}.json", .{ report, @import("../host/process.zig").id(), &nonce });
    const input = Io.Dir.cwd().realPathFileAlloc(io, path, a) catch path;
    const json = try std.json.Stringify.valueAlloc(a, .{ .input = input, .counts = .{ .checked = counts.checked, .specialized = counts.specialized }, .profile = counts.profile }, .{});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = json });
}

/// `kova check --std=<dir> <dir>`: `std`'s own source, read from `path`, checked as the test
/// "std's own source …" checks it, every file and every body, and formatted as `diagnose`
/// formats a package, and writes or reports its locals' types as `diagnose` does. Its `files`
/// are `std`'s.
pub fn diagnoseStd(arena: Allocator, io: Io, env: *const std.process.Environ.Map, build_target: @import("../target.zig").Target, out: *Io.Writer, path: []const u8, formatting: Formatting, release: bool, replaced: []const Replaced) !?Diagnosed {
    const read = try readStd(arena, io, path);
    const texts = try arena.create(StdTexts);
    for (texts, read, std_files) |*t, r, f| t.* = replacedText(replaced, f.name) orelse r;
    var dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var diags: diag.List = .{ .arena = arena };
    var std_c_read: StdC = .{ .io = io, .env = env, .target = build_target, .texts = texts };
    // Every body read, whatever the texts are: the formatter rewrites each file from its tree.
    var all: StdUnits = .{ .c = &std_c_read, .lazy = false };
    const units = try arena.alloc(checker.Unit, std_files.len);
    var unparsed: std.ArrayList([]const u8) = .empty;
    var fmt_arena: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer fmt_arena.deinit();
    var formatted: Formatted = .open(arena, io, env, formatting, .std);
    defer formatted.close();
    var typed: checker.Typed = .{ .arena = arena };
    for (units, std_files, 0..) |*u, f, k| {
        const before = diags.items.items.len;
        u.* = try all.unit(arena, &diags, k);
        if (diags.items.items.len > before) {
            try unparsed.append(arena, f.name);
        } else if (formatting != .off) {
            try formatUnit(arena, io, out, dir, path, f.name["std/".len..], &diags, u, formatting, null, &fmt_arena, &formatted, null);
            if (replaced.len == 0) u.typed = &typed;
        }
    }
    _ = try checker.check(arena, units, std_modules, &diags, .{ .purpose = .complete, .require_std = true, .every = release, .target = build_target }, "");
    const typing = typed.entries.items.len > 0 and !checker.hasError(diags.items.items);
    if (typing and (formatting != .write or release)) try typed.diagnostics(&diags);
    diag.sort(diags.items.items);
    const sources = try arena.alloc(*const diag.Source, units.len);
    for (units, sources) |u, *x| x.* = u.src;
    const checked: Diagnosed = .{ .module = null, .diags = diag.dropHidden(diags.items.items), .files = sources, .unparsed = unparsed.items };
    if (!typing or formatting != .write or release) return checked;
    const Std = struct {
        arena: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        target: @import("../target.zig").Target,
        path: []const u8,
        dir: Io.Dir,

        pub fn check(p: @This(), a: Allocator, out_: *Io.Writer, texts_: []const Replaced) anyerror!?Diagnosed {
            return diagnoseStd(a, p.io, p.env, p.target, out_, p.path, .off, false, texts_);
        }

        pub fn write(p: @This(), name: []const u8, text: []const u8) !void {
            try writeSource(p.arena, p.io, p.dir, p.path, name["std/".len..], name, text);
        }
    };
    return writeTypes(arena, out, &typed, .empty, checked, Std{ .arena = arena, .io = io, .env = env, .target = build_target, .path = path, .dir = dir });
}

/// Reports a file that isn't in its formatted form, at the first line that differs, and
/// shows that line's change alone with the count of the others: the fix is to run the
/// formatter, so a whole diff is text no one applies by hand.
fn reportUnformatted(arena: Allocator, diags: *diag.List, src: *const diag.Source, formatted: []const u8) !void {
    const lines = try diff.diff(arena, src.text, formatted);
    var line: u32 = @intCast(src.line_starts.len);
    var old_line: u32 = 1;
    for (lines) |l| {
        if (l.kind != .same) {
            line = @min(old_line, line);
            break;
        }
        old_line += 1;
    }
    var detail: Io.Writer.Allocating = .init(arena);
    try diff.writeFirstChange(&detail.writer, lines, "    ");
    if (detail.written().len == 0) try detail.writer.writeAll("    (only the line endings differ: each line ends in `\\n`, and the file in one)\n");
    try diags.addDetail(src, src.line_starts[line - 1], "format", "this file is not formatted", "run `kova check` or `kova test` without `--release`, which rewrites it like this:", detail.written());
}

fn checkWithFixture(arena: Allocator, units: []const checker.Unit, mods: []const []const u8, diags: *diag.List, opts: checker.CheckOptions, library: []const u8) !?C.Module {
    const fixtures = @import("../seam_wire.zig");
    if (fixtures.active) |sink| return checkRecording(arena, sink, units, mods, diags, opts, library);
    return checker.check(arena, units, mods, diags, opts, library);
}

noinline fn checkRecording(arena: Allocator, sink: *@import("../seam_wire.zig").Sink, units: []const checker.Unit, mods: []const []const u8, diags: *diag.List, opts: checker.CheckOptions, library: []const u8) !?C.Module {
    const front = @import("front_fixture.zig");
    const index = sink.front;
    front.record(sink, units, mods, opts, library, diags.items.items) catch |err| {
        @import("../seam_wire.zig").failed(sink.*, "front.failed", err);
        return checker.check(arena, units, mods, diags, opts, library);
    };
    var declarations: front.Declarations = .{ .sink = sink.*, .index = index };
    var checking = opts;
    checking.declarations = declarations.observer();
    const module = try checker.check(arena, units, mods, diags, checking, library);
    front.result(sink.*, index, module != null, diags.items.items) catch |err| @import("../seam_wire.zig").failed(sink.*, "diagnostics.failed", err);
    return module;
}
