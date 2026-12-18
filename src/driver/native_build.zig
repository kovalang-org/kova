//! Build, link and launch native executables.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const arena_backing = @import("../arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const native_protocol = @import("../native/report.zig");
const native_target = @import("../native/machine.zig");
const static_link = @import("../native/static_link.zig");
const static_closure = @import("../native/static_closure.zig");
const io_backend = @import("../io_backend.zig");
const C = @import("../checked.zig");
const package = @import("../package.zig");
const temp = @import("../host/temp.zig");
const cflags = @import("../cflags.zig");
const c_tools = @import("../c_tools.zig");
const objects = @import("../objects.zig");
const diag = @import("../diag.zig");
const store = @import("../store.zig");
const std_c = @import("../std_c.zig");
const std_c_slots = @import("../std_c_slots.zig");
const io_failure = @import("../io_failure.zig");
const launch = @import("../host/launch.zig");
const host = @import("../host/target.zig");
const Target = @import("../target.zig").Target;
const Static = @import("../precompiled.zig").Static;
const Bundled = @import("c_build.zig").Bundled;
const NativeRuntime = @import("c_build.zig").NativeRuntime;
const cCompiler = @import("c_build.zig").cCompiler;
const startable = @import("c_build.zig").startable;
const cantStart = @import("c_build.zig").cantStart;
const packageObjects = @import("c_build.zig").packageObjects;
const symbolsOf = @import("c_build.zig").symbolsOf;
const runtimeMissing = @import("c_build.zig").runtimeMissing;
const withoutStdHeaders = @import("c_build.zig").withoutStdHeaders;
const linkFailed = @import("link_report.zig").linkFailed;
const duplicates = @import("link_report.zig").duplicates;
const Defining = @import("link_report.zig").Defining;
const takenMembers = @import("link_report.zig").takenMembers;
const withMembers = @import("link_report.zig").withMembers;
const withoutWhyLoad = @import("link_report.zig").withoutWhyLoad;
const object_symbols = @import("../object_symbols.zig");
const shownFile = @import("../c_header_table.zig").shownFile;
const streamOutput = @import("package_io.zig").streamOutput;
const writeTemp = @import("package_io.zig").writeTemp;

pub const linux_cli = host.linux;

pub const native_cc = @import("../system_cc.zig");

pub fn usesProgramC(module: C.Module, c: package.CBuild) bool {
    if (c.sources.len != 0 or c.libs.len != 0) return true;
    for (module.c_headers) |h| if (!h.in_std) return true;
    return false;
}

pub fn hasProgramExports(module: C.Module) bool {
    for (module.localFunctions()) |f| if (!f.in_std and f.reached and f.exported != null and f.exported.?.header) return true;
    return false;
}

const NativeCc = union(enum) {
    declined: ?native_protocol.Reason,
    failed,
    built: struct {
        objects: Bundled,
        fragments: usize,
        library_roots: []const []const u8 = &.{},
        library_private_heap: bool = false,
    },
};

/// Core's emitted fragments.
pub const CoreCode = []const @import("../image/image.zig").Fragment;

/// Links `core` with C through the system C driver, for `target`. For the host, the host's C
/// compiler links beside the host's C library, glibc, with the install's runtime object
/// (`gnuRuntime`); none of the objects comes from the musl bundle. For a program or test runner
/// for another Linux, Clang builds every object, the runtime too, and LLD links them with the
/// bundle's heap and musl into a static executable (`Cross`). For macOS, on a Mac, a program or
/// its tests: the C driver links a Mach-O object with the install's archives of the runtime and
/// `std`'s C (`Darwin`) and `libSystem`, through Apple's linker. Under a sanitizer the runtime
/// is compiled per build, with it, on either OS. A library is
/// compiled alone here, its objects given back for `library.zig` to join. The sanitizer
/// mode keys the C objects, instruments Kova and reaches the link.
pub fn compileNativeCc(a: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, all: C.Module, packages: package.PackageRows, c: package.CBuild, release: bool, build: *objects.BuildDir, exe: []const u8, target: Target, entry: native_cc.Entry, runtime: NativeRuntime, core: CoreCode) !NativeCc {
    return compileWith(a, io, env, out, all, packages, c, release, build, exe, target, entry, runtime, core) catch |err| switch (err) {
        // Its file looked startable (`startable`), and the system can't run it: the C
        // compiler is the one program a build starts.
        error.InvalidExe => {
            try cantStart(env, out, systemCompiler(io, env, release, runtime, target), "the system can't run it: it is neither a program for this machine nor a script");
            return .failed;
        },
        else => |e| return e,
    };
}

/// Development images trace named frames; a C library's entries do not. The
/// runtime built beside the image passes its callbacks a frame exactly when
/// this holds.
pub fn traces(release: bool, library: bool) bool {
    return !release and !library;
}

/// The C compiler a build for `target` runs, before `startable` roots a relative path.
pub fn systemCompiler(io: Io, env: *const std.process.Environ.Map, release: bool, runtime: NativeRuntime, target: Target) []const u8 {
    return if (runtime == .sanitized or !target.eql(host.target)) native_cc.clangCompiler(env.get("CC"), runtime.sanitizer() == .thread) else cCompiler(io, env, release, .none);
}

fn compileWith(a: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, all: C.Module, packages: package.PackageRows, c: package.CBuild, release: bool, build: *objects.BuildDir, exe: []const u8, target: Target, entry: native_cc.Entry, runtime: NativeRuntime, core: CoreCode) !NativeCc {
    const library = entry == .library;
    const cross = !target.eql(host.target);
    std.debug.assert(!cross or (entry != .library and runtime != .sanitized));
    const macos = target.os == .macos;
    const checked_heap = runtime == .checked_heap;
    // The install carries no runtime for a library under the checking heap: a Mac refuses one,
    // Linux compiles it below.
    const checked_library = library and checked_heap;
    if (macos and checked_library) {
        try out.print("error[not-supported]: kova builds no C library for {f} under the checking heap: build it without `{s}`\n", .{ target, native_protocol.checked_heap });
        return .failed;
    }
    // A sanitized build compiles the runtime and `std`'s C with the sanitizer, not from the
    // install's archives.
    const darwin: ?Darwin = if (macos and runtime != .sanitized) (try Darwin.of(a, io, out, target, cross, release, runtime, library)) orelse return .failed else null;
    const std_calls: [std_c_slots.modules.len]bool = if (env.get(native_protocol.every_std_c) != null) @splat(true) else std_c.called(all);
    const std_called = std.mem.indexOfScalar(bool, &std_calls, true) != null;
    const module = try withoutStdHeaders(a, all, &std_calls);
    const eligibility = try io_backend.select(a, module, switch (entry) {
        .program => .program,
        .tests => .tests,
        .library => .library,
    }, target);
    var scratch = std.heap.ArenaAllocator.init(arena_backing.allocator);
    defer scratch.deinit();
    const code = scratch.allocator();
    const sanitizer_mode = runtime.sanitizer();
    const prepared: native_cc.Prepared = .{ .fragments = core };
    if (entry == .tests and prepared.fragments.len == 0) return .{ .declined = null };
    const side_module = try native_cc.sideModule(a, module);
    for (std_calls, 0..) |called, m| if (called) {
        _ = (try io_failure.at(.{ .cache = .{ .name = "std-c", .dir = (try store.cachePath(a, env, "std-c")).? } }, std_c.dir(a, io, env, m))).?;
    };
    const chosen = systemCompiler(io, env, release, runtime, target);
    var chosen_words = std.mem.tokenizeScalar(u8, chosen, ' ');
    const program = chosen_words.next().?;
    var clang_path: [std.fs.max_path_bytes]u8 = undefined;
    if (runtime == .sanitized and c_tools.findProgram(io, env, program, &clang_path) == null) {
        try out.print("error: the native sanitizer runtime needs `{s}` on the PATH: install clang, or leave out the sanitizer flag\n", .{program});
        return .failed;
    }
    const other: ?Cross = if (cross) (try Cross.of(a, io, env, out, target, program, c, checked_heap)) orelse return .failed else null;
    // The rooted compiler: its absolute path is what the object cache keys and stamps.
    const compiler = (try startable(a, io, env, out, chosen)) orelse return .failed;
    var cc: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    while (words.next()) |word| try cc.append(a, word);
    const c_build: cflags.Build = .{
        .cc = cc.items,
        .target = if (other) |x| x.flags else if (macos) &cflags.macos else &.{},
        .release = release,
        .sanitizer = sanitizer_mode,
        .library = library,
        .checked_heap = checked_heap,
        .bundled_heap = other != null and !checked_heap,
        // The runtime passes Kova's callbacks a trace frame only where the code records frames.
        .traced = traces(release, library),
        .io_auto = eligibility == .eligible,
    };
    var cache: objects.Objects = .init(a, io, env, build);
    var ns, const package_objs, const defining = (try packageObjects(a, io, out, side_module, packages, c, compiler, try c_build.sides(a), try c_build.sources(a), &cache)) orelse return .failed;
    var object: Io.Writer.Allocating = .init(code);
    // The runtime, under its own names: the install's, macOS's archive or a glibc host's
    // object; else, under a sanitizer, for another Linux or on a host of another C library (a
    // `kova` built for musl, which carries no glibc object), for a library under the checking
    // heap or asked for by a probe (`native_protocol.runtime_source`), compiled here from its
    // source.
    const shipped_gnu = !cross and runtime != .sanitized and !checked_library and host.libc == .gnu and env.get(native_protocol.runtime_source) == null;
    const runtime_obj = if (darwin) |d| d.runtime else if (shipped_gnu) (try gnuRuntime(a, io, out, target, c_build)) orelse return .failed else compiled: {
        var runtime_source: Io.Writer.Allocating = .init(a);
        try native_cc.runtimeSource(&runtime_source.writer, sanitizer_mode);
        break :compiled (try ccSupportObject(a, io, out, &cache, try c_build.runtime(a), "native-runtime.c", runtime_source.written())) orelse return .failed;
    };
    const runtime_symbols = runtimeSymbols(a, io, runtime_obj, darwin != null) catch |err| switch (err) {
        error.InvalidRuntime => {
            try out.print("error: the runtime for {f} isn't {s} kova reads (`{s}`): reinstall kova\n", .{ target, if (darwin != null) "an archive" else "an object", runtime_obj });
            return .failed;
        },
        else => |e| return e,
    };
    if (try runtimeClash(a, out, runtime_symbols, module, packages, defining, &ns, library)) return .failed;
    const laid: native_cc.Prepared = .{ .fragments = (try layoutSeeded(a, env, out, target.arch, macos, prepared.fragments)) orelse return .failed };
    native_cc.writeObject(code, laid, target, &ns, sanitizer_mode, &object.writer) catch |err| switch (err) {
        error.Unsupported => @panic("core: admitted C object could not be written"),
        error.InvalidImage => {
            try out.writeAll("error[native-link]: cannot write the native Kova object (InvalidImage); " ++ bug_report.report ++ "\n");
            return .failed;
        },
        else => return err,
    };
    const std_objs: []const []const u8 = if (darwin) |d|
        (if (std_called) try a.dupe([]const u8, &.{d.std_c}) else &.{})
    else if (std_called)
        try std_c.moduleObjects(a, io, env, out, &std_calls, c_build, if (other) |x| x.join else if (macos) &cflags.macos else &.{}, build) orelse return .failed
    else
        &.{};
    // The objects whose C names `duplicates` checks: the program's C, `std`'s it links and
    // its own object, whose definitions, as its exports, count against its C's, `std`'s and
    // its libraries'. One it can't read is kova's own bug, which the link finds.
    const checked: []const Defining = if (defining.len == 0 and c.libs.len == 0 and !std_called) &.{} else checked: {
        const own_symbols = object_symbols.object(a, object.written()) catch |err| switch (err) {
            error.InvalidObject => &.{},
            else => |e| return e,
        };
        const std_defining = if (!std_called) &.{} else stdDefining(a, io, &std_calls, std_objs, darwin != null) catch |err| switch (err) {
            error.InvalidStdArchive => {
                try out.print("error: the installed runtime for {f} isn't an archive kova reads (`{s}`): reinstall kova\n", .{ target, std_objs[0] });
                return .failed;
            },
            else => |e| return e,
        };
        break :checked try std.mem.concat(a, Defining, &.{ defining, std_defining, &.{.{ .by = .kova, .symbols = own_symbols }} });
    };
    if ((checked.len != 0 or module.c_headers.len != 0) and try duplicates(a, out, module, packages, checked, core)) return .failed;
    const obj_path = if (library) exe else try std.fs.path.join(a, &.{ build.path, "kova-code.o" });
    try writeTemp(io, obj_path, object.written());
    // The C compiler of a runtime compiled here, or its flags, may refuse the epoll backend
    // chosen for it; the install's never does.
    const refused: ?io_backend.Refusal = if (c_build.io_auto) io_backend.Refusal.of(runtime_symbols) else null;
    const support = try std.mem.concat(a, []const u8, &.{ &.{runtime_obj}, std_objs });
    var built: NativeCc = .{ .built = .{
        .objects = .{ .package = package_objs, .std = support },
        .fragments = prepared.fragments.len,
    } };
    if (library) {
        var roots: std.ArrayList([]const u8) = .empty;
        try native_cc.appendExportRoots(a, &roots, prepared, &ns, true, false);
        // ELF's first partial link discards unused runtime sections before
        // package C joins it. Root the compiler's private table only for a
        // reference from that C; elfObject then makes the definition local.
        package_c: for (defining) |obj| {
            for (obj.symbols) |sym| {
                if (sym.kind == .undefined and std.mem.eql(u8, sym.name, "__start_kova_stack")) {
                    try roots.append(a, "-Wl,--undefined=__start_kova_stack");
                    break :package_c;
                }
            }
        }
        built.built.library_roots = roots.items;
        built.built.library_private_heap = shipped_gnu;
        return built;
    }
    var link: std.ArrayList([]const u8) = .fromOwnedSlice(try c_build.link(a));
    if (macos) {
        // Exports are kept by their symbols (`N_NO_DEAD_STRIP`), not by linker flags.
        try link.append(a, "-Wl,-dead_strip");
        // The members of static libraries the link takes, for `duplicates`.
        if (c.libs.len != 0) try link.append(a, "-Wl,-why_load");
    } else {
        try native_cc.appendExportRoots(a, &link, prepared, &ns, false, other == null);
        try link.appendSlice(a, native_cc.executable_link_flags);
        if (other == null) try link.append(a, native_cc.executable_kind);
    }
    if (other) |x| {
        try link.appendSlice(a, x.link);
        try link.appendSlice(a, &.{ "-o", exe, x.start, obj_path, runtime_obj });
    } else try link.appendSlice(a, &.{ "-o", exe, obj_path, runtime_obj });
    try link.appendSlice(a, package_objs);
    try link.appendSlice(a, std_objs);
    if (other) |x| try link.appendSlice(a, x.archives) else {
        for (c.libs) |l| try link.append(a, try std.fmt.allocPrint(a, "-l{s}", .{l.name}));
        // macOS's `libm` is `libSystem`, which the driver links.
        if (!macos) try link.appendSlice(a, &cflags.libm);
    }
    var linked = try temp.run(a, io, .{ .argv = link.items });
    if (@import("../seam_wire.zig").active) |sink| if (other == null)
        @import("system_fixture.zig").record(sink, .{
            .request = .{ .target = target, .sanitizer = sanitizer_mode, .checked_heap = checked_heap, .entry = entry },
            .fragments = laid.fragments,
            .ns = &ns,
            .object = object.written(),
            .argv = link.items,
            .driver = cc.items.len,
            .output = exe,
            .kova = obj_path,
            .runtime = runtime_obj,
            .package = package_objs,
            .defining = defining,
            .std_objs = std_objs,
            .std_calls = &std_calls,
            .std_archive = darwin != null,
            .linked = linked,
        });
    // The static library members the link took, by Apple's `-why_load`: Apple's linker only
    // warns of a name one defines that the program or another defines too, or says nothing
    // where dead stripping drops both, where GNU ld and LLD refuse it (`linkFailed`).
    const taken = if (macos and c.libs.len != 0) taken: {
        const report = try std.mem.concat(a, u8, &.{ linked.stdout, linked.stderr });
        linked.stdout = try withoutWhyLoad(a, linked.stdout);
        linked.stderr = try withoutWhyLoad(a, linked.stderr);
        break :taken report;
    } else "";
    if (!linked.term.success()) {
        if (try runtimeMissing(a, compiler, linked.stderr)) |e| {
            try out.print("{s}\n{s}", .{ e, linked.stderr });
            return .failed;
        }
        if (!try linkFailed(a, env, out, module, packages, c, linked, runtime.sanitizer(), checked))
            try out.print("error[c-link]: cannot link the native program\n{s}{s}", .{ linked.stdout, linked.stderr });
        return .failed;
    }
    if (taken.len != 0) {
        const members = try takenMembers(a, io, taken, c.libs);
        if (members.len != 0 and try duplicates(a, out, module, packages, try withMembers(a, checked, members), core)) {
            Io.Dir.cwd().deleteFile(io, exe) catch {};
            return .failed;
        }
    }
    if (entry == .program) try @import("c_build.zig").writeIoNote(out, eligibility, packages);
    if (refused) |r| try r.note(out, chosen);
    return built;
}

/// Where the program, or the library if `library`, links the runtime `runtime` (its defined C
/// names, `runtimeSymbols`) under the runtime's own names (by decision, [Run paths] in
/// `src/design/build.md`): each link symbol of the program the runtime defines too, as a
/// `c-name` error on `out` at the program's place for it; whether there is one. Else `ns`
/// stops renaming the runtime's names, which the image calls by them: what `ns` reserved of
/// them are spellings no object links (a `c.h` macro, typedef or constant, a word of a side
/// file's text), which can't meet the runtime's symbols. Names the image defines itself, as
/// bridges and test entries, are renamed with their uses.
fn runtimeClash(a: Allocator, out: *Io.Writer, runtime: []const object_symbols.Symbol, module: C.Module, packages: package.PackageRows, linked: []const Defining, ns: *@import("../c_namespace.zig").Namespace, library: bool) !bool {
    // Checked even when `ns` reserved nothing: it never sees the side objects' symbols, and a
    // Mach-O asm label's `_kova_` in a side file's text isn't a word it reserves.
    var kept: std.StringHashMapUnmanaged(void) = .empty;
    for (runtime) |s| try kept.put(a, s.name, {});
    // Each clash once, at the first place found, in this order: the export, the C source
    // that defines it, its declaration in a `c.h`, the C source that only uses it, the `c.h`
    // whose side file links it.
    var found: std.StringHashMapUnmanaged(void) = .empty;
    var diags: diag.List = .{ .arena = a };
    const why = try diags.print("kova's runtime has too, and a {s} links the runtime with its names as they are, so the link can't tell the two apart", .{if (library) "library" else "program"});
    const prefix = "the C names of kova's runtime all start with `kova_`, and one without that prefix never clashes with them";
    for (module.localFunctions()) |f| if (f.exported) |x| if (x.header) {
        if (!try clashes(a, &kept, &found, f.name)) continue;
        const l = x.at;
        try diags.items.append(a, .{
            .name = "c-name",
            .file = l.file,
            .line = l.line,
            .col = l.col,
            .line_text = x.line_text,
            .message = try diags.print("`{s}`, the C name of this export, is one {s}", .{ f.name, why }),
            .fix = try diags.print("rename the function: {s}", .{prefix}),
        });
    };
    try sourceClashes(a, &diags, &kept, &found, linked, .defines, why, prefix);
    for (module.c_headers) |h| {
        // By the symbol the link knows it by: an asm label's, else its name. One the header
        // defines `static` or `inline` has none of its own; a call to it the C compiler
        // leaves out of line is in an object's symbols.
        const t = h.table;
        for (t.functions.keys(), t.functions.values()) |name, f| if (!f.defined or listed(t.symbols, name)) if (try clashes(a, &kept, &found, f.symbol)) {
            try diags.items.append(a, try headerClash(a, &diags, packages, h, f.at, try shownFile(a, h.path, h.shown, f.at.file), if (std.mem.eql(u8, name, f.symbol))
                try diags.print("`{s}`, a C name `{s}` declares, is one {s}", .{ name, h.shown, why })
            else
                try diags.print("`{s}`, the symbol `{s}` gives `{s}` by an asm label, is one {s}", .{ f.symbol, h.shown, name, why }), prefix));
        };
        for (t.globals.keys(), t.globals.values()) |name, g| if (g.symbol) |symbol| if (try clashes(a, &kept, &found, symbol)) {
            try diags.items.append(a, try headerClash(a, &diags, packages, h, g.at, try shownFile(a, h.path, h.shown, g.at.file), if (std.mem.eql(u8, name, symbol))
                try diags.print("`{s}`, a C name `{s}` declares, is one {s}", .{ name, h.shown, why })
            else
                try diags.print("`{s}`, the symbol `{s}` gives `{s}` by an asm label, is one {s}", .{ symbol, h.shown, name, why }), prefix));
        };
    }
    try sourceClashes(a, &diags, &kept, &found, linked, .uses, why, prefix);
    // What only the C compiler saw of a `c.h`, through a branch kova's reader didn't take.
    for (linked) |o| if (o.by == .side) for (o.symbols) |sym| if (try clashes(a, &kept, &found, sym.name)) {
        const h = o.by.side;
        try diags.items.append(a, try headerClash(a, &diags, packages, h, h.asked, h.asked.file, try diags.print("`{s}`, a C name the C kova compiles to call `{s}`'s inline functions links, is one {s}", .{ sym.name, h.shown, why }), prefix));
    };
    if (diags.items.items.len != 0) {
        try diag.render(out, diags.items.items);
        return true;
    }
    var names = kept.keyIterator();
    while (names.next()) |name| _ = ns.aliases.remove(name.*);
    return false;
}

/// The `kova_` names the runtime at `path` defines: an archive's by its index (macOS's install),
/// else an object's (Linux's install, or one compiled here, whose sanitizer's own names, as
/// `___asan_globals_registered`, each object of the program defines too).
fn runtimeSymbols(a: Allocator, io: Io, path: []const u8, archive: bool) ![]const object_symbols.Symbol {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    var defined: std.ArrayList(object_symbols.Symbol) = .empty;
    if (archive) {
        const parsed = @import("../native/ar.zig").open(a, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRuntime,
        };
        for (parsed.index) |entry| if (std.mem.eql(u8, entry.name.scope, "C") and own(entry.name.spelling)) try defined.append(a, .{ .name = entry.name.spelling, .kind = .strong });
        return defined.items;
    }
    const symbols = object_symbols.object(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidObject => return error.InvalidRuntime,
    };
    for (symbols) |s| if (s.kind != .undefined and own(s.name)) try defined.append(a, s);
    return defined.items;
}

fn own(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "kova_");
}

/// `std`'s C the program links, `objs`, as one `Defining` for each module whose C it calls
/// (`calls`), by what it defines: on Linux each such module's object, in `std_c_slots.modules`'
/// order; on macOS (`archive`) the install's archive of every module, whose index names
/// what its members define, each name the module's whose namespace holds it (`kova_<id>_*`,
/// `kova__<id>_*`, `<id>` its path with `_` for `/`), as no other module's C defines one.
/// The archive's other modules aren't linked, as on Linux: the linker takes none of their
/// members, which the program's names don't ask for.
fn stdDefining(a: Allocator, io: Io, calls: []const bool, objs: []const []const u8, archive: bool) ![]const Defining {
    var out: std.ArrayList(Defining) = .empty;
    if (!archive) {
        var k: usize = 0;
        for (calls, 0..) |called, m| if (called) {
            try out.append(a, .{ .by = .{ .std = std_c_slots.modules[m] }, .symbols = try symbolsOf(a, io, objs[k]) });
            k += 1;
        };
        return out.items;
    }
    const bytes = try Io.Dir.cwd().readFileAlloc(io, objs[0], a, .unlimited);
    const index = (@import("../native/ar.zig").open(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidStdArchive,
    }).index;
    var ids: [std_c_slots.modules.len][]u8 = undefined;
    for (&ids, std_c_slots.modules) |*id, module| {
        id.* = try a.dupe(u8, module);
        std.mem.replaceScalar(u8, id.*, '/', '_');
    }
    var names: [std_c_slots.modules.len]std.ArrayList(object_symbols.Symbol) = @splat(.empty);
    for (index) |entry| if (std.mem.eql(u8, entry.name.scope, "C")) {
        const name = entry.name.spelling;
        const rest = if (std.mem.startsWith(u8, name, "kova__")) name["kova__".len..] else if (std.mem.startsWith(u8, name, "kova_")) name["kova_".len..] else continue;
        // The module of the longest id before a `_`.
        var of: ?usize = null;
        for (ids, 0..) |id, m| if (rest.len > id.len and std.mem.startsWith(u8, rest, id) and rest[id.len] == '_' and (of == null or id.len > ids[of.?].len)) {
            of = m;
        };
        if (of) |m| if (calls[m]) try names[m].append(a, .{ .name = name, .kind = .strong });
    };
    for (calls, names, std_c_slots.modules) |called, n, module| if (called) try out.append(a, .{ .by = .{ .std = module }, .symbols = n.items });
    return out.items;
}

fn listed(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Whether `name` is one of the archive's, `kept`, not yet in `found`; then it is.
fn clashes(a: Allocator, kept: *const std.StringHashMapUnmanaged(void), found: *std.StringHashMapUnmanaged(void), name: []const u8) !bool {
    if (!kept.contains(name)) return false;
    return !(try found.getOrPut(a, name)).found_existing;
}

/// Each clash of `linked`'s C sources that define, or only use, a name of `kept`.
fn sourceClashes(a: Allocator, diags: *diag.List, kept: *const std.StringHashMapUnmanaged(void), found: *std.StringHashMapUnmanaged(void), linked: []const Defining, role: enum { defines, uses }, why: []const u8, prefix: []const u8) !void {
    for (linked) |o| if (o.by == .source) for (o.symbols) |sym| {
        if ((sym.kind == .undefined) != (role == .uses) or !try clashes(a, kept, found, sym.name)) continue;
        const s = o.by.source;
        try diags.add(s.src, s.at, "c-name", try diags.print("`{s}`, a C name the C source `{s}` {t}, is one {s}", .{ sym.name, s.path, role, why }), if (s.owner.dep)
            try diags.print("`{s}` is its author's C: {s}", .{ s.path, try s.owner.anotherVersion(a) })
        else switch (role) {
            .defines => try diags.print("rename it in `{s}`, and in `c.h` where it declares it: {s}", .{ s.path, prefix }),
            .uses => try diags.print("rename it in `{s}` and in the C that defines it: {s}", .{ s.path, prefix }),
        });
    };
}

/// A clash of `h`'s C at `at`, in `file` as messages name it.
fn headerClash(a: Allocator, diags: *diag.List, packages: package.PackageRows, h: C.CHeader, at: @import("../c_header_table.zig").Where, file: []const u8, message: []const u8, prefix: []const u8) !diag.Diagnostic {
    return .{
        .name = "c-name",
        .file = file,
        .line = at.line,
        .col = at.col,
        .line_text = at.text,
        .message = message,
        .fix = if (packages.get(h.dep)) |dep|
            try diags.print("`{s}` is its author's C: {s}", .{ h.shown, try dep.anotherVersion(a) })
        else
            try diags.print("rename it in `{s}` and in the C that defines it: {s}", .{ h.shown, prefix }),
    };
}

/// The runtime object the host Linux's system link takes, as the install carries it
/// (`precompiled.gnu`), built for the build's mode, I/O backend and checking heap, or for a
/// library, by Zig, so the host's C compiler compiles no runtime; null once it reports that
/// the install lacks it.
fn gnuRuntime(a: Allocator, io: Io, out: *Io.Writer, target: Target, c_build: cflags.Build) !?[]const u8 {
    const precompiled = @import("../precompiled.zig");
    const bin = std.fs.path.dirname(try std.process.executablePathAlloc(io, a)).?;
    const variant: precompiled.Variant = if (c_build.library) .library else if (c_build.checked_heap) .checked_heap else .program;
    const backend: precompiled.IoBackend = if (c_build.io_auto) .auto else .threads;
    const path = try std.fs.path.join(a, &.{ bin, precompiled.gnu.runtime(target.arch, if (c_build.release) .release else .dev, backend, variant) });
    Io.Dir.cwd().access(io, path, .{}) catch {
        try out.print("error: the installed runtime for {f} is missing (`{s}`): reinstall kova\n", .{ target, path });
        return null;
    };
    return path;
}

/// A program or a library for macOS: built on a Mac, whose C driver (`cc`, Apple's Clang)
/// compiles its C and links through Apple's `ld`, with the runtime and `std`'s C as the
/// install's archives (`precompiled.darwin`), not compiled per build. Apple's linker signs it
/// ad hoc, as an arm64 Mac requires to run it. A sanitized build takes neither archive, whose
/// objects aren't instrumented and whose runtime has a heap of its own no sanitizer sees: it
/// compiles both per build, as Linux's sanitized builds do.
const Darwin = struct {
    runtime: []const u8,
    std_c: []const u8,

    /// Null once it reports why it can't: not on a Mac, or an install without the archives.
    /// Under the checking heap the runtime is the archive built with it on from the first
    /// allocation, as on Linux (`gnuRuntime`), since C constructors may call Kova before
    /// `main`. A library's is the archive built for one, with no start-up.
    fn of(a: Allocator, io: Io, out: *Io.Writer, target: Target, cross: bool, release: bool, runtime: NativeRuntime, library: bool) !?Darwin {
        if (cross) {
            try out.print("error[not-supported]: a program with C for {f} links with Apple's linker, on a Mac: build it there; kova here builds programs of pure Kova for {f}\n", .{ target, target });
            return null;
        }
        const darwin = @import("../precompiled.zig").darwin;
        const bin = std.fs.path.dirname(try std.process.executablePathAlloc(io, a)).?;
        const variant: @import("../precompiled.zig").Variant = if (library) .library else if (runtime == .checked_heap) .checked_heap else .program;
        const d: Darwin = .{
            .runtime = try std.fs.path.join(a, &.{ bin, darwin.runtime(if (release) .release else .dev, variant) }),
            .std_c = try std.fs.path.join(a, &.{ bin, darwin.std_c }),
        };
        for ([_][]const u8{ d.runtime, d.std_c }) |path| Io.Dir.cwd().access(io, path, .{}) catch {
            try out.print("error: the installed runtime for {f} is missing (`{s}`): reinstall kova\n", .{ target, path });
            return null;
        };
        return d;
    }
};

/// The system C driver for another Linux than the host's: Clang for that target with the
/// headers, C library and start file of the bundle installed beside `kova`, never the host's
/// (`--sysroot` at the bundle, `-nostdlibinc`, `-nostdlib`), linked by LLD into a static
/// executable with that bundle's heap and musl, as the written route links them.
const Cross = struct {
    /// Every compile's and link's, after the compiler's words: the target and its headers.
    flags: []const []const u8,
    /// A joining link's (`cc -r`) beside those: the target and the linker.
    join: []const []const u8,
    /// The final link's own: the linker, and nothing of the host's.
    link: []const []const u8,
    /// The start file, before every object.
    start: []const u8,
    /// The bundled heap (except under the checking heap), libc and compiler support, after every object.
    archives: []const []const u8,

    /// Null once it reports what the host lacks to build for `target`: Clang, LLD, or a copy
    /// of a system library `c` links.
    fn of(a: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, target: Target, clang: []const u8, c: package.CBuild, checked_heap: bool) !?Cross {
        std.debug.assert(target.os == .linux);
        if (c.libs.len != 0) {
            try out.print("error[not-supported]: this program links the system library `{s}`, and kova has no copy of it for {f}: a program for {f} links only the C library\n", .{ c.libs[0].name, target, target });
            return null;
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (c_tools.findProgram(io, env, clang, &buf) == null) {
            try out.print("error[not-supported]: a program with C for {f} builds with Clang, and there is no `{s}` on the PATH: install Clang (the `clang` package), or set `$CC` to a Clang\n", .{ target, clang });
            return null;
        }
        if (c_tools.findProgram(io, env, "ld.lld", &buf) == null) {
            try out.print("error[not-supported]: a program with C for {f} links with LLD, and there is no `ld.lld` on the PATH: install LLD (the `lld` package)\n", .{target});
            return null;
        }
        const bin = std.fs.path.dirname(try std.process.executablePathAlloc(io, a)).?;
        const arch = target.arch;
        const triple = try std.fmt.allocPrint(a, "--target={s}-linux-musl", .{arch.triple()});
        const flags = try cflags.cross(a, arch.triple(), std.fs.path.dirname(try Static.libc.path(a, bin, arch)).?, try @import("../c_header_profile.zig").linuxIncludes(a, io, arch));
        var archives: std.ArrayList([]const u8) = .empty;
        try archives.append(a, "-Wl,--start-group");
        for (Static.supportArchives(checked_heap)) |input| {
            // Take the allocator as a unit before libc or Zig's weak fallback. Duplicate
            // strong definitions fail the link instead of silently splitting the family.
            if (input == .heap) try archives.append(a, "-Wl,--whole-archive");
            try archives.append(a, try input.path(a, bin, arch));
            if (input == .heap) try archives.append(a, "-Wl,--no-whole-archive");
        }
        try archives.append(a, "-Wl,--end-group");
        return .{
            .flags = flags,
            .join = try a.dupe([]const u8, &.{ triple, "-fuse-ld=lld" }),
            .link = &.{ "-fuse-ld=lld", "-static", "-nostdlib" },
            .start = try Static.crt1.path(a, bin, arch),
            .archives = archives.items,
        };
    }
};

fn ccSupportObject(a: Allocator, io: Io, out: *Io.Writer, cache: *objects.Objects, flags: []const []const u8, name: []const u8, text: []const u8) !?[]const u8 {
    try writeTemp(io, try std.fs.path.join(a, &.{ cache.build.path, name }), text);
    const made = cache.object(a, io, flags, .{ .dir = cache.build.path, .path = name, .text = text }) catch |err| switch (err) {
        error.FileNotFound => {
            try out.print("error: there is no C compiler `{s}`, to build the native runtime support: install one, as `cc`, or set `$CC` to one, as `CC=clang`\n", .{flags[0]});
            return null;
        },
        else => return err,
    };
    return switch (made) {
        .built => |b| b.path,
        .failed => |f| {
            try out.print("error[c-link]: cannot compile native runtime support with `{s}`\n{s}", .{ flags[0], f });
            return null;
        },
    };
}

const NativeBuild = union(enum) { built, failed, declined: native_protocol.Reason };

pub fn writeSpillReport(io: Io, report: *Io.Writer, path: []const u8, spills: *Io.Writer.Allocating) !bool {
    try spills.writer.writeAll("null\n");
    const file = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        try report.print("error: cannot create spill report `{s}` ({s})\n", .{ path, @errorName(err) });
        return false;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, spills.written());
    return true;
}

/// `fragments`, their code moved by `image.padCode` when `KOVA_INTERNAL_LAYOUT_SEED` names a
/// nonzero seed (bench/row_counts.py times a change over several); null after reporting a
/// seed that isn't a number, or one for a Mach-O object (`macho_object`), whose writer starts
/// each function's section at its C name, so a pad before the body can't be written.
fn layoutSeeded(a: Allocator, env: *const std.process.Environ.Map, report: *Io.Writer, arch: @import("../target.zig").Arch, macho_object: bool, fragments: []const @import("../image/image.zig").Fragment) !?[]const @import("../image/image.zig").Fragment {
    const text = env.get("KOVA_INTERNAL_LAYOUT_SEED") orelse return fragments;
    const seed = std.fmt.parseInt(u64, text, 10) catch {
        try report.print("error: KOVA_INTERNAL_LAYOUT_SEED: `{s}` is not a whole number\n", .{text});
        return null;
    };
    if (seed == 0) return fragments;
    if (macho_object) {
        try report.writeAll("error: KOVA_INTERNAL_LAYOUT_SEED: a macOS program with C is not laid out: its object starts each function at its own symbol\n");
        return null;
    }
    return try @import("../image/image.zig").padCode(a, fragments, seed, if (arch == .arm64) 4 else null);
}

// Callers can release `a` before reporting a decline; return only static reasons here.
pub fn linkNativeExecutable(a: Allocator, io: Io, env: *const std.process.Environ.Map, report: *Io.Writer, machine: native_target.Machine, fragments: []const @import("../image/image.zig").Fragment, name: []const u8, release: bool, backend: @import("../precompiled.zig").IoBackend, checked_heap: bool, symbols: bool, storage: static_link.Storage) !NativeBuild {
    if (@import("../seam_wire.zig").active) |sink| return linkRecorded(a, io, env, report, machine, fragments, name, release, backend, checked_heap, symbols, storage, sink);
    return linkNative(a, io, env, report, machine, fragments, name, release, backend, checked_heap, symbols, storage);
}

/// The link, with its archive pulls and placement written beside its link fixture.
noinline fn linkRecorded(a: Allocator, io: Io, env: *const std.process.Environ.Map, report: *Io.Writer, machine: native_target.Machine, fragments: []const @import("../image/image.zig").Fragment, name: []const u8, release: bool, backend: @import("../precompiled.zig").IoBackend, checked_heap: bool, symbols: bool, storage: static_link.Storage, sink: *@import("../seam_wire.zig").Sink) !NativeBuild {
    const placement = @import("../native/placement_receipt.zig");
    const index = sink.link;
    var rows: placement.Rows = .init(@import("../arena_backing.zig").allocator);
    defer rows.out.deinit();
    placement.active = &rows;
    defer placement.active = null;
    const result = try linkNative(a, io, env, report, machine, fragments, name, release, backend, checked_heap, symbols, storage);
    // Only a link that reached its writer has a fixture to sit beside.
    if (sink.link != index) rows.save(sink.*, index);
    return result;
}

fn linkNative(a: Allocator, io: Io, env: *const std.process.Environ.Map, report: *Io.Writer, machine: native_target.Machine, fragments: []const @import("../image/image.zig").Fragment, name: []const u8, release: bool, backend: @import("../precompiled.zig").IoBackend, checked_heap: bool, symbols: bool, storage: static_link.Storage) !NativeBuild {
    const exe = try std.process.executablePathAlloc(io, a);
    const bin = std.fs.path.dirname(exe) orelse return .{ .declined = .{ .text = "cannot locate the installed runtime" } };
    const mode: @import("../precompiled.zig").Runtime = if (release) .release else .dev;
    const inputs = static_link.inputs(machine, mode, backend, checked_heap);
    const interface = try static_closure.Interface.of(a, machine, fragments);
    const laid = (try layoutSeeded(a, env, report, machine.target.arch, false, fragments)) orelse return .failed;

    // The runtime's objects for these names, from the store; the key names everything their
    // bytes depend on: the compiler, the machine, the runtime's flavour, the installed
    // inputs (by path, inode, size, mtime and ctime: an install or an edit changes one) and
    // the names.
    var key = store.KeyBuilder.init(@import("cache_options").compiler, "runtime link", "2");
    for ([_][]const u8{ @tagName(machine.target.arch), @tagName(machine.target.os), @tagName(machine.libc), @tagName(mode), @tagName(backend), if (checked_heap) "checking heap" else "" }) |word| key.add(word);
    interface.hash(&key);
    const stamps = try inputStamps(a, io, bin, inputs.slice());
    if (stamps) |digest| key.add(&digest);
    const k = key.finish();
    const cache = if (stamps != null) store.Store.open(io, env) else null;
    defer if (cache) |c| c.close();
    if (cache) |c| if (c.get(a, k, store.max_payload)) |data| {
        if (static_closure.decode(a, data)) |runtime| return linkWith(a, io, report, machine, laid, runtime, &.{}, name, symbols) else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NativeWire => {}, // unreadable: bind again, and replace it
        }
    };

    // An exact hit needs neither the index nor the archives. Otherwise try
    // the installed per-import masks before binding the archives ourselves.
    const index = try @import("../precompiled.zig").runtimeIndex(a, machine.target, mode, backend);
    var indexed = @import("../native/runtime_index.zig").load(a, io, bin, index, inputs.slice(), checked_heap, @import("cache_options").compiler, interface) catch null;
    if (indexed) |*runtime| {
        defer runtime.mapping.destroy(io);
        return linkWith(a, io, report, machine, laid, runtime.objects, &.{}, name, symbols);
    }

    var bundle = static_link.Bundle.load(a, io, bin, machine, mode, backend, checked_heap, storage) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .declined = .{ .text = "the installed static runtime bundle is missing" } },
        else => {
            try report.print("error[native-link]: cannot read the installed static runtime bundle ({s})\n", .{@errorName(err)});
            return .failed;
        },
    };
    defer bundle.deinit();
    if (@import("../seam_wire.zig").active) |sink|
        @import("link_fixture.zig").archive(sink, bundle, laid, std.fs.path.basename(name), symbols);
    // A link of the names alone that fails links the archives, to fail as it reports.
    const data = (try static_closure.derive(a, &bundle, interface)) orelse
        return linkWith(a, io, report, machine, laid, bundle.crt, bundle.archives, name, symbols);
    const runtime = static_closure.decode(a, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NativeWire => {
            try report.writeAll("error[native-link]: the runtime's bound objects don't read back; " ++ bug_report.report ++ "\n");
            return .failed;
        },
    };
    // Kept only if no input changed while it was read.
    if (cache) |c| if (try inputStamps(a, io, bin, inputs.slice())) |after| if (std.mem.eql(u8, &after, &stamps.?)) c.put(k, data);
    return linkWith(a, io, report, machine, laid, runtime, &.{}, name, symbols);
}

/// The identity of each installed input, null if one is missing.
fn inputStamps(a: Allocator, io: Io, bin: []const u8, inputs: []const []const u8) !?[32]u8 {
    var h: std.crypto.hash.Blake3 = .init(.{});
    for (inputs) |installed| {
        const path = try std.fs.path.join(a, &.{ bin, installed });
        defer a.free(path);
        if (!c_tools.identity(io, &h, path)) return null;
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

fn linkWith(a: Allocator, io: Io, report: *Io.Writer, machine: native_target.Machine, fragments: []const @import("../image/image.zig").Fragment, runtime: []const @import("../native/static_input.zig").Object, archives: []const @import("../native/static_input.zig").Archive, name: []const u8, symbols: bool) !NativeBuild {
    var program = static_link.program(machine, fragments, runtime, archives) catch {
        try report.writeAll("error[native-link]: the native image has no C `main`; " ++ bug_report.report ++ "\n");
        return .failed;
    };
    program.symbols = symbols;
    program.identifier = std.fs.path.basename(name);
    if (@import("../seam_wire.zig").active) |sink|
        @import("link_fixture.zig").bound(sink, machine, fragments, runtime, archives, program.identifier, symbols);
    var image: Image = .{ .a = a, .write_file = @import("../native/writer.zig").fileWriter(machine), .program = program };
    return image.output(a, io, report, name);
}

/// A written executable, streamed to its output as it is written, not through a copy in
/// memory; a link issue, found before the first byte, leaves the old file.
const Image = struct {
    a: Allocator,
    write_file: native_target.FileWriter,
    program: native_target.FileProgram,
    issue: ?native_target.LinkIssue = null,

    pub fn write(image: *Image, out: *Io.Writer) native_target.FileError!bool {
        image.issue = try image.write_file(image.a, image.program, out);
        return image.issue == null;
    }

    fn output(image: *Image, a: Allocator, io: Io, report: *Io.Writer, name: []const u8) !NativeBuild {
        _ = streamOutput(a, io, name, .executable_file, image) catch |err| switch (err) {
            error.InvalidObject, error.InvalidImage, error.UnsupportedObject, error.UnsupportedStorage, error.UnsupportedFixup => {
                try report.print("error[native-link]: cannot link the native image ({s}); " ++ bug_report.report ++ "\n", .{@errorName(err)});
                return .failed;
            },
            else => |e| return e,
        };
        if (image.issue) |problem| switch (problem) {
            .undefined_symbol => |sym| {
                try report.print("error[native-link]: no definition for `{s}::{s}`; " ++ bug_report.report ++ "\n", .{ sym.scope, sym.spelling });
                return .failed;
            },
            .duplicate_symbol => |sym| {
                try report.print("error[native-link]: duplicate definition of `{s}::{s}`; " ++ bug_report.report ++ "\n", .{ sym.scope, sym.spelling });
                return .failed;
            },
            .unsupported_relocation => |relocation| {
                try report.print("error[native-link]: an input needs the relocation `{s}`, which kova's linker doesn't write; " ++ bug_report.report ++ "\n", .{relocation});
                return .failed;
            },
            .branch_range => |bytes| {
                try report.print("error[target-limit]: the image has {d} MiB of code, past the 128 MiB a direct arm64 branch spans; kova doesn't write the veneers that would bridge it\n", .{bytes >> 20});
                return .failed;
            },
        };
        return .built;
    }
};

/// Compiles the program in a temporary directory and runs it with `args`, with the
/// standard streams of `kova`, under `name`, its first argument, as `kova build` names it.
/// Returns its exit status, or 128 plus the signal number if only the child died by signal.
/// If `kova` also caught a signal, `Temp` re-raises it unless the child exited normally.
/// A build failure is reported on `out` and returns 1. A `runner`, the words of a command
/// that runs a program for another target here (an emulator, a remote host), comes first,
/// then the program's path and `args`.
pub fn runExecutable(arena: Allocator, io: Io, out: *Io.Writer, dir_path: []const u8, exe_path: []const u8, name: []const u8, args: []const [:0]const u8, runner: []const []const u8) !std.process.Child.Term {
    // What `kova` reported comes before what the program writes.
    try out.flush();
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = name;
    for (args, argv[1..]) |a, *v| v.* = a;
    // The program decides what a signal it gets does (see `Temp`), and `kova` waits for it.
    try temp.checkInterrupted();
    var child = if (runner.len != 0)
        try std.process.spawn(io, .{ .argv = try launch.runnerArgs(arena, runner, exe_path, argv) })
    else if (launch.relaying()) try std.process.spawn(io, .{
        .argv = try launch.fileArgs(arena, exe_path, argv, null),
        .stdin = launch.stdio(0),
        .stdout = launch.stdio(1),
        .stderr = launch.stdio(2),
    }) else child: {
        var dir = try io_failure.at(.{ .temp = dir_path }, Io.Dir.cwd().openDir(io, dir_path, .{}));
        defer dir.close(io);
        break :child try std.process.spawn(io, .{ .argv = argv, .exe = .{ .path = dir } });
    };
    defer child.kill(io);
    const slot = temp.track(&child, false);
    defer temp.untrack(slot);
    return child.wait(io);
}

pub fn programStatus(term: std.process.Child.Term, faults: ?*Io.Writer) !u8 {
    if (faults) |out| if (term == .signal and native_protocol.hardFault(term.signal)) try out.writeAll(native_protocol.run_fault);
    return switch (term) {
        .exited => |code| code: {
            // It ended as it decided, so `kova` ends with its status, not by the signal.
            temp.forget();
            break :code code;
        },
        // Ended by a signal, also one `kova` caught, which `kova` ends by too (see `Temp`).
        .signal, .stopped => |sig| 128 +| @as(u8, @truncate(@backingInt(sig))),
        .unknown => 1,
    };
}
