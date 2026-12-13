//! Common header, lookup and publication of installed std packs and declarations.
const std = @import("std");
const Io = std.Io;
const store = @import("store.zig");
const std_c = @import("std_c.zig");
const fp = @import("checker/fingerprints.zig");
const options = @import("cache_options");

pub fn stamp(domain: []const u8, schema: []const u8, enabled: bool) store.KeyBuilder {
    // The compiler identity includes all embedded sources. A plain install
    // over an opted-in one must ignore the leftover files.
    var key = store.KeyBuilder.init(options.compiler, domain, schema);
    key.add(&.{@intFromBool(enabled)});
    key.add(@import("host/target.zig").target.name());
    return key;
}

pub fn word(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

pub fn put(bytes: []u8, at: usize, n: usize) void {
    std.mem.writeInt(u32, bytes[at..][0..4], @intCast(n), .little);
}

// Stamp, file size, directory count, one fingerprint per std C module.
pub const header = 40 + std_c.modules.len * @sizeOf(fp.Fp);

pub const HeaderHashes = [std_c.modules.len]?fp.Fp;

pub fn matchesHeaders(bytes: []const u8, hashes: *const HeaderHashes) bool {
    for (hashes.*, 0..) |entry, i| if (entry) |digest| {
        const offset = 40 + i * digest.len;
        if (!std.mem.eql(u8, &digest, bytes[offset..][0..digest.len])) return false;
    };
    return true;
}

pub fn writeHeader(w: *Io.Writer, key: store.Key, count: usize, hashes: *const HeaderHashes) !void {
    try w.writeAll(&key);
    try @import("native/wire.zig").putCountPair(w, 0, count);
    for (hashes.*) |entry| try w.writeAll(&(entry orelse @as(fp.Fp, @splat(0))));
}

pub fn finish(w: *Io.Writer) !void {
    if (w.end > std.math.maxInt(u32)) return error.FileTooBig;
    put(w.buffered(), 32, w.end);
}

pub fn directoryCount(bytes: []const u8, key: store.Key) ?u32 {
    if (bytes.len < header or !std.mem.eql(u8, bytes[0..32], &key) or word(bytes, 32) != bytes.len) return null;
    return word(bytes, 36);
}

const Input = struct { file: Io.File, size: usize };

pub fn open(a: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) !Input {
    const path = try std.fs.path.join(a, &.{ dir, "kova-runtime", name });
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    errdefer file.close(io);
    const size = try file.length(io);
    if (size < header or size > std.math.maxInt(u32)) return error.InvalidSize;
    return .{ .file = file, .size = size };
}

pub fn install(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}
