//! A failed read or write of a file, as `kova` reports it: the operation, the path and a
//! fix (design/tooling.md, Tooling). Zig's
//! errors carry no value, so the code around a call that reads or writes notes what it does
//! as its error passes (`at`), and `main.zig`'s `runReported`, where every error that leaves a
//! command lands, writes the message (`write`). The words are here alone: a call site says
//! what it does, never how its failure reads. The note is the process's one, written by
//! the thread that runs the command; a call on another thread (`Io.Group`) is noted where
//! its error comes back.

const std = @import("std");
const bug_report = @import("bug_report.zig");
const Io = std.Io;

/// What `kova` was doing when a call failed, and the path it names.
pub const Doing = union(enum) {
    /// Reading the package or module in this directory: its manifest, its directories.
    read_package: []const u8,
    /// Reading or writing the directory selected by `kova init`.
    init_package: []const u8,
    /// Moving this loose source into `src/` during `kova init`.
    init_source: InDir,
    /// Reading this source file of the package.
    read_source: []const u8,
    /// Rewriting this source file, in the directory `dir` (`driver/package_io.zig`, `writeWhole`).
    write_source: InDir,
    /// Writing this file `kova build` makes, in the destination directory `dir`.
    write_output: InDir,
    /// Reading `std`'s source for `--std=<dir>`: this file of it, or the directory where
    /// `file` is empty.
    read_std: InDir,
    /// Reading or writing kova's cache `name`, `deps` or `std-c`, in `dir`.
    cache: struct { name: []const u8, dir: []const u8 },
    /// Writing this file in a build's temporary directory, or making that directory in
    /// `$TMPDIR`, this one.
    temp: []const u8,

    pub const InDir = struct { file: []const u8, dir: []const u8 };
};

/// The innermost `Doing` the last error passed, with the error.
var last: ?struct { err: anyerror, doing: Doing } = null;

/// `result`, an error union, as it is; its error is noted as `doing`'s, unless a call inside
/// noted it first: the innermost says what failed. A result that isn't an error forgets the
/// note: an error noted before it was handled, as a `catch` that goes on does, and a later
/// error of the same name isn't its.
pub fn at(doing: Doing, result: anytype) @TypeOf(result) {
    if (result) |_| {
        last = null;
        return result;
    } else |err| return fail(doing, err);
}

/// `err`, noted as `doing`'s, as `at` notes it. Running out of memory is no file's failure,
/// and isn't noted.
pub fn fail(doing: Doing, err: anytype) @TypeOf(err) {
    if (@as(anyerror, err) == error.OutOfMemory) return err;
    if (last == null or last.?.err != err) last = .{ .err = err, .doing = held(doing) };
    return err;
}

/// The paths of the note, which outlive the arena of the code that noted it, as a pass of
/// `--apply`'s: at most two, each at most a path's length (one longer is left out).
var held_bytes: [2 * std.fs.max_path_bytes]u8 = undefined;

/// `doing`, its paths copied into `held_bytes`.
fn held(doing: Doing) Doing {
    var fixed: std.heap.FixedBufferAllocator = .init(&held_bytes);
    const a = fixed.allocator();
    const copy = struct {
        fn f(al: std.mem.Allocator, x: []const u8) []const u8 {
            return al.dupe(u8, x) catch "";
        }
    }.f;
    return switch (doing) {
        .read_package => |p| .{ .read_package = copy(a, p) },
        .init_package => |p| .{ .init_package = copy(a, p) },
        .read_source => |p| .{ .read_source = copy(a, p) },
        .temp => |p| .{ .temp = copy(a, p) },
        .init_source => |w| .{ .init_source = .{ .file = copy(a, w.file), .dir = copy(a, w.dir) } },
        .write_source => |w| .{ .write_source = .{ .file = copy(a, w.file), .dir = copy(a, w.dir) } },
        .write_output => |w| .{ .write_output = .{ .file = copy(a, w.file), .dir = copy(a, w.dir) } },
        .read_std => |w| .{ .read_std = .{ .file = copy(a, w.file), .dir = copy(a, w.dir) } },
        .cache => |c| .{ .cache = .{ .name = c.name, .dir = copy(a, c.dir) } },
    };
}

/// Forgets what was noted: a command starts with nothing.
pub fn reset() void {
    last = null;
}

/// Writes the error `err` that ended a command: where `at` noted it, what was done, the path
/// and a fix. `command`: the `kova` command that would write nothing with `--release`, for a
/// source file that can't be rewritten; null where none would.
pub fn write(out: *Io.Writer, err: anyerror, command: ?[]const u8) Io.Writer.Error!void {
    const n = if (last) |n| (if (n.err == err) n else null) else null;
    const doing = (n orelse {
        if (err == error.OutOfMemory) return out.writeAll("error: kova ran out of memory: free memory, as by running fewer builds at once, then run again\n");
        if (classOf(err) == null) return out.print("error: {t}\n", .{err});
        return out.print("error: a read or write of a file failed ({t}): check that the package, `$TMPDIR` and kova's cache (`$XDG_CACHE_HOME/kova`, else `~/.cache/kova`) can be read and written, then run again; kova doesn't say which file, and " ++ bug_report.report ++ "\n", .{err});
    }).doing;
    const class = classOf(err) orelse .other;
    switch (doing) {
        .read_package => |p| try out.print("error: can't read `{s}`", .{p}),
        .init_package => |p| try out.print("error: can't initialize a package in `{s}`", .{p}),
        .init_source => |s| try out.print("error: can't move `{s}/{s}` into `src/`", .{ s.dir, s.file }),
        .read_source => |f| try out.print("error: can't read `{s}`", .{f}),
        .write_source => |w| try out.print("error: can't write `{s}`, which is left as it was", .{w.file}),
        .write_output => |w| try out.print("error: can't write `{s}`", .{w.file}),
        .read_std => |s| try out.print("error: can't read `{s}{s}{s}`", .{ s.dir, if (s.file.len > 0) "/" else "", s.file }),
        .cache => |c| try out.print("error: can't use `{s}`, kova's cache of {s}", .{ c.dir, if (std.mem.eql(u8, c.name, "deps")) "dependencies" else if (std.mem.eql(u8, c.name, "std-c")) "`std`'s C" else c.name }),
        .temp => |t| try out.print("error: can't write `{s}`, for a build's temporary files (`$TMPDIR`)", .{t}),
    }
    try out.writeAll(": ");
    switch (doing) {
        // `EACCES`; `EPERM` is a file of another user's in a sticky directory, or an
        // immutable one, in a directory that may well be writable.
        .write_source, .write_output => |w| if (err == error.AccessDenied)
            try out.print("the directory `{s}` isn't writable", .{w.dir})
        else
            try reason(out, err),
        else => try reason(out, err),
    }
    try out.writeAll(": ");
    const room = switch (err) {
        error.DiskQuota => "free space under your disk quota",
        error.FileTooBig => "raise the limit, as `ulimit -f unlimited`",
        else => "free space on its disk",
    };
    switch (doing) {
        .read_package => try out.writeAll(switch (class) {
            .missing => "name an existing path in a package, or a standalone `.kova` file",
            .denied => "make its directories and files readable",
            else => "check that it can be read, then run again",
        }),
        .init_package => switch (class) {
            .full => try out.print("{s}, then run again", .{room}),
            else => try out.writeAll("choose a directory you can create, read and write that has no `kova.toml` or `src/`"),
        },
        .init_source => switch (class) {
            .full => try out.print("{s}, then run again", .{room}),
            .denied => try out.writeAll("make the directory writable and check that you can move the file, then run again"),
            else => try out.writeAll("check that the file is still there and that nothing else is writing to `src/`, then run again"),
        },
        .read_source => try out.writeAll(switch (class) {
            .missing => "run again: it was moved or deleted while kova ran",
            .denied => "make it readable",
            else => "check that it can be read, then run again",
        }),
        .write_source => switch (class) {
            .denied => if (command) |c| try out.print("make it writable, or run `kova {s} --release`, which skips automatic source rewrites", .{c}) else try out.writeAll("make it writable"),
            .full => try out.print("{s}, then run again", .{room}),
            .missing => try out.writeAll("run again: it was moved or deleted while kova ran"),
            else => try out.writeAll("check that it can be written, then run again"),
        },
        .write_output => switch (class) {
            .denied => try out.writeAll("pass `--out-dir=DIR` with a writable directory, or make this one writable"),
            .full => try out.print("{s}, then run again", .{room}),
            .is_dir => try out.writeAll("move it aside, or pass `--out-dir=DIR` with another directory"),
            else => try out.writeAll(switch (err) {
                error.ReservedOutputName => "rename the build target so it doesn't write `.gitignore`",
                error.MultilineOutputPath => "rename the source file or select a one-line directory path with `--out-dir=DIR`",
                else => "check that it can be written, then run again",
            }),
        },
        .read_std => |s| switch (class) {
            .missing, .is_dir => if (s.file.len == 0)
                try out.writeAll("pass the standard library source directory as `--std=<dir>`")
            else
                try out.print("`{s}` is a file of the `std` this `kova` was built with: name `std`'s source, or rebuild `kova`", .{s.file}),
            .denied => try out.writeAll("make it readable"),
            else => try out.writeAll("check that it can be read, then run again"),
        },
        .cache => |c| switch (class) {
            .denied => try out.writeAll("make it writable, or set `XDG_CACHE_HOME` to a directory that is, which moves all of kova's caches"),
            .full => try out.print("{s}, or set `XDG_CACHE_HOME` to a directory on another disk, which moves all of kova's caches", .{room}),
            else => try out.print("delete `{s}`, which the next build makes again, or set `XDG_CACHE_HOME` to another directory, which moves all of kova's caches", .{c.dir}),
        },
        .temp => switch (class) {
            .denied => try out.writeAll("set `TMPDIR` to a directory you can write"),
            .full => try out.print("{s}, or set `TMPDIR` to a directory on another disk", .{room}),
            else => try out.writeAll("set `TMPDIR` to another directory, then run again"),
        },
    }
    try out.writeAll("\n");
}

/// What the system said, in words.
fn reason(out: *Io.Writer, err: anyerror) Io.Writer.Error!void {
    try out.writeAll(switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.ReadOnlyFileSystem => "its file system is read-only",
        error.NoSpaceLeft => "the disk is full",
        error.DiskQuota => "the disk quota is used up",
        error.FileTooBig => "it would pass the limit on a file's size, `ulimit -f`",
        error.FileNotFound => "there is no such file or directory",
        error.NotDir => "a part of the path is not a directory",
        error.IsDir => "it is a directory",
        error.NameTooLong => "the path is too long",
        error.SymLinkLoop => "its symbolic links loop",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "too many files are open",
        error.InputOutput, error.HardwareFailure => "the disk reported an error",
        error.ReservedOutputName => "this name is reserved for Git ignore rules",
        error.MultilineOutputPath => "the output path contains a newline",
        else => return out.print("the system says `{t}`", .{err}),
    });
}

/// How a failure is fixed: null for an error that isn't a file's.
const Class = enum { denied, full, missing, is_dir, other };

fn classOf(err: anyerror) ?Class {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .denied,
        error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => .full,
        error.FileNotFound, error.NotDir => .missing,
        error.IsDir => .is_dir,
        error.NameTooLong, error.SymLinkLoop, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.InputOutput, error.PathAlreadyExists, error.DirNotEmpty, error.FileBusy, error.DeviceBusy, error.NoDevice, error.BadPathName, error.LinkQuotaExceeded, error.NotOpenForWriting, error.NotOpenForReading => .other,
        else => null,
    };
}

test "a failure noted is written with its path and fix; another error as it is" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    reset();
    try std.testing.expectError(error.NoSpaceLeft, at(.{ .write_source = .{ .file = "main.kova", .dir = "pkg" } }, @as(anyerror!void, error.NoSpaceLeft)));
    // An outer note of the same error keeps the inner one.
    try std.testing.expectError(error.NoSpaceLeft, at(.{ .temp = "/tmp/x" }, @as(anyerror!void, error.NoSpaceLeft)));
    try write(&w, error.NoSpaceLeft, "check");
    try std.testing.expectEqualStrings("error: can't write `main.kova`, which is left as it was: the disk is full: free space on its disk, then run again\n", w.buffered());
    w.end = 0;
    try write(&w, error.Unexpected, null);
    try std.testing.expectEqualStrings("error: Unexpected\n", w.buffered());
    w.end = 0;
    reset();
    try write(&w, error.AccessDenied, null);
    try std.testing.expectEqualStrings("error: a read or write of a file failed (AccessDenied): check that the package, `$TMPDIR` and kova's cache (`$XDG_CACHE_HOME/kova`, else `~/.cache/kova`) can be read and written, then run again; kova doesn't say which file, and " ++ bug_report.report ++ "\n", w.buffered());
}

test "a note is forgotten once a call succeeds, and running out of memory isn't noted" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    reset();
    // A failure handled, then a call that succeeds, then the same error of another file.
    try std.testing.expectError(error.FileNotFound, at(.{ .read_source = "a.kova" }, @as(anyerror!void, error.FileNotFound)));
    try at(.{ .read_source = "b.kova" }, @as(anyerror!void, {}));
    try std.testing.expectError(error.FileNotFound, at(.{ .read_source = "c.kova" }, @as(anyerror!void, error.FileNotFound)));
    try write(&w, error.FileNotFound, null);
    try std.testing.expectEqualStrings("error: can't read `c.kova`: there is no such file or directory: run again: it was moved or deleted while kova ran\n", w.buffered());
    w.end = 0;
    reset();
    try std.testing.expectError(error.OutOfMemory, at(.{ .read_source = "a.kova" }, @as(anyerror!void, error.OutOfMemory)));
    try write(&w, error.OutOfMemory, null);
    try std.testing.expectEqualStrings("error: kova ran out of memory: free memory, as by running fewer builds at once, then run again\n", w.buffered());
}
