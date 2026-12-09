//! Eviction of C build cache entries. Linkers use build-local names, not evictable paths.
const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const Io = std.Io;
const quota = @import("cache_quota.zig");

/// A `tmp-` file older than this was left by a build that was killed.
const stale_tmp_ns = 60 * 60 * std.time.ns_per_s;

pub fn sweep(io: Io, path: []const u8, cap: u64) void {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    sweepDir(io, dir, cap) catch {};
}

fn sweepDir(io: Io, dir: Io.Dir, cap: u64) !void {
    const gate = dir.openFile(io, ".", .{ .lock = .exclusive, .lock_nonblocking = true }) catch return;
    defer gate.close(io);
    var lifetime: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer lifetime.deinit();
    const now = Io.Timestamp.now(io, .real).nanoseconds;
    var entries: quota.Entries = .{};
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        const stat = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (std.mem.startsWith(u8, e.name, "tmp-")) {
            if (now - stat.mtime.nanoseconds > stale_tmp_ns) dir.deleteFile(io, e.name) catch {};
        } else if (std.mem.endsWith(u8, e.name, ".o") or std.mem.endsWith(u8, e.name, ".deps")) {
            try entries.add(lifetime.allocator(), e.name, stat.size, quota.used(stat));
        }
    }
    entries.trim(io, dir, cap, remove);
}

fn remove(io: Io, dir: Io.Dir, name: []const u8) bool {
    dir.deleteFile(io, name) catch return false;
    return true;
}

/// A hit is pinned under a unique build-local path before it is handed to the linker.
/// A cross-filesystem build can't link, but can copy instead. The caller holds
/// a shared lock on the directory through the lookup and stamp update.
pub fn pin(io: Io, dir: Io.Dir, name: []const u8, path: []const u8) bool {
    const cwd = Io.Dir.cwd();
    dir.hardLink(name, cwd, path, io, .{}) catch {
        dir.copyFile(name, cwd, path, io, .{ .replace = false }) catch return false;
    };
    dir.setTimestamps(io, name, .{ .access_timestamp = .now }) catch {};
    return true;
}

test "sweep expires unused entries, trims oldest first, and preserves build links" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const names = [_][]const u8{ "tmp-old.build", "tmp-new.h", "a.o", "a.deps", "b.o", "b.deps", "c.o", "c.deps" };
    for (names) |n| try tmp.dir.writeFile(io, .{ .sub_path = n, .data = "four" });
    const now = Io.Timestamp.now(io, .real);
    const recent: Io.Timestamp = now.subDuration(.fromSeconds(2 * 60 * 60));
    const weeks_ago: Io.Timestamp = now.subDuration(.fromSeconds(14 * 24 * 60 * 60));
    try tmp.dir.setTimestamps(io, "tmp-old.build", .{ .modify_timestamp = .{ .new = recent } });
    for ([_][]const u8{ "a.o", "a.deps" }) |n| try tmp.dir.setTimestamps(io, n, .{ .modify_timestamp = .{ .new = weeks_ago } });
    for ([_][]const u8{ "b.o", "b.deps" }) |n| try tmp.dir.setTimestamps(io, n, .{ .modify_timestamp = .{ .new = weeks_ago }, .access_timestamp = .{ .new = weeks_ago } });
    for ([_][]const u8{ "c.o", "c.deps" }) |n| try tmp.dir.setTimestamps(io, n, .{ .modify_timestamp = .{ .new = recent }, .access_timestamp = .{ .new = recent } });
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const linked = try std.fs.path.join(std.testing.allocator, &.{ path, "build-input" });
    defer std.testing.allocator.free(linked);
    try std.testing.expect(pin(io, tmp.dir, "b.o", linked));
    // Neither stale nor over-budget entries can disappear during a lookup.
    {
        const reading = try tmp.dir.openFile(io, ".", .{ .lock = .shared });
        defer reading.close(io);
        try sweepDir(io, tmp.dir, 0);
        try tmp.dir.access(io, "b.deps", .{});
    }
    // `b.o` was read despite its old mtime; `b.deps` expires and `c.*` exceed the cap.
    try sweepDir(io, tmp.dir, 12);
    for (names) |n| {
        const kept = if (tmp.dir.access(io, n, .{})) |_| true else |_| false;
        try std.testing.expectEqual(std.mem.eql(u8, n, "tmp-new.h") or n[0] == 'a' or std.mem.eql(u8, n, "b.o"), kept);
    }
    try sweepDir(io, tmp.dir, 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "b.o", .{}));
    const data = try tmp.dir.readFileAlloc(io, "build-input", std.testing.allocator, .limited(5));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("four", data);
}
