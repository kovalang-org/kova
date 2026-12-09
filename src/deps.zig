//! A package's dependencies (design/modules.md, Packages). Each line of `[deps]` names a
//! package, the git repository it is fetched from at the tag `v` and its version, and the
//! hash of its files, which the fetched files must have. A local path line instead reads a
//! package in place and selects it ahead of any Git requests for that name. Only the root
//! and packages reached through local paths may name another local path.
//!
//! The build takes, for each package, the highest version that any package in the graph
//! asks for, and one copy of it (Go's minimal version selection): every version asked for
//! is read, for the versions its own manifest asks for, then the highest of each package
//! is taken, and of those only the packages reached from the one being built. There is no
//! lockfile: the manifests say it all. A dependency that asks for the package being built
//! gets it: the one being built is its own copy.
//!
//! A fetched package is kept in one cache per machine, `$XDG_CACHE_HOME/kova/deps/`,
//! or `~/.cache/kova/deps/` (the directory names the language), in a directory named after
//! its hash and its URL, `b3-<hex>-<url hash>/`,
//! which holds what a build reads and nothing else: its `kova.toml`, `src/`, `c.h`, and
//! for each source its `[c]` lists, the directory it is in at the top, as `vendor/` for
//! `vendor/crc.c`, or the file alone at the top. A hash already in the cache
//! from the same URL is not fetched again, so a build that has fetched once needs no
//! network, and a wrong URL fails whether the cache holds the hash or not; it is hashed
//! again, and a changed cache entry is fetched again. A fetch locks its own `fetch-…` directory
//! in the cache, fetches into it, and renames it into place once hashed, so builds that
//! run at once share the cache. A later fetch deletes abandoned `fetch-…` directories
//! it can lock, but leaves older binaries' `tmp-…` directories alone. A line with no hash
//! is refused without fetching; `kova add` writes the hash. git may
//! fetch over https and ssh only, whatever the machine's configuration allows, as a URL
//! comes from a dependency's manifest (`GIT_ALLOW_PROTOCOL`, unless the environment sets
//! it).
//!
//! The hash, `b3:` and 64 hex digits, is the BLAKE3 of those files, in the order of their
//! paths: for each, its path from the
//! package's directory, a zero byte, its size in decimal, a zero byte, then its bytes. The
//! bytes are the commit's, whatever git's configuration or `.gitattributes` would make of
//! them (line ends, filters), so the hash is the same on every machine; a link is no file.
//! The paths are joined by `/`: on Windows the walk gives `\`, which must be written `/`
//! before the hash, or the hash differs there. The version a line asks
//! for is the one its files' `kova.toml` gives.
//!
//! An error in a dependency's manifest, or in a line of it, is its author's: its fix is
//! another version of the package the one being built lists that brings it in.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const quota = @import("cache_quota.zig");
const diag = @import("diag.zig");
const io_failure = @import("io_failure.zig");
const eq = std.mem.eql;
const package = @import("package.zig");
const Manifest = package.Manifest;
const Require = package.Require;

// Older binaries sweep `tmp-*` by age and don't take locks. Neither sweep can tell
// whether the other's fetch is live, so they must use different temporary names.
const fetch_prefix = "fetch-";

/// A selected dependency and its source directory. Its label in errors is either its
/// path relative to the root manifest or a Git package and version, as `json@1.2.0/`.
pub const Found = struct {
    package: *const package.Package,
    dir: []const u8,
    label: []const u8,
    manifest: Manifest,
    overrides_git: bool = false,
};

/// One copy of a package, whether local, cached or newly fetched.
pub const Node = struct {
    name: []const u8,
    version: []const u8,
    dir: []const u8,
    label: []const u8,
    manifest: Manifest,
    source: union(enum) { path: []const u8, git: struct { url: []const u8, hash: []const u8 } },

    pub fn table(n: Node, arena: Allocator) ![]const u8 {
        return switch (n.source) {
            .path => |path| std.fmt.allocPrint(arena, "{{ path = \"{s}\" }}", .{path}),
            .git => |g| std.fmt.allocPrint(arena, "{{ git = \"{s}\", version = \"{s}\", hash = \"{s}\" }}", .{ g.url, n.version, g.hash }),
        };
    }
};

pub fn printOverrides(out: *Io.Writer, found: []const Found) !void {
    for (found) |d| if (d.overrides_git) try out.print("note: using `{s}` at `{s}` instead of the Git dependency\n", .{ d.manifest.name, d.package.local.? });
}

/// A line of `[deps]` met in the graph, `r`; `by`, the fetched package whose manifest
/// holds it, as "`left` 1.0.0", or empty for a local manifest; and `top`, the root line
/// that brings it in (itself, for a line of the package being built).
const Ask = struct { r: Require, by: []const u8 = "", top: Require };

/// The fix of an error in `a`'s line: `fix`, when the line is the package's own. A
/// dependency's manifest is its author's: the fix is a version that doesn't ask for it.
fn fixAt(diags: *diag.List, a: Ask, fix: []const u8) ![]const u8 {
    return if (a.by.len == 0) fix else theirs(diags, a.by, a.top);
}

/// The fix of an error in the manifest of `by`, as "`left` 1.0.0", which the package being
/// built's line `top` brings in.
fn theirs(diags: *diag.List, by: []const u8, top: Require) ![]const u8 {
    const line = top.src.lineCol(top.at).line;
    if (top.name.len == 0) return "add a version of this package whose manifest lists only Git dependencies";
    if (top.source == .path) return diags.print("the `kova.toml` of {s} is its author's to fix: change the Git dependency brought in by `{s}` at {s}:{d}", .{ by, top.name, top.src.name, line });
    const own = try diags.print("`{s}` {s}", .{ top.name, top.source.git.version });
    if (std.mem.eql(u8, by, own)) return diags.print("the `kova.toml` of {s} is its author's to fix: depend on another version of `{s}`, at {s}:{d}", .{ by, top.name, top.src.name, line });
    return diags.print("the `kova.toml` of {s} is its author's to fix: depend on another version of `{s}`, at {s}:{d}, which brings it in", .{ by, top.name, top.src.name, line });
}

/// Pin dependency directories until the caller has finished with all their paths,
/// including handing headers and sources to an external C compiler.
pub const Pins = struct {
    files: std.ArrayList(Io.File) = .empty,
    trim: ?struct { path: []const u8, cap: u64 } = null,

    pub fn deinit(pins: *Pins, io: Io) void {
        for (pins.files.items) |f| f.close(io);
        if (pins.trim) |t| sweepPackages(io, t.path, t.cap) catch {};
        pins.* = .{};
    }

    fn keep(pins: *Pins, a: Allocator, io: Io, file: Io.File) !void {
        errdefer file.close(io);
        try pins.files.append(a, file);
        file.setTimestamps(io, .{ .modify_timestamp = .now }) catch {};
    }
};

/// The dependencies of `root`, in the order they are reached. Null when one can't be
/// had or a manifest has an error, each reported in `diags`.
pub fn resolve(arena: Allocator, io: Io, env: *const std.process.Environ.Map, root: Manifest, pins: *Pins, diags: *diag.List) !?[]const Found {
    return resolveFetched(arena, io, root, .{ .env = env, .pins = pins, .diags = diags });
}

/// Validate a proposed edit against the whole graph. Pending hash repairs in the root
/// are readable by tag so they can be made one at a time without missing URL conflicts.
pub fn resolveForAdd(arena: Allocator, io: Io, env: *const std.process.Environ.Map, root: Manifest, pins: *Pins, diags: *diag.List) !?[]const Found {
    return resolveFetched(arena, io, root, .{ .env = env, .pins = pins, .diags = diags, .repairing = true });
}

fn resolveFetched(arena: Allocator, io: Io, root: Manifest, fetch: Fetch) !?[]const Found {
    const diags = fetch.diags;
    if (root.requires.len == 0) return &.{};
    const before = diags.items.items.len;
    const result = try resolveGraph(arena, io, null, root, .graph, fetch);
    return if (diags.items.items.len > before) null else result.found;
}

const Scope = enum { direct, graph };
const Fetch = struct {
    env: *const std.process.Environ.Map,
    pins: *Pins,
    diags: *diag.List,
    repairing: bool = false,
};

pub const Missing = struct { name: []const u8, version: []const u8, direct: bool };

pub const Cached = struct {
    found: []const Found = &.{},
    missing: []const Missing = &.{},
};

/// Read the requested dependency scope with the build's version selection rules. Missing
/// cache entries are not fetched, and a missing selected version does not select an older one.
pub fn resolveCached(arena: Allocator, io: Io, env: *const std.process.Environ.Map, root: Manifest, scope: Scope) !Cached {
    return resolveGraph(arena, io, try cachePath(arena, env, "deps"), root, scope, null);
}

const Selection = struct { version: []const u8, node: ?Node, from_path: bool = false, overrides_git: bool = false };
const Chosen = std.StringHashMapUnmanaged(Selection);

fn resolveGraph(arena: Allocator, io: Io, cached: ?[]const u8, root: Manifest, scope: Scope, fetch: ?Fetch) !Cached {
    var ignored: diag.List = .{ .arena = arena };
    const diags = if (fetch) |f| f.diags else &ignored;
    const before = diags.items.items.len;
    var local: Local = .{ .arena = arena, .io = io, .root = root, .diags = diags };
    for (root.requires) |r| if (r.source == .path) {
        local.root.dir = try io_failure.at(.{ .read_package = root.dir }, Io.Dir.cwd().realPathFileAlloc(io, root.dir, arena));
        break;
    };
    for (root.requires) |r| if (r.source == .path) try local.visit(local.root.dir, r);
    if (fetch != null and diags.items.items.len > before) return .{};

    // Each version asked for, by `name@version`; null when it couldn't be had.
    var nodes: std.StringHashMapUnmanaged(?Node) = .empty;
    // The first Git line that asks for each package, by name.
    var first: std.StringHashMapUnmanaged(Require) = .empty;
    var queue: std.ArrayList(Ask) = .empty;
    for (root.requires) |r| try queue.append(arena, .{ .r = r, .top = r });
    var cache = cached;
    var cache_tried = fetch == null;
    var sweep = true;
    var chosen = local.chosen;
    var expanded: std.StringHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const a = queue.items[i];
        const r = a.r;
        if (eq(u8, r.name, root.name)) continue;
        if (chosen.getPtr(r.name)) |sel| if (sel.from_path) {
            if (r.source == .git) {
                sel.overrides_git = true;
                continue;
            }
            if (scope == .graph) if (sel.node) |n| {
                if (!(try expanded.getOrPut(arena, r.name)).found_existing)
                    for (n.manifest.requires) |next| try queue.append(arena, .{ .r = next, .top = a.top });
            };
            continue;
        };
        const g = switch (r.source) {
            .git => |g| g,
            .path => continue, // Unavailable local package in a docs query.
        };
        if (first.get(r.name)) |f| {
            const url = f.source.git.url;
            if (!eq(u8, url, g.url)) {
                if (fetch == null) continue;
                const line = f.src.lineCol(f.at).line;
                // The line met first is the package's own when it lists the package: its URL
                // is one the user can change.
                const fix = if (a.by.len == 0)
                    try diags.print("fetch it from one place: write `git = \"{s}\"` here, or `git = \"{s}\"` at {s}:{d}", .{ url, g.url, f.src.name, line })
                else if (f.src == root.src)
                    try diags.print("{s}; or write `git = \"{s}\"` at {s}:{d}", .{ try theirs(diags, a.by, a.top), g.url, f.src.name, line })
                else
                    try theirs(diags, a.by, a.top);
                try diags.add(r.src, r.at, "deps-source", try diags.print("`{s}` is fetched from `{s}` at {s}:{d}, and here from `{s}`: a build has one copy of each package", .{ r.name, url, f.src.name, line, g.url }), fix);
                continue;
            }
        } else try first.put(arena, r.name, r);
        const can_read = g.hash != null or (fetch != null and fetch.?.repairing and r.src == root.src);
        if (!can_read and fetch != null) {
            try diags.add(r.src, r.at, "deps-hash", try diags.print("the dependency `{s}` gives no `hash`, which the files fetched are checked against", .{r.name}), try fixAt(diags, a, try diags.print("run `kova add {s}@{s}` to write the hash", .{ r.name, g.version })));
        }
        if (can_read and !cache_tried) {
            cache_tried = true;
            cache = try cacheDir(arena, io, fetch.?.env, "deps");
            if (cache == null) try diags.add(r.src, r.at, "deps-cache", "the dependencies are fetched into a cache in `$XDG_CACHE_HOME`, or else in `$HOME/.cache`, and neither is set", "set `HOME`, or `XDG_CACHE_HOME`");
        }
        const key = try std.fmt.allocPrint(arena, "{s}@{s}", .{ r.name, g.version });
        const asked = try nodes.getOrPut(arena, key);
        if (!asked.found_existing) {
            const loaded = if (can_read and cache != null) try loadNode(arena, io, cache.?, a, fetch, &sweep) else null;
            asked.value_ptr.* = loaded;
            const pick = try chosen.getOrPut(arena, r.name);
            if (!pick.found_existing or newer(g.version, pick.value_ptr.version)) {
                pick.value_ptr.* = .{ .version = g.version, .node = loaded };
            }
            if (scope == .graph) if (loaded) |n| {
                const by = if (fetch != null) try diags.print("`{s}` {s}", .{ n.name, n.version }) else "";
                for (n.manifest.requires) |next| try queue.append(arena, .{ .r = next, .by = by, .top = a.top });
            };
        }
        if (fetch == null) continue;
        const node = asked.value_ptr.* orelse continue;
        if (g.hash) |h| if (!eq(u8, h, node.source.git.hash)) try hashMismatch(diags, a, h, node.source.git.hash);
    }
    if (fetch != null and diags.items.items.len > before) return .{};
    return reached(arena, root, chosen, scope);
}

/// Paths can only lead out of the root or another local package. Discover the whole
/// local tree first so even a transitive path can replace a Git request without fetching it.
const Local = struct {
    arena: Allocator,
    io: Io,
    root: Manifest,
    diags: *diag.List,
    chosen: Chosen = .empty,
    active: std.StringHashMapUnmanaged(void) = .empty,

    fn visit(l: *Local, parent: []const u8, r: Require) !void {
        const dir = try localDir(l.arena, l.io, parent, r, l.diags) orelse return;
        if (eq(u8, r.name, l.root.name) and eq(u8, dir, l.root.dir)) return l.cycle(r);
        const previous = if (l.chosen.get(r.name)) |pick| pick.node else null;
        if (previous) |existing| if (eq(u8, dir, existing.dir)) {
            if (l.active.contains(r.name)) try l.cycle(r);
            return;
        };
        const n = try readLocal(l.arena, l.io, l.root.dir, dir, r, l.diags) orelse return;
        if (previous) |existing| {
            try l.diags.add(r.src, r.at, "deps-path", try l.diags.print("`{s}` already uses the local package at `{s}`; a build has one copy of each package", .{ r.name, existing.source.path }), "point both dependency lines at the same directory, or rename one of the packages");
            return;
        }
        if (eq(u8, n.name, l.root.name)) {
            try l.diags.add(r.src, r.at, "deps-path", try l.diags.print("`{s}` is also the name of the package being built; a build has one copy of each package", .{n.name}), "rename the local dependency or remove this line");
            return;
        }
        try l.chosen.put(l.arena, n.name, .{ .version = n.version, .node = n, .from_path = true });
        try l.active.put(l.arena, n.name, {});
        defer _ = l.active.remove(n.name);
        for (n.manifest.requires) |next| if (next.source == .path) try l.visit(n.dir, next);
    }

    fn cycle(l: *Local, r: Require) !void {
        try l.diags.add(r.src, r.at, "deps-path-cycle", try l.diags.print("this path returns to `{s}`, forming a circle of path dependencies", .{r.name}), "remove a dependency line in the circle; put code both packages need in a separate library");
    }
};

pub fn forPathAdd(arena: Allocator, io: Io, cwd: []const u8, root: Manifest, r: Require, diags: *diag.List) !?Node {
    const dir = try localDir(arena, io, cwd, r, diags) orelse return null;
    return readLocal(arena, io, root.dir, dir, r, diags);
}

fn localDir(arena: Allocator, io: Io, parent: []const u8, r: Require, diags: *diag.List) !?[]const u8 {
    const path = r.source.path;
    const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ parent, path });
    const reading: io_failure.Doing = .{ .read_package = full };
    const cwd = Io.Dir.cwd();
    const dir = cwd.openDir(io, full, .{}) catch |err| switch (err) {
        error.NotDir, error.FileNotFound, error.SymLinkLoop => {
            try diags.add(r.src, r.at, "deps-path", try diags.print("`{s}` does not lead to a directory", .{path}), "give the path to a directory with `kova.toml` and `src/`");
            return null;
        },
        else => |e| return io_failure.fail(reading, e),
    };
    defer dir.close(io);
    return try io_failure.at(reading, dir.realPathFileAlloc(io, ".", arena));
}

/// Both directories are canonical. The standard path.relative cannot grow its
/// scratch buffer when the result needs more bytes than the two inputs.
pub fn relativeDir(arena: Allocator, root: []const u8, dir: []const u8) ![]const u8 {
    var from = std.mem.tokenizeScalar(u8, root, '/');
    var to = std.mem.tokenizeScalar(u8, dir, '/');
    while (from.peek()) |part| {
        if (!eq(u8, part, to.peek() orelse break)) break;
        _ = from.next();
        _ = to.next();
    }
    const rest = to.rest();
    var up: usize = 0;
    while (from.next()) |_| up += 1;
    if (up == 0) return if (rest.len == 0) "." else rest;
    const out = try arena.alloc(u8, 3 * up + rest.len - @intFromBool(rest.len == 0));
    for (0..up - 1) |i| out[3 * i ..][0..3].* = "../".*;
    const last = out[3 * (up - 1) ..];
    last[0..2].* = "..".*;
    if (rest.len != 0) {
        last[2] = '/';
        @memcpy(last[3..], rest);
    }
    return out;
}

fn readLocal(arena: Allocator, io: Io, root: []const u8, dir: []const u8, r: Require, diags: *diag.List) !?Node {
    const path = try relativeDir(arena, root, dir);
    const label = try std.mem.concat(arena, u8, &.{ path, "/" });
    const reading: io_failure.Doing = .{ .read_package = dir };
    const opened = try io_failure.at(reading, Io.Dir.cwd().openDir(io, dir, .{}));
    defer opened.close(io);
    const wanted = [_]struct { path: []const u8, kind: Io.File.Kind }{
        .{ .path = "kova.toml", .kind = .file }, .{ .path = "src", .kind = .directory },
    };
    for (wanted) |item| {
        const kind = if (opened.statFile(io, item.path, .{})) |stat| stat.kind else |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => .unknown,
            else => |e| return io_failure.fail(reading, e),
        };
        if (kind == item.kind) continue;
        try diags.add(r.src, r.at, "deps-path", try diags.print("`{s}` has no {s} `{s}`", .{ r.source.path, if (item.kind == .file) "file" else "directory", item.path }), "give the path to a package with `kova.toml` and `src/`");
        return null;
    }
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, try std.mem.concat(arena, u8, &.{ label, "kova.toml" }), try io_failure.at(reading, opened.readFileAlloc(io, "kova.toml", arena, .unlimited)));
    const before = diags.items.items.len;
    const parsed = try package.manifest(arena, io, dir, src, diags);
    const m = parsed orelse return null;
    if (r.name.len != 0 and !eq(u8, m.name, r.name)) {
        try diags.add(r.src, r.at, "deps-name", try diags.print("the package at `{s}` is named `{s}` by its `kova.toml`, and this line lists it as `{s}`", .{ r.source.path, m.name, r.name }), try diags.print("list it as `{s} = {{ path = \"{s}\" }}`, and import it as `{s}`", .{ m.name, r.source.path, m.name }));
        return null;
    }
    if (diags.items.items.len != before) return null;
    return .{ .name = m.name, .version = m.version, .dir = dir, .label = label, .manifest = m, .source = .{ .path = path } };
}

fn hashMismatch(diags: *diag.List, a: Ask, expected: []const u8, actual: []const u8) !void {
    const r = a.r;
    const g = r.source.git;
    try diags.add(r.src, r.at, "deps-hash", try diags.print("`{s}` {s}, fetched from `{s}`, has the hash `{s}`, and this line gives `{s}`: its files at the tag `v{s}` are not the ones the hash was written for", .{ r.name, g.version, g.url, actual, expected, g.version }), try fixAt(diags, a, try diags.print("see what changed at the tag; to build with these files, run `kova add {s}@{s}`", .{ r.name, g.version })));
}

fn reached(arena: Allocator, root: Manifest, chosen: Chosen, scope: Scope) !Cached {
    // Use only the packages reached through the selected versions. Root requests come first,
    // so `via` is null for a direct dependency even if another package also lists it.
    var found: std.ArrayList(Found) = .empty;
    var missing: std.ArrayList(Missing) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const Reached = struct { name: []const u8, via: ?*const package.Package = null };
    var names: std.ArrayList(Reached) = .empty;
    for (root.requires) |r| try names.append(arena, .{ .name = r.name });
    var k: usize = 0;
    while (k < names.items.len) : (k += 1) {
        const next = names.items[k];
        if (std.mem.eql(u8, next.name, root.name)) continue;
        if ((try seen.getOrPut(arena, next.name)).found_existing) continue;
        const selection = chosen.get(next.name) orelse continue;
        const n = selection.node orelse {
            try missing.append(arena, .{ .name = next.name, .version = selection.version, .direct = next.via == null });
            continue;
        };
        const p = try arena.create(package.Package);
        p.* = try package.packageOf(arena, n.manifest, true);
        p.via = next.via;
        p.line = try std.fmt.allocPrint(arena, "{s} = {s}", .{ n.name, try n.table(arena) });
        p.local = if (n.source == .path) n.source.path else null;
        p.dir = n.dir;
        try found.append(arena, .{ .package = p, .dir = n.dir, .label = n.label, .manifest = n.manifest, .overrides_git = selection.overrides_git });
        if (scope == .graph) for (n.manifest.requires) |r| try names.append(arena, .{ .name = r.name, .via = next.via orelse p });
    }
    return .{ .found = found.items, .missing = missing.items };
}

/// The machine's cache `name` (`deps`, `obj`, `std-c`), made if it isn't there; null when the
/// environment names no place for it (a variable set to nothing names none).
pub fn cacheDir(arena: Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    const path = try cachePath(arena, env, name) orelse return null;
    Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        // A link to a directory, as the case runner gives each case to share `std-c` (`cases.zig`).
        error.NotDir => if ((try Io.Dir.cwd().statFile(io, path, .{})).kind != .directory) return err,
        else => |e| return e,
    };
    return path;
}

/// Where the machine's cache `name` is, made or not (`cacheDir`); null as there.
pub fn cachePath(arena: Allocator, env: *const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    if (nonEmpty(env, "XDG_CACHE_HOME")) |b| return try std.fmt.allocPrint(arena, "{s}/kova/{s}", .{ b, name });
    if (nonEmpty(env, "HOME")) |h| return try std.fmt.allocPrint(arena, "{s}/.cache/kova/{s}", .{ h, name });
    return null;
}

fn nonEmpty(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const v = env.get(name) orelse return null;
    return if (v.len > 0) v else null;
}

pub const Latest = union(enum) { version: []const u8, untagged, offline };

pub fn latest(arena: Allocator, io: Io, env: *const std.process.Environ.Map, url: []const u8) !Latest {
    const listed = git(arena, io, env, &.{ "ls-remote", "--tags", "--refs", "--", url }) catch |err| switch (err) {
        error.FileNotFound => return .offline,
        else => |e| return e,
    };
    if (!listed.term.success()) return .offline;
    var best: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, listed.stdout, '\n');
    const prefix = "refs/tags/v";
    while (lines.next()) |line| {
        const ref = line[(std.mem.indexOfScalar(u8, line, '\t') orelse continue) + 1 ..];
        if (!std.mem.startsWith(u8, ref, prefix)) continue;
        const version = ref[prefix.len..];
        if (package.isVersion(version) and (best == null or newer(version, best.?))) best = version;
    }
    return if (best) |v| .{ .version = v } else .untagged;
}

/// Get the contents for `add`. An existing line at this version identifies a preferred
/// hash. Otherwise look for the version among verified entries of this URL before fetching.
pub fn forAdd(arena: Allocator, io: Io, env: *const std.process.Environ.Map, r: Require, pins: *Pins, diags: *diag.List) !?Node {
    const cache = try cacheDir(arena, io, env, "deps") orelse {
        try diags.add(r.src, r.at, "deps-cache", "the machine cache has no directory", "set `HOME` or `XDG_CACHE_HOME`");
        return null;
    };
    if (try cachedVersion(arena, io, cache, r, pins)) |node| return node;
    var sweep = true;
    var request = r;
    // The old hash is not a constraint on an explicit `add`.
    request.source.git.hash = null;
    return loadNode(arena, io, cache, .{ .r = request, .top = request }, .{ .env = env, .pins = pins, .diags = diags }, &sweep);
}

fn cachedVersion(arena: Allocator, io: Io, cache: []const u8, r: Require, pins: *Pins) !?Node {
    const c = try Io.Dir.cwd().openDir(io, cache, .{ .iterate = true });
    defer c.close(io);
    if (r.source.git.hash) |hash| {
        if (try cachedForAdd(arena, io, c, cache, r, hash, pins)) |node| return node;
    }
    const suffix = try std.fmt.allocPrint(arena, "-{x}", .{urlKey(r.source.git.url)});
    var match: ?Node = null;
    var it = c.iterate();
    while (try it.next(io)) |e| {
        if (!packageEntry(e) or !std.mem.endsWith(u8, e.name, suffix)) continue;
        const hash = try std.fmt.allocPrint(arena, "b3:{s}", .{e.name[3..67]});
        if (r.source.git.hash != null and std.mem.eql(u8, hash, r.source.git.hash.?)) continue;
        const node = try cachedForAdd(arena, io, c, cache, r, hash, pins) orelse continue;
        // Two different trees claiming the same version need the tag to decide.
        if (match != null) return null;
        match = node;
    }
    return match;
}

fn cachedForAdd(arena: Allocator, io: Io, c: Io.Dir, cache: []const u8, r: Require, hash: []const u8, pins: *Pins) !?Node {
    const dir = try entry(arena, cache, hash, r.source.git.url);
    const file = try pinVerified(arena, io, c, dir, hash) orelse return null;
    var keep = false;
    defer if (!keep) file.close(io);
    var request = r;
    request.source.git.hash = hash;
    const node = try readNode(arena, io, dir, .{ .r = request, .top = request }, .{ .hash = hash }, null) orelse return null;
    if (!std.mem.eql(u8, node.manifest.version, r.source.git.version)) return null;
    keep = true;
    try pins.keep(arena, io, file);
    return node;
}

const Entry = struct { hash: []const u8, fetched: bool = false };

/// Pin and verify a cached entry or fetch it. The first fetch sweeps abandoned fetches.
fn acquire(arena: Allocator, io: Io, cache: []const u8, a: Ask, fetch: Fetch, sweep: *bool) !?Node {
    const r = a.r;
    const cwd = Io.Dir.cwd();
    const env = fetch.env;
    const pins = fetch.pins;
    const diags = fetch.diags;
    const g = r.source.git;
    const tag = try std.fmt.allocPrint(arena, "v{s}", .{g.version});
    const c = try cwd.openDir(io, cache, .{ .iterate = sweep.* });
    defer c.close(io);
    if (g.hash) |h| {
        const dir = try entry(arena, cache, h, g.url);
        if (try pinVerified(arena, io, c, dir, h)) |file| {
            try pins.keep(arena, io, file);
            return readNode(arena, io, dir, a, .{ .hash = h }, diags);
        }
    }
    if (sweep.*) {
        pins.trim = .{ .path = cache, .cap = quota.bytes(env, .deps) };
        sweep.* = false;
        // Clearing is housekeeping: what it can't do, a later fetch tries again.
        sweepStale(io, c) catch {};
    }
    var random: [8]u8 = undefined;
    io.random(&random);
    const tmp = try std.fmt.allocPrint(arena, "{s}/" ++ fetch_prefix ++ "{x}", .{ cache, &random });
    const name = std.fs.path.basename(tmp);
    var lock: ?Io.File = try createLockedFetch(io, c, name);
    defer if (lock) |f| f.close(io);
    // A rename releases the temporary name for reuse; don't delete it after that.
    var published = false;
    defer if (!published) c.deleteTree(io, name) catch {};
    // Clone negotiates the remote's object format. With no checkout, there are no
    // working-tree files or filters before we can select the exact tag.
    const cloned = try gitAt(arena, io, env, &.{ "clone", "--quiet", "--template=", "--no-local", "--no-checkout", "--depth=1", "--no-tags", "--branch", tag, "--", g.url, tmp }, a, diags) orelse return null;
    const checkout = if (!cloned.term.success()) cloned else checkout: {
        const ref = try std.fmt.allocPrint(arena, "refs/tags/{s}", .{tag});
        const tagged = try gitAt(arena, io, env, &.{ "-C", tmp, "show-ref", "--verify", "--quiet", ref }, a, diags) orelse return null;
        const revision = if (tagged.term.success()) ref else exact: {
            // Clone prefers a same-named branch. Accept only the exact tag, if any.
            const fetched = try gitAt(arena, io, env, &.{ "-C", tmp, "fetch", "--quiet", "--depth=1", "--no-tags", "--no-recurse-submodules", "--", g.url, ref }, a, diags) orelse return null;
            if (!fetched.term.success()) break :checkout fetched;
            break :exact "FETCH_HEAD";
        };
        const info = try std.fmt.allocPrint(arena, "{s}/.git/info", .{tmp});
        try cwd.createDirPath(io, info);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/attributes", .{info}), .data = "* -text -eol -filter -ident -working-tree-encoding\n" });
        break :checkout try gitAt(arena, io, env, &.{ "-C", tmp, "-c", "submodule.recurse=false", "checkout", "--quiet", "--detach", "--force", revision, "--" }, a, diags) orelse return null;
    };
    if (!checkout.term.success()) {
        var detail: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, checkout.stderr, '\n');
        while (lines.next()) |line| try detail.print(arena, "    git: {s}\n", .{line});
        // git refuses a protocol `GIT_ALLOW_PROTOCOL` leaves out, as `http` or a path.
        const refused = std.mem.indexOf(u8, checkout.stderr, "fatal: transport '") != null and std.mem.indexOf(u8, checkout.stderr, "' not allowed") != null;
        const local_fix = file_url_fix ++ "; otherwise use an HTTPS or SSH Git URL; git says:";
        const fix = if (ownFileUrl(a))
            if (std.mem.indexOf(u8, checkout.stderr, "fatal: transport 'file' not allowed") != null)
                "for a trusted local Git repository, rerun with `GIT_ALLOW_PROTOCOL=file`; " ++ local_fix
            else
                local_fix
        else if (a.by.len == 0 and refused)
            "a dependency is fetched over https or ssh: write its URL as `https://…` or `git@host:path`; git says:"
        else if (a.by.len == 0)
            try diags.print("check the URL, and that the repository has the tag `{s}`; git says:", .{tag})
        else
            try diags.print("{s}; git says:", .{try theirs(diags, a.by, a.top)});
        try diags.addDetail(r.src, r.at, "deps-fetch", try diags.print("`{s}` {s} can't be fetched: git could not fetch `{s}` at the tag `{s}`", .{ if (r.name.len == 0) g.url else r.name, g.version, g.url, tag }), fix, detail.items);
        return null;
    }
    const hash = (try treeHash(arena, io, tmp, true)).?;
    const before = diags.items.items.len;
    var node = (try readNode(arena, io, tmp, a, .{ .hash = hash, .fetched = true }, diags)) orelse return null;
    if (diags.items.items.len > before) return null;
    if (g.hash) |expected| if (!std.mem.eql(u8, expected, hash)) {
        try hashMismatch(diags, a, expected, hash);
        return null;
    };
    const dir = try entry(arena, cache, hash, g.url);
    // A reader opens and pins its entry under this same gate. On a collision,
    // keep the other fetch's tree if it is good, otherwise replace it under the gate.
    const gate = try c.openFile(io, ".", .{ .lock = .exclusive });
    defer gate.close(io);
    const dest = std.fs.path.basename(dir);
    if (!try verified(arena, io, dir, hash)) {
        if (!try discardBadEntry(io, c, dest)) {
            try diags.add(r.src, r.at, "deps-cache", try diags.print("the cached files of `{s}` {s} changed, but the cache entry is still in use", .{ node.name, g.version }), "retry after the other Kova command completes, so the cache can be repaired");
            return null;
        }
        try c.rename(name, c, dest, io);
        published = true;
    }
    lock.?.close(io);
    lock = null;
    try pins.keep(arena, io, try c.openFile(io, dest, .{ .lock = .shared, .follow_symlinks = false }));
    node.dir = dir;
    node.manifest.dir = dir;
    return node;
}

// Called under the exclusive cache gate. Never wait for a reader holding a pin:
// it may need that gate to resolve its next dependency before it releases its pins.
fn discardBadEntry(io: Io, c: Io.Dir, name: []const u8) !bool {
    const stat = c.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => |e| return e,
    };
    if (stat.kind != .directory) {
        try c.deleteFile(io, name);
        return true;
    }
    const lock = c.openFile(io, name, .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => |e| return e,
    };
    defer lock.close(io);
    try c.deleteTree(io, name);
    return true;
}

fn pinVerified(arena: Allocator, io: Io, c: Io.Dir, dir: []const u8, hash: []const u8) !?Io.File {
    const gate = try c.openFile(io, ".", .{ .lock = .shared });
    defer gate.close(io);
    // Only successful readers leave a pin. Concurrent repairers may both detect
    // damage, but neither can mistake the other's verification for a build pin.
    if (!try verified(arena, io, dir, hash)) return null;
    return try c.openFile(io, std.fs.path.basename(dir), .{ .lock = .shared, .follow_symlinks = false });
}

fn verified(arena: Allocator, io: Io, dir: []const u8, hash: []const u8) !bool {
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const got = treeHash(scratch.allocator(), io, dir, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop => return false,
        else => |e| return e,
    };
    return std.mem.eql(u8, got orelse return false, hash);
}

/// Read a package manifest from the cache. Only the build supplies a fetch policy.
fn loadNode(arena: Allocator, io: Io, cache: []const u8, a: Ask, fetch: ?Fetch, sweep: *bool) !?Node {
    if (fetch) |f| {
        if (a.r.source.git.hash == null and f.repairing) {
            if (try cachedVersion(arena, io, cache, a.r, f.pins)) |node| return node;
        }
        return acquire(arena, io, cache, a, f, sweep);
    }
    const hash = a.r.source.git.hash orelse return null;
    return readNode(arena, io, try entry(arena, cache, hash, a.r.source.git.url), a, .{ .hash = hash }, null);
}

fn readNode(arena: Allocator, io: Io, dir: []const u8, a: Ask, hit: Entry, report: ?*diag.List) !?Node {
    const r = a.r;
    const g = r.source.git;
    var label = try std.fmt.allocPrint(arena, "{s}@{s}/", .{ if (r.name.len == 0) g.url else r.name, g.version });
    const tag = try std.fmt.allocPrint(arena, "v{s}", .{g.version});
    var ignored: diag.List = .{ .arena = arena };
    const diags = report orelse &ignored;
    const text = Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/kova.toml", .{dir}), arena, .unlimited) catch |err| switch (err) {
        error.NotDir, error.AccessDenied => if (report == null) return null else return err,
        error.FileNotFound => {
            if (report == null) return null;
            try diags.add(r.src, r.at, "deps-fetch", try diags.print("`{s}` at the tag `{s}` has no `kova.toml`, so it is not a package", .{ g.url, tag }), try fixAt(diags, a, "depend on a package: a repository with `kova.toml` and `src/`, at a tag `v` and its version"));
            return null;
        },
        else => |e| return e,
    };
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, try std.fmt.allocPrint(arena, "{s}kova.toml", .{label}), text);
    // Its manifest's errors are its author's.
    const before = diags.items.items.len;
    const parsed = try package.manifest(arena, io, dir, src, diags);
    if (r.name.len == 0 and diags.items.items.len > before) return null;
    if (report != null and diags.items.items.len > before) {
        const fix = try theirs(diags, try diags.print("`{s}` {s}", .{ r.name, g.version }), a.top);
        for (diags.items.items[before..]) |*d| d.fix = fix;
    }
    const m = parsed orelse return null;
    if (r.name.len != 0 and !std.mem.eql(u8, m.name, r.name)) {
        if (report == null) return null;
        try diags.add(r.src, r.at, "deps-name", try diags.print("the package at `{s}` is named `{s}` by its `kova.toml`, and this line lists it as `{s}`: a dependency is listed by its package's name, which imports its root module", .{ g.url, m.name, r.name }), try fixAt(diags, a, try diags.print("list it as `{s} = {{ … }}`, and import it as `{s}`", .{ m.name, m.name })));
        return null;
    }
    // The version the build compares is the one the files say they are: else a line's
    // version, with the hash of another version's files, would build where the cache holds
    // them and fail to fetch where it doesn't.
    if (m.version.len > 0 and !std.mem.eql(u8, m.version, g.version)) {
        if (report == null) return null;
        if (hit.fetched) {
            try diags.add(r.src, r.at, "deps-version", try diags.print("`{s}` at the tag `{s}` is version {s}, as its `kova.toml` says, and a tag `v` and a version name one version", .{ g.url, tag, m.version }), try fixAt(diags, a, try diags.print("depend on another version of `{s}`: its tag `{s}` is its author's to fix", .{ m.name, tag })));
        } else {
            try diags.add(r.src, r.at, "deps-version", try diags.print("the hash this line gives is of `{s}` {s}, as its `kova.toml` says, and the line asks for {s}", .{ r.name, m.version, g.version }), try fixAt(diags, a, try diags.print("run `kova add {s}@{s}` to write the version and hash together", .{ r.name, g.version })));
        }
        return null;
    }
    if (r.name.len == 0) {
        label = try std.fmt.allocPrint(arena, "{s}@{s}/", .{ m.name, g.version });
        src.name = try std.fmt.allocPrint(arena, "{s}kova.toml", .{label});
    }
    var portable = true;
    for (m.requires) |req| if (req.source == .path) {
        portable = false;
        if (report != null) try diags.add(req.src, req.at, "deps-path", "a Git dependency cannot use `path`: the directory might not exist on another machine", try theirs(diags, try diags.print("`{s}` {s}", .{ m.name, m.version }), a.top));
    };
    if (!portable) return null;
    return .{ .name = m.name, .version = g.version, .dir = dir, .label = label, .source = .{ .git = .{ .url = g.url, .hash = hit.hash } }, .manifest = m };
}

const file_url_fix = "for a local package, use `kova add ../dir` or replace `git`, `version` and `hash` with `path = \"../dir\"`";

fn ownFileUrl(a: Ask) bool {
    return a.by.len == 0 and std.mem.startsWith(u8, a.r.source.git.url, "file://");
}

/// Runs git with `args`, never waiting for a password. Null when there is no git, which is
/// reported at the request.
fn gitAt(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8, a: Ask, diags: *diag.List) !?std.process.RunResult {
    return git(arena, io, env, args) catch |err| switch (err) {
        error.FileNotFound => {
            try diags.add(a.r.src, a.r.at, "deps-fetch", "a dependency is fetched with `git`, and there is no `git` to run", if (ownFileUrl(a)) file_url_fix ++ "; otherwise install git" else "install git");
            return null;
        },
        else => |e| return e,
    };
}

fn git(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !std.process.RunResult {
    var child_env = try env.clone(arena);
    // Use the fetch's own repository, even if invoked from a Git hook or a worktree
    // with a separate index. Keep the user's transport and other Git configuration.
    for ([_][]const u8{
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR",
        "GIT_DIR",                          "GIT_WORK_TREE",        "GIT_IMPLICIT_WORK_TREE",
        "GIT_INDEX_FILE",                   "GIT_GRAFT_FILE",       "GIT_SHALLOW_FILE",
        "GIT_PREFIX",                       "GIT_NAMESPACE",        "GIT_REPLACE_REF_BASE",
        "GIT_QUARANTINE_PATH",
    }) |name| _ = child_env.swapRemove(name);
    try child_env.put("GIT_TERMINAL_PROMPT", "0");
    // A URL is a dependency's manifest's, so git may only fetch with it: the machine's
    // configuration can't let it run a command, as `ext::` does. The variable overrides
    // every `protocol.allow`; one the environment sets is the user's choice (the case runner's
    // `file`).
    if (env.get("GIT_ALLOW_PROTOCOL") == null) try child_env.put("GIT_ALLOW_PROTOCOL", "https:ssh");
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "git", "-c", "core.hooksPath=/dev/null" }, args });
    // A tool's run: what git says is in English, which the refusal of a protocol is read in.
    return @import("host/temp.zig").run(arena, io, .{ .argv = argv, .environ_map = &child_env });
}

/// The cache's directory of the files with `hash`, fetched from `url`: `b3-<hex>-<url>`,
/// `<url>` 16 hex digits of the BLAKE3 of the URL. The URL is part of the name, so a line
/// whose hash is in the cache but whose URL is wrong fails as it would where the cache
/// doesn't hold it.
pub fn entry(arena: Allocator, cache: []const u8, hash: []const u8, url: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/b3-{s}-{x}", .{ cache, hash[3..], urlKey(url) });
}

fn urlKey(url: []const u8) [8]u8 {
    var digest: [8]u8 = undefined;
    std.crypto.hash.Blake3.hash(url, &digest, .{});
    return digest;
}

/// A fetch locks its directory before using it. The shared cache lock closes the gap
/// between mkdir and flock without serializing fetches or leaving a lockfile to unlink.
fn createLockedFetch(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const gate = try dir.openFile(io, ".", .{ .lock = .shared });
    defer gate.close(io);
    try dir.createDir(io, name, .default_dir);
    errdefer dir.deleteTree(io, name) catch {};
    return dir.openFile(io, name, .{ .lock = .exclusive, .follow_symlinks = false });
}

/// Deletes abandoned `fetch-*` directories, regardless of age. Skip the sweep if another
/// process is creating a fetch directory, and skip any directory a fetch still locks.
fn sweepStale(io: Io, dir: Io.Dir) !void {
    const gate = dir.openFile(io, ".", .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return,
        else => return err,
    };
    defer gate.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, fetch_prefix)) continue;
        const lock = dir.openFile(io, e.name, .{
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
        }) catch continue;
        defer lock.close(io);
        dir.deleteTree(io, e.name) catch {};
    }
}

fn sweepPackages(io: Io, path: []const u8, cap: u64) !void {
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const gate = dir.openFile(io, ".", .{ .lock = .exclusive, .lock_nonblocking = true }) catch return;
    defer gate.close(io);
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var entries: quota.Entries = .{};
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!packageEntry(e)) continue;
        const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        const size = treeSize(io, dir, e.name) catch continue;
        try entries.add(a, e.name, size, st.mtime);
    }
    entries.trim(io, dir, cap, removePackage);
}

fn packageEntry(e: Io.Dir.Entry) bool {
    if (e.kind != .directory or e.name.len != 84 or !std.mem.startsWith(u8, e.name, "b3-") or e.name[67] != '-') return false;
    for (e.name[3..], 3..) |c, i| if (i != 67 and !std.ascii.isHex(c)) return false;
    return true;
}

fn treeSize(io: Io, parent: Io.Dir, name: []const u8) !u64 {
    const dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var w = try dir.walk(std.heap.page_allocator);
    defer w.deinit();
    var size: u64 = 0;
    while (try w.next(io)) |e| if (e.kind == .file) {
        size +|= (try e.dir.statFile(io, e.basename, .{ .follow_symlinks = false })).size;
    };
    return size;
}

fn removePackage(io: Io, dir: Io.Dir, name: []const u8) bool {
    const lock = dir.openFile(io, name, .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch return false;
    defer lock.close(io);
    dir.deleteTree(io, name) catch return false;
    return true;
}

test "dependency sweep counts whole trees and skips a pinned package" {
    const io = std.testing.io;
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const names = [_][]const u8{
        "b3-0000000000000000000000000000000000000000000000000000000000000000-0000000000000000",
        "b3-1111111111111111111111111111111111111111111111111111111111111111-1111111111111111",
        "b3-2222222222222222222222222222222222222222222222222222222222222222-2222222222222222",
    };
    for (names, 0..) |name, i| {
        try tmp.dir.createDirPath(io, try std.fs.path.join(a, &.{ name, "src" }));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ name, "src/file" }), .data = "abcd" });
        const time = Io.Timestamp.now(io, .real).subDuration(.fromSeconds(@intCast(120 - 60 * i)));
        try tmp.dir.setTimestamps(io, name, .{ .modify_timestamp = .{ .new = time } });
    }
    var pins: Pins = .{};
    defer pins.deinit(io);
    try pins.keep(a, io, try tmp.dir.openFile(io, names[0], .{ .lock = .shared }));
    // A miss trims at the end of the build. While another build still holds the
    // oldest package, evict the next oldest instead.
    const old = Io.Timestamp.now(io, .real).subDuration(.fromSeconds(180));
    try tmp.dir.setTimestamps(io, names[0], .{ .modify_timestamp = .{ .new = old } });
    try sweepPackages(io, root, 8);
    try tmp.dir.access(io, names[0], .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, names[1], .{}));
    try tmp.dir.access(io, names[2], .{});
    pins.deinit(io);
    var missed: Pins = .{ .trim = .{ .path = root, .cap = 4 } };
    missed.deinit(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, names[0], .{}));
    try tmp.dir.access(io, names[2], .{});
}

test sweepStale {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const live_name = fetch_prefix ++ "live";
    const stale_name = fetch_prefix ++ "stale";
    // An old sweeper ignores our directories; ours ignores a live legacy fetch.
    try std.testing.expect(!std.mem.startsWith(u8, live_name, "tmp-"));
    inline for (.{ stale_name, "b3-cached", "tmp-legacy" }) |name| try tmp.dir.createDirPath(io, name ++ "/src");
    {
        const live = try createLockedFetch(io, tmp.dir, live_name);
        defer live.close(io);
        try tmp.dir.createDirPath(io, live_name ++ "/src");
        try std.testing.expectError(error.PathAlreadyExists, createLockedFetch(io, tmp.dir, live_name));
        const old = Io.Timestamp.now(io, .real).subDuration(.fromSeconds(2 * 60 * 60));
        try tmp.dir.setTimestamps(io, live_name, .{ .modify_timestamp = .{ .new = old } });
        try sweepStale(io, tmp.dir);
        try tmp.dir.access(io, live_name ++ "/src", .{});
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, stale_name, .{}));
        try tmp.dir.access(io, "tmp-legacy/src", .{});
    }
    try sweepStale(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, live_name, .{}));
    try tmp.dir.access(io, "b3-cached/src", .{});
}

test "sweep cannot enter between mkdir and the fetch lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const name = fetch_prefix ++ "starting";
    {
        const gate = try tmp.dir.openFile(io, ".", .{ .lock = .shared });
        defer gate.close(io);
        try tmp.dir.createDir(io, name, .default_dir);
        try sweepStale(io, tmp.dir);
        try tmp.dir.access(io, name, .{});
    }
    // An exit before taking the fetch lock leaves an unlocked directory to reap.
    try sweepStale(io, tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, name, .{}));
}

/// The hash of the package in `path` (see the file's header). With `prune`, a fetch's,
/// everything else in `path`, the repository's history included, is deleted first; without,
/// the cache's, null if there is anything else.
fn treeHash(arena: Allocator, io: Io, path: []const u8, prune: bool) !?[]const u8 {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const manifest_kind = if (dir.statFile(io, "kova.toml", .{ .follow_symlinks = false })) |st| st.kind else |_| .unknown;
    const manifest_text = if (manifest_kind == .file) try dir.readFileAlloc(io, "kova.toml", arena, .unlimited) else "";
    const sources = try package.cSources(arena, manifest_text);
    var gone: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var walked: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const name = try arena.dupe(u8, e.name);
        if (e.kind == .file and keeps(sources, name)) {
            try paths.append(arena, name);
        } else if (e.kind == .directory and keepsDir(sources, name)) {
            try walked.append(arena, name);
        } else try gone.append(arena, name);
    }
    for (walked.items) |top| {
        var sub = try dir.openDir(io, top, .{ .iterate = true });
        defer sub.close(io);
        var walker = try sub.walkSelectively(arena);
        defer walker.deinit();
        errdefer while (walker.stack.items.len != 0) walker.leave(io);
        const modules = std.mem.eql(u8, top, "src");
        while (try walker.next(io)) |e| {
            if (e.kind == .directory and !(modules and std.mem.eql(u8, e.basename, "testdata"))) {
                try walker.enter(io, e);
                continue;
            }
            const entry_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ top, e.path });
            // A module's test data, a link, or anything else that is no file is not part of the package.
            try (if (e.kind == .file) &paths else &gone).append(arena, entry_path);
        }
    }
    if (!prune and gone.items.len > 0) return null;
    for (gone.items) |g| try dir.deleteTree(io, g);
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var h: std.crypto.hash.Blake3 = .init(.{});
    for (paths.items) |p| {
        const bytes = try dir.readFileAlloc(io, p, arena, .unlimited);
        var size: [24]u8 = undefined;
        h.update(p);
        h.update(&.{0});
        h.update(try std.fmt.bufPrint(&size, "{d}", .{bytes.len}));
        h.update(&.{0});
        h.update(bytes);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return try std.fmt.allocPrint(arena, "b3:{x}", .{&digest});
}

/// Whether a dependency's files hold the file `path`, from the package's directory, its
/// parts joined by `/`, when its `[c]` lists `sources`: what a build reads beside `src/`,
/// `kova.toml`, `c.h`, and the C of each source, with the directory it is in at the top,
/// as `vendor/` for `vendor/crc.c`, whose headers it may include, or the file alone at the
/// top. The package being built must read no other file of its own (`driver/link_report.zig`, `c-left-out`).
pub fn keeps(sources: []const []const u8, path: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse {
        if (std.mem.eql(u8, path, "kova.toml") or std.mem.eql(u8, path, "c.h")) return true;
        for (sources) |s| if (std.mem.eql(u8, s, path)) return true;
        return false;
    };
    return keepsDir(sources, path[0..slash]) and !package.moduleFixturePath(path);
}

/// Whether a dependency's files hold everything below the directory `name` at the top.
fn keepsDir(sources: []const []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, name, "src")) return true;
    if (std.mem.eql(u8, name, "cmd")) return false;
    for (sources) |s| if (std.mem.indexOfScalar(u8, s, '/')) |slash| if (std.mem.eql(u8, s[0..slash], name)) return true;
    return false;
}

test keeps {
    const sources: []const []const u8 = &.{ "vendor/x/crc.c", "top.c" };
    for ([_][]const u8{ "kova.toml", "c.h", "src/a.kova", "vendor/crc.h", "vendor/x/crc.c", "top.c" }) |p| try std.testing.expect(keeps(sources, p));
    for ([_][]const u8{ "top.h", "README.md", "other/y.h", "vendorx/a.h", "c.h/x" }) |p| try std.testing.expect(!keeps(sources, p));
}

test treeHash {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"a\"\n" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.kova", .data = "" });
    const bare = (try treeHash(arena, io, root, false)).?;
    // A README is no part of it, and a fetch deletes it.
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "" });
    try std.testing.expectEqual(null, try treeHash(arena, io, root, false));
    try std.testing.expectEqualStrings(bare, (try treeHash(arena, io, root, true)).?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "README.md", .{}));
    // `c.h` is, and the directory of each source `[c]` lists, with its headers.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kova.toml", .data = "name = \"a\"\n[c]\nsources = [\"vendor/x/crc.c\", \"top.c\"]\n" });
    for ([_][]const u8{ "vendor/x/crc.c", "vendor/crc.h", "top.c", "other/y.c" }) |p| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(p) orelse ".");
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = p });
    }
    const with_c = (try treeHash(arena, io, root, true)).?;
    try std.testing.expect(!std.mem.eql(u8, bare, with_c));
    for ([_][]const u8{ "c.h", "vendor/x/crc.c", "vendor/crc.h", "top.c" }) |p| try tmp.dir.access(io, p, .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "other", .{}));
    try std.testing.expectEqualStrings(with_c, (try treeHash(arena, io, root, false)).?);
    // Only module fixture directories are excluded, not files or C directories with that name.
    for ([_][]const u8{ "src/testdata/fixture.kova", "src/nested/testdata/fixture.h" }) |p| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(p).?);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = p });
    }
    try std.testing.expectEqualStrings(with_c, (try treeHash(arena, io, root, true)).?);
    for ([_][]const u8{ "src/testdata", "src/nested/testdata" }) |p| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, p, .{}));
    }
    var hash = with_c;
    for ([_][]const u8{ "src/nested/testdata", "src/testdata_extra/input.kova", "vendor/testdata/crc.h" }) |p| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(p).?);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = p });
        const next = (try treeHash(arena, io, root, false)).?;
        try std.testing.expect(!std.mem.eql(u8, hash, next));
        hash = next;
    }
}

/// Whether version `a` is higher than `b`, each three numbers joined by dots.
fn newer(a: []const u8, b: []const u8) bool {
    var xs = std.mem.splitScalar(u8, a, '.');
    var ys = std.mem.splitScalar(u8, b, '.');
    while (xs.next()) |x| {
        const y = ys.next() orelse return true;
        // With no leading zeros, length then byte order is numeric order, even for large versions.
        if (x.len != y.len) return x.len > y.len;
        const order = std.mem.order(u8, x, y);
        if (order != .eq) return order == .gt;
    }
    return false;
}

test newer {
    try std.testing.expect(newer("1.10.0", "1.9.0"));
    try std.testing.expect(newer("2.0.0", "1.99.99"));
    try std.testing.expect(!newer("1.0.0", "1.0.0"));
    try std.testing.expect(!newer("0.9.1", "0.10.0"));
}
