//! Embedded `std` C headers and sources, with per-module materialization and object caching.
//! The C sources listed in `std/kova.toml`, their headers and vendored includes are embedded
//! as `std`'s `.kova` files are (`build.zig` lists them), and written once to
//! `$XDG_CACHE_HOME/kova/std-c/<hash>/` (else
//! `~/.cache/kova/std-c/`), a tree per module of `std` with C, `<hash>` of its own files'
//! text, where the C compiler reads them as files, and `objects.zig`'s keys, by each file's
//! path and identity, find them again (`dir`): so an edit to one module's C rewrites that
//! module's tree alone, and only its objects compile again.
//!
//! A module's `c.h` is read where a build reaches the module (`driver/std_units.zig`, `StdUnits`), from
//! the text `kova` holds, named where the tree puts it (`treePath`); everything else is only for
//! a build one of whose reached functions of `std` calls C (`called`): the tree written, the
//! side file of `c.h` compiled, and the sources compiled and linked, with flags of their own
//! (`cflags.std_c`, the build's C compiler and sanitizer), whatever the build's, into
//! `std-c/obj/`. With neither variable set, such a build is refused (`driver/std_units.zig`,
//! `stdCMissing`), as `deps` refuses: a fixed directory every user shares would let one
//! plant objects another links. A check, or a build that calls none of it, needs no cache.
//!
//! One object per module of `std` with C (`modules`), and a build compiles and links those
//! of the modules whose C it calls, no other (`moduleObjects`): a module with C is a directory under
//! `std/` that holds a `c.h`, and its sources are those `[c] sources` lists under that
//! directory (`owner`: under the deepest such directory, where one module's is inside
//! another's; a source under none fails `zig build test`). Each module's sources are
//! compiled with `-I` of their own directories and of the module's, and with its names
//! header first (`namesHeader`, `std/crypto/crypto_names.h`), and joined into one object.
//! Its `c.h`'s functions are named `kova_<module>_*` (`kova_crypto_*` for `std::crypto`);
//! the header renames every other name the module's C defines into `kova__<module>_*`, so
//! each global the object defines is in the module's own namespace, and a program's C,
//! another module's or the C library can define the same name. So a new module's C is its
//! directory under `std/`, its `c.h` with functions named so, its sources added to
//! `[c] sources`, and its names header written by `tools/std_c_names.py`; nothing here changes.

const std = @import("std");
const bug_report = @import("bug_report.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const C = @import("checked.zig");
const cflags = @import("cflags.zig");
const store = @import("store.zig");
const objects = @import("objects.zig");
const package = @import("package.zig");
const c_cache = @import("c_cache.zig");
const quota = @import("cache_quota.zig");
const c_tools = @import("c_tools.zig");
const temp = @import("host/temp.zig");

/// `std`'s C files, each by its path under `lib/std` and its text.
const files = files: {
    const names = @import("std_files").c_names;
    var out: [names.len]struct { path: []const u8, text: []const u8 } = undefined;
    for (names, &out) |n, *f| f.* = .{ .path = n, .text = @embedFile("std/" ++ n) };
    break :files out;
};

/// The text of `std`'s file `path`, which `build.zig` lists.
pub fn text(path: []const u8) []const u8 {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f.text;
    unreachable;
}

/// A tree of the cache whose root wasn't touched for this long is deleted when another is
/// written; a build that uses one touches it once a day.
const unused_ns = 7 * day_ns;
const day_ns = 24 * 60 * 60 * std.time.ns_per_s;

/// The real path so the source paths, `-I` flags and joined-object keys are the same
/// through the runner's per-case cache symlinks as in the prebuild.
fn cacheRoot(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !?[]const u8 {
    const root = try store.cacheDir(arena, io, env, "std-c") orelse return null;
    return try Io.Dir.cwd().realPathFileAlloc(io, root, arena);
}

/// The directory, absolute, that holds the C files of `modules[m]`, those under its directory
/// (`owner`), as `lib/std` does (`crypto/hacl/Hacl_P256.c`), written the first
/// time a build asks for this text of them: into a directory of its own, then renamed into
/// place, so builds at once share it. A tree whose files aren't this text, as a hand that
/// edited or deleted one leaves it, is moved aside and written again. The first write of a
/// tree deletes those no build has used for a week, as an older `kova`'s, and those moved
/// aside. Null when the environment names no cache (no `HOME`, no `XDG_CACHE_HOME`).
pub fn dir(arena: Allocator, io: Io, env: *const std.process.Environ.Map, m: usize) !?[]const u8 {
    const root = try cacheRoot(arena, io, env) orelse return null;
    return try writeTree(arena, io, root, m);
}

fn writeTree(arena: Allocator, io: Io, root: []const u8, m: usize) ![]const u8 {
    const tree = treeName(m);
    const name: []const u8 = &tree;
    var parent = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer parent.close(io);
    const now = Io.Timestamp.now(io, .real).nanoseconds;
    var random: [8]u8 = undefined;
    if (parent.statFile(io, name, .{})) |stat| {
        // Touched before it is read, so another module's build, sweeping as it writes its
        // own tree, sees it in use the sooner.
        if (now - stat.mtime.nanoseconds > day_ns) parent.setTimestampsNow(io, name, .{}) catch {};
        if (try intact(arena, io, parent, name, m)) return try std.fs.path.join(arena, &.{ root, name });
        // Named as a killed build's, which the sweep below deletes; this one at once.
        io.random(&random);
        const aside = try std.fmt.allocPrint(arena, "tmp-{x}", .{&random});
        parent.rename(name, parent, aside, io) catch {};
        parent.deleteTree(io, aside) catch {};
    } else |_| {}
    io.random(&random);
    const tmp = try std.fmt.allocPrint(arena, "tmp-{x}", .{&random});
    errdefer parent.deleteTree(io, tmp) catch {};
    for (files) |f| if (owner(modules, f.path) == m) {
        const path = try std.fs.path.join(arena, &.{ tmp, f.path });
        try parent.createDirPath(io, std.fs.path.dirname(path).?);
        try parent.writeFile(io, .{ .sub_path = path, .data = f.text });
    };
    parent.rename(tmp, parent, name, io) catch |err| switch (err) {
        // Another build wrote it first.
        error.DirNotEmpty => parent.deleteTree(io, tmp) catch {},
        else => |e| return e,
    };
    var it = parent.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory or std.mem.eql(u8, e.name, name) or std.mem.eql(u8, e.name, "obj")) continue;
        const stat = parent.statFile(io, e.name, .{}) catch continue;
        // A `tmp-` one a killed build left, after an hour.
        const age = now - stat.mtime.nanoseconds;
        if (if (std.mem.startsWith(u8, e.name, "tmp-")) age > 60 * 60 * std.time.ns_per_s else age > unused_ns) parent.deleteTree(io, e.name) catch {};
    }
    return try std.fs.path.join(arena, &.{ root, name });
}

/// The path a check names this module's `c.h` by (`driver/std_units.zig`, `StdC`). A check reads the
/// embedded header, so this doesn't create or resolve the cache root. A build writes the
/// tree through `dir`; both paths lead to the same tree through any cache symlink. Null as `dir`.
pub fn treePath(arena: Allocator, env: *const std.process.Environ.Map, m: usize) !?[]const u8 {
    const root = try store.cachePath(arena, env, "std-c") orelse return null;
    const tree = treeName(m);
    return try std.fs.path.join(arena, &.{ root, &tree });
}

/// The name of the tree of this text of the C files of `modules[m]`.
fn treeName(m: usize) [16]u8 {
    var hash: std.hash.Wyhash = .init(0);
    for (files) |f| if (owner(modules, f.path) == m) {
        hash.update(f.path);
        hash.update(std.mem.asBytes(&f.text.len));
        hash.update(f.text);
    };
    var name: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&name, "{x:0>16}", .{hash.final()}) catch unreachable;
    return name;
}

/// Whether the tree `name` in `parent` holds each of the files of `modules[m]` with its text.
fn intact(arena: Allocator, io: Io, parent: Io.Dir, name: []const u8, m: usize) !bool {
    for (files) |f| if (owner(modules, f.path) == m) {
        const got = parent.readFileAlloc(io, try std.fs.path.join(arena, &.{ name, f.path }), arena, .limited(f.text.len + 1)) catch return false;
        if (!std.mem.eql(u8, got, f.text)) return false;
    };
    return true;
}

test dir {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(arena);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try env.put("XDG_CACHE_HOME", root);
    const crypto = moduleOf("std/crypto/c.h").?;
    const math = moduleOf("std/math/c.h").?;
    const first = (try dir(arena, io, &env, crypto)).?;
    try std.testing.expectEqualStrings(first, (try dir(arena, io, &env, crypto)).?);
    try std.testing.expectEqualStrings(first, (try treePath(arena, &env, crypto)).?);
    // The prebuild and a case's cache symlink give the same paths to object builds.
    try tmp.dir.createDirPath(io, "case-cache/kova");
    try tmp.dir.symLink(io, "../../kova/std-c", "case-cache/kova/std-c", .{ .is_directory = true });
    try env.put("XDG_CACHE_HOME", try std.fs.path.join(arena, &.{ root, "case-cache" }));
    try std.testing.expectEqualStrings(std.fs.path.dirname(first).?, (try cacheRoot(arena, io, &env)).?);
    try std.testing.expectEqualStrings(first, (try dir(arena, io, &env, crypto)).?);
    // A module's tree holds its files alone.
    const glue = try std.fs.path.join(arena, &.{ first, "crypto/glue.c" });
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ first, "math" }), .{}));
    const math_tree = (try dir(arena, io, &env, math)).?;
    const sin = try std.fs.path.join(arena, &.{ math_tree, "math/musl/sin.c" });
    // A file of math's edited, then deleted: each time math's tree written again, in the same
    // place, and crypto's left as it is, so its objects' keys, by its files' identities, hold.
    const inode = (try Io.Dir.cwd().statFile(io, glue, .{})).inode;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sin, .data = "edited" });
    try std.testing.expectEqualStrings(math_tree, (try dir(arena, io, &env, math)).?);
    try std.testing.expectEqualStrings(text("math/musl/sin.c"), try Io.Dir.cwd().readFileAlloc(io, sin, arena, .unlimited));
    try Io.Dir.cwd().deleteFile(io, sin);
    _ = try dir(arena, io, &env, math);
    try std.testing.expectEqualStrings(text("math/musl/sin.c"), try Io.Dir.cwd().readFileAlloc(io, sin, arena, .unlimited));
    try std.testing.expectEqualStrings(first, (try dir(arena, io, &env, crypto)).?);
    try std.testing.expectEqual(inode, (try Io.Dir.cwd().statFile(io, glue, .{})).inode);
    // Nothing but the two trees is left: the damaged ones are gone.
    var parent = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(first).?, .{ .iterate = true });
    defer parent.close(io);
    var it = parent.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try std.testing.expectEqual(2, count);
    // No cache named: no tree written anywhere.
    try std.testing.expectEqual(null, try dir(arena, io, &.init(arena), crypto));
}

/// The modules of `std` with C, each by its directory under `std/` (`crypto`): those that
/// hold a `c.h`, sorted, as `build.zig` lists them for the case runner too.
pub const modules = @import("std_files").c_modules;

/// The index in `modules` of the module of `std`'s file `file` (`std/crypto/p384.kova`), null
/// where its module has no C.
pub fn moduleOf(file: []const u8) ?usize {
    const d = std.fs.path.dirname(file) orelse return null;
    if (!std.mem.startsWith(u8, d, "std/")) return null;
    for (modules, 0..) |m, k| if (std.mem.eql(u8, m, d["std/".len..])) return k;
    return null;
}

/// The modules whose C a function of `std` that `module` reaches calls, its body or one of
/// its anonymous functions, by index in `modules`: the program links their objects
/// (`moduleObjects`), and no other's.
pub fn called(module: C.Module) [modules.len]bool {
    var out: [modules.len]bool = @splat(false);
    // A file that calls C imports `c`, so its module has a `c.h`.
    for ([_][]const C.Function{ module.libraryFunctions(), module.localFunctions() }) |run| for (run) |*f| {
        if (!f.reached or f.generic) continue;
        if (f.pack_flags) |flags| {
            for (&out, 0..) |*used, i| if ((flags.c >> @intCast(i)) & 1 != 0) {
                used.* = true;
            };
        } else if (f.in_std and callsC(f.body)) out[moduleOf(f.file).?] = true;
    };
    return out;
}

fn callsC(body: C.Body) bool {
    if (body.calls_c) return true;
    for (body.anons) |a| if (callsC(a.body)) return true;
    return false;
}

/// The objects of `std`'s C a program or a library links, one for each module whose C it
/// calls (`called`), in `modules`' order, built as `build` says: each source of
/// those modules compiled with `build.stdC`'s flags, `-I` of each of its module's
/// sources' directories and of the module's, and its names header (`cflags.stdNames`), from
/// the cache of objects in `std-c/obj/` or into it (`objects.zig`), then each module's
/// joined (`join`, with `join_flags` too: another target's and its linker), kept there too, by the objects' names; where `std-c/obj/` can't be made, into
/// `build`, the build's own directory. Null when a step fails, which is reported on `out` as
/// `bug_report.report` says.
pub fn moduleObjects(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, calls: []const bool, c_build: cflags.Build, join_flags: []const []const u8, build: *objects.BuildDir) !?[]const []const u8 {
    // The check that reached the C read its `c.h` from the cache, or refused the build.
    const root = (try cacheRoot(arena, io, env)).?;
    var roots: [modules.len][]const u8 = @splat("");
    for (calls, &roots, 0..) |c, *r, m| if (c) {
        r.* = try writeTree(arena, io, root, m);
    };
    const tree: Tree = .{
        .roots = &roots,
        .obj = try std.fs.path.join(arena, &.{ root, "obj" }),
        .sources = try package.cSources(arena, text("kova.toml")),
        .modules = modules,
    };
    return tree.moduleObjects(arena, io, env, out, calls, c_build, join_flags, build);
}

/// `std`'s C as trees of files: the modules with C, by directory, as `modules` (a test's, of
/// its own), the directory of each called one's tree, absolute, by index in `modules`, the
/// cache of their objects, and the sources `[c]` lists, by path from a tree.
const Tree = struct {
    roots: []const []const u8,
    obj: []const u8,
    sources: []const []const u8,
    modules: []const []const u8,

    /// `moduleObjects`, of this tree.
    fn moduleObjects(t: Tree, arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, calls: []const bool, c_build: cflags.Build, join_flags: []const []const u8, build: *objects.BuildDir) !?[]const []const u8 {
        const cc = c_build.cc;
        const argv = try c_build.stdC(arena);
        // The sources of the modules called, each with its module's include path: each
        // source's directory, so the vendored C finds its headers as its own build lays them
        // out (`std/crypto/VENDOR.md`), then the module's, where its names header is. All
        // compiled in one call, so up to `jobs_max` at once.
        var sources: std.ArrayList(objects.Source) = .empty;
        var of: std.ArrayList(usize) = .empty;
        for (t.modules, calls, 0..) |name, c, m| if (c) {
            var include: std.ArrayList([]const u8) = .empty;
            for (t.sources) |s| if (owner(t.modules, s) == m) {
                const flag = try std.fmt.allocPrint(arena, "-I{s}", .{std.fs.path.dirname(s) orelse "."});
                const seen = for (include.items) |x| {
                    if (std.mem.eql(u8, x, flag)) break true;
                } else false;
                if (!seen) try include.append(arena, flag);
            };
            const own = try std.fmt.allocPrint(arena, "-I{s}", .{name});
            const seen = for (include.items) |x| {
                if (std.mem.eql(u8, x, own)) break true;
            } else false;
            if (!seen) try include.append(arena, own);
            try include.append(arena, try cflags.stdNames(arena, name));
            for (t.sources) |s| if (owner(t.modules, s) == m) {
                try sources.append(arena, .{ .dir = t.roots[m], .path = s, .flags = include.items });
                try of.append(arena, m);
            };
        };
        const obj_dir = t.obj;
        var cache: objects.Objects = .{ .env = env, .cache = if (Io.Dir.cwd().createDirPath(io, obj_dir)) obj_dir else |_| null, .build = build, .cap = quota.bytes(env, .std_objects) };
        const made = cache.objects(arena, io, argv, sources.items) catch |err| switch (err) {
            error.FileNotFound => {
                try out.print("error: there is no C compiler `{s}`, to build `std`'s C: install one, as `cc`, or set `$CC` to one, as `CC=clang`\n", .{cc[0]});
                return null;
            },
            else => |e| return e,
        };
        for (sources.items, made) |s, m| if (m == .failed) {
            try out.print("error: the C compiler `{s}` fails on `std`'s C, `std/{s}`: either it doesn't find a header of the C library, or " ++ bug_report.report ++ "\n{s}", .{ try std.mem.join(arena, " ", cc), s.path, m.failed });
            return null;
        };
        var joined: std.ArrayList([]const u8) = .empty;
        // The whole command but its files, so the key changes with any of its words.
        const joiner = try std.mem.concat(arena, []const u8, &.{ cc, &cflags.join, join_flags });
        const kept = if (cache.cache != null) Io.Dir.cwd().openDir(io, obj_dir, .{}) catch null else null;
        defer if (kept) |d| d.close(io);
        var joined_miss = false;
        defer if (joined_miss) c_cache.sweep(io, obj_dir, cache.cap);
        for (calls, 0..) |c, m| if (c) {
            var objs: std.ArrayList([]const u8) = .empty;
            var hash: std.crypto.hash.Blake3 = .init(.{});
            c_tools.command(io, env, &hash, joiner, cc.len);
            var cacheable = kept != null;
            for (made, of.items) |o, in| if (in == m) {
                try objs.append(arena, o.built.path);
                if (o.built.entry) |entry| hash.update(entry) else cacheable = false;
            };
            const into = try build.objectPath(arena);
            try joined.append(arena, into);
            const entry = cache_name: {
                if (!cacheable) break :cache_name null;
                var key: [16]u8 = undefined;
                hash.final(&key);
                break :cache_name try std.fmt.allocPrint(arena, "std-{x}.o", .{&key});
            };
            if (entry) |file| {
                if (kept.?.openFile(io, ".", .{ .lock = .shared })) |gate| {
                    defer gate.close(io);
                    if (c_cache.pin(io, kept.?, file, into)) continue;
                } else |_| {}
            }
            if (!try join(arena, io, out, joiner, objs.items, into)) return null;
            if (entry) |file| {
                joined_miss = true;
                const gate = kept.?.openFile(io, ".", .{ .lock = .shared }) catch continue;
                defer gate.close(io);
                Io.Dir.cwd().hardLink(into, kept.?, file, io, .{}) catch {
                    Io.Dir.cwd().copyFile(into, kept.?, file, io, .{ .replace = false }) catch {};
                };
            }
        };
        return joined.items;
    }
};

/// The index in `mods` (`modules`, or a test's) of the module whose file `path` (by its path
/// under `std/`) is: the one whose directory holds it, the deepest where one module's is
/// inside another's.
fn owner(mods: []const []const u8, path: []const u8) ?usize {
    var best: ?usize = null;
    for (mods, 0..) |m, k| {
        const inside = path.len > m.len and std.mem.startsWith(u8, path, m) and path[m.len] == '/';
        if (inside and (best == null or m.len > mods[best.?].len)) best = k;
    }
    return best;
}

// Each C file of `std` but `kova.toml` (read from the text `kova` holds) is of a module
// with C: none is left out of every tree, no source out of every build.
test "each of std's C files is of a module with a c.h" {
    for (files) |f| if (owner(modules, f.path) == null and !std.mem.eql(u8, f.path, "kova.toml")) {
        std.debug.print("`std/{s}` is in no directory of `std` with a `c.h`\n", .{f.path});
        return error.TestUnexpectedResult;
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (try package.cSources(arena_state.allocator(), text("kova.toml"))) |s| try std.testing.expect(owner(modules, s) != null);
    try std.testing.expectEqual(moduleOf("std/crypto/p384.kova"), owner(modules, "crypto/hacl/Hacl_P256.c"));
    try std.testing.expectEqual(null, moduleOf("std/os/os.kova"));
    try std.testing.expectEqual(null, moduleOf("std/list.kova"));
    const nested: []const []const u8 = &.{ "a", "a/b", "ab" };
    try std.testing.expectEqual(.{ 0, 1, 2, null }, .{ owner(nested, "a/x.c"), owner(nested, "a/b/y/z.c"), owner(nested, "ab/w.c"), owner(nested, "c/v.c") });
}

/// `objs` joined by `joiner` (`cc -r` and its flags, `cflags.join`) into `into`. False when it
/// fails, which is reported on `out` as `bug_report.report` says.
fn join(arena: Allocator, io: Io, out: *Io.Writer, joiner: []const []const u8, objs: []const []const u8, into: []const u8) !bool {
    const step = try std.mem.concat(arena, []const u8, &.{ joiner, &.{ "-o", into }, objs });
    const r = try temp.run(arena, io, .{ .argv = step });
    if (r.term.success()) return true;
    try out.print("error: `{s}` failed on `std`'s C; " ++ bug_report.report ++ "\n{s}{s}", .{ step[0], r.stdout, r.stderr });
    return false;
}

// Two modules with C, `a` (a glue, and a vendored C source beside a header of its own and an
// assembly one) and `b`: a build that calls `a`'s compiles and links `a`'s object alone, and
// one that calls both finds `a`'s in the cache and compiles `b`'s. `a`'s names header renames
// the vendored names, so a program that defines them too links, and each side uses its own.
test "a build compiles the C of the modules it calls, each into an object of its own" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(io, &env, "cc", &buf) == null) return error.SkipZigTest;
    // The fixture's assembly is ELF's, and its names are C's unprefixed, as no Mach-O symbol is.
    if (@import("host/target.zig").target.objectFormat() != .elf) return error.SkipZigTest;
    for ([_][2][]const u8{
        .{ "tree/a/glue.c", "#include \"inner.h\"\nint kova_a_f(void) { return inner() + table; }\n" },
        .{ "tree/a/lib/inner.h", "int inner(void);\nextern int table;\n" },
        .{ "tree/a/lib/inner.c", "#include \"inner.h\"\nint inner(void) { return 1; }\n" },
        .{ "tree/a/lib/table.S", ".data\n.globl table\ntable: .long 1\n.section .note.GNU-stack,\"\",%progbits\n" },
        .{ "tree/a/a_names.h", "#define inner kova__a_inner\n#define table kova__a_table\n" },
        .{ "tree/b/glue.c", "int kova_b_g(void) { return 3; }\n" },
        .{ "tree/b/b_names.h", "" },
        .{ "main_a.c", "int kova_a_f(void);\nint inner(void) { return 5; }\nint table = 7;\nint main(void) { return kova_a_f() == 2 && inner() + table == 12 ? 0 : 1; }\n" },
        .{ "main_ab.c", "int kova_a_f(void);\nint kova_b_g(void);\nint main(void) { return kova_a_f() + kova_b_g() == 5 ? 0 : 1; }\n" },
    }) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    try tmp.dir.createDirPath(io, "build");
    const root = try std.fs.path.join(arena, &.{ top, "tree" });
    const tree: Tree = .{ .roots = &.{ root, root }, .obj = try std.fs.path.join(arena, &.{ top, "obj" }), .sources = &.{ "a/glue.c", "a/lib/inner.c", "a/lib/table.S", "b/glue.c" }, .modules = &.{ "a", "b" } };
    var build: objects.BuildDir = .{ .path = try std.fs.path.join(arena, &.{ top, "build" }) };
    var out: Io.Writer.Allocating = .init(arena);
    var counts: [2]usize = undefined;
    var firsts: [2]Io.File.INode = undefined;
    for ([_][]const bool{ &.{ true, false }, &.{ true, true } }, [_][]const u8{ "main_a", "main_ab" }, &counts, &firsts) |calls, main, *count, *first| {
        const objs = (try tree.moduleObjects(arena, io, &env, &out.writer, calls, .{ .cc = &.{"cc"}, .release = true }, &.{}, &build)) orelse {
            std.debug.print("{s}", .{out.written()});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(std.mem.count(bool, calls, &.{true}), objs.len);
        first.* = (try Io.Dir.cwd().statFile(io, objs[0], .{})).inode;
        const exe = try std.fs.path.join(arena, &.{ top, main });
        const r = try temp.run(arena, io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ &.{ "cc", "-o", exe, try std.fmt.allocPrint(arena, "{s}.c", .{exe}) }, objs }) });
        if (!r.term.success()) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
        try std.testing.expect(r.term.success());
        try std.testing.expect((try temp.run(arena, io, .{ .argv = &.{exe} })).term.success());
        // What the cache holds: each source's object compiled, and each module's join.
        var obj = try tmp.dir.openDir(io, "obj", .{ .iterate = true });
        defer obj.close(io);
        var it = obj.iterate();
        count.* = 0;
        while (try it.next(io)) |e| count.* += @intFromBool(std.mem.endsWith(u8, e.name, ".o"));
    }
    // `a`'s three sources and its join; then `b`'s source and join, `a`'s found again.
    // A wrapper still links the same programs but keeps all objects private, as does a host
    // whose C compiler's reads can't be traced (`objects.zig`, `cachedObject`).
    const share = @import("host/c_include_trace.zig").supported and objects.trustedDriver(io, &env, "cc");
    try std.testing.expectEqual(@as([2]usize, if (share) .{ 4, 6 } else .{ 0, 0 }), counts);
    try std.testing.expectEqual(share, firsts[0] == firsts[1]);

    // With neither object cache available, the package and std C share a build
    // directory. The std batch must leave the earlier package object intact.
    try tmp.dir.createDirPath(io, "uncached/kova/std-c");
    try tmp.dir.writeFile(io, .{ .sub_path = "uncached/kova/obj", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "uncached/kova/std-c/obj", .data = "" });
    const cache_root = try std.fs.path.join(arena, &.{ top, "uncached" });
    try env.put("XDG_CACHE_HOME", cache_root);
    var package_objects: objects.Objects = .init(arena, io, &env, &build);
    const main_obj = (try package_objects.object(arena, io, &.{"cc"}, .{ .dir = top, .path = "main_a.c" })).built;
    try std.testing.expect(!main_obj.cached);
    var loose_tree = tree;
    loose_tree.obj = try std.fs.path.join(arena, &.{ cache_root, "kova/std-c/obj" });
    const loose = (try loose_tree.moduleObjects(arena, io, &env, &out.writer, &.{ true, false }, .{ .cc = &.{"cc"}, .release = true }, &.{}, &build)).?;
    const exe = try std.fs.path.join(arena, &.{ top, "loose" });
    const linked = try temp.run(arena, io, .{ .argv = &.{ "cc", "-o", exe, main_obj.path, loose[0] } });
    if (!linked.term.success()) std.debug.print("{s}{s}", .{ linked.stdout, linked.stderr });
    try std.testing.expect(linked.term.success());
    try std.testing.expect((try temp.run(arena, io, .{ .argv = &.{exe} })).term.success());
}

test "password KDF: RFC 9106, bounds, allocation failure and wipes" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(io, &env, "cc", &buf) == null) return error.SkipZigTest;
    // The allocation failures and wipes are counted through the GNU linker's `--wrap`, which
    // Apple's `ld` lacks.
    if (!@import("host/target.zig").linux) return error.SkipZigTest;
    try env.put("XDG_CACHE_HOME", root);
    const m = moduleOf("std/password_kdf/password_kdf.kova").?;
    const tree = (try dir(arena, io, &env, m)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "test.c", .data = @embedFile("password_kdf_test.c") });
    const test_c = try std.fs.path.join(arena, &.{ root, "test.c" });
    const exe = try std.fs.path.join(arena, &.{ root, "test" });
    const glue = try std.fs.path.join(arena, &.{ tree, "password_kdf/glue.c" });
    const mono = try std.fs.path.join(arena, &.{ tree, "password_kdf/monocypher/monocypher.c" });
    const include = std.fs.path.dirname(glue) orelse unreachable;
    for ([_][]const []const u8{
        &.{ "cc", "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-I", include, "-Wl,--wrap=malloc,--wrap=free,--wrap=crypto_wipe", "-o", exe, test_c, glue, mono },
        &.{exe},
    }) |argv| {
        const r = try temp.run(arena, io, .{ .argv = argv });
        if (!r.term.success()) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
        try std.testing.expect(r.term.success());
    }
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end tests of a second or more each: `zig build test-slow` runs them, `zig build test`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "std C objects are reused through a cache symlink, not across different flags" {
        if (!@import("host/c_include_trace.zig").supported) return error.SkipZigTest;
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var env: std.process.Environ.Map = .init(arena);
        if (!objects.trustedDriver(io, &env, "cc")) return error.SkipZigTest;
        var calls: [modules.len]bool = @splat(false);
        calls[moduleOf("std/math/c.h").?] = true;
        var out: Io.Writer.Allocating = .init(arena);
        try env.put("XDG_CACHE_HOME", root);
        var build: objects.BuildDir = .{ .path = root };
        const prebuilt = (try moduleObjects(arena, io, &env, &out.writer, &calls, .{ .cc = &.{"cc"}, .release = true }, &.{}, &build)) orelse {
            std.debug.print("{s}", .{out.written()});
            return error.TestUnexpectedResult;
        };
        const cwd = Io.Dir.cwd();
        const before = try cwd.statFile(io, prebuilt[0], .{});

        try tmp.dir.createDirPath(io, "case-cache/kova");
        try tmp.dir.symLink(io, "../../kova/std-c", "case-cache/kova/std-c", .{ .is_directory = true });
        try env.put("XDG_CACHE_HOME", try std.fs.path.join(arena, &.{ root, "case-cache" }));
        const reused = (try moduleObjects(arena, io, &env, &out.writer, &calls, .{ .cc = &.{"cc"}, .release = true }, &.{}, &build)).?;
        try std.testing.expectEqual(before.inode, (try cwd.statFile(io, reused[0], .{})).inode);
        const pic = (try moduleObjects(arena, io, &env, &out.writer, &calls, .{ .cc = &.{"cc"}, .release = true, .library = true }, &.{}, &build)).?;
        try std.testing.expect(before.inode != (try cwd.statFile(io, pic[0], .{})).inode);
    }
};
