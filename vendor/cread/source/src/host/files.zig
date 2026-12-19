//! Host file operations: mappings, in-memory files and executable lookup.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Io = std.Io;

/// A new file in memory, closed on exec; null when its descriptor would be a standard
/// stream's (one of them was closed), which it must not stand in for.
pub fn memoryFile(io: Io, name: [:0]const u8) !?Io.File {
    const fd = try posix.memfd_createZ(name, linux.MFD.CLOEXEC);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    if (fd <= posix.STDERR_FILENO) {
        file.close(io);
        return null;
    }
    return file;
}

pub const Mapping = []align(std.heap.page_size_min) const u8;

/// Unlike `Io.File.createMemoryMap`, never copy the file on mapping failure.
/// The caller must ensure the inode is not rewritten while mapped.
pub fn mapReadOnly(file: Io.File, size: usize) ?Mapping {
    return posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) catch null;
}

/// `file`'s bytes, mapped, when the file is one fs-verity guards, which no one can change;
/// null for any other file. `error.StreamTooLong` at `limit` bytes or more.
pub fn mapImmutable(file: Io.File, limit: u64) !?Mapping {
    const fd = file.handle;
    // Ask about the opened inode, not its name. fs-verity cannot be cleared,
    // even by the owner, and the mapping pins that inode across rename/unlink.
    // FS_IOC_MEASURE_VERITY succeeds only on a verity file. Don't infer it
    // from statx: some filesystems omit VERITY from stx_attributes_mask.
    var digest: extern struct { algorithm: u16 = 0, size: u16 = 64, bytes: [64]u8 = undefined } = .{};
    const Header = extern struct { algorithm: u16, size: u16 };
    if (linux.errno(linux.ioctl(fd, linux.IOCTL.IOWR('f', 134, Header), @intFromPtr(&digest))) != .SUCCESS)
        return null;
    // Size must be sampled after verity is confirmed: a concurrent writer
    // could have truncated the file before the installer enabled verity.
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stat)) != .SUCCESS or !stat.mask.SIZE)
        return null;
    if (stat.size == 0) return null; // Let the object or archive reader diagnose empty input.
    if (stat.size >= limit) return error.StreamTooLong;
    return mapReadOnly(file, @intCast(stat.size));
}

pub fn unmap(mapping: Mapping) void {
    posix.munmap(mapping);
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
