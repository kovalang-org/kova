//! Private build products and their publication in the destination directory.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const io_failure = @import("../io_failure.zig");
const Sanitizer = @import("c_build.zig").Sanitizer;
const Target = @import("../target.zig").Target;
const host_target = @import("../host/target.zig").target;

pub const Outputs = struct {
    dest: Io.Dir,
    dest_path: []const u8,
    stage: Io.Dir,
    stage_name: []const u8,
    files: []File,
    keep_stage: bool = false,

    const File = struct {
        name: []const u8,
        staged: []const u8,
        shown: []const u8,
        backup: []const u8,
        existed: bool = false,
    };

    /// Outputs into `override`, else `kova-out/<mode>/` beside `target_dir`'s package or file,
    /// `kova-out/<os-arch>/<mode>/` for another target than the host's (`build_for`).
    pub fn init(a: Allocator, io: Io, target_dir: []const u8, override: ?[]const u8, build_for: Target, release: bool, sanitize: Sanitizer, names: []const []const u8) !Outputs {
        for (names) |name| {
            if (std.mem.eql(u8, name, ".gitignore")) return io_failure.fail(writing(name, target_dir), error.ReservedOutputName);
            if (std.mem.indexOfScalar(u8, name, '\n') != null) return io_failure.fail(writing(name, target_dir), error.MultilineOutputPath);
        }
        const cwd = Io.Dir.cwd();
        const dest_path = override orelse default: {
            const root = try path.join(a, &.{ target_dir, "kova-out" });
            const mode = try std.mem.concat(a, u8, &.{ if (release) "release" else "dev", switch (sanitize) {
                .none => "",
                .address => "-sanitize",
                .thread => "-sanitize-thread",
            } });
            try io_failure.at(writing(root, target_dir), cwd.createDirPath(io, root));
            const ignore = try path.join(a, &.{ root, ".gitignore" });
            try io_failure.at(writing(ignore, root), ignoreOutputs(io, cwd, ignore));
            const platform = if (build_for.eql(host_target)) "" else build_for.name();
            break :default try path.join(a, &.{ root, platform, mode });
        };
        const dest = try io_failure.at(writing(dest_path, path.dirname(dest_path) orelse "."), cwd.createDirPathOpen(io, dest_path, .{}));
        errdefer dest.close(io);
        const here = try io_failure.at(.{ .read_package = "." }, cwd.realPathFileAlloc(io, ".", a));
        const absolute = try io_failure.at(writing(dest_path, dest_path), dest.realPathFileAlloc(io, ".", a));
        const relative = try path.relativeAlloc(a, here, null, here, absolute);
        if (std.mem.indexOfScalar(u8, relative, '\n') != null) return io_failure.fail(writing(dest_path, dest_path), error.MultilineOutputPath);
        const files = try a.alloc(File, names.len);
        var random: [8]u8 = undefined;
        io.random(&random);
        const stage_name = try std.fmt.allocPrint(a, ".build-{x}", .{&random});
        for (files, names, 0..) |*f, n, i| f.* = .{
            .name = n,
            .staged = try path.join(a, &.{ absolute, stage_name, n }),
            .shown = try path.join(a, &.{ relative, n }),
            .backup = try std.fmt.allocPrint(a, ".old-{d}", .{i}),
        };
        try io_failure.at(writing(dest_path, dest_path), dest.createDir(io, stage_name, .fromMode(0o700)));
        errdefer dest.deleteTree(io, stage_name) catch {};
        const stage = try io_failure.at(writing(dest_path, dest_path), dest.openDir(io, stage_name, .{}));
        return .{ .dest = dest, .dest_path = dest_path, .stage = stage, .stage_name = stage_name, .files = files };
    }

    pub fn deinit(outputs: Outputs, io: Io) void {
        outputs.stage.close(io);
        if (!outputs.keep_stage) outputs.dest.deleteTree(io, outputs.stage_name) catch {};
        outputs.dest.close(io);
    }

    pub fn printPaths(outputs: Outputs, out: *Io.Writer) !void {
        for (outputs.files) |f| try out.print("{s}\n", .{f.shown});
    }

    pub fn publish(outputs: *Outputs, io: Io, report: *Io.Writer) !void {
        const dest, const stage = .{ outputs.dest, outputs.stage };
        // Lock the directory inode, not a named lock file: aliases share the lock,
        // and a crash releases it without leaving another file in the output set.
        const lock = try io_failure.at(writing(outputs.dest_path, outputs.dest_path), dest.openFile(io, ".", .{ .lock = .exclusive }));
        defer lock.close(io);

        // Back up the old members without removing them. Do all checks and allocate
        // the backup directory entries before replacing any file. A single rename
        // needs no backup. Never follow an output symlink outside the locked dir.
        if (outputs.files.len > 1) for (outputs.files) |*f| {
            const doing = writing(f.shown, outputs.dest_path);
            const stat = dest.statFile(io, f.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return io_failure.fail(doing, err),
            };
            if (stat.kind == .directory) return io_failure.fail(doing, error.IsDir);
            try io_failure.at(doing, dest.hardLink(f.name, stage, f.backup, io, .{}));
            f.existed = true;
        };
        for (outputs.files, 0..) |f, i| {
            stage.rename(f.name, dest, f.name, io) catch |err| {
                var n = i;
                while (n > 0) {
                    n -= 1;
                    const old = outputs.files[n];
                    const restored = if (old.existed) stage.rename(old.backup, dest, old.name, io) else dest.deleteFile(io, old.name);
                    restored catch {
                        outputs.keep_stage = true;
                    };
                }
                if (outputs.keep_stage) report.print("error: couldn't restore the previous output set; check `{s}/{s}` for backups before rebuilding\n", .{ outputs.dest_path, outputs.stage_name }) catch {};
                return io_failure.fail(writing(f.shown, outputs.dest_path), err);
            };
        }
    }
};

fn writing(file: []const u8, dir: []const u8) io_failure.Doing {
    return .{ .write_output = .{ .file = file, .dir = dir } };
}

fn ignoreOutputs(io: Io, dir: Io.Dir, sub_path: []const u8) !void {
    // Repair a missing ignore file after an interrupted creation of kova-out.
    if (dir.statFile(io, sub_path, .{ .follow_symlinks = false })) |_| return else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var atomic = try dir.createFileAtomic(io, sub_path, .{});
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, "*\n");
    try atomic.file.sync(io);
    atomic.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

test "late publication failure restores the old set or retains backups if repair also fails" {
    if (!@import("../host/target.zig").linux) return error.SkipZigTest;
    const t = std.testing;
    const real = t.io;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer io_failure.reset();
    inline for (.{ false, true }) |fail_restore| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(real, ".", a);
        var outputs = try Outputs.init(a, real, dir, dir, host_target, false, .none, &.{ "libapi.a", "libapi.so", "api.h" });
        var diagnostics: Io.Writer.Allocating = .init(a);
        {
            defer outputs.deinit(real);
            for (outputs.files) |f| {
                try tmp.dir.writeFile(real, .{ .sub_path = f.name, .data = "old" });
                try outputs.stage.writeFile(real, .{ .sub_path = f.name, .data = "new" });
            }
            var faults = real.vtable.*;
            faults.dirRename = struct {
                fn rename(ctx: ?*anyopaque, from: Io.Dir, old: []const u8, to: Io.Dir, new: []const u8) Io.Dir.RenameError!void {
                    if (std.mem.eql(u8, old, "libapi.so")) return error.NoSpaceLeft;
                    if (fail_restore and std.mem.eql(u8, old, ".old-0")) return error.HardwareFailure;
                    return real.vtable.dirRename(ctx, from, old, to, new);
                }
            }.rename;
            const io: Io = .{ .userdata = real.userdata, .vtable = &faults };
            try t.expectError(error.NoSpaceLeft, outputs.publish(io, &diagnostics.writer));
        }
        for (outputs.files, 0..) |f, i| {
            const contents = try tmp.dir.readFileAlloc(real, f.name, a, .unlimited);
            try t.expectEqualStrings(if (fail_restore and i == 0) "new" else "old", contents);
        }
        if (fail_restore) {
            const backup = try path.join(a, &.{ outputs.stage_name, ".old-0" });
            try t.expectEqualStrings("old", try tmp.dir.readFileAlloc(real, backup, a, .unlimited));
            try t.expect(std.mem.indexOf(u8, diagnostics.written(), outputs.stage_name) != null);
        } else {
            try t.expectError(error.FileNotFound, tmp.dir.statFile(real, outputs.stage_name, .{}));
            try t.expectEqualStrings("", diagnostics.written());
        }
    }
}
