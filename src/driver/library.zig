//! Write native C libraries and their public headers.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c_exports = @import("../c_exports.zig");
const elf_keep = @import("elf_keep.zig");
const C = @import("../checked.zig");
const package = @import("../package.zig");
const temp = @import("../host/temp.zig");
const cflags = @import("../cflags.zig");
const objects = @import("../objects.zig");
const NativeRuntime = @import("c_build.zig").NativeRuntime;
const Bundled = @import("c_build.zig").Bundled;
const c_tools = @import("../c_tools.zig");
const rooted = @import("c_build.zig").rooted;
const runtimeMissing = @import("c_build.zig").runtimeMissing;
const tool = @import("c_build.zig").tool;
const linkFailed = @import("link_report.zig").linkFailed;
const Symbol = @import("../object_symbols.zig").Symbol;
const compileNativeCc = @import("native_build.zig").compileNativeCc;
const systemCompiler = @import("native_build.zig").systemCompiler;
const native_cc = @import("native_build.zig").native_cc;
const productDir = @import("package_io.zig").productDir;
const tempDir = @import("package_io.zig").tempDir;
const writeOutput = @import("package_io.zig").writeOutput;

/// Writes the C library `name` to the private staging directory:
/// `lib<name>.a` and `lib<name>.so` (`lib<name>.dylib` on macOS), from one native object,
/// and `<name>.h`, the header of its `export fn`s. Each is made in a temporary directory
/// first, so a failed build leaves none, then written whole (`writeOutput`). The object
/// joins the module's own with the runtime, `std`'s C and the packages' C, sources (`c`) and
/// side files of `c.h`s that hold a wrapper (`checkSides`), and keeps only the exports
/// global: so a library holds what C's would, a `.a` of one member, which a program's link
/// cuts to the exports it calls, as the shared library's link does. The shared library links
/// `c`'s libraries, and the header names those a program that links the `.a` links too. A
/// tool failure is reported on `out` and returns status 1.
pub fn buildLibrary(arena: Allocator, io: Io, env: *std.process.Environ.Map, out: *Io.Writer, module: C.Module, packages: package.PackageRows, c: package.CBuild, release: bool, runtime: NativeRuntime, name: []const u8, core: @import("native_build.zig").CoreCode, outputs: @import("build_outputs.zig").Outputs) !u8 {
    const target = @import("../host/target.zig").target;
    const tmp = try tempDir(arena, io, env);
    defer tmp.deinit(io, out);
    var build: objects.BuildDir = .{ .path = tmp.path };
    const product = try productDir(arena, io, tmp.path);
    const own = try std.fmt.allocPrint(arena, "{s}/{s}.o", .{ product, name });
    const built = switch (try compileNativeCc(arena, io, env, out, module, packages, c, release, &build, own, target, .library, runtime, core)) {
        .built => |b| b,
        .failed => return 1,
        .declined => @panic("core: an admitted library could not be linked"),
    };
    var cc: std.ArrayList([]const u8) = .empty;
    const compiler = try rooted(arena, io, systemCompiler(io, env, release, runtime, target));
    var words = std.mem.tokenizeScalar(u8, compiler, ' ');
    while (words.next()) |w| try cc.append(arena, w);
    var exports: std.ArrayList([]const u8) = .empty;
    for (module.localFunctions()) |f| if (f.exported) |x| {
        if (x.header) try exports.append(arena, f.name);
    };
    const files: Files = .{ .product = product, .name = name, .own = own, .cc = cc.items, .exports = exports.items };
    const obj = (if (target.os == .macos) try darwinObject(arena, io, out, files, built.objects) else try elfObject(arena, io, out, files, built.objects, built.library_roots)) orelse return 1;
    const archive, const shared, const header = outputs.files[0..3].*;
    const archive_path = try std.fs.path.join(arena, &.{ tmp.path, archive.name });
    const shared_path = try std.fs.path.join(arena, &.{ tmp.path, shared.name });
    if (!try archiveObject(arena, io, env, out, archive_path, obj)) return 1;
    var link = cc;
    const sanitize = runtime.sanitizer();
    if (target.os == .macos) {
        // A program finds it on its run path, as Apple's tools name a library built to be
        // shipped beside one. Apple's linker cuts it to what the exports reach and signs it ad hoc.
        try link.appendSlice(arena, &cflags.macos);
        try link.appendSlice(arena, &.{ "-dynamiclib", "-install_name", try std.fmt.allocPrint(arena, "@rpath/{s}", .{shared.name}), "-Wl,-dead_strip" });
        // Apple's linker leaves no name undefined in a library: a sanitized one links the
        // sanitizer's runtime, the host's own, which `dyld` loads once.
        try link.appendSlice(arena, sanitize.flags());
    } else {
        // A section a C source's `__start_` or `__stop_` symbol names is kept, as GNU ld does
        // unasked and LLVM's lld doesn't.
        try link.appendSlice(arena, &.{ "-shared", "-pthread", "-Wl,--gc-sections", "-Wl,-z,nostart-stop-gc" });
        try link.appendSlice(arena, native_cc.immutable_data_link_flags);
        // Deleting mimalloc's pthread key at unload cannot wait for a host thread already
        // running its destructor. Keep the code mapped so thread exit can finish safely.
        if (built.library_private_heap) try link.append(arena, "-Wl,-z,nodelete");
        // Clang leaves the sanitizer runtime to the host executable.
        if (sanitize == .none) try link.append(arena, "-Wl,-z,defs");
        try link.appendSlice(arena, sanitize.flags());
    }
    try link.appendSlice(arena, &.{ "-o", shared_path, obj });
    const libs = try arena.alloc([]const u8, c.libs.len);
    for (c.libs, libs) |l, *x| {
        x.* = l.name;
        try link.append(arena, try std.fmt.allocPrint(arena, "-l{s}", .{l.name}));
    }
    // macOS's `libm` is `libSystem`, which the driver links.
    if (target.os != .macos) try link.appendSlice(arena, &cflags.libm);
    const linked = try temp.run(arena, io, .{ .argv = link.items });
    if (!linked.term.success()) {
        // The exports are the object's only global names: one a library member the link
        // takes defines too is the user's clash, not kova's bug.
        const symbols = try arena.alloc(Symbol, exports.items.len);
        for (exports.items, symbols) |n, *x| x.* = .{ .name = n, .kind = .strong };
        if (try linkFailed(arena, env, out, module, packages, c, linked, sanitize, &.{.{ .by = .kova, .symbols = symbols }})) return 1;
        if (try runtimeMissing(arena, link.items[0], linked.stderr)) |e| {
            try out.print("{s}\n{s}", .{ e, linked.stderr });
            return 1;
        }
        try out.print("error: `{s}` failed on the library's object; " ++ bug_report.report ++ "\n{s}{s}", .{ link.items[0], linked.stdout, linked.stderr });
        return 1;
    }
    var h: Io.Writer.Allocating = .init(arena);
    try c_exports.header(arena, &h.writer, module, name, shared.name, libs);
    try writeOutput(arena, io, archive.staged, .{ .made = archive_path }, .default_file);
    try writeOutput(arena, io, shared.staged, .{ .made = shared_path }, .executable_file);
    try writeOutput(arena, io, header.staged, .{ .text = h.written() }, .default_file);
    return 0;
}

/// Write a new static archive and report archiver failures with the tool to install.
fn archiveObject(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, path: []const u8, obj: []const u8) !bool {
    const install = if (@import("../host/target.zig").target.os == .macos)
        "install or select Apple's Xcode Command Line Tools"
    else
        "put GNU `ar` or LLVM `ar` (`llvm-ar`) on the PATH";
    const command = c_tools.archiveCommand(io, env) orelse {
        try out.print("error: building a static library needs `ar` or `llvm-ar`: {s}\n", .{install});
        return false;
    };
    try c_tools.prepareArchiveMember(io, obj);
    const argv = try std.mem.concat(arena, []const u8, &.{ command, &.{ path, obj } });
    const result = temp.run(arena, io, .{ .argv = argv, .environ_map = env }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => {
            try out.print("error: can't start `{s}` to build the static library ({s}): {s}\n", .{ command[0], @errorName(err), install });
            return false;
        },
        else => |e| return e,
    };
    if (result.term.success()) return true;
    try out.print("error: `{s}` couldn't write the static library: check the tool's error below; if the tool is missing or doesn't support deterministic archives, {s}\n{s}{s}", .{ command[0], install, result.stdout, result.stderr });
    return false;
}

/// What both ways of joining a library's object take: where it goes, the module's own
/// object, the C driver's words and the C names of the exports, the only globals it keeps.
const Files = struct {
    product: []const u8,
    name: []const u8,
    own: []const u8,
    cc: []const []const u8,
    exports: []const []const u8,
};

/// The library's ELF object: position-independent, a section per function and variable.
/// `std`'s C joins the module's by `cc -r --gc-sections`, rooted at the exports (`roots`), so
/// the object holds what they reach of the two, whose sections kova knows; the packages' C
/// joins it whole, by `cc -r`, as `ld -r` sees no section a final link keeps by name, a
/// `.ctors` or a linker set's, which `__start_`/`__stop_` symbols reach. Where either joins,
/// everything the object defines but the exports (a library has one at least) is made local
/// (`elf_keep.zig`), an assembly source's `.globl` too, which `-fvisibility=hidden` doesn't
/// reach, or a C source's `visibility("default")`, since `ld -r` keeps hidden globals global.
/// Null when a step fails, reported on `out`.
fn elfObject(arena: Allocator, io: Io, out: *Io.Writer, files: Files, bundled: Bundled, roots: []const []const u8) !?[]const u8 {
    const reached = try std.fmt.allocPrint(arena, "{s}/{s}-reached.o", .{ files.product, files.name });
    var join: std.ArrayList([]const u8) = .fromOwnedSlice(try arena.dupe([]const u8, files.cc));
    try join.appendSlice(arena, &cflags.join);
    try join.append(arena, "-Wl,--gc-sections");
    try join.appendSlice(arena, roots);
    try join.appendSlice(arena, &.{ "-o", reached, files.own });
    try join.appendSlice(arena, bundled.std);
    if (!try tool(arena, io, out, join.items)) return null;
    // The packages' C whole: a section only its name keeps would be lost to `-r --gc-sections`.
    const obj = if (bundled.package.len == 0) reached else obj: {
        const all = try std.fmt.allocPrint(arena, "{s}/{s}-all.o", .{ files.product, files.name });
        if (!try tool(arena, io, out, try std.mem.concat(arena, []const u8, &.{ files.cc, &cflags.join, &.{ "-o", all, reached }, bundled.package }))) return null;
        break :obj all;
    };
    // Only the exports stay global.
    if (bundled.package.len + bundled.std.len > 0) {
        var keep: std.StringHashMapUnmanaged(void) = .empty;
        for (files.exports) |n| try keep.put(arena, n, {});
        const bytes = try Io.Dir.cwd().readFileAlloc(io, obj, arena, .unlimited);
        elf_keep.keepGlobals(arena, bytes, &keep) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidObject, error.UnsupportedSection => {
                try out.print("error: `{s} -r` wrote an object kova can't read ({s}); " ++ bug_report.report ++ "\n", .{ files.cc[0], @errorName(err) });
                return null;
            },
        };
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = obj, .data = bytes });
    }
    return obj;
}

/// The library's Mach-O object, joined by Apple's linker (`cc -r`) from the module's own, the
/// packages' C whole, and what they need of the install's archives of the runtime, built for
/// a library, and `std`'s C (`bundled.std`), member by member as a final link takes them.
/// Apple's linker can't dead-strip a joined object (`-r` refuses `-dead_strip`), so the
/// shared library's link and a program's that links the `.a` with `-dead_strip` cut it to what
/// the exports reach. Its export list keeps the exports alone global and makes every other
/// name local, a hidden one or an assembly source's `.globl` alike, so kova rewrites nothing.
/// Null when a step fails, reported on `out`.
fn darwinObject(arena: Allocator, io: Io, out: *Io.Writer, files: Files, bundled: Bundled) !?[]const u8 {
    var list: Io.Writer.Allocating = .init(arena);
    // C names take macOS's `_`.
    for (files.exports) |n| try list.writer.print("_{s}\n", .{n});
    const exports = try std.fmt.allocPrint(arena, "{s}/{s}.exports", .{ files.product, files.name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = exports, .data = list.written() });
    const obj = try std.fmt.allocPrint(arena, "{s}/{s}-all.o", .{ files.product, files.name });
    const join = try std.mem.concat(arena, []const u8, &.{ files.cc, &cflags.macos, &cflags.join, &.{ try std.fmt.allocPrint(arena, "-Wl,-exported_symbols_list,{s}", .{exports}), "-o", obj, files.own }, bundled.package, bundled.std });
    if (!try tool(arena, io, out, join)) return null;
    return obj;
}
