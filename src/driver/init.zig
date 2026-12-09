//! Make a package in place, keeping any loose sources and publishing the manifest last.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const ast = @import("../ast.zig");
const package = @import("../package.zig");
const io_failure = @import("../io_failure.zig");
const target = @import("target.zig");

const starter = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "main.kova", .text =
    \\import std
    \\import std::stdout
    \\
    \\fn main(io: std::Io) !std::IoError {
    \\    try stdout::print("Hello, Kova!\n", io)
    \\}
    \\
    },
    .{ .name = "main.test.kova", .text =
    \\import std::testing
    \\
    \\test "addition" {
    \\    let sum: u8 = 1 + 1
    \\    testing::expect(sum == 2)
    \\}
    \\
    },
};

pub fn run(arena: Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, folder: []const u8, given_name: ?[]const u8) !u8 {
    if (folder.len == 0) {
        try err_out.writeAll("error: an empty path names no directory; omit it to use the working directory\n");
        return 1;
    }
    const doing: io_failure.Doing = .{ .init_package = folder };
    const cwd = Dir.cwd();
    const existing = try io_failure.at(doing, canonicalIfPresent(arena, io, folder));
    const location = existing orelse (try io_failure.at(doing, newLocation(arena, io, folder)) orelse {
        try err_out.print("error: `{s}` uses `..` after a directory that doesn't exist; name the directory without that `..`\n", .{folder});
        return 1;
    });
    if (target.insideTestdata(location)) {
        try err_out.print("error: `{s}` is inside `testdata/`; choose a directory outside `testdata/`\n", .{folder});
        return 1;
    }
    const name = given_name orelse inferred: {
        const stem = try std.mem.replaceOwned(u8, arena, path.basename(location), "-", "_");
        break :inferred try ast.toSnakeCase(arena, stem);
    };
    if (try package.badName(arena, name, .package)) |problem| {
        try err_out.print("error: {s}; choose a package name with `--name=NAME`\n", .{problem});
        return 1;
    }

    if (existing == null) try io_failure.at(doing, cwd.createDirPath(io, location));
    const dir = try io_failure.at(doing, cwd.openDir(io, location, .{ .iterate = true, .follow_symlinks = false }));
    defer dir.close(io);
    for ([_][]const u8{ "kova.toml", "src" }) |reserved| {
        if (dir.statFile(io, reserved, .{ .follow_symlinks = false })) |_| {
            try err_out.print("error: `{s}` already contains `{s}`; choose a directory with no `kova.toml` or `src/`\n", .{ folder, reserved });
            return 1;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return io_failure.fail(doing, err),
        }
    }

    var sources: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try io_failure.at(doing, it.next(io))) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".kova") or entry.kind == .directory) continue;
        if (entry.kind != .file) {
            try err_out.print("error: `{s}` is not a regular source file; move it aside or replace it with a regular file before running `kova init`\n", .{entry.name});
            return 1;
        }
        try sources.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, sources.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    for (sources.items) |source| {
        if (try package.sourceNameProblem(arena, source)) |problem| {
            try err_out.print("error: {s}; {s} before running `kova init`\n", .{ problem.message, problem.fix });
            return 1;
        }
    }

    const manifest = try std.fmt.allocPrint(arena, "name = \"{s}\"\nversion = \"0.1.0\"\n", .{name});
    try io_failure.at(doing, install(io, dir, sources.items, manifest, location, err_out));
    try out.print("initialized package {s}\n", .{name});
    for (sources.items) |source| try out.print("moved  {s} -> src/{s}\n", .{ source, source });
    return 0;
}

fn canonicalIfPresent(arena: Allocator, io: Io, folder: []const u8) !?[]const u8 {
    const resolved = Dir.cwd().realPathFileAlloc(io, folder, arena) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return resolved;
}

/// Resolve the existing prefix before creating anything: a symlink in it can lead
/// into `testdata/`. A `..` after a missing component has no existing parent to resolve.
fn newLocation(arena: Allocator, io: Io, folder: []const u8) !?[]const u8 {
    var parent = path.dirname(folder);
    while (true) {
        if (try canonicalIfPresent(arena, io, parent orelse ".")) |base| {
            const tail = std.mem.trimStart(u8, folder[if (parent) |p| p.len else 0..], &.{path.sep});
            var parts = std.mem.tokenizeScalar(u8, tail, path.sep);
            while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
            return try path.resolve(arena, &.{ base, tail });
        }
        parent = path.dirname(parent orelse return error.FileNotFound);
    }
}

fn install(io: Io, dir: Dir, sources: []const []const u8, text: []const u8, location: []const u8, err_out: *Io.Writer) !void {
    var manifest = try prepareFile(io, dir, "kova.toml", text);
    defer manifest.deinit(io);

    // This fresh directory is the only destination; valid source names are kept verbatim.
    // Exclusive creation and nonreplacing moves also preserve files made after preflight.
    try dir.createDir(io, "src", .default_dir);
    errdefer dir.deleteDir(io, "src") catch |err| switch (err) {
        error.FileNotFound => {},
        else => err_out.print("error: couldn't remove `{s}/src` ({t}); check its contents and remove it once empty before retrying\n", .{ location, err }) catch {},
    };
    const src = try dir.openDir(io, "src", .{ .follow_symlinks = false });
    defer src.close(io);
    if (sources.len == 0) {
        var created: usize = 0;
        errdefer for (starter[0..created]) |file| {
            src.deleteFile(io, file.name) catch {};
        };
        for (starter) |file| {
            var pending = try prepareFile(io, src, file.name, file.text);
            defer pending.deinit(io);
            try pending.link(io);
            created += 1;
        }
        try manifest.link(io);
    } else {
        var moved: usize = 0;
        errdefer for (sources[0..moved]) |source| {
            src.renamePreserve(source, dir, source, io) catch |err| {
                err_out.print("error: couldn't move `{s}/src/{s}` back to `{s}/{s}` ({t}); move it back without replacing any file\n", .{ location, source, location, source, err }) catch {};
            };
        };
        for (sources) |source| {
            const doing: io_failure.Doing = .{ .init_source = .{ .file = source, .dir = location } };
            try io_failure.at(doing, dir.renamePreserve(source, src, source, io));
            moved += 1;
        }
        try manifest.link(io);
    }
}

fn prepareFile(io: Io, dir: Dir, name: []const u8, text: []const u8) !Io.File.Atomic {
    var file = try dir.createFileAtomic(io, name, .{});
    errdefer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    return file;
}
