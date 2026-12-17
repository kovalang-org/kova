//! Raw action receipts for comparing two compiler installs. The snapshot path is unchanged.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const env_name = "KOVA_CASE_TRACE";
pub const emission_env = "KOVA_CASE_TRACE_EMISSION";
pub const placement_env = "KOVA_CASE_TRACE_PLACEMENT";
pub const commands_env = "KOVA_CASE_TRACE_COMMANDS";
pub const reference_env = "KOVA_CASE_TRACE_REFERENCE";

pub fn supports(commands: []const u8, command: []const u8) bool {
    var list = std.mem.splitScalar(u8, commands, ',');
    while (list.next()) |word| if (std.mem.eql(u8, word, command)) return true;
    return false;
}

pub const Trace = struct {
    root: []const u8,
    mode: enum { command, emission, placement, scoreboard },
    commands: []const u8 = "",
    reference: ?[]const u8 = null,
    next: usize = 0,
    last: ?[]const u8 = null,

    pub fn begin(t: *Trace, a: Allocator, io: Io, argv: []const []const u8, kova: []const u8) ![]const u8 {
        const path = try std.fmt.allocPrint(a, "{s}/{d}", .{ t.root, t.next });
        t.next += 1;
        t.last = path;
        try Io.Dir.cwd().createDirPath(io, path);
        var dir = try Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        const args = try a.dupe([]const u8, argv);
        // Only tool identity, not paths the compiler names in its output.
        if (std.mem.eql(u8, args[0], kova)) args[0] = "<kova>";
        try dir.writeFile(io, .{ .sub_path = "argv", .data = try std.json.Stringify.valueAlloc(a, args, .{}) });
        return path;
    }

    pub fn finish(t: Trace, io: Io) !void {
        var dir = try Io.Dir.cwd().openDir(io, t.root, .{});
        defer dir.close(io);
        var count: [32]u8 = undefined;
        const complete = if (t.mode == .scoreboard) try std.fmt.bufPrint(&count, "{d}", .{t.next}) else "";
        try dir.writeFile(io, .{ .sub_path = "complete", .data = complete });
    }
};

pub fn result(a: Allocator, io: Io, path: []const u8, term: std.process.Child.Term, stdout: []const u8, stderr: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "exit", .data = try @import("report.zig").status(a, term) });
    try dir.writeFile(io, .{ .sub_path = "stdout", .data = stdout });
    try dir.writeFile(io, .{ .sub_path = "stderr", .data = stderr });
}

pub fn artifacts(a: Allocator, io: Io, path: []const u8, source: Io.Dir, kind: enum { products, sources, workspace, scratch }) !void {
    var src = try source.openDir(io, ".", .{ .iterate = true });
    defer src.close(io);
    var action = try Io.Dir.cwd().openDir(io, path, .{});
    defer action.close(io);
    const sub = switch (kind) {
        .products, .sources => "files",
        .workspace, .scratch => @tagName(kind),
    };
    try action.createDir(io, sub, .default_dir);
    var dest = try action.openDir(io, sub, .{});
    defer dest.close(io);
    var walk = try src.walk(a);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        if (kind == .sources) {
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.basename, ".kova")) continue;
            if (std.fs.path.dirname(entry.path)) |parent| try dest.createDirPath(io, parent);
        }
        switch (entry.kind) {
            .directory => try dest.createDirPath(io, entry.path),
            .file => {
                try entry.dir.copyFile(entry.basename, dest, entry.path, io, .{});
                if (kind == .workspace or kind == .scratch or kind == .products) {
                    // The copy's creation umask must not hide changed file permissions.
                    const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
                    try dest.setFilePermissions(io, entry.path, stat.permissions, .{});
                }
            },
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = try entry.dir.readLink(io, entry.basename, &buf);
                try dest.symLink(io, buf[0..n], entry.path, .{});
            },
            else => return error.UnexpectedBuildOutput,
        }
    }
}
