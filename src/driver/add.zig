//! Add or inspect a dependency of the nearest package.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const deps = @import("../deps.zig");
const diag = @import("../diag.zig");
const package = @import("../package.zig");
const package_io = @import("package_io.zig");
const target = @import("target.zig");
const io_failure = @import("../io_failure.zig");
const eq = std.mem.eql;

const Request = union(enum) {
    path: []const u8,
    git: Spec,
    name: Spec,

    const Spec = struct { text: []const u8, version: ?[]const u8 };

    fn parse(word: []const u8) Request {
        if (std.mem.startsWith(u8, word, "./") or std.mem.startsWith(u8, word, "../") or std.fs.path.isAbsolute(word))
            return .{ .path = word };
        if (std.mem.indexOf(u8, word, "://")) |scheme| {
            // The `@` in a URI's authority belongs to its userinfo, not the version.
            const path = std.mem.indexOfScalarPos(u8, word, scheme + 3, '/') orelse word.len;
            return .{ .git = splitVersion(word, path) };
        }
        // Git also accepts `[user@]host:path`. Only split an `@` in its path.
        if (std.mem.indexOfScalar(u8, word, ':')) |colon| {
            if (std.mem.indexOfScalar(u8, word[0..colon], '/') == null)
                return .{ .git = splitVersion(word, colon + 1) };
        }
        if (eq(u8, word, ".") or eq(u8, word, "..") or std.mem.indexOfScalar(u8, word, '/') != null)
            return .{ .path = word };
        return .{ .name = splitVersion(word, 0) };
    }

    fn splitVersion(word: []const u8, start: usize) Spec {
        const at = std.mem.lastIndexOfScalar(u8, word[start..], '@') orelse return .{ .text = word, .version = null };
        return .{ .text = word[0 .. start + at], .version = word[start + at + 1 ..] };
    }
};

pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Writer, err_out: *Writer, word: []const u8) !u8 {
    const request = Request.parse(word);
    switch (request) {
        .git, .name => |spec| {
            if (spec.text.len == 0) return fail(err_out, "name a dependency or give its Git URL or local path", .{});
            if (spec.version) |v| if (!package.isVersion(v)) {
                try err_out.print("error: `{s}` is not a version; use three numbers with no leading zeros, as in `1.2.0`\n", .{v});
                return 2;
            };
        },
        .path => {},
    }
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const root = try target.nearestPackage(arena, io, cwd) orelse
        return fail(err_out, "no `kova.toml` in this directory or above it; run `kova init` to make a package", .{});
    const dir = try package_io.openPackage(io, root.dir);
    defer dir.close(io);
    const reading: io_failure.Doing = .{ .read_package = root.dir };
    const manifest_path = try io_failure.at(reading, dir.realPathFileAlloc(io, "kova.toml", arena));
    // Lock the parent of the actual file, so two paths to a linked manifest
    // also serialize without a lockfile beside it.
    const lock = try io_failure.at(reading, Io.Dir.cwd().openFile(io, std.fs.path.dirname(manifest_path).?, .{ .lock = .exclusive }));
    defer lock.close(io);
    var diags: diag.List = .{ .arena = arena };
    const m = (try io_failure.at(reading, package.readManifest(arena, io, dir, root.dir, &diags))) orelse {
        if (diags.items.items.len != 0) return reported(err_out, &diags);
        return fail(err_out, "no `kova.toml` in `{s}`; run `kova init` to make a package", .{root.dir});
    };
    if (diags.items.items.len != 0) return reported(err_out, &diags);
    if (!eq(u8, root.dir, cwd)) try err_out.print("package {s} at {s}\n", .{ m.name, root.dir });
    var pins: deps.Pins = .{};
    defer pins.deinit(io);
    const arg = try arena.create(diag.Source);
    arg.* = try .init(arena, "kova add", word);
    var asked: package.Require = .{ .name = "", .source = undefined, .src = arg, .at = 0, .table_start = 0, .table_end = 0 };
    const node = switch (request) {
        .path => |path| local: {
            asked.source = .{ .path = path };
            const node = (try deps.forPathAdd(arena, io, cwd, m, asked, &diags)) orelse return reported(err_out, &diags);
            for (node.source.path) |ch| if (std.ascii.isControl(ch) or ch == '"' or ch == '\\')
                return fail(err_out, "give a directory whose relative path has no quotes, backslashes or control characters", .{});
            break :local node;
        },
        .git, .name => |spec| git: {
            const existing = for (m.requires) |r| {
                if (request == .name and eq(u8, spec.text, r.name)) break r;
                if (request == .git and r.source == .git and eq(u8, spec.text, r.source.git.url)) break r;
            } else null;
            if (request == .name and existing == null)
                return fail(err_out, "`{s}` is not in `[deps]`; add it by its Git URL or directory path", .{spec.text});
            if (existing) |r| {
                if (spec.version == null) return inspect(arena, io, env, out, err_out, m, r, &pins, &diags);
                if (r.source == .path) return fail(err_out, "`{s}` is a path dependency and has no requested version; give its Git URL to use a versioned dependency", .{r.name});
            }
            const url = if (existing) |r| r.source.git.url else spec.text;
            for (url) |ch| if (std.ascii.isControl(ch) or ch == '"' or ch == '\\')
                return fail(err_out, "give a Git URL without quotes, backslashes or control characters", .{});
            const version = spec.version orelse switch (try deps.latest(arena, io, env, url)) {
                .version => |v| v,
                .offline => {
                    if (std.mem.startsWith(u8, url, "file://")) return fail(err_out, "could not list tags for `{s}`; for local development, use `kova add ../dir` with the package directory", .{url});
                    return fail(err_out, "could not list tags for `{s}`; check the Git URL and connection, or give an explicit version already in the cache", .{url});
                },
                .untagged => return fail(err_out, "`{s}` has no `vX.Y.Z` tag; use a package with a version tag", .{url}),
            };
            if (existing) |r| asked = r;
            if (request == .git) asked.name = "";
            const hash = if (existing) |r| if (eq(u8, r.source.git.version, version)) r.source.git.hash else null else null;
            asked.source = .{ .git = .{ .url = url, .version = version, .hash = hash } };
            break :git (try deps.forAdd(arena, io, env, asked, &pins, &diags)) orelse return reported(err_out, &diags);
        },
    };
    if (diags.items.items.len != 0) return reported(err_out, &diags);
    if (eq(u8, node.name, m.name)) return fail(err_out, "`{s}` is this package's own name; its modules import each other by path", .{m.name});
    if (node.source == .git and !try library(arena, io, err_out, node.dir, node.manifest, node.label, false)) return 1;

    const old = for (m.requires) |r| {
        if (eq(u8, node.name, r.name)) break r;
    } else null;
    const unchanged = if (old) |r| same: {
        if ((r.source == .path) != (node.source == .path)) break :same false;
        if (r.source == .path) break :same eq(u8, r.source.path, node.source.path);
        const g = r.source.git;
        const url = node.source.git.url;
        if (!eq(u8, g.url, url))
            return fail(err_out, "`{s}` is already fetched from `{s}`, not `{s}`; a build has one copy of each package, so a fork needs its own name", .{ node.name, g.url, url });
        break :same eq(u8, g.version, node.version) and eq(u8, g.hash orelse "", node.source.git.hash);
    } else false;
    const proposed = try arena.create(diag.Source);
    proposed.* = try .init(arena, m.src.name, if (unchanged) m.src.text else try manifestEdit(arena, m, old, node));
    const next = (try package.manifest(arena, io, root.dir, proposed, &diags)) orelse return reported(err_out, &diags);
    if (diags.items.items.len != 0) return reported(err_out, &diags);
    const found = (try deps.resolveForAdd(arena, io, env, next, &pins, &diags)) orelse return reported(err_out, &diags);
    for (found) |d| {
        const local = d.package.local != null;
        const selected_other = eq(u8, d.manifest.name, node.name) and !eq(u8, d.dir, node.dir);
        if ((local or selected_other) and !try library(arena, io, err_out, d.dir, d.manifest, d.label, local)) return 1;
    }
    if (!unchanged) {
        // The lock covers other adds, not editors saving while Git is running.
        const still_at = io_failure.at(reading, dir.realPathFileAlloc(io, "kova.toml", arena)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        };
        const current = if (eq(u8, still_at, manifest_path))
            io_failure.at(reading, dir.readFileAlloc(io, "kova.toml", arena, .unlimited)) catch |err| switch (err) {
                error.FileNotFound => "",
                else => |e| return e,
            }
        else
            "";
        if (!eq(u8, current, m.src.text)) return fail(err_out, "`kova.toml` changed while resolving dependencies; run `kova add` again", .{});
        try package_io.writeSource(arena, io, dir, ".", manifest_path, "kova.toml", proposed.text);
    }
    try deps.printOverrides(err_out, found);
    switch (node.source) {
        .path => |path| try out.print("{s}: {s}\n", .{ node.name, path }),
        .git => try out.print("{s}@{s}\n", .{ node.name, node.version }),
    }
    return 0;
}

fn inspect(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Writer, err_out: *Writer, m: package.Manifest, r: package.Require, pins: *deps.Pins, diags: *diag.List) !u8 {
    const found = (try deps.resolve(arena, io, env, m, pins, diags)) orelse return reported(err_out, diags);
    try deps.printOverrides(err_out, found);
    for (found) |d| if (eq(u8, d.manifest.name, r.name)) {
        if (d.package.local) |path| {
            try out.print("{s}: {s}\n", .{ r.name, path });
            return 0;
        }
        const g = r.source.git;
        const newest = switch (try deps.latest(arena, io, env, g.url)) {
            .version => |v| v,
            .untagged => "none",
            .offline => "unknown: offline",
        };
        try out.print("{s}: requested {s}, selected {s}, newest {s}\n", .{ r.name, g.version, d.manifest.version, newest });
        return 0;
    };
    unreachable; // A direct dependency must be selected if the graph resolved.
}

fn library(arena: Allocator, io: Io, err_out: *Writer, path: []const u8, m: package.Manifest, label: []const u8, local: bool) !bool {
    const dir = try package_io.openPackage(io, path);
    defer dir.close(io);
    var diags: diag.List = .{ .arena = arena };
    const files = package.dependencyRootFiles(arena, io, dir, m, &diags) catch |err| switch (err) {
        error.NotDir, error.FileNotFound => {
            _ = try fail(err_out, "`{s}` {s} has no `src/` directory; add a package with `kova.toml` and `src/`", .{ m.name, m.version });
            return false;
        },
        else => |e| return e,
    };
    var packages: package.PackageRows = .{};
    const units = try package_io.readUnits(arena, io, dir, files, &packages, &.{}, null, &.{}, false);
    for (units.units, units.lexed) |u, lexed| {
        const parsed = try @import("../parser.zig").parseIn(arena, u.src, lexed.tokens, &diags, units.declared);
        for (parsed.decls) |decl| switch (decl) {
            .func => |f| if (f.owner == null and eq(u8, f.name.text, "main")) {
                const line = u.src.lineCol(f.name.start).line;
                const fix = if (local)
                    "Move the program to `cmd/` in the local package, or use another directory."
                else
                    "Use a version without a root `main`, or put the program in `cmd/` beside its library.";
                _ = try fail(err_out, "`{s}{s}:{d}` declares `main`; a dependency must be a library. {s}", .{ label, u.src.name, line, fix });
                return false;
            },
            else => {},
        };
    }
    return true;
}

fn manifestEdit(arena: Allocator, m: package.Manifest, old: ?package.Require, node: deps.Node) ![]const u8 {
    const text = m.src.text;
    const value = try node.table(arena);
    if (old) |r| return std.mem.concat(arena, u8, &.{ text[0..r.table_start], value, text[r.table_end..] });
    const at = m.deps_end orelse text.len;
    const nl_at = std.mem.indexOfScalar(u8, text, '\n') orelse 0;
    const newline = if (nl_at > 0 and text[nl_at - 1] == '\r') "\r\n" else "\n";
    const separator = if (at > 0 and text[at - 1] != '\n') newline else "";
    const header = if (m.deps_end == null) try std.mem.concat(arena, u8, &.{ newline, "[deps]", newline }) else "";
    return std.mem.concat(arena, u8, &.{ text[0..at], separator, header, node.name, " = ", value, newline, text[at..] });
}

fn fail(out: *Writer, comptime fmt: []const u8, args: anytype) !u8 {
    try out.print("error: " ++ fmt ++ "\n", args);
    return 1;
}

fn reported(out: *Writer, diags: *diag.List) !u8 {
    try diag.render(out, diags.items.items);
    return 1;
}
