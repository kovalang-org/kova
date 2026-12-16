//! What a command reads from the directory it is given: a package, `kova.toml` beside a
//! `src/` directory, whose files directly in `src/` are the package's root module, imported
//! by the package's name, and each directory below a module named by its path, as
//! `wordfreq::text` for `src/text/` (design/modules.md, Packages). A directory with no
//! `kova.toml` is one module, of the `.kova` files directly in it (provisional, as a Go
//! file runs with no `go.mod`).
//!
//! The manifest is data: lines of `key = "value"`, `#` comments, and tables. `name`,
//! `version`, `public = ["api", …]`, the modules below the root that other packages may
//! import; `[deps]`, the Git or local path dependencies; and `[c]`, the C libraries and
//! the C (`.c`) and assembly (`.S`) files the package links (design/c-abi.md, Building
//! and linking), are built. `targets` and `[release]` are not yet, and any other key
//! is reported. Dependencies' sources are read from the machine's cache or in place
//! (see `deps.zig`), skipping their test files.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("diag.zig");
const deps = @import("deps.zig");
const io_failure = @import("io_failure.zig");
const lexer = @import("lexer.zig");
const targets = @import("target.zig");

const dep_line_syntax = "a dependency is a table on one line: `json = { git = \"…\", version = \"…\", hash = \"…\" }` or `json = { path = \"../json\" }`";
const dep_add_fix = "use `kova add` with a Git URL or a local package directory";

/// One `.kova` file of the package, or of one of its dependencies.
pub const File = struct {
    /// Its path from the directory given, as errors and the test report name it:
    /// `src/text/words.kova`, or `words.kova` with no manifest; a local dependency's by its
    /// path, or a Git dependency's by its name and version, as `json@1.2.0/src/json.kova`.
    path: []const u8,
    /// Bytes of the diagnostic display prefix, not part of the package-relative path.
    label_len: usize = 0,
    /// The path to read it from: from the directory given, a local package, or the cache.
    read: []const u8,
    /// Its module's path, as an import writes it: `wordfreq::text`, `wordfreq` for the root
    /// module, and empty with no manifest.
    module: []const u8,
    /// Whether it is in the root module of the package being built, or in the one module
    /// with no manifest.
    root: bool,
    /// The package it is in; null with no manifest.
    package: ?*const Package,
};

/// A package of the build: the one being built, or a dependency.
pub const Package = struct {
    name: []const u8,
    /// As its manifest gives it; empty when it gives none.
    version: []const u8 = "",
    /// A dependency: its files are never formatted, its tests never
    /// built, and its warnings are its own author's.
    dep: bool,
    /// The modules another package may import, by path: the root module, and each that
    /// `public` lists.
    public: []const []const u8,
    /// The packages its `[deps]` lists, by name: the only ones it imports.
    deps: []const []const u8,
    /// How a package lists this one under `[deps]`, at the version the build uses, for a
    /// fix: `json = { git = "…", version = "1.2.0", hash = "b3:…" }`. Empty for the package
    /// being built.
    line: []const u8 = "",
    /// Its directory, which holds its manifest and `c.h`; empty for the package being built,
    /// which is in the directory given.
    dir: []const u8 = "",
    /// What its `[c]` lists.
    c: CTable = .{},
    /// `[release]`'s `checks`: a release build of this package, when it is the one built,
    /// keeps the checks.
    checks: bool = true,
    /// For a dependency the package being built doesn't list, the one it lists that brings
    /// this one in.
    via: ?*const Package = null,
    /// A local dependency path, relative to the package being built.
    local: ?[]const u8 = null,

    /// The fix of what a dependency's author wrote, its files, its C or its imports: another
    /// version of it, or of the dependency listed that brings it in.
    pub fn anotherVersion(p: *const Package, arena: Allocator) ![]const u8 {
        if (p.local) |path| return std.fmt.allocPrint(arena, "fix the local package at `{s}`", .{path});
        const v = p.via orelse return std.fmt.allocPrint(arena, "depend on another version of `{s}` than {s}", .{ p.name, p.version });
        if (v.local) |path| return std.fmt.allocPrint(arena, "change the Git dependency on `{s}` brought in by the local package at `{s}`", .{ p.name, path });
        return std.fmt.allocPrint(arena, "depend on another version of `{s}` than {s}, which brings in `{s}` {s}", .{ v.name, v.version, p.name, p.version });
    }

    /// How `from` can list `to` in its own manifest. A local path is relative to that manifest.
    pub fn dependencyFix(from: *const Package, to: *const Package, arena: Allocator) ![]const u8 {
        if (to.local != null and from.dep) {
            const from_path = from.local orelse return std.fmt.allocPrint(arena, "the Git package must list `{s}` from Git, not by local path: {s}", .{ to.name, try from.anotherVersion(arena) });
            const path = try deps.relativeDir(arena, from.dir, to.dir);
            return std.fmt.allocPrint(arena, "add `{s} = {{ path = \"{s}\" }}` under `[deps]` in `{s}/kova.toml`", .{ to.name, path, from_path });
        }
        return std.fmt.allocPrint(arena, "add `{s}` under `[deps]` in `kova.toml`", .{to.line});
    }

    /// Whether another package may import its module `path`.
    pub fn exports(p: Package, path: []const u8) bool {
        for (p.public) |x| if (std.mem.eql(u8, x, path)) return true;
        return false;
    }

    /// Whether it lists the package `name` under `[deps]`.
    pub fn needs(p: Package, name: []const u8) bool {
        for (p.deps) |x| if (std.mem.eql(u8, x, name)) return true;
        return false;
    }
};

/// The rows named by a command's source files. Layout and dependency discovery
/// keep their package pointers; only this table crosses into source consumers.
pub const PackageRows = struct {
    root: ?*const Package = null,
    dependencies: std.ArrayList(*const Package) = .empty,

    pub fn get(rows: *const PackageRows, id: ?diag.PackageId) ?*const Package {
        const key = id orelse return null;
        return if (key == .root) rows.root.? else rows.dependencies.items[@backingInt(key) - 1];
    }

    pub fn intern(rows: *PackageRows, arena: Allocator, pkg: *const Package) !diag.PackageId {
        if (!pkg.dep) {
            std.debug.assert(rows.root == null or rows.root == pkg);
            rows.root = pkg;
            return .root;
        }
        if (std.mem.indexOfScalar(*const Package, rows.dependencies.items, pkg)) |i|
            return @fromBackingInt(@as(u32, @intCast(i + 1)));
        try rows.dependencies.append(arena, pkg);
        return @fromBackingInt(@as(u32, @intCast(rows.dependencies.items.len)));
    }
};

/// A line of `[deps]`: a package and where its source comes from.
pub const Require = struct {
    name: []const u8,
    source: union(enum) { path: []const u8, git: Git },

    /// The manifest the line is in, and where in it.
    src: *const diag.Source,
    at: u32,
    table_start: u32,
    table_end: u32,

    pub const Git = struct {
        url: []const u8,
        version: []const u8,
        /// `b3:` and 64 hex digits, if the line gives it.
        hash: ?[]const u8 = null,
    };
};

/// A module `public` lists, below the root, as `api`, and where it is written.
pub const Public = struct { path: []const u8, at: u32 };

/// A library or a source `[c]` lists, and where its manifest writes it.
pub const CItem = struct { value: []const u8, at: u32 };

/// What a manifest's `[c]` lists: the C libraries to link, by the name `-l` takes, and the
/// C files to compile, by their paths from the manifest's directory.
pub const CTable = struct {
    libs: []const CItem = &.{},
    sources: []const CItem = &.{},
    /// The manifest, which errors of the build name, at an item's `at`.
    src: ?*const diag.Source = null,
};

/// What a `kova.toml` says, once it gives a name to build with.
pub const Manifest = struct {
    dir: []const u8,
    src: *const diag.Source,
    name: []const u8,
    /// Empty when it gives none that is a version.
    version: []const u8,
    public: []const Public,
    requires: []const Require,
    /// Whether every line of `[deps]` is one to fetch: one that isn't leaves a module
    /// its imports name unknown.
    deps_ok: bool,
    /// End of the `[deps]` header or its last entry (including that line’s newline).
    deps_end: ?usize = null,
    c: CTable = .{},
    checks: bool = true,
};

/// The names no module can take: `std` and `c`, those kept for capability values, and
/// `ptr`, the mark of a line that follows a raw pointer (design/modules.md).
const reserved_modules = [_][]const u8{ "std", "c", "io", "cpu", "ptr" };

pub const BuildDeps = struct {
    env: *const std.process.Environ.Map,
    pins: *deps.Pins,
    found: *[]const deps.Found,
};

pub const Programs = union(enum) {
    none, // package sources alone
    all, // package sources and every program
    group, // every program and what they import
    one: []const u8,

    pub fn focused(programs: Programs) bool {
        return programs == .group or programs == .one;
    }
};

/// A source path selects its module directory, and for folders, the subtree below it.
pub const LayoutScope = struct {
    dir: []const u8,
    descendants: bool = true,

    pub fn includes(scope: LayoutScope, dir: []const u8) bool {
        return std.mem.eql(u8, scope.dir, dir) or (scope.descendants and isBelow(dir, scope.dir, "/"));
    }
};

fn isBelow(path: []const u8, parent: []const u8, sep: []const u8) bool {
    return std.mem.startsWith(u8, path, parent) and std.mem.startsWith(u8, path[parent.len..], sep);
}

/// A focused target reports layout errors in its selected directories and in modules it
/// reaches. Even a directory rejected by the walk can be named by a path or import.
pub const Layout = struct {
    issues: std.ArrayList(Issue) = .empty,

    const Issue = struct {
        dir: []const u8,
        module: []const u8,
        dep: bool,
        blocks_subtree: bool,
        reached: bool = false,
        shown: []const u8,
        code: []const u8,
        message: []const u8,
        fix: []const u8,

        fn report(issue: Issue, diags: *diag.List) !void {
            const src: diag.Source = try .init(diags.arena, issue.shown, issue.shown);
            try diags.add(&src, 0, issue.code, issue.message, issue.fix);
        }
    };

    pub fn reach(layout: *Layout, name: []const u8) void {
        for (layout.issues.items) |*issue| {
            issue.reached = issue.reached or std.mem.eql(u8, name, issue.module) or
                (issue.blocks_subtree and isBelow(name, issue.module, "::"));
        }
    }

    pub fn report(layout: Layout, scope: LayoutScope, diags: *diag.List) !void {
        for (layout.issues.items) |issue| {
            const selected = !issue.dep and (scope.includes(issue.dir) or
                (issue.blocks_subtree and isBelow(scope.dir, issue.dir, "/")));
            if (selected or issue.reached) try issue.report(diags);
        }
    }
};

pub fn files(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, build_deps: ?BuildDeps, diags: *diag.List) ![]const File {
    return selectedFiles(arena, io, dir, path, build_deps, diags, .none);
}

/// The `.kova` files of the package in `dir`, given as `path`, the root module's first, each
/// module's sorted by name, then those of its dependencies. Errors of the manifests, of the
/// layout and of fetching go to `diags`. Empty when there are none, when the manifest gives
/// no name to build with, or when a dependency can't be had. With no `build_deps`, only
/// the package's own files are wanted; its dependencies aren't fetched.
pub fn selectedFiles(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, build_deps: ?BuildDeps, diags: *diag.List, programs: Programs) ![]const File {
    var local = try localFiles(arena, io, dir, path, diags, programs, null);
    if (build_deps) |build| if (local.manifest) |m| {
        if (!try addDependencies(arena, io, build, m, diags, &local.files, null)) return &.{};
    };
    return local.files.items;
}

const LocalFiles = struct { files: std.ArrayList(File) = .empty, manifest: ?Manifest = null };

/// The source layout, without fetching dependencies.
pub fn localFiles(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, diags: *diag.List, programs: Programs, layout: ?*Layout) !LocalFiles {
    var out: std.ArrayList(File) = .empty;
    const text = try dir.readFileAlloc(io, "kova.toml", arena, .unlimited);
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "kova.toml", text);
    const m = try manifest(arena, io, path, src, diags) orelse return .{};
    if (!m.deps_ok) return .{};

    // A `.kova` file beside the manifest is in no module, so only a whole-package target sees it.
    if (layout == null) {
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".kova")) {
            const file = try arena.dupe(u8, entry.name);
            const stray: diag.Source = try .init(arena, file, try dir.readFileAlloc(io, file, arena, .unlimited));
            try diags.add(&stray, 0, "package-layout", try diags.print("`{s}` is beside `kova.toml`, and a package's code is in `src/`: its files are the root module, and each directory below is a module", .{entry.name}), try diags.print("move it to `src/{s}`", .{entry.name}));
        };
    }
    const own = try arena.create(Package);
    own.* = try packageOf(arena, m, false);
    const t: Tree = .{ .dir = dir, .package = own, .layout = layout };
    try tree(arena, io, t, m, diags, &out);
    const selected = switch (programs) {
        .none => &.{},
        .all, .group => try programNames(arena, io, dir),
        .one => |name| &.{name},
    };
    for (selected) |name| try programFiles(arena, io, t, name, diags, &out);
    return .{ .files = out, .manifest = m };
}

/// Append dependency modules. Version resolution still sees the whole manifest so a
/// focused build chooses the same versions as the package build.
pub fn addDependencies(arena: Allocator, io: Io, build: BuildDeps, m: Manifest, diags: *diag.List, out: *std.ArrayList(File), layout: ?*Layout) !bool {
    if (m.requires.len == 0) return true;

    const in_cache: io_failure.Doing = .{ .cache = .{ .name = "deps", .dir = try @import("store.zig").cachePath(arena, build.env, "deps") orelse "" } };
    const found = try io_failure.at(in_cache, deps.resolve(arena, io, build.env, m, build.pins, diags)) orelse return false;
    build.found.* = found;
    for (found) |d| {
        const reading: io_failure.Doing = if (d.package.local != null) .{ .read_package = d.dir } else in_cache;
        const dep_dir = try io_failure.at(reading, Io.Dir.cwd().openDir(io, d.dir, .{ .iterate = true }));
        defer dep_dir.close(io);
        try io_failure.at(reading, tree(arena, io, .{ .dir = dep_dir, .base = d.dir, .label = d.label, .package = d.package, .tests = false, .layout = layout }, d.manifest, diags, out));
    }
    return true;
}

/// A standalone target reads exactly the source and test file that share its basename.
pub fn standaloneFiles(arena: Allocator, io: Io, dir: Io.Dir, stem: []const u8) ![]const File {
    const out = try arena.alloc(File, 2);
    var len: usize = 0;
    for ([_][]const u8{ ".kova", ".test.kova" }) |suffix| {
        const name = try std.mem.concat(arena, u8, &.{ stem, suffix });
        const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind != .file) continue;
        out[len] = .{ .path = name, .read = name, .module = "", .root = true, .package = null };
        len += 1;
    }
    return out[0..len];
}

/// Reads `kova.toml` in `dir`, if present. Returns null when no `kova.toml` exists
/// or when the manifest has no valid package name.
pub fn readManifest(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, diags: *diag.List) !?Manifest {
    const text = dir.readFileAlloc(io, "kova.toml", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "kova.toml", text);
    return manifest(arena, io, path, src, diags);
}

/// All non-test `.kova` files of the selected dependency `d`.
pub fn depFiles(arena: Allocator, io: Io, d: deps.Found, diags: *diag.List) ![]const File {
    var dep_dir = Io.Dir.cwd().openDir(io, d.dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer dep_dir.close(io);
    var all: std.ArrayList(File) = .empty;
    try tree(arena, io, .{ .dir = dep_dir, .base = d.dir, .label = d.label, .package = d.package, .tests = false }, d.manifest, diags, &all);
    return all.items;
}

/// The non-test files directly in a dependency's `src/`, for checking whether it is a library.
pub fn dependencyRootFiles(arena: Allocator, io: Io, dir: Io.Dir, m: Manifest, diags: *diag.List) ![]const File {
    var root_files: std.ArrayList(File) = .empty;
    try module(arena, io, .{ .dir = dir, .package = null, .tests = false }, "src", m.name, true, diags, &root_files);
    return root_files.items;
}

/// The non-test `.kova` files of the selected dependency `d`, restricted to its root module
/// and the modules listed in its `public` array (`design/doc.md`).
pub fn depPublicFiles(arena: Allocator, io: Io, d: deps.Found, diags: *diag.List) ![]const File {
    const all = try depFiles(arena, io, d, diags);
    var public_files: std.ArrayList(File) = .empty;
    for (all) |f| {
        if (d.package.exports(f.module)) try public_files.append(arena, f);
    }
    return public_files.items;
}

/// `std` has the same directory modules as a package, but directly in `dir`, not `src/`.
/// Its C-only manifest doesn't name the modules, and directories of vendored C needn't
/// be named as Kova modules.
pub fn stdFiles(arena: Allocator, io: Io, dir: Io.Dir, diags: *diag.List) ![]const File {
    var out: std.ArrayList(File) = .empty;
    try walk(arena, io, .{ .dir = dir, .package = null, .std_source = true }, ".", "std", diags, &out, true);
    return out.items;
}

/// A C source of the build: its package's directory, absolute, its path from there, and
/// where its manifest lists it.
pub const CSource = struct { dir: []const u8, path: []const u8, src: *const diag.Source, at: u32, owner: *const Package };

/// A C library of the build, and each manifest's line that lists it.
pub const CLib = struct { name: []const u8, asked: []const Asked };
pub const Asked = struct { src: *const diag.Source, at: u32, owner: *const Package };

/// What the `[c]` of every package of a build asks for.
pub const CBuild = struct {
    sources: []const CSource = &.{},
    /// In the order a static link needs: a library after every package that lists it, so
    /// after the libraries of the packages that depend on its package.
    libs: []const CLib = &.{},
    /// The directory of the package being built, absolute where it can be had: the program's
    /// object is kept under it in the cache of objects (`objects.Objects.program`).
    dir: []const u8 = "",
};

/// The `[c]` of `packages`, joined: the package being built first, each before the
/// packages it depends on, and each library once, at its last place in that order.
/// `own_dir` is the directory of the package being built.
pub fn cBuild(arena: Allocator, io: Io, packages: []const *const Package, own_dir: []const u8) !CBuild {
    // Depth first, each package after its dependencies; then reversed.
    const Order = struct {
        all: []const *const Package,
        seen: std.ArrayList(*const Package) = .empty,
        out: std.ArrayList(*const Package) = .empty,
        fn visit(o: *@This(), a: Allocator, p: *const Package) Allocator.Error!void {
            if (std.mem.indexOfScalar(*const Package, o.seen.items, p) != null) return;
            try o.seen.append(a, p);
            for (p.deps) |name| for (o.all) |d| if (std.mem.eql(u8, d.name, name)) try o.visit(a, d);
            try o.out.append(a, p);
        }
    };
    var order: Order = .{ .all = packages };
    for (packages) |p| if (!p.dep) try order.visit(arena, p);
    for (packages) |p| try order.visit(arena, p);
    std.mem.reverse(*const Package, order.out.items);

    var sources: std.ArrayList(CSource) = .empty;
    var libs: std.ArrayList(CLib) = .empty;
    for (order.out.items) |p| {
        const src = p.c.src orelse continue;
        if (p.c.sources.len > 0) {
            const rel = if (p.dir.len > 0) p.dir else own_dir;
            const dir = Io.Dir.cwd().realPathFileAlloc(io, rel, arena) catch rel;
            for (p.c.sources) |s| try sources.append(arena, .{ .dir = dir, .path = s.value, .src = src, .at = s.at, .owner = p });
        }
        for (p.c.libs) |l| {
            var asked: []const Asked = try arena.dupe(Asked, &.{.{ .src = src, .at = l.at, .owner = p }});
            for (libs.items, 0..) |x, k| if (std.mem.eql(u8, x.name, l.value)) {
                asked = try std.mem.concat(arena, Asked, &.{ x.asked, asked });
                _ = libs.orderedRemove(k);
                break;
            };
            try libs.append(arena, .{ .name = l.value, .asked = asked });
        }
    }
    return .{ .sources = sources.items, .libs = libs.items, .dir = Io.Dir.cwd().realPathFileAlloc(io, own_dir, arena) catch own_dir };
}

test cBuild {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src: diag.Source = try .init(arena, "kova.toml", "");
    const P = struct {
        fn of(name: []const u8, dep: bool, needs: []const []const u8, libs: []const CItem) Package {
            return .{ .name = name, .dep = dep, .public = &.{}, .deps = needs, .dir = if (dep) "/cache" else "", .c = .{ .libs = libs, .src = null } };
        }
    };
    // `app` needs `left` and `right`, and `right` needs `left`: `left`'s libraries come
    // last, though the fetch reached it first.
    var app = P.of("app", false, &.{ "left", "right" }, &.{ .{ .value = "z", .at = 1 }, .{ .value = "m", .at = 2 } });
    var left = P.of("left", true, &.{}, &.{.{ .value = "z", .at = 3 }});
    var right = P.of("right", true, &.{"left"}, &.{ .{ .value = "ssl", .at = 4 }, .{ .value = "m", .at = 5 } });
    inline for (.{ &app, &left, &right }) |p| p.c.src = &src;
    const got = try cBuild(arena, std.testing.io, &.{ &app, &left, &right }, ".");
    const want = [_][]const u8{ "ssl", "m", "z" };
    try std.testing.expectEqual(want.len, got.libs.len);
    for (want, got.libs) |w, l| try std.testing.expectEqualStrings(w, l.name);
    try std.testing.expectEqual(2, got.libs[2].asked.len);
}

/// The package that manifest `m` describes; a dependency's with `dep`.
pub fn packageOf(arena: Allocator, m: Manifest, dep: bool) !Package {
    const public = try arena.alloc([]const u8, m.public.len + 1);
    public[0] = m.name;
    for (m.public, public[1..]) |p, *x| x.* = try std.fmt.allocPrint(arena, "{s}::{s}", .{ m.name, p.path });
    const names = try arena.alloc([]const u8, m.requires.len);
    for (m.requires, names) |r, *n| n.* = r.name;
    return .{ .name = m.name, .version = m.version, .dep = dep, .public = public, .deps = names, .c = m.c, .checks = m.checks };
}

/// A directory of `.kova` files being read: the one given, or a dependency's in the cache.
const Tree = struct {
    dir: Io.Dir,
    /// Its path, to read its files by: empty for the directory given, else the
    /// dependency's in the cache.
    base: []const u8 = "",
    /// What errors write before a file's path: empty, or `json@1.2.0/`.
    label: []const u8 = "",
    package: ?*const Package,
    /// Whether its test files are read: not a dependency's.
    tests: bool = true,
    std_source: bool = false,
    layout: ?*Layout = null,

    fn issue(t: Tree, diags: *diag.List, rel: []const u8, name: []const u8, shown: []const u8, code: []const u8, message: []const u8, fix: []const u8, blocks_subtree: bool) !void {
        const entry: Layout.Issue = .{
            .dir = rel,
            .module = name,
            .dep = if (t.package) |p| p.dep else false,
            .blocks_subtree = blocks_subtree,
            .shown = shown,
            .code = code,
            .message = message,
            .fix = fix,
        };
        if (t.layout) |layout| try layout.issues.append(diags.arena, entry) else try entry.report(diags);
    }
};

/// Adds the modules of the package in `t`, of manifest `m`, to `out`, and reports each
/// module `public` lists that it doesn't have.
fn tree(arena: Allocator, io: Io, t: Tree, m: Manifest, diags: *diag.List, out: *std.ArrayList(File)) !void {
    const first = out.items.len;
    var src_dir = t.dir.openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    src_dir.close(io);
    try walk(arena, io, t, "src", m.name, diags, out, true);
    const mine = out.items[first..];
    for (m.public) |p| {
        const full = try std.fmt.allocPrint(arena, "{s}::{s}", .{ m.name, p.path });
        const has = for (mine) |f| {
            if (std.mem.eql(u8, f.module, full)) break true;
        } else false;
        if (has) continue;
        var below: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (mine, 0..) |f, k| if (!f.root and (k == 0 or !std.mem.eql(u8, f.module, mine[k - 1].module))) {
            try below.print(arena, "{s}`{s}`", .{ if (count == 0) "" else ", ", f.module[m.name.len + 2 ..] });
            count += 1;
        };
        const fix = if (count == 0)
            try diags.print("remove `\"{s}\"`: the root module, `{s}`, is always public, and there is no other", .{ p.path, m.name })
        else
            try diags.print("name a module below the root, by its path from `src/`, as `public = [\"…\"]` lists them: {s}", .{below.items});
        try diags.add(m.src, p.at, "manifest-value", try diags.print("`public` lists `{s}`, and `{s}` has no module `{s}`, the `.kova` files of a directory `src/{s}/`", .{ p.path, m.name, full, try std.mem.replaceOwned(u8, arena, p.path, "::", "/") }), fix);
    }
}

/// The directories directly in `cmd/`, ordered by output name rather than directory order.
pub fn programNames(arena: Allocator, io: Io, dir: Io.Dir) ![]const []const u8 {
    const cmd = dir.openDir(io, "cmd", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => |e| return e,
    };
    defer cmd.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = cmd.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    sort(names.items);
    return names.items;
}

/// A command module's path cannot be spelled in an import. Its files still carry
/// the package itself, so dependencies and C are shared with `src/`.
fn programFiles(arena: Allocator, io: Io, t: Tree, name: []const u8, diags: *diag.List, out: *std.ArrayList(File)) !void {
    const rel = try std.fmt.allocPrint(arena, "cmd/{s}", .{name});
    if (try targets.directoryName(arena, name) orelse try badName(arena, name, .module)) |problem| {
        const separated = try arena.dupe(u8, name);
        std.mem.replaceScalar(u8, separated, '.', '_');
        std.mem.replaceScalar(u8, separated, '-', '_');
        const snake = try targets.toSnakeCase(arena, separated);
        const fix = if (try badName(arena, snake, .module) == null and !std.mem.eql(u8, snake, t.package.?.name))
            try diags.print("rename the directory to `cmd/{s}/`", .{snake})
        else
            "rename the directory to an unused lowercase `snake_case` name";
        return t.issue(diags, rel, rel, rel, "program-name", problem, fix, true);
    }
    if (std.mem.eql(u8, name, "testdata"))
        return t.issue(diags, rel, rel, rel, "program-name", "`testdata` names a module's fixtures, not a program", "rename it to a program name, or put the fixtures in `cmd/<name>/testdata/`", true);
    if (std.mem.eql(u8, name, t.package.?.name))
        return t.issue(diags, rel, rel, rel, "program-name", try diags.print("`{s}` is also the package's name: the package and a program in `cmd/` cannot share an output name", .{name}), "rename the program's directory in `cmd/`", true);
    const dir = try t.dir.openDir(io, rel, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var subs: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and !std.mem.eql(u8, entry.name, "testdata"))
            try subs.append(arena, try arena.dupe(u8, entry.name));
    }
    sort(subs.items);
    for (subs.items) |sub| {
        const path = try diags.print("{s}/{s}", .{ rel, sub });
        try t.issue(diags, path, rel, path, "program-layout", try diags.print("`{s}/` is one module: only `testdata/` may be a subdirectory", .{rel}), try diags.print("put the program's files directly in `{s}/`, or move shared code to a public module in `src/`", .{rel}), true);
    }
    const start = out.items.len;
    try module(arena, io, t, rel, rel, false, diags, out);
    for (out.items[start..]) |f| if (!targets.isTest(f.path)) return;
    const where: diag.Source = try .init(arena, rel, rel);
    try missingMain(diags, &where, rel);
}

pub fn missingMain(diags: *diag.List, where: *const diag.Source, cmd: []const u8) !void {
    try diags.add(where, 0, "program-main", try diags.print("`{s}/` is a program and has no `fn main`", .{cmd}), try diags.print("add `fn main()` in `{s}/main.kova`, or move code meant for the package's API into `src/`", .{cmd}));
}

/// Adds the `.kova` files directly in `rel`, of module `path`, to `out`. A file whose name
/// has a dotted part it can't have, or isn't lowercase `snake_case`, is reported, and still
/// read, as the name it is told to take would be.
fn module(arena: Allocator, io: Io, t: Tree, rel: []const u8, path: []const u8, root: bool, diags: *diag.List, out: *std.ArrayList(File)) !void {
    var d = try t.dir.openDir(io, rel, .{ .iterate = true });
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".kova")) continue;
        if (!t.tests and targets.isTest(entry.name)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    sort(names.items);
    for (names.items) |n| {
        const own = if (std.mem.eql(u8, rel, ".")) n else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, n });
        const shown = if (t.label.len == 0) own else try std.fmt.allocPrint(arena, "{s}{s}", .{ t.label, own });
        if (try sourceNameProblem(arena, n)) |problem| {
            try t.issue(diags, rel, path, shown, "file-name", problem.message, try theirs(diags, t, problem.fix), false);
        }
        try out.append(arena, .{
            .path = shown,
            .label_len = t.label.len,
            .read = if (t.base.len == 0) own else try std.fmt.allocPrint(arena, "{s}/{s}", .{ t.base, own }),
            .module = path,
            .root = root and !(t.package != null and t.package.?.dep),
            .package = t.package,
        });
    }
}

/// Whether a package-relative file is under a module's fixture directory.
pub fn moduleFixturePath(file: []const u8) bool {
    return (std.mem.startsWith(u8, file, "src/") or std.mem.startsWith(u8, file, "cmd/")) and
        std.mem.indexOf(u8, file, "/testdata/") != null;
}

/// Adds module `path`, the files in `rel`, then each directory below it, a module of its
/// own, to `out`.
fn walk(arena: Allocator, io: Io, t: Tree, rel: []const u8, path: []const u8, diags: *diag.List, out: *std.ArrayList(File), root: bool) !void {
    try module(arena, io, t, rel, path, root, diags, out);
    var d = try t.dir.openDir(io, rel, .{ .iterate = true });
    defer d.close(io);
    var subs: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or entry.name[0] == '.' or std.mem.eql(u8, entry.name, "testdata")) continue;
        try subs.append(arena, try arena.dupe(u8, entry.name));
    }
    sort(subs.items);
    for (subs.items) |sub| {
        const sub_rel = if (std.mem.eql(u8, rel, ".")) sub else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, sub });
        const bad = if (t.std_source) null else try targets.directoryName(arena, sub) orelse try badName(arena, sub, .module);
        const sub_path = try std.fmt.allocPrint(arena, "{s}::{s}", .{ path, sub });
        if (bad) |problem| {
            const shown = try std.fmt.allocPrint(arena, "{s}{s}/", .{ t.label, sub_rel });
            // A name that is only not `snake_case` gets its `snake_case` form, if that fits;
            // a dotted part is joined with `_`.
            const snake = try targets.toSnakeCase(arena, try std.mem.replaceOwned(u8, arena, sub, ".", "_"));
            const fix = if (try badName(arena, snake, .module) == null) try diags.print("rename the directory `{s}/{s}/`", .{ rel, snake }) else "rename the directory";
            try t.issue(diags, sub_rel, sub_path, shown, "module-name", try diags.print("a directory below `src/` is a module, named by it in an import, and {s}", .{problem}), try theirs(diags, t, fix), true);
            continue;
        }
        try walk(arena, io, t, sub_rel, sub_path, diags, out, false);
    }
}
fn sort(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

/// The fix `fix` of a file's or a directory's name in `t`, or, in a dependency, whose files
/// are its author's, another version.
fn theirs(diags: *diag.List, t: Tree, fix: []const u8) ![]const u8 {
    const p = t.package orelse return fix;
    if (!p.dep) return fix;
    return diags.print("a dependency's files' and directories' names are its author's: {s}", .{try p.anotherVersion(diags.arena)});
}

/// Why a `.kova` file's name isn't valid, with a rename to fix it.
pub fn sourceNameProblem(arena: Allocator, n: []const u8) !?targets.Problem {
    if (try targets.fileName(arena, n)) |problem| return problem;
    const dot = std.mem.indexOfScalar(u8, n, '.').?;
    if (targets.snakeCase(n[0..dot])) return null;
    return .{
        .message = try std.fmt.allocPrint(arena, "a file's name is lowercase `snake_case`, as `word_count.kova`, and `{s}` is not", .{n}),
        .fix = try targets.rename(arena, n[0..dot], n[dot .. n.len - ".kova".len]),
    };
}

/// Why `name` can't name a module or a package, if it can't: it isn't lowercase
/// `snake_case`, or it is reserved.
pub fn badName(arena: Allocator, name: []const u8, what: enum { module, package }) !?[]const u8 {
    if (!targets.snakeCase(name)) return try std.fmt.allocPrint(arena, "a {t}'s name is lowercase `snake_case`, as `word_count`, and `{s}` is not", .{ what, name });
    if (lexer.wordTag(name) != .ident) return try std.fmt.allocPrint(arena, "`{s}` is a Kova keyword, not a name you can use in an import", .{name});
    for (reserved_modules) |r| if (std.mem.eql(u8, name, r)) {
        return try std.fmt.allocPrint(arena, "`{s}` is reserved: `std` and `c` name the standard library and C, `io` and `cpu` are kept for capability values, and `ptr` for `std::ptr`, whose `ptr::` marks a line that follows a raw pointer", .{name});
    };
    if (what == .package and std.mem.eql(u8, name, "testdata")) return "`testdata` is reserved for directories that hold test data";
    return null;
}

/// Reads the manifest `src` of the package given as `path`, and returns what it says, or
/// null when it gives no name that can be built with. Each problem goes to `diags`.
pub fn manifest(arena: Allocator, io: Io, path: []const u8, src: *const diag.Source, diags: *diag.List) !?Manifest {
    var name: ?[]const u8 = null;
    var name_ok = false;
    var version = false;
    var version_text: []const u8 = "";
    var public: ?std.ArrayList(Public) = null;
    var requires: std.ArrayList(Require) = .empty;
    var deps_ok = true;
    var deps_end: ?usize = null;
    var c: CLines = .{ .table = .{ .src = src } };
    var checks: ?bool = null;
    // The table the lines are in: the top, `[deps]`, `[c]`, `[release]`, or one with an
    // error, whose lines have had theirs.
    var table: enum { top, deps, c, release, skip } = .top;
    var offset: u32 = 0;
    var lines = std.mem.splitScalar(u8, src.text, '\n');
    while (lines.next()) |raw| : (offset += @intCast(raw.len + 1)) {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const at = offset + @as(u32, @intCast(std.mem.indexOf(u8, raw, line).?));
        if (line[0] == '[') {
            const t = tableName(line);
            table = .skip;
            if (std.mem.eql(u8, t, "deps")) {
                table = .deps;
                deps_end = @min(src.text.len, offset + raw.len + 1);
            } else if (std.mem.eql(u8, t, "c")) {
                table = .c;
            } else if (std.mem.eql(u8, t, "dependencies")) {
                // Cargo's name: its lines are read as `[deps]`'s.
                table = .deps;
                try diags.add(src, at, "manifest-key", "`kova.toml` lists the dependencies under `[deps]`", "write `[deps]`");
            } else if (std.mem.eql(u8, t, "release")) {
                table = .release;
            } else if (std.mem.eql(u8, t, "package")) {
                // Cargo's and Python's table for the package's own keys.
                table = .top;
                try diags.add(src, at, "manifest-key", "`kova.toml` has no table `[package]`: the package's keys are at the top of the file", "remove `[package]`, and keep `name` and `version` above every table");
            } else {
                try diags.add(src, at, "manifest-key", try diags.print("`kova.toml` has no table `[{s}]`", .{t}), "remove it and its lines: the keys so far are `name`, `version` and `public`, at the top of the file, and the tables `[deps]`, `[c]` and `[release]`");
            }
            continue;
        }
        if (table == .skip) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            if (table == .c) {
                try diags.add(src, at, "manifest-syntax", "a line of `[c]` is a list: `libs = [\"z\"]` or `sources = [\"vendor/crc.c\"]`", "remove the line, or write it as `libs = [\"…\"]` or `sources = [\"…\"]`");
            } else if (table == .release) {
                try diags.add(src, at, "manifest-syntax", "a line of `[release]` is `key = value`, as `checks = false`", "remove the line, or write it as `checks = false`");
            } else if (table == .deps) {
                deps_ok = false;
                try diags.add(src, at, "manifest-syntax", dep_line_syntax, "remove this line and " ++ dep_add_fix);
            } else try diags.add(src, at, "manifest-syntax", "a line of `kova.toml` is `key = \"value\"`, or a table, as `[deps]`", "remove the line, or write it as `name = \"…\"`, `version = \"…\"` or `public = [\"…\"]`, the keys so far");
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const value_at = at + @as(u32, @intCast(std.mem.indexOf(u8, line[eq + 1 ..], value).? + eq + 1));
        if (table == .deps) {
            const count = requires.items.len;
            try dependency(arena, src, at, key, value, value_at, if (name_ok) name else null, &requires, diags);
            if (requires.items.len == count) deps_ok = false;
            deps_end = @min(src.text.len, offset + raw.len + 1);
            continue;
        }
        if (table == .c) {
            try c.line(arena, io, path, src, at, key, value, value_at, diags);
            continue;
        }
        if (table == .release) {
            try releaseLine(src, at, key, value, value_at, &checks, diags);
            continue;
        }
        if (std.mem.eql(u8, key, "targets")) {
            try diags.add(src, at, "not-built", "`targets` is not built yet: a package is built for the machine it is on", "remove the line `targets = …`");
            continue;
        }
        if (std.mem.eql(u8, key, "kind")) {
            try diags.add(src, at, "manifest-key", "`kova.toml` has no `kind`: a package whose root module declares `main` builds a program, and one with no `main` and an `export fn` in a public module builds a C library too", "remove the line `kind = …`");
            continue;
        }
        const is_name = std.mem.eql(u8, key, "name");
        const is_public = std.mem.eql(u8, key, "public");
        if (!is_name and !is_public and !std.mem.eql(u8, key, "version")) {
            try diags.add(src, at, "manifest-key", try diags.print("`kova.toml` has no key `{s}`", .{key}), "remove the line: the keys so far are `name`, `version` and `public`");
            continue;
        }
        if (if (is_name) name != null else if (is_public) public != null else version) {
            try diags.add(src, at, "manifest-key", try diags.print("`{s}` is already given", .{key}), "remove this line");
            continue;
        }
        if (is_public) {
            public = .empty;
            const items = try stringList(arena, value) orelse {
                try diags.add(src, value_at, "manifest-value", "`public` lists the modules below the root that other packages may import, each by its path from `src/`, in double quotes: `public = [\"api\", \"api::v2\"]`", "write `public = [\"api\"]`, with the modules of your own; the root module is always public");
                continue;
            };
            for (items) |x| try public.?.append(arena, .{ .path = x.value, .at = value_at + x.at });
            continue;
        }
        if (value.len > 0 and value[0] == '"') if (std.mem.indexOfScalarPos(u8, value, 1, '"')) |close| {
            const after = std.mem.trim(u8, value[close + 1 ..], " \t");
            if (after.len == 0 or after[0] == '#') value = value[0 .. close + 1];
        };
        const quoted = value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"';
        const inner = if (quoted) value[1 .. value.len - 1] else value;
        if (is_name) {
            name = inner;
            if (!quoted) {
                // TOML's single quotes, or none: the fix keeps the text inside, if it can name one.
                const bare = if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') value[1 .. value.len - 1] else value;
                const fix = if (try badName(arena, bare, .package) == null) try diags.print("write `name = \"{s}\"`", .{bare}) else "write `name = \"word_count\"`, with a name of your own";
                try diags.add(src, value_at, "manifest-value", "a value in `kova.toml` is text, in double quotes", fix);
            } else if (try badName(arena, inner, .package)) |problem| {
                try diags.add(src, value_at, "manifest-value", try diags.print("the package's name is the name its root module is imported by, and {s}", .{problem}), "write `name = \"word_count\"`, with a name of your own");
            } else name_ok = true;
        } else {
            version = true;
            if (!quoted or !isVersion(inner)) try badVersion(diags, src, value_at, "version", value) else version_text = inner;
        }
    }
    if (name == null) {
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
        const base = std.fs.path.basename(real);
        const suggest = if (try badName(arena, base, .package) == null) base else "word_count";
        try diags.add(src, 0, "manifest-key", "`kova.toml` gives no `name`: a package's root module is imported by its name", try diags.print("add `name = \"{s}\"`", .{suggest}));
    }
    if (!version) try diags.add(src, 0, "manifest-key", "`kova.toml` gives no `version`", "add `version = \"0.1.0\"`");
    if (!name_ok) return null;
    c.table.libs = c.libs.items;
    c.table.sources = c.sources.items;
    return .{ .dir = path, .src = src, .name = name.?, .version = version_text, .public = if (public) |p| p.items else &.{}, .requires = requires.items, .deps_ok = deps_ok, .deps_end = deps_end, .c = c.table, .checks = checks orelse true };
}

/// A line of `[release]`: `checks` is built; `optimize` and `min_cpu` are not yet.
fn releaseLine(src: *const diag.Source, at: u32, key: []const u8, value: []const u8, value_at: u32, checks: *?bool, diags: *diag.List) !void {
    if (std.mem.eql(u8, key, "optimize")) {
        return diags.add(src, at, "not-built", "`optimize` is not built yet: a release build optimises for speed", "remove the line `optimize = …`");
    }
    if (std.mem.eql(u8, key, "min_cpu")) {
        return diags.add(src, at, "not-built", "`min_cpu` is not built yet: a release build runs on every CPU of its architecture", "remove the line `min_cpu = …`");
    }
    if (!std.mem.eql(u8, key, "checks")) {
        return diags.add(src, at, "manifest-key", try diags.print("`[release]` has no key `{s}`", .{key}), "remove the line: `[release]` takes `checks = false`, which builds a release binary without its checks");
    }
    if (checks.* != null) return diags.add(src, at, "manifest-key", "`checks` is already given", "remove this line");
    const end = std.mem.indexOfScalar(u8, value, '#') orelse value.len;
    const word = std.mem.trim(u8, value[0..end], " \t");
    if (std.mem.eql(u8, word, "false")) {
        checks.* = false;
    } else if (std.mem.eql(u8, word, "true")) {
        checks.* = true;
    } else {
        checks.* = true;
        try diags.add(src, value_at, "manifest-value", try diags.print("`checks` is `true` or `false`, and `{s}` is neither", .{word}), "write `checks = false`, which builds a release binary without its checks, or remove the line to keep them");
    }
}

/// Table headers allow a comment after the closing bracket.
fn tableName(line: []const u8) []const u8 {
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return line;
    if (!restIsComment(line[close + 1 ..])) return line;
    return std.mem.trim(u8, line[1..close], " \t");
}

/// The sources the `[c]` of the manifest `text` lists that are paths inside the package,
/// whether or not they are C files that exist: what a fetch keeps of a dependency beside
/// `src/` (see `deps.zig`), before its manifest's errors are known.
pub fn cSources(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_c = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            in_c = std.mem.eql(u8, tableName(line), "c");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!in_c or !std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), "sources")) continue;
        const items = try stringList(arena, std.mem.trim(u8, line[eq + 1 ..], " \t")) orelse continue;
        for (items) |x| {
            var parts = std.mem.splitScalar(u8, x.value, '/');
            const inside = x.value.len > 0 and x.value[0] != '/' and while (parts.next()) |p| {
                // `..`, `.`, and a hidden name, as `.git`: no part of a fetched package.
                if (p.len == 0 or p[0] == '.') break false;
            } else true;
            if (inside) try out.append(arena, x.value);
        }
    }
    return out.items;
}

test cSources {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try cSources(arena_state.allocator(), "name = \"a\"\nsources = [\"no.c\"]\n[c]\nlibs = [\"z\"]\nsources = [\"vendor/crc.c\", \"../out.c\", \"/abs.c\", \".git/hooks/x.c\", \"top.c\"]\n[deps]\n");
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings("vendor/crc.c", got[0]);
    try std.testing.expectEqualStrings("top.c", got[1]);
}

/// The lines of `[c]` read so far.
const CLines = struct {
    table: CTable,
    libs: std.ArrayList(CItem) = .empty,
    sources: std.ArrayList(CItem) = .empty,
    /// Whether `libs` and `sources` were given, each.
    given: [2]bool = .{ false, false },

    /// Reads the line `key = value` of `[c]`, at `at`, of the manifest `src` of the package
    /// in `path`, or reports what is wrong with it.
    fn line(c: *CLines, arena: Allocator, io: Io, path: []const u8, src: *const diag.Source, at: u32, key: []const u8, value: []const u8, value_at: u32, diags: *diag.List) !void {
        const is_libs = std.mem.eql(u8, key, "libs");
        if (!is_libs and !std.mem.eql(u8, key, "sources")) return unknownC(src, at, key, diags);
        const given = &c.given[@intFromBool(!is_libs)];
        if (given.*) return diags.add(src, at, "manifest-key", try diags.print("`{s}` is already given", .{key}), "remove this line, and list its items in the first");
        given.* = true;
        const items = try stringList(arena, value) orelse {
            return diags.add(src, value_at, "manifest-value", if (is_libs)
                "`libs` lists the C libraries the build links, each by the name the linker's `-l` takes, in double quotes: `libs = [\"z\"]` links `libz`"
            else
                "`sources` lists the C files the build compiles, each by its path from `kova.toml`'s directory, in double quotes: `sources = [\"vendor/crc.c\"]`", if (is_libs) "write `libs = [\"z\"]`, with the libraries of your own" else "write `sources = [\"vendor/crc.c\"]`, with the files of your own");
        };
        const list = if (is_libs) &c.libs else &c.sources;
        for (items) |x| {
            const x_at = value_at + x.at;
            const repeated = for (list.items) |y| {
                if (std.mem.eql(u8, y.value, x.value)) break true;
            } else false;
            if (repeated) {
                try diags.add(src, x_at, "manifest-value", try diags.print("`{s}` is already listed", .{x.value}), "remove this one");
                continue;
            }
            const ok = if (is_libs) try badLib(diags, src, x_at, x.value) else try badSource(arena, io, path, diags, src, x_at, x.value);
            if (ok) try list.append(arena, .{ .value = x.value, .at = x_at });
        }
    }
};

/// Reports `key`, which `[c]` doesn't have: a compiler's flags, defines and include paths
/// are the package's C to say, in a wrapper file.
fn unknownC(src: *const diag.Source, at: u32, key: []const u8, diags: *diag.List) !void {
    const Known = struct { keys: []const []const u8, message: []const u8, fix: []const u8 };
    const wrapper = "a `#define` goes in a wrapper, as `vendor/crc_build.c`, of `#define NDEBUG` and the rest, then `#include \"crc.c\"`, listed in `sources` in place of `vendor/crc.c`; the optimisation and the sanitizer are the build's, `--release` and `--sanitize`";
    const known = [_]Known{
        .{ .keys = &.{ "flags", "cflags", "defines", "define", "ldflags" }, .message = "no flag reaches the C compiler or the linker from the manifest, so a package's C says what it needs in C", .fix = wrapper },
        .{ .keys = &.{ "include", "includes", "include_dirs", "include_paths" }, .message = "a source finds a header beside itself or by its path from `kova.toml`'s directory, and a system header where the C compiler looks, as `CPATH` adds to", .fix = "include the header by its path, as `#include \"vendor/zlib/zlib.h\"`, or from a wrapper `.c` file listed in `sources`" },
        .{ .keys = &.{ "lib", "link", "libraries" }, .message = "the libraries to link are `libs`", .fix = "write `libs = [\"…\"]`" },
        .{ .keys = &.{ "source", "srcs", "files" }, .message = "the C files to compile are `sources`", .fix = "write `sources = [\"…\"]`" },
    };
    for (known) |k| for (k.keys) |name| if (std.mem.eql(u8, name, key)) {
        return diags.add(src, at, "manifest-key", try diags.print("`[c]` has no `{s}`: {s}", .{ key, k.message }), k.fix);
    };
    try diags.add(src, at, "manifest-key", try diags.print("`[c]` has no key `{s}`: it lists `libs`, the C libraries to link, and `sources`, the C files to compile", .{key}), "remove the line");
}

/// Whether `name` names a library as `-l` takes it, as `z`; if not, it is reported at `at`,
/// with the name to write.
fn badLib(diags: *diag.List, src: *const diag.Source, at: u32, name: []const u8) !bool {
    // `-lz`, `libz`, `libz.so`, `libz.so.1`, `libz.a`: each is `z`.
    const is_path = std.mem.indexOfScalar(u8, name, '/') != null;
    var bare = if (is_path) std.fs.path.basename(name) else name;
    if (std.mem.startsWith(u8, bare, "-l")) bare = bare[2..];
    if (std.mem.startsWith(u8, bare, "lib") and bare.len > 3) bare = bare[3..];
    for ([_][]const u8{ ".so", ".a", ".dylib" }) |ext| if (std.mem.indexOf(u8, bare, ext)) |i| {
        const rest = bare[i + ext.len ..];
        const numbered = for (rest) |ch| {
            if (ch != '.' and !std.ascii.isDigit(ch)) break false;
        } else true;
        if (numbered and i > 0) {
            bare = bare[0..i];
            break;
        }
    };
    const shaped = bare.len > 0 and for (bare) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_-+.", ch) == null) break false;
    } else true;
    if (is_path) {
        try diags.add(src, at, "manifest-value", try diags.print("a library is listed by its name, which the linker finds in its own directories and those of `LIBRARY_PATH`, and `{s}` is a path", .{name}), if (shaped) try diags.print("write `\"{s}\"`, and add its directory to `LIBRARY_PATH` where the linker doesn't look", .{bare}) else "write the name `-l` takes, as `\"z\"` for `libz.so`, and add its directory to `LIBRARY_PATH` where the linker doesn't look");
        return false;
    }
    if (!shaped) {
        try diags.add(src, at, "manifest-value", try diags.print("a library is listed by the name the linker's `-l` takes, as `z` for `libz.so`, and `{s}` is not one", .{name}), "write the library's name, as `\"z\"`");
        return false;
    }
    if (std.mem.eql(u8, bare, name)) return true;
    try diags.add(src, at, "manifest-value", try diags.print("a library is listed by the name the linker's `-l` takes, as `z` for `libz.so`, and `{s}` is written as more than its name", .{name}), try diags.print("write `\"{s}\"`", .{bare}));
    return false;
}

/// Whether `file`, given by the manifest of the package in `path`, is a C or assembly file of the package;
/// if not, it is reported at `at`.
fn badSource(arena: Allocator, io: Io, path: []const u8, diags: *diag.List, src: *const diag.Source, at: u32, file: []const u8) !bool {
    const base = std.fs.path.basename(file);
    var parts = std.mem.splitScalar(u8, file, '/');
    const outside = file.len == 0 or file[0] == '/' or while (parts.next()) |p| {
        if (std.mem.eql(u8, p, "..")) break true;
    } else false;
    if (outside) {
        try diags.add(src, at, "manifest-value", try diags.print("a source is a file of the package, by its path from `kova.toml`'s directory, and `{s}` is outside it", .{file}), try diags.print("copy it into the package, as `vendor/{s}`, and list that: a dependency's files are fetched with it, and nothing outside", .{base}));
        return false;
    }
    parts.reset();
    const plain = while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) break false;
    } else true;
    if (!plain) {
        var fixed: std.ArrayList(u8) = .empty;
        parts.reset();
        while (parts.next()) |p| if (p.len > 0 and !std.mem.eql(u8, p, ".")) try fixed.print(arena, "{s}{s}", .{ if (fixed.items.len == 0) "" else "/", p });
        try diags.add(src, at, "manifest-value", try diags.print("a source is named by its path from `kova.toml`'s directory, one way only, and `{s}` has a `.` or an empty part", .{file}), try diags.print("write `\"{s}\"`", .{fixed.items}));
        return false;
    }
    // A hidden directory, as `.git/`, is no part of a fetched package (`deps.zig`).
    parts.reset();
    const hidden = while (parts.next()) |p| {
        if (p[0] == '.') break true;
    } else false;
    if (hidden) {
        try diags.add(src, at, "manifest-value", try diags.print("a source can't be hidden, and `{s}` is: a name in its path starts with `.`, and a dependency's fetch keeps no hidden file, as `.git/`'s", .{file}), try diags.print("move it into a directory whose name doesn't start with `.`, as `vendor/{s}`, and list that", .{base}));
        return false;
    }
    // Assembly is `.S`, which the C compiler preprocesses, as `std`'s `crypto/vale.S`: one way,
    // so `.s`, which it doesn't, is renamed.
    if (std.mem.endsWith(u8, file, ".s")) {
        try diags.add(src, at, "manifest-value", try diags.print("assembly is a `.S` file, which the C compiler preprocesses (`#include`, `#if`), and `{s}` ends in `.s`", .{file}), try diags.print("rename it `{s}S` and list that", .{file[0 .. file.len - 1]}));
        return false;
    }
    if (!std.mem.endsWith(u8, file, ".c") and !std.mem.endsWith(u8, file, ".S")) {
        const message = if (std.mem.endsWith(u8, file, ".h"))
            try diags.print("`{s}` is a header: a header is included by the sources and the `c.h` that need it, and only a `.c` or `.S` file is compiled", .{file})
        else
            try diags.print("a source is a C file, its name ending in `.c`, or assembly, ending in `.S`, and `{s}` is neither", .{file});
        try diags.add(src, at, "manifest-value", message, "list the `.c` and `.S` files that need compiling, each once");
        return false;
    }
    if (moduleFixturePath(file)) {
        try diags.add(src, at, "manifest-value", try diags.print("`{s}` is in a module's `testdata/` directory, which is not compiled", .{file}), try diags.print("move it out of `testdata/`, as `vendor/{s}`, and list it there", .{base}));
        return false;
    }
    if (std.mem.startsWith(u8, file, "cmd/")) {
        try diags.add(src, at, "c-source", try diags.print("`{s}` is in `cmd/`, which is left out when another package fetches this one", .{file}), try diags.print("move the C source to `vendor/{s}` and list it there so every program can link it", .{base}));
        return false;
    }
    const full = try std.fs.path.join(arena, &.{ path, file });
    const stat = Io.Dir.cwd().statFile(io, full, .{}) catch null;
    if (stat == null or stat.?.kind == .directory) {
        try diags.add(src, at, "c-source", try diags.print("there is no file `{s}` in the package", .{file}), "correct the path: a source is named by its path from `kova.toml`'s directory, as `vendor/crc.c`");
        return false;
    }
    return true;
}

test badLib {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diags: diag.List = .{ .arena = arena_state.allocator() };
    var src: diag.Source = try .init(arena_state.allocator(), "kova.toml", "x");
    for ([_][]const u8{ "z", "stdc++", "gtk-3", "python3.12", "sqlite3" }) |ok| try std.testing.expect(try badLib(&diags, &src, 0, ok));
    try std.testing.expectEqual(0, diags.items.items.len);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{ .{ "-lz", "write `\"z\"`" }, .{ "libz", "write `\"z\"`" }, .{ "libz.so", "write `\"z\"`" }, .{ "libz.so.1", "write `\"z\"`" }, .{ "libz.a", "write `\"z\"`" }, .{ "/usr/lib/libz.so", "write `\"z\"`, and add its directory to `LIBRARY_PATH` where the linker doesn't look" } }) |c| {
        try std.testing.expect(!try badLib(&diags, &src, 0, c[0]));
        try std.testing.expectEqualStrings(c[1], diags.items.items[diags.items.items.len - 1].fix.?);
    }
    try std.testing.expect(!try badLib(&diags, &src, 0, "z lib"));
}

/// Reports `value`, given for `key`, which isn't a version.
fn badVersion(diags: *diag.List, src: *const diag.Source, at: u32, key: []const u8, value: []const u8) !void {
    const quoted = std.mem.trim(u8, value, "'\"");
    // A number's leading zeros go: `01` is `1`, as two versions that differ only in them
    // would be one version.
    var bare: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, quoted, '.');
    var first = true;
    while (parts.next()) |part| : (first = false) {
        const digits = std.mem.trimStart(u8, part, "0");
        try bare.print(diags.arena, "{s}{s}", .{ if (first) "" else ".", if (digits.len == 0 and part.len > 0) "0" else digits });
    }
    // Two numbers, as `1.0`, take a third.
    const three = try diags.print("{s}.0", .{bare.items});
    const fix = if (isVersion(bare.items)) bare.items else if (isVersion(three)) three else "0.1.0";
    const zeros = isVersion(bare.items) and !std.mem.eql(u8, bare.items, quoted);
    const message = if (zeros)
        try diags.print("a version's numbers are written with no leading zeros, and `{s}` has one", .{value})
    else
        try diags.print("a version is three numbers joined by dots, in double quotes, and `{s}` is not", .{value});
    try diags.add(src, at, "manifest-value", message, try diags.print("write `{s} = \"{s}\"`", .{ key, fix }));
}

/// Reads the line `key = value` of `[deps]`, at `at`, and adds the dependency to `requires`,
/// or reports what is wrong with it. `own` is the package's own name, if it is known.
fn dependency(arena: Allocator, src: *const diag.Source, at: u32, key: []const u8, value: []const u8, value_at: u32, own: ?[]const u8, requires: *std.ArrayList(Require), diags: *diag.List) !void {
    if (try badName(arena, key, .package)) |problem| {
        const snake = try targets.toSnakeCase(arena, key);
        const fix = if (try badName(arena, snake, .package) == null) try diags.print("write `{s}`, if its `kova.toml` names it so", .{snake}) else "write the name its `kova.toml` gives";
        return diags.add(src, at, "manifest-key", try diags.print("a dependency is listed by its package's name, which imports its root module, and {s}", .{problem}), fix);
    }
    for (requires.items) |r| if (std.mem.eql(u8, r.name, key)) {
        return diags.add(src, at, "manifest-key", try diags.print("`{s}` is already listed", .{key}), "remove this line");
    };
    const parsed = try inlineTable(arena, value) orelse {
        return diags.add(src, value_at, "manifest-value", dep_line_syntax, dep_add_fix);
    };
    var req: Require = .{ .name = key, .source = undefined, .src = src, .at = at, .table_start = value_at, .table_end = value_at + @as(u32, @intCast(parsed.end)) };
    for (parsed.fields) |f| if (std.mem.eql(u8, f.key, "path")) {
        if (parsed.fields.len != 1)
            return diags.add(src, value_at, "manifest-key", "a path dependency gives only `path`: `git`, `version` and `hash` are for fetched dependencies", "keep only `path` to use local files, or remove `path` to fetch from Git");
        if (f.value.len == 0 or std.fs.path.isAbsolute(f.value) or std.mem.indexOfScalar(u8, f.value, 0) != null)
            return diags.add(src, value_at + f.at, "manifest-value", "`path` is a nonempty directory path relative to this manifest", "write `path = \"../json\"`, with the path to the package");
        req.source = .{ .path = f.value };
        return requires.append(arena, req);
    };
    if (own != null and std.mem.eql(u8, own.?, key)) {
        return diags.add(src, at, "manifest-key", try diags.print("`{s}` is this package's own name, and a package doesn't depend on itself: its modules import each other by path", .{key}), "remove this line");
    }
    var git: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var hash: ?[]const u8 = null;
    var ok = true;
    for (parsed.fields) |f| {
        const slot = if (std.mem.eql(u8, f.key, "git")) &git else if (std.mem.eql(u8, f.key, "version")) &version else if (std.mem.eql(u8, f.key, "hash")) &hash else {
            ok = false;
            try diags.add(src, value_at + f.at, "manifest-key", try diags.print("a dependency gives `git`, `version` and `hash`, and no `{s}`: it is fetched from its `git` repository at the tag `v` and its version", .{f.key}), try diags.print("remove `{s} = …`", .{f.key}));
            continue;
        };
        if (slot.* != null) {
            ok = false;
            try diags.add(src, value_at + f.at, "manifest-key", try diags.print("`{s}` is already given", .{f.key}), try diags.print("remove this `{s} = …`", .{f.key}));
            continue;
        }
        slot.* = f.value;
        if (slot == &version and !isVersion(f.value)) {
            ok = false;
            try badVersion(diags, src, value_at + f.at, "version", try diags.print("\"{s}\"", .{f.value}));
        } else if (slot == &hash and !isHash(f.value)) {
            ok = false;
            try diags.add(src, value_at + f.at, "manifest-value", try diags.print("a hash is `b3:` and 64 hex digits, the BLAKE3 of the package's files, and `{s}` is not", .{f.value}), try diags.print("remove `hash = …` and run `kova add {s}@<version>` with the version on this line", .{key}));
        }
    }
    if (git == null) {
        ok = false;
        try diags.add(src, value_at, "manifest-key", try diags.print("the dependency `{s}` gives no `git`, the URL of the repository it is fetched from", .{key}), try diags.print("add `git = \"https://…/{s}\"`, with its URL", .{key}));
    }
    if (version == null) {
        ok = false;
        try diags.add(src, value_at, "manifest-key", try diags.print("the dependency `{s}` gives no `version`: it is fetched at the tag `v` and the version, the least this package works with", .{key}), "add `version = \"1.0.0\"`, with the version of its tag");
    }
    if (ok) {
        req.source = .{ .git = .{ .url = git.?, .version = version.?, .hash = hash } };
        try requires.append(arena, req);
    }
}

/// A `key = "value"` of an inline table, and where its key is in the table's text.
const Field = struct { key: []const u8, value: []const u8, at: u32 };

/// The fields of `text`, an inline table of quoted values on one line, as
/// `{ git = "…", version = "1.0.0" }`, maybe followed by a comment; null if it is not one.
fn inlineTable(arena: Allocator, text: []const u8) !?struct { fields: []const Field, end: usize } {
    var out: std.ArrayList(Field) = .empty;
    var i: usize = 0;
    if (!expect(text, &i, '{')) return null;
    if (!expect(text, &i, '}')) while (true) {
        skipSpace(text, &i);
        const key_at = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or text[i] == '-')) i += 1;
        const key = text[key_at..i];
        if (key.len == 0 or !expect(text, &i, '=')) return null;
        const value = quotedAt(text, &i) orelse return null;
        try out.append(arena, .{ .key = key, .value = value, .at = @intCast(key_at) });
        if (expect(text, &i, '}')) break;
        if (!expect(text, &i, ',')) return null;
    };
    return if (restIsComment(text[i..])) .{ .fields = out.items, .end = i } else null;
}

/// The strings of `text`, a list on one line, as `["api", "units"]`, maybe followed by a
/// comment, each with where it starts in `text`; null if it is not one.
fn stringList(arena: Allocator, text: []const u8) !?[]const Field {
    var out: std.ArrayList(Field) = .empty;
    var i: usize = 0;
    if (!expect(text, &i, '[')) return null;
    if (!expect(text, &i, ']')) while (true) {
        skipSpace(text, &i);
        const at = i;
        const value = quotedAt(text, &i) orelse return null;
        try out.append(arena, .{ .key = "", .value = value, .at = @intCast(at) });
        if (expect(text, &i, ']')) break;
        if (!expect(text, &i, ',')) return null;
    };
    return if (restIsComment(text[i..])) out.items else null;
}

fn skipSpace(text: []const u8, i: *usize) void {
    while (i.* < text.len and (text[i.*] == ' ' or text[i.*] == '\t')) i.* += 1;
}

/// Whether `ch` comes next in `text` from `i`, after spaces; if it does, `i` moves past it.
fn expect(text: []const u8, i: *usize, ch: u8) bool {
    skipSpace(text, i);
    if (i.* >= text.len or text[i.*] != ch) return false;
    i.* += 1;
    return true;
}

/// The text inside the double quotes that come next in `text` from `i`, after spaces; `i`
/// moves past them. Null if no quoted text comes next.
fn quotedAt(text: []const u8, i: *usize) ?[]const u8 {
    if (!expect(text, i, '"')) return null;
    const start = i.*;
    const close = std.mem.indexOfScalarPos(u8, text, start, '"') orelse return null;
    i.* = close + 1;
    return text[start..close];
}

fn restIsComment(rest: []const u8) bool {
    const r = std.mem.trim(u8, rest, " \t");
    return r.len == 0 or r[0] == '#';
}

/// Whether `text` is `b3:` and 64 lowercase hex digits.
pub fn isHash(text: []const u8) bool {
    if (text.len != 3 + 64 or !std.mem.startsWith(u8, text, "b3:")) return false;
    for (text[3..]) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

test inlineTable {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = (try inlineTable(arena, "{ git = \"https://x/json\", version = \"1.0.0\" }  # c")).?.fields;
    try std.testing.expectEqual(2, fields.len);
    try std.testing.expectEqualStrings("git", fields[0].key);
    try std.testing.expectEqualStrings("https://x/json", fields[0].value);
    try std.testing.expectEqualStrings("version", fields[1].key);
    try std.testing.expectEqual(0, (try inlineTable(arena, "{}")).?.fields.len);
    try std.testing.expectEqual(null, try inlineTable(arena, "\"1.0\""));
    try std.testing.expectEqual(null, try inlineTable(arena, "{ git = x }"));
    try std.testing.expectEqual(null, try inlineTable(arena, "{ git = \"x\" } y"));
    const list = (try stringList(arena, "[\"api\", \"api::v2\"]")).?;
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqualStrings("api::v2", list[1].value);
    try std.testing.expectEqual(null, try stringList(arena, "api"));
}

/// Whether `text` is three numbers joined by dots, as `0.1.0`.
pub fn isVersion(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    return count == 3;
}

test isVersion {
    try std.testing.expect(isVersion("0.1.0"));
    try std.testing.expect(isVersion("12.30.4"));
    try std.testing.expect(!isVersion("1.0"));
    try std.testing.expect(!isVersion("1.0.x"));
    try std.testing.expect(!isVersion("v1.0.0"));
    try std.testing.expect(!isVersion("01.0.0"));
    try std.testing.expect(isVersion("10.0.0"));
}
