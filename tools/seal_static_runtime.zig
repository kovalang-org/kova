//! Enable fs-verity on installed static link inputs, where available.
const std = @import("std");
const linux = std.os.linux;

// Linux UAPI <linux/fsverity.h>, FS_IOC_ENABLE_VERITY. Version 1, SHA-256,
// 4 KiB hash blocks, no salt or signature.
const Enable = extern struct {
    version: u32 = 1,
    hash_algorithm: u32 = 1,
    block_size: u32 = 4096,
    reserved: [29]u32 = @splat(0),
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[1..]) |path| {
        const file = std.Io.Dir.cwd().openFile(init.io, path, .{ .follow_symlinks = false }) catch continue;
        defer file.close(init.io);
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .NLINK = true }, &stat)) != .SUCCESS or
            !stat.mask.TYPE or !linux.S.ISREG(stat.mode) or !stat.mask.NLINK or stat.nlink != 1) continue;
        // InstallFile published a complete file. The ioctl succeeds only if
        // no one has it open for writing. Already-enabled and unsupported files
        // are fine: the linker checks each opened inode before mapping.
        const arg: Enable = .{};
        _ = linux.ioctl(file.handle, linux.IOCTL.IOW('f', 133, Enable), @intFromPtr(&arg));
    }
}
