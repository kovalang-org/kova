//! The read-only container for the host's closed std declarations. Section
//! references are file offsets, checked without reading any row payload.
const std = @import("std");
const Io = std.Io;
const artifact = @import("std_artifact.zig");
const files = @import("host/files.zig");
const HeaderHashes = artifact.HeaderHashes;
const enabled = @import("cache_options").std_prefix_image;

fn stamp() @import("store.zig").Key {
    var key = artifact.stamp("std declarations", "1", enabled);
    // prepareStd produces the same complete lowering inputs for both tiers.
    key.add("fast,require_std,emit,export_facts");
    return key.finish();
}

pub const Section = enum {
    scopes,
    indexes,
    types,
    signatures,
    constants,
    layouts,
    stubs,
    c_tables,
    templates,
};
pub const Sections = std.EnumArray(Section, []const u8);
const count = std.enums.values(Section).len;
const payload = artifact.header + count * 4;

// Store just the exclusive ends. Each section starts where the last ended,
// so references cannot overlap, leave gaps or point back into the directory.
pub fn encode(a: std.mem.Allocator, headers: *const HeaderHashes, sections: Sections) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try artifact.writeHeader(w, stamp(), count, headers);
    var end: usize = payload;
    for (sections.values) |bytes| {
        if (bytes.len > std.math.maxInt(u32) - end) return error.FileTooBig;
        end += bytes.len;
        try w.writeInt(u32, @intCast(end), .little);
    }
    for (sections.values) |bytes| try w.writeAll(bytes);
    try artifact.finish(w);
    return out.written();
}

fn read(bytes: []const u8, headers: *const HeaderHashes) ?Sections {
    const n = artifact.directoryCount(bytes, stamp()) orelse return null;
    if (n != count or bytes.len < payload or !artifact.matchesHeaders(bytes, headers)) return null;
    var sections: Sections = undefined;
    var start: usize = payload;
    for (&sections.values, 0..) |*section, i| {
        const end = artifact.word(bytes, artifact.header + i * 4);
        if (end < start or end > bytes.len) return null;
        section.* = bytes[start..end];
        start = end;
    }
    if (start != bytes.len) return null;
    return sections;
}

pub const Installed = struct {
    mapping: files.Mapping,
    sections: Sections,

    pub fn open(a: std.mem.Allocator, io: Io, headers: *const HeaderHashes) ?Installed {
        if (!enabled) return null;
        const dir = std.process.executableDirPathAlloc(io, a) catch return null;
        const input = artifact.open(a, io, dir, "std-prefix.image") catch return null;
        defer input.file.close(io);
        const mm = files.mapReadOnly(input.file, input.size) orelse return null;
        const sections = read(mm, headers) orelse {
            files.unmap(mm);
            return null;
        };
        return .{ .mapping = mm, .sections = sections };
    }

    pub fn close(image: Installed) void {
        files.unmap(image.mapping);
    }
};

test "std declarations: mapped sections, stamp, size, header dependencies and directory bounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sections: Sections = .initFill("");
    sections.set(.types, "abc");
    sections.set(.templates, "body");
    const none: HeaderHashes = @splat(null);
    var headers = none;
    headers[0] = @splat(1);
    const bytes = try a.dupe(u8, try encode(a, &headers, sections));
    const loaded = read(bytes, &headers).?;
    for (sections.values, loaded.values) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(loaded.get(.types).ptr == bytes[payload..].ptr);
    // A changed declaration matters only when this build reads that header.
    headers[0] = @splat(2);
    try std.testing.expect(read(bytes, &headers) == null);
    try std.testing.expect(read(bytes, &none) != null);
    for (0..bytes.len) |len| try std.testing.expect(read(bytes[0..len], &none) == null);
    bytes[0] ^= 1;
    try std.testing.expect(read(bytes, &none) == null);
    bytes[0] ^= 1;
    artifact.put(bytes, 36, count + 1);
    try std.testing.expect(read(bytes, &none) == null);
    artifact.put(bytes, 36, count);
    for ([_]usize{ payload - 1, payload + 1, std.math.maxInt(u32) }) |bad| {
        artifact.put(bytes, artifact.header, bad);
        try std.testing.expect(read(bytes, &none) == null);
    }
    artifact.put(bytes, artifact.header, payload);
    artifact.put(bytes, payload - 4, bytes.len - 1);
    try std.testing.expect(read(bytes, &none) == null);
}
