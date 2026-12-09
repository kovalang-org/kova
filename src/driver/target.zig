//! Resolve a command's path before reading any sources.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const eq = std.mem.eql;
const targets = @import("../target.zig");
const package = @import("../package.zig");
const io_failure = @import("../io_failure.zig");

pub const Target = struct {
    dir: []const u8,
    programs: package.Programs = .all,
    test_scope: TestScope = .all,
    layout_scope: ?package.LayoutScope = null,
    kind: union(enum) {
        package: PackageRoot,
        standalone: []const u8, // basename shared by x.kova and x.test.kova
        std_source, // internal `check --std=DIR DIR` only
    },
};

/// Package-relative paths. A directory selects a module and its descendants.
pub const TestScope = union(enum) {
    all,
    subtree: []const u8,
    file: []const u8,

    pub fn includes(scope: TestScope, file: []const u8) bool {
        return switch (scope) {
            .all => true,
            .file => |one| eq(u8, file, one),
            .subtree => |sub| file.len > sub.len and file[sub.len] == path.sep and eq(u8, file[0..sub.len], sub),
        };
    }
};

pub const PackageRoot = struct {
    dir: []const u8,
    /// Write a banner before processing sources in another directory.
    pub fn announce(root: PackageRoot, io: Io, arena: Allocator, out: *Io.Writer, cwd: []const u8) !void {
        if (eq(u8, cwd, root.dir)) return;
        const dir = try @import("package_io.zig").openPackage(io, root.dir);
        defer dir.close(io);
        var diags: @import("../diag.zig").List = .{ .arena = arena };
        const manifest = try io_failure.at(.{ .read_package = root.dir }, @import("../package.zig").readManifest(arena, io, dir, root.dir, &diags));
        if (manifest) |m| try out.print("package {s} at {s}\n", .{ m.name, root.dir });
    }
};

/// Walk up from an absolute directory. This also serves `doc`, which looks up the
/// package from the working directory without selecting a file or program.
pub fn nearestPackage(arena: Allocator, io: Io, start: []const u8) !?PackageRoot {
    var dir = start;
    while (true) {
        const manifest = try path.join(arena, &.{ dir, "kova.toml" });
        if (Io.Dir.cwd().statFile(io, manifest, .{})) |_| {
            return .{ .dir = dir };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return io_failure.fail(.{ .read_package = manifest }, err),
        }
        dir = path.dirname(dir) orelse return null;
    }
}

pub fn resolve(arena: Allocator, io: Io, out: *Io.Writer, given: ?[]const u8, verb: []const u8) !?Target {
    const input = given orelse ".";
    const cwd = Io.Dir.cwd();
    const stat = try io_failure.at(.{ .read_package = input }, cwd.statFile(io, input, .{}));
    const folder = stat.kind == .directory;
    const filename = path.basename(input);
    const from = if (folder) input else path.dirname(input) orelse ".";
    const absolute = try io_failure.at(.{ .read_package = from }, cwd.realPathFileAlloc(io, from, arena));
    // A link can lead either into testdata or out from a path written inside it.
    if (insideTestdata(absolute) or
        (insideTestdata(from) and insideTestdata(try path.resolveAlloc(arena, &.{from})))) return fixtureTarget(out, input);
    if (!folder and (stat.kind != .file or !std.mem.endsWith(u8, filename, ".kova"))) {
        try out.print("error: `{s}` is not a `.kova` source file; select a `.kova` file or the package directory\n", .{input});
        return null;
    }
    if (!folder and try fileInTestdata(arena, io, input)) return fixtureTarget(out, input);
    if (try nearestPackage(arena, io, absolute)) |root| {
        const relative = std.mem.trimStart(u8, absolute[root.dir.len..], &.{path.sep});
        const head = relative[0 .. std.mem.indexOfScalar(u8, relative, path.sep) orelse relative.len];
        if (eq(u8, head, "cmd")) {
            if (relative.len == head.len and folder) return .{
                .dir = root.dir,
                .kind = .{ .package = root },
                .programs = .group,
                .layout_scope = .{ .dir = head },
                .test_scope = .{ .subtree = head },
            };
            if (relative.len > head.len) {
                const name = relative[head.len + 1 ..];
                const cmd = name[0 .. std.mem.indexOfScalar(u8, name, path.sep) orelse name.len];
                return .{
                    .dir = root.dir,
                    .kind = .{ .package = root },
                    .programs = .{ .one = cmd },
                    .layout_scope = .{ .dir = relative[0 .. head.len + 1 + cmd.len] },
                    .test_scope = if (!folder and targets.isTest(filename))
                        .{ .file = try path.join(arena, &.{ relative, filename }) }
                    else
                        .{ .subtree = relative[0 .. head.len + 1 + cmd.len] },
                };
            }
            try out.print("error: `{s}` is directly in `cmd/`; put it in `cmd/<name>/` and select that program\n", .{input});
            return null;
        }
        if (folder or eq(u8, head, "src")) return .{
            .dir = if (relative.len == 0) from else root.dir,
            .kind = .{ .package = root },
            .programs = if (eq(u8, head, "src")) .none else .all,
            .layout_scope = if (eq(u8, head, "src")) .{
                .dir = relative,
                .descendants = folder or (eq(u8, verb, "test") and !targets.isTest(filename)),
            } else null,
            .test_scope = if (!eq(u8, head, "src")) .all else if (!folder and targets.isTest(filename))
                .{ .file = try path.join(arena, &.{ relative, filename }) }
            else
                .{ .subtree = relative },
        };
    }
    if (!folder) {
        const suffix: []const u8 = if (std.mem.endsWith(u8, filename, ".test.kova")) ".test.kova" else ".kova";
        const stem = filename[0 .. filename.len - suffix.len];
        if (stem.len == 0 or eq(u8, stem, ".") or eq(u8, stem, "..")) {
            try out.print("error: `{s}` needs a file name before `{s}`, as in `hello{s}`\n", .{ input, suffix, suffix });
            return null;
        }
        // A standalone target reads both files, no matter which one was named.
        const other = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ absolute, stem, if (eq(u8, suffix, ".kova")) ".test.kova" else ".kova" });
        if (try fileInTestdata(arena, io, other)) return fixtureTarget(out, other);
        return .{ .dir = from, .kind = .{ .standalone = stem } };
    }
    try out.print("error: no `kova.toml` at or above `{s}`; name a file (for example `kova {s} hello.kova`) or run `kova init`\n", .{ input, verb });
    return null;
}

fn fixtureTarget(out: *Io.Writer, input: []const u8) !?Target {
    try out.print("error: `{s}` is inside `testdata/`; select the package or a source file outside `testdata/`\n", .{input});
    return null;
}

fn fileInTestdata(arena: Allocator, io: Io, file: []const u8) !bool {
    const absolute = Io.Dir.cwd().realPathFileAlloc(io, file, arena) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return io_failure.fail(.{ .read_package = file }, e),
    };
    return insideTestdata(path.dirname(absolute) orelse return false);
}

pub fn insideTestdata(dir: []const u8) bool {
    var components = std.mem.tokenizeScalar(u8, dir, path.sep);
    while (components.next()) |part| if (eq(u8, part, "testdata")) return true;
    return false;
}

test "a symlink does not make a testdata path a source target" {
    const io = std.testing.io;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "testdata", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "testdata/input.kova", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "example.kova", .data = "" });
    try tmp.dir.symLink(io, "testdata/input.kova", "example.test.kova", .{});
    try tmp.dir.symLink(io, "..", "testdata/module_link", .{ .is_directory = true });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "example.test.kova", "example.kova", "testdata/module_link" }) |file| {
        var out: Io.Writer.Allocating = .init(arena);
        const input = try path.join(arena, &.{ dir, file });
        try std.testing.expectEqual(null, try resolve(arena, io, &out.writer, input, "test"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "is inside `testdata/`") != null);
    }
}
