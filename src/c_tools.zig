//! Tool lookup and identity for C builds and their caches.
const std = @import("std");
const Io = std.Io;
const host = @import("host/target.zig");

/// The command before the archive path and its ordered object paths, or null if
/// neither Linux archiver is on PATH. The absolute path selects Apple's tool,
/// not GNU libtool, which does a different job.
pub fn archiveCommand(io: Io, env: *const std.process.Environ.Map) ?[]const []const u8 {
    if (host.target.os == .macos) return &.{ "/usr/bin/libtool", "-static", "-D", "-o" };
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (findProgram(io, env, "ar", &buf) != null) return &.{ "ar", "rcsD" };
    if (findProgram(io, env, "llvm-ar", &buf) != null) return &.{ "llvm-ar", "rcsD" };
    return null;
}

/// Set the mode of a generated object before archiving it. Apple's libtool
/// copies this mode even with `-D`; GNU and LLVM ar normalize it themselves.
pub fn prepareArchiveMember(io: Io, path: []const u8) !void {
    if (host.target.os == .macos) try Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o644), .{});
}

test archiveCommand {
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    if (host.target.os == .macos) {
        try std.testing.expectEqualStrings("/usr/bin/libtool", archiveCommand(io, &env).?[0]);
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try env.put("PATH", path);
    try std.testing.expectEqual(null, archiveCommand(io, &env));
    for ([_][]const u8{ "llvm-ar", "ar" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "", .flags = .{ .permissions = .executable_file } });
        const argv = archiveCommand(io, &env).?;
        try std.testing.expectEqualStrings(name, argv[0]);
        try std.testing.expectEqualStrings("rcsD", argv[1]);
    }
}

/// The environment variables, of GCC's and Clang's documented ones, that change which
/// headers the C compiler reads or its flags. Neither compiler's build records them: one
/// made under another `CPATH` is read without a complaint.
const compiler_env = [_][]const u8{
    "CPATH",           "C_INCLUDE_PATH",       "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "GCC_EXEC_PREFIX",
    "COMPILER_PATH",   "CCC_OVERRIDE_OPTIONS", "SDKROOT",            "SOURCE_DATE_EPOCH", "PATH",
    "LD_LIBRARY_PATH", "LD_PRELOAD",
};

/// The C compiler's command `argv` into `hash`: `compiler_env`, each word, and the identity
/// of each program among its first `programs` words, the words `$CC` gave it (a wrapper and
/// its driver; its flags are no programs), which stands in for their version. The other words
/// are keyed by their text alone: a file one names, as the source, is the caller's to key by
/// its bytes or to observe, never by a stamp that differs between two checkouts of the same
/// bytes.
pub fn command(io: Io, env: *const std.process.Environ.Map, hash: *std.crypto.hash.Blake3, argv: []const []const u8, programs: usize) void {
    for (compiler_env) |name| {
        if (env.get(name)) |v| {
            hash.update(&.{1});
            hash.update(std.mem.asBytes(&@as(u64, v.len)));
            hash.update(v);
        } else hash.update(&.{0});
    }
    for (argv, 0..) |word, i| {
        hash.update(&.{0});
        hash.update(word);
        if (i >= programs or word.len == 0 or word[0] == '-') continue;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        _ = identity(io, hash, findProgram(io, env, word, &buf) orelse continue);
    }
}

/// `path`, its inode, size, mtime and ctime into `hash`, which stand in for its
/// version; false, and nothing, if it can't be read.
pub fn identity(io: Io, hash: *std.crypto.hash.Blake3, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    hash.update(path);
    hash.update(std.mem.asBytes(&.{ @as(u64, @intCast(stat.inode)), stat.size, @as(i128, stat.mtime.nanoseconds), @as(i128, stat.ctime.nanoseconds) }));
    return true;
}

/// A direct Clang driver name, including the versioned name distributions install.
pub fn isClangDriver(program: []const u8) bool {
    const name = std.fs.path.basename(program);
    if (std.mem.eql(u8, name, "clang")) return true;
    const version = std.mem.cutPrefix(u8, name, "clang-") orelse return false;
    if (version.len == 0) return false;
    for (version) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The path of the program `name` runs as a spawn finds it: `name` itself with a `/` in it,
/// else the first executable file of that name in a directory of the `PATH`, its default
/// included. Null when there is none.
pub fn findProgram(io: Io, env: *const std.process.Environ.Map, name: []const u8, buf: []u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse Io.Threaded.default_PATH, ':');
    while (dirs.next()) |dir| {
        const path = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch continue;
        // A directory passes `access`, and a spawn skips it.
        const stat = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}
