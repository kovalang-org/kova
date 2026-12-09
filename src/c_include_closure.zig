//! An include cache hit requires the files the preprocessor observed to be
//! unchanged, and the earlier candidates it missed to still be absent.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const wire = @import("c_header_wire.zig");
const cache = @import("store.zig");

pub const max_inputs = 8192;

pub const Stamp = struct {
    kind: Io.File.Kind = .file,
    inode: u64,
    size: u64,
    mtime: i96,
    ctime: i96,

    pub fn of(s: Io.File.Stat) ?Stamp {
        if (s.kind != .file) return null;
        return observed(s);
    }

    pub fn observed(s: Io.File.Stat) Stamp {
        // Search directories are checked for identity (the compiler deduplicates
        // them), not contents. The negative probes track names within them.
        if (s.kind == .directory) return .{ .kind = s.kind, .inode = s.inode, .size = 0, .mtime = 0, .ctime = 0 };
        return full(s);
    }

    pub fn full(s: Io.File.Stat) Stamp {
        return .{ .kind = s.kind, .inode = s.inode, .size = s.size, .mtime = s.mtime.nanoseconds, .ctime = s.ctime.nanoseconds };
    }
};

pub const Source = struct { stamp: Stamp, digest: ?cache.Key = null };
pub const Observation = struct {
    path: wire.Path,
    source: ?Source,
    directory_listing: bool = false,
    fixed_path: bool = false,
};
pub fn fileDigest(io: Io, path: []const u8, expected: ?Stamp) !cache.Key {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const before = Stamp.of(try file.stat(io)) orelse return error.NotAFile;
    if (before.size > 64 * 1024 * 1024 or (expected != null and !std.meta.eql(before, expected.?))) return error.FileChanged;
    var h = std.crypto.hash.Blake3.init(.{});
    var buf: [32768]u8 = undefined;
    var offset: u64 = 0;
    while (offset < before.size) {
        const chunk = buf[0..@min(buf.len, before.size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return error.FileChanged;
        h.update(chunk);
        offset += chunk.len;
    }
    const after = Stamp.of(try file.stat(io)) orelse return error.NotAFile;
    if (!std.meta.eql(before, after)) return error.FileChanged;
    var digest: cache.Key = undefined;
    h.final(&digest);
    return digest;
}

pub fn validate(io: Io, temp: Allocator, root: []const u8, observations: []Observation, check_content: bool) !bool {
    for (observations) |*o| {
        const path = try o.path.expand(temp, root);
        if (check_content and !o.path.local and wire.Path.isWithin(root, path)) return false;
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            if (err == error.FileNotFound and o.source == null) continue;
            return false;
        };
        const source = o.source orelse return false;
        const stamp = if (o.directory_listing) Stamp.full(st) else Stamp.observed(st);
        // Inodes are filesystem-local. A relocated local file must prove its content
        // even if its metadata happens to match the original checkout's.
        if ((check_content and o.path.local) or !std.meta.eql(stamp, source.stamp)) {
            if (!check_content) return false;
            const digest = fileDigest(io, path, stamp) catch return false;
            if (!std.mem.eql(u8, &digest, &(source.digest orelse return false))) return false;
            o.source.?.stamp = stamp;
        }
    }
    return true;
}

/// Whether an object's record still holds: `stale`, or `held`, or `refreshed` when it holds
/// with new stamps in `observations` (the record's own checkout, where a local file kept its
/// bytes under a new stamp), which the caller writes back.
pub const Check = enum { stale, held, refreshed };

/// Validate the same relative lookups, including negative probes, in the record's checkout
/// (`moved` false) or another. External inputs and directory listings use stamps. A local
/// file whose stamp changed, as a `touch`, a branch switched and back or a rebase rewrites
/// it, holds if its bytes match the recorded digest, and its stamp is refreshed; in another
/// checkout a local file always proves its bytes (inodes are filesystem-local), and one with
/// a fixed path or listed directory does not hold. A local search directory holds under a new
/// inode in either: its lookups are observations of their own. Preserve same-file
/// relationships (include deduplication and pragma once), which are all an inode decides.
pub fn validateObject(io: Io, a: Allocator, root: []const u8, observations: []Observation, moved: bool) !Check {
    var forward: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer forward.deinit(a);
    var backward: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer backward.deinit(a);
    var refreshed = false;
    for (observations) |*obs| {
        if (moved and obs.path.local and (obs.fixed_path or obs.directory_listing)) return .stale;
        const path = try obs.path.expand(a, root);
        if (moved and !obs.path.local and wire.Path.isWithin(root, path)) return .stale;
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            if (err == error.FileNotFound and obs.source == null) continue;
            return .stale;
        };
        const old = obs.source orelse return .stale;
        const stamp = if (obs.directory_listing) Stamp.full(st) else Stamp.observed(st);
        if (moved or !std.meta.eql(stamp, old.stamp)) {
            if (stamp.kind != old.stamp.kind) return .stale;
            if (!obs.path.local or obs.directory_listing) {
                if (!std.meta.eql(stamp, old.stamp)) return .stale;
            } else if (stamp.kind != .directory) {
                const want = old.digest orelse return .stale;
                const got = fileDigest(io, path, stamp) catch return .stale;
                if (!std.mem.eql(u8, &got, &want)) return .stale;
            }
        }
        const f = try forward.getOrPut(a, old.stamp.inode);
        if (f.found_existing and f.value_ptr.* != stamp.inode) return .stale;
        f.value_ptr.* = stamp.inode;
        const b = try backward.getOrPut(a, stamp.inode);
        if (b.found_existing and b.value_ptr.* != old.stamp.inode) return .stale;
        b.value_ptr.* = old.stamp.inode;
        if (!moved and !std.meta.eql(stamp, old.stamp)) {
            obs.source.?.stamp = stamp;
            refreshed = true;
        }
    }
    return if (refreshed) .refreshed else .held;
}

pub const Artifact = struct {
    name: []const u8,
    observations: []Observation,
    read: []const wire.Path = &.{},
    root: []const u8,

    pub fn load(a: Allocator, io: Io, dir: Io.Dir, record: []const u8, root: []const u8) ?Artifact {
        const bytes = dir.readFileAlloc(io, record, a, .limited(cache.max_payload)) catch return null;
        var decoder = wire.Decoder.init(a, bytes, root);
        const m = decoder.read(Artifact, 0) catch return null;
        if (decoder.rest.len != 0 or m.observations.len == 0 or m.observations.len > max_inputs or !validName(m.name)) return null;
        return m;
    }

    pub fn write(m: Artifact, a: Allocator, io: Io, dir: Io.Dir, record: []const u8, root: []const u8) !void {
        var encoder: wire.Encoder = .{ .a = a, .root = root };
        try encoder.write(Artifact, m, 0);
        var file = try dir.createFileAtomic(io, record, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, encoder.bytes.items);
        try file.replace(io);
    }

    fn validName(name: []const u8) bool {
        if (name.len != 32) return false;
        for (name) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
};

pub fn token(a: Allocator, io: Io) ![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(a, "{x}", .{&bytes});
}
