//! Read C headers and build C objects and support code for system linking.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const checker = @import("../checker.zig");
const c_target = @import("../c_target.zig");
const Entry = @import("../entry.zig").Entry;
const CNamespace = @import("../c_namespace.zig").Namespace;
const io_backend = @import("../io_backend.zig");
const C = @import("../checked.zig");
const ast = @import("../ast.zig");
const package = @import("../package.zig");
const temp = @import("../host/temp.zig");
const cflags = @import("../cflags.zig");
const c_tools = @import("../c_tools.zig");
const objects = @import("../objects.zig");
const c_header = @import("../c_header.zig");
const targets = @import("../target.zig");
const host = @import("../host/target.zig");
const c_side = @import("../c_side.zig");
const std_c = @import("../std_c.zig");
const Found = @import("diagnose.zig").Found;
const compile = @import("fixes.zig").compile;
const leftOut = @import("link_report.zig").leftOut;
const leftOutError = @import("link_report.zig").leftOutError;
const symbolClashes = @import("link_report.zig").symbolClashes;
const Defining = @import("link_report.zig").Defining;
const object_symbols = @import("../object_symbols.zig");
const arena_backing = @import("../arena_backing.zig");
const writeTemp = @import("package_io.zig").writeTemp;
const carried_texts = @import("std_units.zig").carried_texts;

pub const Sanitizer = cflags.Sanitizer;

/// Native runtimes use either the checking heap or Clang's interceptors, never both.
pub const NativeRuntime = union(enum) {
    plain,
    checked_heap,
    sanitized: Sanitizer,

    pub fn sanitizer(runtime: NativeRuntime) Sanitizer {
        return if (runtime == .sanitized) runtime.sanitized else .none;
    }
};

/// Reads the `c.h` of each package a file of which imports `c` (design/c-abi.md), evaluating
/// the macros its files name after `c::`, and gives it to each such file (`checker.Unit.c`). An
/// error of the C goes to `diags` as the C front end gives it, at its file and line. A package
/// that no file imports `c` in reads nothing, so a program with no C pays nothing. With
/// `skip`, for a check, a `c.h` read for another target than the host that includes a system
/// header not found is no error, as the machine has none of that target's (design/modules.md,
/// Platform differences): it is returned, for `headerless` to leave its modules out. On the
/// host such a header is an error.
pub fn readHeaders(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: targets.Target, path: []const u8, units: []checker.Unit, diags: *diag.List, skip: bool) ![]const Headerless {
    var skipped: std.ArrayList(Headerless) = .empty;
    var headers: std.ArrayList(*c_header.Header) = .empty;
    var owners: std.ArrayList(*const package.Package) = .empty;
    for (units) |*unit| {
        if (!importsC(unit.file)) continue;
        const pkg = unit.src.package.?;
        const k = std.mem.indexOfScalar(*const package.Package, owners.items, pkg) orelse k: {
            const dir = if (pkg.dir.len > 0) pkg.dir else path;
            const rel = try std.fs.path.join(arena, &.{ dir, "c.h" });
            const h = try arena.create(c_header.Header);
            h.* = .{
                .prefix = pkg.name,
                .path = Io.Dir.cwd().realPathFileAlloc(io, rel, arena) catch rel,
                .shown = if (pkg.dep) try std.fmt.allocPrint(arena, "{s}@{s}/c.h", .{ pkg.name, pkg.version }) else "c.h",
                .dep = if (pkg.dep) pkg else null,
                .table = null,
            };
            try headers.append(arena, h);
            try owners.append(arena, pkg);
            break :k headers.items.len - 1;
        };
        unit.c = headers.items[k];
    }
    for (headers.items, owners.items) |h, p| {
        const stat = Io.Dir.cwd().statFile(io, h.path, .{}) catch continue;
        if (stat.kind == .directory) continue;
        // The names after `c::`, in every file that imports `c`.
        var names: std.ArrayList([]const u8) = .empty;
        for (units) |unit| if (unit.c == h) try cNames(arena, unit.src.text, &names);
        h.table = try c_header.readCached(arena, io, env, target, h.path, null, names.items);
        if (skip and !target.eql(host.target)) if (h.table.?.missingSystemHeader()) |include| {
            try skipped.append(arena, .{ .header = h, .include = include });
            continue;
        };
        for (h.table.?.errors) |e| {
            // On macOS the C library's headers are the SDK's, which Apple's Command Line Tools hold.
            const sdk = if (host.target.os == .macos) " (the C library's are the macOS SDK's: `xcode-select --install`, or `SDKROOT` set to one)" else "";
            const fix = if (std.mem.endsWith(u8, e.message, "not found"))
                try diags.print("install the headers of the library it names{s}, or correct the name in `{s}`", .{ sdk, h.shown })
            else
                try diags.print("correct the C at this line: `{s}` is read as the C compiler reads it", .{h.shown});
            try diags.items.append(arena, .{
                .name = "c-header",
                .file = try c_header.shownFile(arena, h.path, h.shown, e.file),
                .line = e.line,
                .col = e.col,
                .line_text = e.line_text,
                .message = e.message,
                .fix = fix,
            });
        }
        // A file of the package being built that its dependents won't have.
        if (p.dep) continue;
        const dir = std.fs.path.dirname(h.path).?;
        for (h.table.?.files[1..]) |file| if (try leftOut(arena, io, p.c, dir, file)) |left| {
            const at = try includeOf(arena, io, h.table.?.files, dir, file);
            // The file that includes it: `c.h`, or a header `c.h` includes.
            const by = if (at) |w| (if (std.mem.eql(u8, w.file, h.path)) "c.h" else w.file[dir.len + 1 ..]) else "c.h";
            const who = if (std.mem.eql(u8, by, "c.h")) "`c.h`" else try diags.print("`{s}`, which `c.h` includes,", .{by});
            const e = try leftOutError(diags, who, null, left);
            try diags.items.append(arena, .{
                .name = "c-left-out",
                .file = by,
                .line = if (at) |w| w.line else 1,
                .col = if (at) |w| w.col else 1,
                .line_text = if (at) |w| w.text else "",
                .message = e.message,
                .fix = e.fix,
            });
        };
    }
    return skipped.items;
}

/// A package's `c.h` that includes a system header, `include`, the machine has none of for
/// the target.
pub const Headerless = struct { header: *const c_header.Header, include: []const u8 };

/// What a check for a target without the system headers `skipped` need leaves out: each
/// module a file of which imports `c` of one of them, and each module that imports one left
/// out. `units` is what stays.
pub const LeftOut = struct {
    units: []checker.Unit,
    /// Each module left out, in the order of `units`, with why: the system header its
    /// `c.h` includes, or the module it imports that is left out.
    modules: []const Module,

    pub const Module = struct { name: []const u8, why: union(enum) { include: []const u8, imports: []const u8 } };
};

pub fn headerless(arena: Allocator, units: []checker.Unit, skipped: []const Headerless) !LeftOut {
    if (skipped.len == 0) return .{ .units = units, .modules = &.{} };
    var out: std.ArrayList(LeftOut.Module) = .empty;
    const modules = try @import("../checker/tables.zig").Modules.of(arena, &.{}, units);
    const left = try arena.alloc(bool, modules.paths.len);
    @memset(left, false);
    for (units) |unit| for (skipped) |s| if (unit.c == s.header) {
        const m = modules.find(unit.src.module).?;
        if (left[m]) continue;
        left[m] = true;
        try out.append(arena, .{ .name = unit.src.module, .why = .{ .include = s.include } });
    };
    // Until no more: a module that imports one left out.
    var grew = out.items.len > 0;
    while (grew) {
        grew = false;
        for (units) |unit| {
            const m = modules.find(unit.src.module) orelse continue;
            if (left[m]) continue;
            for (unit.file.imports) |imp| {
                if (std.mem.eql(u8, imp.path, "c")) continue;
                const i = modules.find(imp.path) orelse continue;
                if (!left[i]) continue;
                left[m] = true;
                grew = true;
                try out.append(arena, .{ .name = unit.src.module, .why = .{ .imports = modules.path(i) } });
                break;
            }
        }
    }
    var kept: std.ArrayList(checker.Unit) = .empty;
    for (units) |unit| {
        const m = modules.find(unit.src.module);
        if (m == null or !left[m.?]) try kept.append(arena, unit);
    }
    return .{ .units = kept.items, .modules = out.items };
}

/// The note that names the modules `left` leaves out of a check for `target`.
pub fn writeLeftOut(w: *Io.Writer, target: targets.Target, left: LeftOut) !void {
    if (left.modules.len == 0) return;
    try w.print("note: these modules aren't checked for {f}, whose C headers this machine doesn't have; a check on a {f} machine checks them:\n", .{ target, target });
    for (left.modules) |m| switch (m.why) {
        .include => |h| try w.print("  {s}: its `c.h` includes <{s}>\n", .{ m.name, h }),
        .imports => |i| try w.print("  {s}: it imports `{s}`\n", .{ m.name, i }),
    };
}

/// Whether `file` imports `c`.
pub fn importsC(file: ast.File) bool {
    for (file.imports) |imp| if (std.mem.eql(u8, imp.path, "c")) return true;
    return false;
}

/// Adds to `names` each name after `c::` in the source `text`, in a string's `${…}` too.
pub fn cNames(arena: Allocator, text: []const u8, names: *std.ArrayList([]const u8)) !void {
    const toks = try lexer.codeTokens(arena, text);
    for (toks, 0..) |t, i| {
        if (i + 2 >= toks.len or t.tag != .ident or toks[i + 1].tag != .colon_colon) continue;
        if (!std.mem.eql(u8, text[t.start..t.end], "c")) continue;
        try names.append(arena, text[toks[i + 2].start..toks[i + 2].end]);
    }
}

/// Where a file of `files`, those of the package in `dir`, includes `target` by a name in
/// quotes, as `#include "crc.h"`: the file, the line and the column of the name; null when
/// none does so (a macro's include).
fn includeOf(arena: Allocator, io: Io, files: []const []const u8, dir: []const u8, target: []const u8) !?c_header.Where {
    for (files) |f| {
        if (!std.mem.startsWith(u8, f, dir)) continue;
        const text = Io.Dir.cwd().readFileAlloc(io, f, arena, .unlimited) catch continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var n: u32 = 0;
        while (lines.next()) |line| {
            n += 1;
            const rest = std.mem.trimStart(u8, line, " \t");
            if (rest.len == 0 or rest[0] != '#') continue;
            const directive = std.mem.trimStart(u8, rest[1..], " \t");
            if (!std.mem.startsWith(u8, directive, "include")) continue;
            const open = std.mem.indexOfScalar(u8, directive, '"') orelse continue;
            const close = std.mem.indexOfScalarPos(u8, directive, open + 1, '"') orelse continue;
            const name = directive[open + 1 .. close];
            const resolved = try std.fs.path.resolveAlloc(arena, &.{ std.fs.path.dirname(f).?, name });
            if (!std.mem.eql(u8, resolved, try std.fs.path.resolveAlloc(arena, &.{target}))) continue;
            const col: u32 = @intCast(@intFromPtr(name.ptr) - @intFromPtr(line.ptr) + 1);
            return .{ .file = f, .line = n, .col = col, .text = line };
        }
    }
    return null;
}

/// ThreadSanitizer always uses Clang. Otherwise use a nonblank `$CC`, or default to
/// `cc` for release and prefer `clang` when available for development. Search `PATH`
/// with the same default as process launch (src/design/build.md, Implementation).
pub fn cCompiler(io: Io, env: *const std.process.Environ.Map, release: bool, sanitize: Sanitizer) []const u8 {
    if (sanitize == .thread) return "clang";
    if (env.get("CC")) |cc| if (std.mem.trim(u8, cc, " ").len > 0) return cc;
    if (release) return "cc";
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    return if (c_tools.findProgram(io, env, "clang", &buf) != null) "clang" else "cc";
}

test cCompiler {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "with");
    try tmp.dir.createDirPath(io, "without");
    // A directory: a spawn would skip it too.
    try tmp.dir.createDirPath(io, "dir/clang");
    try tmp.dir.writeFile(io, .{ .sub_path = "with/clang", .data = "", .flags = .{ .permissions = .executable_file } });
    // Not executable: a spawn would skip it.
    try tmp.dir.writeFile(io, .{ .sub_path = "without/clang", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const with = try std.fmt.allocPrint(std.testing.allocator, "{s}/dir:{s}/without:{s}/with", .{ root, root, root });
    defer std.testing.allocator.free(with);
    const without = try std.fmt.allocPrint(std.testing.allocator, "{s}/dir:{s}/without", .{ root, root });
    defer std.testing.allocator.free(without);

    const Case = struct { cc: ?[]const u8, path: []const u8, release: bool, sanitize: Sanitizer = .none, want: []const u8 };
    for ([_]Case{
        .{ .cc = "ccache gcc", .path = with, .release = false, .want = "ccache gcc" },
        .{ .cc = "ccache gcc", .path = with, .release = true, .want = "ccache gcc" },
        .{ .cc = "gcc", .path = without, .release = false, .want = "gcc" },
        .{ .cc = "gcc", .path = without, .release = true, .want = "gcc" },
        .{ .cc = null, .path = with, .release = false, .want = "clang" },
        .{ .cc = null, .path = with, .release = true, .want = "cc" },
        .{ .cc = null, .path = without, .release = false, .want = "cc" },
        .{ .cc = null, .path = without, .release = true, .want = "cc" },
        .{ .cc = " ", .path = with, .release = false, .want = "clang" },
        .{ .cc = "", .path = with, .release = true, .want = "cc" },
        .{ .cc = "ccache gcc", .path = with, .release = false, .sanitize = .address, .want = "ccache gcc" },
        .{ .cc = "ccache gcc", .path = without, .release = true, .sanitize = .thread, .want = "clang" },
        .{ .cc = null, .path = without, .release = false, .sanitize = .thread, .want = "clang" },
    }) |c| {
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("PATH", c.path);
        if (c.cc) |cc| try env.put("CC", cc);
        try std.testing.expectEqualStrings(c.want, cCompiler(io, &env, c.release, c.sanitize));
    }
}

/// Null once it reports on `out` that the C compiler `compiler` (its first word) can't be
/// started: checked before anything runs it, so each route that runs one (a program's C,
/// its tests, a library, a sanitizer or cross build, on Linux and macOS) says the same,
/// naming `$CC` where it chose the compiler, never a file failure. A file the system won't
/// run though marked executable passes, to fail as it starts. Else `compiler`, `rooted`.
pub fn startable(a: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, compiler: []const u8) !?[]const u8 {
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    const program = words.next() orelse return compiler;
    try cantStart(env, out, compiler, unstartable(io, env, program) orelse return try rooted(a, io, compiler));
    return null;
}

/// `compiler` with a relative path in its first word (`./cc`, `bin/cc`) made absolute from
/// the working directory, where `startable` looked at it: a compile runs in the source's or
/// the build's directory, where the relative path names another file or none.
pub fn rooted(a: Allocator, io: Io, compiler: []const u8) ![]const u8 {
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    const program = words.next() orelse return compiler;
    if (std.mem.indexOfScalar(u8, program, '/') == null or std.fs.path.isAbsolute(program)) return compiler;
    const at = @intFromPtr(program.ptr) - @intFromPtr(compiler.ptr);
    return std.mem.concat(a, u8, &.{ compiler[0..at], try std.process.currentPathAlloc(io, a), "/", compiler[at..] });
}

/// Reports that the C compiler `compiler` can't be started, and why, `reason`.
pub fn cantStart(env: *const std.process.Environ.Map, out: *Io.Writer, compiler: []const u8, reason: []const u8) !void {
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    const program = words.next().?;
    if (std.mem.eql(u8, compiler, env.get("CC") orelse ""))
        try out.print("error: `$CC` names a C compiler kova can't start, `{s}`: {s}: set `$CC` to a C compiler, as `CC=clang`, or unset it\n", .{ program, reason })
    else
        try out.print("error: kova can't start the C compiler `{s}`: {s}: install one, as `cc`, or set `$CC` to one, as `CC=clang`\n", .{ program, reason });
}

/// Why `program` can't be started, in words; null when it can, as far as its file tells.
fn unstartable(io: Io, env: *const std.process.Environ.Map, program: []const u8) ?[]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (std.mem.indexOfScalar(u8, program, '/') == null) return if (c_tools.findProgram(io, env, program, &buf) == null) "it isn't on the PATH" else null;
    const denied = "permission to run it is denied";
    const stat = Io.Dir.cwd().statFile(io, program, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => "there is no such file",
        error.AccessDenied, error.PermissionDenied => denied,
        else => null,
    };
    switch (stat.kind) {
        .file => {},
        .directory => return "it is a directory",
        else => return "it isn't a regular file",
    }
    Io.Dir.cwd().access(io, program, .{ .execute = true }) catch |err| return switch (err) {
        error.AccessDenied, error.PermissionDenied => denied,
        else => null,
    };
    return null;
}

/// `module` with no `c.h` of `std`'s but those of the modules whose C it calls, `calls`
/// (`std_c.called`).
pub fn withoutStdHeaders(arena: Allocator, module: C.Module, calls: []const bool) !C.Module {
    var kept: std.ArrayList(C.CHeader) = .empty;
    for (module.c_headers) |h| if (!h.in_std or calls[std_c.moduleOf(h.shown).?]) try kept.append(arena, h);
    var out = module;
    out.c_headers = kept.items;
    return out;
}

/// C objects linked beside native code, split for library packaging.
pub const Bundled = struct {
    package: []const []const u8,
    std: []const []const u8,
};

test "C import declarations use the header's integer rank" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"ranks\"\nversion = \"0.1.0\"\n" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data =
        \\typedef long long wide;
        \\typedef long native;
        \\typedef unsigned long long u_wide;
        \\typedef unsigned long u_native;
        \\typedef wide (*wide_fn)(wide);
        \\static inline wide shift(wide n) { return n + 3; }
        \\static inline wide_fn get_shift(void) { return shift; }
        \\static inline const wide *location(void) { return 0; }
        \\u_wide step(u_wide n);
        \\native keep(native n);
        \\u_native keep_unsigned(u_native n);
        \\wide from_ptr(const wide *n);
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.kova", .data =
        \\import c
        \\import std::ptr
        \\
        \\#c(never_blocks)
        \\fn main() {
        \\    let x: i64 = c::shift(-4)
        \\    let y: u64 = c::step(10000000000000000000)
        \\    c::keep_unsigned(y)
        \\    c::from_ptr(c::location())
        \\    let adapted: export fn(i64) i64 = c::shift
        \\    let z = ptr::call(adapted, x)
        \\    let f = c::get_shift()
        \\    if f != null {
        \\        c::keep(ptr::call(f, z))
        \\    }
        \\}
        \\
    });
    const env: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var found: Found = .{};
    defer found.dep_pins.deinit(io);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const d = (try compile(arena, io, &env, &out.writer, dir, .off, true, &found, true, &.{}, &carried_texts, null)) orelse {
        std.debug.print("{s}", .{out.written()});
        return error.TestUnexpectedResult;
    };
    const m = d.module.?;
    const header = m.c_headers[0];
    const side = try c_side.side(arena, header, .{});
    try std.testing.expect(std.mem.indexOf(u8, side.text, "wide kova_c_call_5_ranksshift(wide a0) { return shift(a0); }") != null);
    try std.testing.expect(std.mem.indexOf(u8, side.text, "const wide *kova_c_call_5_rankslocation(void) { return location(); }") != null);
    try std.testing.expectEqual(@as(usize, 2), header.pointer_calls.len);
    for (header.pointer_calls) |call| {
        const named_params = if (call.native == null) "void *f, long long a0" else "long long a0";
        const def = try std.fmt.allocPrint(arena, "long long {s}({s}) {{", .{ call.symbol, named_params });
        try std.testing.expect(std.mem.indexOf(u8, side.text, def) != null);
    }
}

/// The error of the C compiler `compiler` whose link, `stderr`, found no runtime of
/// `--sanitize`'s: GCC links each apart from itself, `libasan` and `libubsan`, which a
/// distribution packages apart (GCC's `libubsan.so` names `/usr/lib64/libubsan.so.1.0.0`, which
/// the linker then can't find); Clang's come with it. Null when it found them.
pub fn runtimeMissing(arena: Allocator, compiler: []const u8, stderr: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "cannot find") == null and std.mem.indexOf(u8, line, "unable to find") == null) continue;
        inline for (.{ "asan", "ubsan", "tsan" }) |lib| {
            if (std.mem.indexOf(u8, line, "lib" ++ lib) != null or std.mem.indexOf(u8, line, "-l" ++ lib) != null)
                return try std.fmt.allocPrint(arena, "error: the C compiler `{s}` can't link a sanitizer's runtime, `lib{s}`, which isn't installed: install it (on Fedora, `sudo dnf install lib{s}`), or set `CC=clang`, whose runtimes come with it", .{ compiler, lib, lib });
        }
    }
    return null;
}

/// The error of the C compiler `compiler` that builds for another kind of target.
fn otherTargetError(arena: Allocator, compiler: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "error: the C compiler `{s}` builds for another kind of target than kova's, whose pointers are {d}-bit and bytes {s}-endian: set `$CC` to a C compiler for such a target", .{ compiler, targets.pointer_bits, if (targets.little_endian) "little" else "big" });
}

/// Compile the package's C sources with `for_sources`, then the side files of its `c.h`
/// with `argv` (`cflags.Build`'s `sources` and `sides`). Return the namespace, the objects to link and what each defines
/// (`Defining`, in the same order); null on failure, reported on `out`. A target mismatch
/// takes precedence over errors from headers for the wrong target.
pub fn packageObjects(arena: Allocator, io: Io, out: *Io.Writer, module: C.Module, c: package.CBuild, compiler: []const u8, argv: []const []const u8, for_sources: []const []const u8, cache: *objects.Objects) !?struct { CNamespace, []const []const u8, []const Defining } {
    var reserved = try CNamespace.Reserved.of(arena, module);
    if (module.c_headers.len == 0 and c.sources.len == 0) return .{ try reserved.finish(arena), &.{}, &.{} };
    var report: Io.Writer.Allocating = .init(arena);
    if (try sourceObjects(arena, io, &report.writer, c, for_sources, cache)) |sources| {
        var defining: std.ArrayList(Defining) = .empty;
        for (sources, c.sources) |obj, s| {
            const symbols = try symbolsOf(arena, io, obj);
            try reserved.addSymbols(arena, symbols);
            try defining.append(arena, .{ .by = .{ .source = s }, .symbols = symbols });
        }
        // Aro supplies the checked ABI, but the real C compiler can see
        // additional declarations and macros. Use the same input path and
        // flags as checkSides, which reports any preprocessing errors.
        for (module.c_headers) |h| {
            if (!c_side.hasBridges(h)) continue;
            const path = try sidePath(arena, cache.build.path, h);
            var pre: Io.Writer.Allocating = .init(arena);
            try c_side.prologue(&pre.writer, h);
            try writeTemp(io, path, pre.written());
            const dir = try Io.Dir.cwd().openDir(io, cache.build.path, .{});
            defer dir.close(io);
            const args = try std.mem.concat(arena, []const u8, &.{ argv, &.{ "-w", "-E", "-dD", std.fs.path.basename(path) } });
            const expanded = temp.run(arena, io, .{ .argv = args, .cwd = .{ .dir = dir } }) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            if (expanded.term.success()) try reserved.addPreprocessed(arena, expanded.stdout);
        }
        const ns = try reserved.finish(arena);
        if (try checkSides(arena, io, &report.writer, module, argv, cache, ns)) |sides| {
            const paths = try std.mem.concat(arena, []const u8, &.{ sources, try arena.alloc([]const u8, sides.len) });
            for (sides, paths[sources.len..]) |side, *p| {
                p.* = side.path;
                try defining.append(arena, .{ .by = .{ .side = side.header }, .symbols = try symbolsOf(arena, io, side.path) });
            }
            return .{ ns, paths, defining.items };
        }
    }
    if (try otherTarget(arena, io, cache.build.path, for_sources)) {
        try out.print("{s}\n", .{try otherTargetError(arena, compiler)});
    } else try out.writeAll(report.written());
    return null;
}

/// The external symbols of the object at `path`, their names in `arena`; none for one kova
/// can't read: a compiler targeting the wrong architecture is diagnosed by the target check
/// on failure, and malformed link inputs are the linker's error.
pub fn symbolsOf(arena: Allocator, io: Io, path: []const u8) ![]const object_symbols.Symbol {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena_backing.allocator, .unlimited);
    defer arena_backing.allocator.free(bytes);
    const symbols = object_symbols.object(arena, bytes) catch |err| switch (err) {
        error.InvalidObject => return &.{},
        else => |e| return e,
    };
    const owned = try arena.dupe(object_symbols.Symbol, symbols);
    for (owned) |*s| s.name = try arena.dupe(u8, s.name);
    return owned;
}

/// Whether the C compiler of `argv`, its words and flags, builds for another kind of target
/// than kova's: preprocess the target check on its own in `dir`. False if it can't run.
fn otherTarget(arena: Allocator, io: Io, dir: []const u8, argv: []const []const u8) !bool {
    const path = try std.fs.path.join(arena, &.{ dir, "target.check.c" });
    try writeTemp(io, path, c_target.target_check);
    const r = temp.run(arena, io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ argv, &.{ "-E", path } }) }) catch |err| switch (err) {
        error.Interrupted => return err,
        else => return false,
    };
    return !r.term.success() and std.mem.indexOf(u8, r.stderr, c_target.target_mismatch) != null;
}

// A C compiler for 32-bit x86 is found out by the check alone, which includes no header, so
// it needs no 32-bit headers. Skipped off x86-64, and with no `cc` on the default `PATH`.
test otherTarget {
    const io = std.testing.io;
    if (@import("../host/target.zig").target.arch != .x86_64) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(io, &env, "cc", &buf) == null) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.testing.expect(try otherTarget(arena, io, dir, &.{ "cc", "-m32", "-O0" }));
    try std.testing.expect(!try otherTarget(arena, io, dir, &.{ "cc", "-O0" }));
    try std.testing.expect(!try otherTarget(arena, io, dir, &.{"kova-no-such-cc"}));
}

test runtimeMissing {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    // GCC 15 on Fedora without the package `libubsan`; elsewhere `-lubsan`.
    const ubsan = "error: the C compiler `gcc` can't link a sanitizer's runtime, `libubsan`, which isn't installed: install it (on Fedora, `sudo dnf install libubsan`), or set `CC=clang`, whose runtimes come with it";
    try std.testing.expectEqualStrings(ubsan, (try runtimeMissing(a.allocator(), "gcc", "/usr/bin/ld: cannot find /usr/lib64/libubsan.so.1.0.0: No such file or directory\ncollect2: error: ld returned 1 exit status\n")) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings(ubsan, (try runtimeMissing(a.allocator(), "gcc", "/usr/bin/ld: cannot find -lubsan: No such file or directory\n")) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(?[]const u8, null), try runtimeMissing(a.allocator(), "cc", "/usr/bin/ld: cannot find -lz: No such file or directory\n"));
}

/// The objects of the C sources of `c`, each compiled with `argv`, the build's C compiler
/// and flags (`cflags.Build.sources`), from `cache` or into it (`objects.zig`), else into
/// the build's own directory. A library's join makes them local (`buildLibrary`). Null when one fails, reported on `out`: the C
/// compiler's errors, then the manifest's line that lists it; or when a source of the
/// package being built reads a file of the package that a dependency's files leave out
/// (`leftOut`).
fn sourceObjects(arena: Allocator, io: Io, out: *Io.Writer, c: package.CBuild, argv: []const []const u8, cache: *objects.Objects) !?[]const []const u8 {
    const objs = try arena.alloc([]const u8, c.sources.len);
    var diags: diag.List = .{ .arena = arena };
    const sources = try arena.alloc(objects.Source, c.sources.len);
    for (c.sources, sources) |s, *x| x.* = .{ .dir = s.dir, .path = s.path, .shown = if (s.owner.dep) try diags.print("{s}@{s}", .{ s.owner.name, s.owner.version }) else null };
    const made = cache.objects(arena, io, argv, sources) catch |err| switch (err) {
        error.FileNotFound => {
            try out.print("error: there is no C compiler `{s}`, to build the C sources `[c]` lists: install one, as `cc`, or set `$CC` to one, as `CC=clang`\n", .{argv[0]});
            return null;
        },
        else => return err,
    };
    for (c.sources, made, objs) |s, m, *o| {
        switch (m) {
            .built => |b| {
                o.* = b.path;
                if (s.owner.dep) continue;
                // A link to a directory is named once, not for each file below it.
                var links: std.ArrayList([]const u8) = .empty;
                for (b.read) |p| if (try leftOut(arena, io, s.owner.c, s.dir, p)) |left| {
                    if (left.link) |l| {
                        const named = for (links.items) |x| {
                            if (std.mem.eql(u8, x, l)) break true;
                        } else false;
                        if (named) continue;
                        try links.append(arena, l);
                    }
                    const e = try leftOutError(&diags, try diags.print("the C source `{s}`", .{s.path}), s.path, left);
                    try diags.add(s.src, s.at, "c-left-out", e.message, e.fix);
                };
            },
            .failed => |text| {
                try out.writeAll(text);
                const fix = if (s.owner.dep)
                    try diags.print("if the errors name a system header the C compiler doesn't find, install that library's development files; else the C is its author's: {s}", .{try s.owner.anotherVersion(arena)})
                else
                    "correct the C at the lines above: a source is compiled in `kova.toml`'s directory, where it finds a header beside itself or by its path from there; if they name a system header the C compiler doesn't find, install that library's development files";
                try diags.add(s.src, s.at, "c-source", try diags.print("the C source `{s}` doesn't compile: the C compiler's errors are above", .{s.path}), fix);
                try diag.render(out, diags.items.items);
                return null;
            },
        }
    }
    if (diags.items.items.len > 0) {
        try diag.render(out, diags.items.items);
        return null;
    }
    return objs;
}

fn sidePath(arena: Allocator, dir: []const u8, h: C.CHeader) ![]const u8 {
    const shown = try std.mem.replaceOwned(u8, arena, h.shown, "/", "-");
    return std.fmt.allocPrint(arena, "{s}/{s}.check.c", .{ dir, shown });
}

/// The object of a `c.h`'s side file, which the program links.
const SideObject = struct { path: []const u8, header: C.CHeader };

/// Compiles the side file of each `c.h` the module uses (`c_side.zig`) with the C
/// compiler `argv` gives, into `cache` (`objects.zig`), warnings off: the header is the
/// user's C (`cflags.Build.sides`). Returns the objects of
/// those that define a wrapper, for the link; null when one fails, each reported on `out`:
/// each assertion that failed, which says how kova read the name, when that is why; else
/// the C compiler's own errors, its paths as messages write them, then `c-header` at the
/// first `import c` of it. A header's errors are written before the next header is checked,
/// so each `c-header` is under its C's errors.
fn checkSides(arena: Allocator, io: Io, out: *Io.Writer, module: C.Module, argv: []const []const u8, cache: *objects.Objects, ns: CNamespace) !?[]const SideObject {
    var diags: diag.List = .{ .arena = arena };
    if (try symbolClashes(arena, &diags, module)) {
        try diag.render(out, diags.items.items);
        return null;
    }
    var linked: std.ArrayList(SideObject) = .empty;
    for (module.c_headers) |h| {
        // Named after the header it checks: `c.h.check.c`, `json@1.2.0-c.h.check.c`, in the
        // build's directory.
        const path = try sidePath(arena, cache.build.path, h);
        const include_link = try std.mem.concat(arena, u8, &.{ path, ".include" });
        const header_dir = std.fs.path.dirname(h.path).?;
        Io.Dir.cwd().symLink(io, header_dir, include_link, .{ .is_directory = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        // Stable include spelling in the generated source, even when the package moves.
        var input = h;
        input.path = try std.fs.path.join(arena, &.{ std.fs.path.basename(include_link), std.fs.path.basename(h.path) });
        const s = try c_side.side(arena, input, ns);
        try writeTemp(io, path, s.text);
        const made = cache.object(arena, io, argv, .{ .dir = cache.build.path, .path = std.fs.path.basename(path), .text = s.text }) catch |err| switch (err) {
            error.FileNotFound => {
                try out.print("error: there is no C compiler `{s}`, to build the C side code: install one, as `cc`, or set `$CC` to one, as `CC=clang`\n", .{argv[0]});
                return null;
            },
            else => return err,
        };
        const text = switch (made) {
            .built => |b| {
                if (s.wraps) try linked.append(arena, .{ .path = b.path, .header = h });
                continue;
            },
            .failed => |text| text,
        };
        const before = diags.items.items.len;
        // An assertion's message is in the source line the C compiler shows too: only the
        // line of the error itself says it failed.
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "static assertion failed") == null) continue;
            for (s.asserts) |a| if (std.mem.indexOf(u8, line, a.message) != null) try diags.items.append(arena, .{
                .name = "c-disagree",
                .file = try c_header.shownFile(arena, h.path, h.shown, a.at.file),
                .line = a.at.line,
                .col = a.at.col,
                .line_text = a.at.text,
                .message = a.message,
                .fix = try diags.print("the two read a header alike unless it tests the compiler, as `#ifdef __clang__`, `__GNUC__` or `__ARO_EMULATE__` (kova's reader, Aro), so give both the same C; if it doesn't, the two disagree, and " ++ bug_report.report ++ ", with `{s}`", .{h.shown}),
            });
        }
        if (diags.items.items.len == before) {
            // The C compiler's errors, the package's files after what messages write for
            // its directory.
            const d = c_header.shownDir(h.path, h.shown);
            // Apple's Clang names a header found beside the side file from `./`.
            const link_dir = try std.mem.concat(arena, u8, &.{ std.fs.path.basename(include_link), "/" });
            const relative = try std.mem.replaceOwned(u8, arena, text, try std.mem.concat(arena, u8, &.{ "./", link_dir }), link_dir);
            const stable = try std.mem.replaceOwned(u8, arena, relative, link_dir, d.as);
            try out.writeAll(try std.mem.replaceOwned(u8, arena, stable, try std.mem.concat(arena, u8, &.{ d.dir, "/" }), d.as));
            const fix = if (h.dep) |dep|
                try diags.print("`{s}` is its author's C: {s}", .{ h.shown, try dep.anotherVersion(arena) })
            else
                "correct the C at the lines above: kova's reader, Aro, reads it with no error where it tests the compiler, as `#ifdef __clang__`, `__GNUC__` or `__ARO_EMULATE__`, or holds what only the C compiler acts on, as `#pragma GCC poison`; if it does neither, kova's reader misses an error, and " ++ bug_report.report ++ ", with `c.h`";
            try diags.items.append(arena, .{
                .name = "c-header",
                .file = h.asked.file,
                .line = h.asked.line,
                .col = h.asked.col,
                .line_text = h.asked.text,
                .message = try diags.print("the C compiler fails on `{s}` with the `c::` names the program uses, and kova's reader read it with no error: the C compiler's errors are above", .{h.shown}),
                .fix = fix,
            });
        }
        const mine = diags.items.items[before..];
        diag.sort(mine);
        for (mine) |x| {
            try diag.renderOne(out, x);
            try out.writeAll("\n");
        }
    }
    if (diags.items.items.len == 0) return linked.items;
    try diag.count(out, diags.items.items);
    return null;
}

/// A tool of a library's build: binutils' name, then LLVM's, which a machine with Clang alone has.
pub const Tool = enum {
    ar,

    fn names(t: Tool) [2][]const u8 {
        return switch (t) {
            .ar => .{ "ar", "llvm-ar" },
        };
    }

    /// The program that runs `t`, the first of its names on the `PATH`; null when neither is.
    fn find(t: Tool, io: Io, env: *const std.process.Environ.Map, buf: []u8) ?[]const u8 {
        for (t.names()) |n| if (c_tools.findProgram(io, env, n, buf) != null) return n;
        return null;
    }

    /// `find`, or null when neither is on the `PATH`, which is reported on `out`.
    pub fn need(t: Tool, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer) !?[]const u8 {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        if (t.find(io, env, &buf)) |n| return n;
        const n = t.names();
        try out.print("error: there is neither `{s}` nor `{s}`, which build a C library: install binutils, which has `{s}`, or LLVM, which has `{s}`\n", .{ n[0], n[1], n[0], n[1] });
        return null;
    }
};

/// Runs `argv`, a step of a library's build; false when it fails, which is reported on `out`.
pub fn tool(arena: Allocator, io: Io, out: *Io.Writer, argv: []const []const u8) !bool {
    const r = try temp.run(arena, io, .{ .argv = argv });
    if (r.term.success()) return true;
    try out.print("error: `{s}` failed on the library's object; " ++ bug_report.report ++ "\n{s}{s}", .{ argv[0], r.stdout, r.stderr });
    return false;
}

test Tool {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "llvm");
    try tmp.dir.createDirPath(io, "both");
    for ([_][]const u8{ "llvm/llvm-ar", "both/ar", "both/llvm-ar" }) |p| try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "", .flags = .{ .permissions = .executable_file } });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    // Clang's machine: LLVM's.
    try env.put("PATH", try std.fmt.bufPrint(&buf, "{s}/llvm", .{root}));
    try std.testing.expectEqualStrings("llvm-ar", Tool.ar.find(io, &env, &buf).?);
    // Both: binutils'.
    try env.put("PATH", try std.fmt.bufPrint(&buf, "{s}/both", .{root}));
    try std.testing.expectEqualStrings("ar", Tool.ar.find(io, &env, &buf).?);
    // Neither.
    try env.put("PATH", root);
    try std.testing.expectEqual(null, Tool.ar.find(io, &env, &buf));
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "the executable C-call gate uses the checked reach and explains threaded I/O" {
        const Eligibility = io_backend.Eligibility;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"reach_gate\"\nversion = \"0.1.0\"\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data =
            \\typedef int (*tick_fn)(void);
            \\static inline int tick(void) { return 42; }
            \\static inline void clear(int *n) { *n = 0; }
            \\static inline int run_tick(tick_fn tick) { return tick(); }
            \\
        });
        try tmp.dir.createDirPath(io, "src");
        for ([_]struct {
            source: []const u8,
            witness: ?[]const u8,
            library: bool = false,
            std_c_calls: bool = false,
        }{
            .{ .witness = "handler", .source =
            \\import std
            \\import std::http
            \\import std::net
            \\import c
            \\struct App { seed: u32 }
            \\#c(thread_bound)
            \\fn handler(_: http::Request, _: App, _: std::Io) http::Response!std::IoError {
            \\    c::tick()
            \\    return http::Response.empty(204)
            \\}
            \\fn main(io: std::Io) !std::IoError {
            \\    var listener = try net::Listener.open("127.0.0.1:0", io)
            \\    var routes = http::Routes<App>.new()
            \\    routes->add(http::Method.Get, "/", handler)
            \\    http::serve(mut listener, routes, App{ seed: 0 }, http::Limits{ .. }, std::Stop.new(), http::report_faults_to_stderr, io)
            \\}
            \\
            },
            .{ .witness = "call_pointer", .source =
            \\import std::ptr
            \\import c
            \\#c(thread_bound)
            \\fn call_pointer(f: export fn() i32) i32 { return ptr::call(f) }
            \\#c(never_blocks)
            \\fn outer() i32 { return call_pointer(c::tick) }
            \\fn main() { outer() }
            \\
            },
            .{ .witness = "call_pointer", .source =
            \\import std::ptr
            \\import c
            \\#c(thread_bound)
            \\fn call_pointer(f: c::tick_fn) i32 {
            \\    if f == null { panic("missing callback") }
            \\    return ptr::call(f)
            \\}
            \\fn main() { call_pointer(c::tick) }
            \\
            },
            .{ .witness = "Item.cleanup", .source =
            \\import std
            \\import c
            \\struct Item implements std::Cleanup { value: i32 }
            \\#c(thread_bound)
            \\fn (item: mut Item)->cleanup() { c::clear(mut item.value) }
            \\#c(never_blocks)
            \\fn outer() i32 {
            \\    let item = Item{ value: 42 }
            \\    return item.value
            \\}
            \\fn main() { outer() }
            \\
            },
            .{ .witness = "Item<T>.cleanup", .source =
            \\import std
            \\import c
            \\struct Item<T> implements std::Cleanup { value: T }
            \\#c(thread_bound)
            \\fn (_: mut Item<T>)->cleanup() {
            \\    var n: i32 = 0
            \\    c::clear(mut n)
            \\}
            \\struct Crate { item: Item<i32> }
            \\#c(never_blocks)
            \\fn outer() i32 {
            \\    let box = Crate{ item: Item<i32>{ value: 42 } }
            \\    return box.item.value
            \\}
            \\fn main() { outer() }
            \\
            },
            .{ .witness = "generic", .source =
            \\import c
            \\#c(thread_bound)
            \\fn generic<T>(value: own T) T {
            \\    c::tick()
            \\    return value
            \\}
            \\#c(never_blocks)
            \\fn outer() i32 { return generic(i32(42)) }
            \\fn main() { outer() }
            \\
            },
            .{ .witness = "callback", .source =
            \\import c
            \\#c(thread_bound)
            \\export fn callback() i32 { return c::tick() }
            \\fn main() {}
            \\
            },
            .{ .witness = "callback", .source =
            \\import c
            \\#c(thread_bound)
            \\export fn callback() i32 { return c::tick() }
            \\#c(never_blocks)
            \\fn run_callback() i32 { return c::run_tick(callback) }
            \\fn main() { run_callback() }
            \\
            },
            .{ .witness = null, .std_c_calls = true, .source =
            \\import std
            \\import std::crypto
            \\import std::math
            \\fn main(io: std::Io) !crypto::CryptoError {
            \\    math::sin(1.0)
            \\    var hash = crypto::Sha256.new()
            \\    hash->update("ex")
            \\    hash->update("ample")
            \\    hash.digest()
            \\    let record = try crypto::hash_password("example", io)
            \\    try crypto::verify_password("example", record)
            \\}
            \\
            },
            .{ .witness = null, .source =
            \\import c
            \\import std::ptr
            \\#c(thread_bound)
            \\pub fn unrelated() i32 { return c::tick() }
            \\#c(never_blocks)
            \\fn direct<T>(value: own T) T {
            \\    c::tick()
            \\    return value
            \\}
            \\#c(blocks)
            \\fn call_pointer(f: export fn() i32) i32 { return ptr::call(f) }
            \\fn main() { direct(call_pointer(c::tick)) }
            \\
            },
            .{ .witness = null, .library = true, .source =
            \\import c
            \\#c(thread_bound)
            \\export fn entry() i32 { return c::tick() }
            \\
            },
            .{ .witness = null, .source =
            \\import c
            \\pub fn address() export fn() i32 { return c::tick }
            \\fn main() {
            \\    address()
            \\}
            \\
            },
        }) |case| {
            var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer state.deinit();
            const arena = state.allocator();
            var env: std.process.Environ.Map = .init(arena);
            try tmp.dir.writeFile(io, .{ .sub_path = "src/gate.kova", .data = case.source });
            const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
            try env.put("XDG_CACHE_HOME", dir);
            var out: Io.Writer.Allocating = .init(arena);
            var found: Found = .{};
            defer found.dep_pins.deinit(io);
            const d = (try compile(arena, io, &env, &out.writer, dir, .off, !case.std_c_calls, &found, true, &.{}, &carried_texts, null)) orelse {
                std.debug.print("{s}", .{out.written()});
                return error.TestUnexpectedResult;
            };
            const m = d.module.?;
            const entry: Entry = if (case.library) .library else .program;
            try (try Eligibility.of(arena, m, entry, false)).note(&out.writer);
            try std.testing.expectEqualStrings("", out.written());
            const eligible = try Eligibility.of(arena, m, entry, true);
            try eligible.note(&out.writer);
            if (case.witness) |witness| {
                try std.testing.expectEqual(.threaded, std.meta.activeTag(eligible));
                const expect = try std.fmt.allocPrint(arena, "`{s}`", .{witness});
                try std.testing.expect(std.mem.indexOf(u8, out.written(), expect) != null);
                try std.testing.expect(std.mem.indexOf(u8, out.written(), "it can call these `#c(thread_bound)` functions") != null);
                try std.testing.expect(std.mem.indexOf(u8, out.written(), "No change needed.") != null);
            } else {
                const want: std.meta.Tag(Eligibility) = if (case.library) .not_considered else .eligible;
                try std.testing.expectEqual(want, std.meta.activeTag(eligible));
                try std.testing.expectEqualStrings("", out.written());
            }
            if (case.std_c_calls) {
                // A private copy of the rows the gate reads, to mark one at a time.
                var thread_bound = m;
                thread_bound.functions.changed = try m.functions.changed.clone(arena);
                thread_bound.functions.local = .fromOwnedSlice(try arena.dupe(C.Function, m.functions.local.items));
                for ([_]struct { name: []const u8, mark: ast.CCallMark }{
                    .{ .name = "kova_math_sin", .mark = .never_blocks },
                    .{ .name = "kova_crypto_sha256_init", .mark = .never_blocks },
                    .{ .name = "kova_crypto_sha256_update", .mark = .blocks },
                    .{ .name = "kova_crypto_sha256_digest", .mark = .never_blocks },
                    .{ .name = "kova_password_kdf_derive", .mark = .blocks },
                    .{ .name = "kova_password_kdf_verify", .mark = .blocks },
                    .{ .name = "kova_password_kdf_wipe_tag", .mark = .never_blocks },
                }) |expected| found: {
                    // The gate's two runs: the library rows this build selected, then its own.
                    for ([_][]C.Function{ thread_bound.functions.materialized(), thread_bound.functions.local.items }) |run| for (run) |*f| {
                        if (!f.reached or !f.in_std) continue;
                        const call = f.body.foreign_call orelse continue;
                        if (!std.mem.eql(u8, call.name orelse continue, expected.name)) continue;
                        try std.testing.expectEqual(expected.mark, f.c_call_mark);
                        // A reached std C wrapper can require threaded I/O too.
                        const src: diag.Source = .{ .name = f.file, .text = "", .line_starts = &.{0} };
                        f.c_mark_site = .{ .src = &src, .at = 0, .name = f.name };
                        f.c_call_mark = .thread_bound;
                        const blocked = try Eligibility.of(arena, thread_bound, entry, true);
                        try std.testing.expect(blocked == .threaded);
                        try std.testing.expectEqual(@as(usize, 1), blocked.threaded.count());
                        f.c_call_mark = expected.mark;
                        f.c_mark_site = null;
                        break :found;
                    };
                    std.debug.print("expected reached std C call {s}\n", .{expected.name});
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
};
