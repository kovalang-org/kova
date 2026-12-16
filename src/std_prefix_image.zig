//! The read-only container for the host's closed std declarations. Section
//! references are file offsets, checked without reading any row payload.
const std = @import("std");
const Io = std.Io;
const artifact = @import("std_artifact.zig");
const files = @import("host/files.zig");
const HeaderHashes = artifact.HeaderHashes;
const store = @import("store.zig");
const Target = @import("target.zig").Target;

/// What the rows depend on besides the compiler: the target, and with
/// `--std` or `--internals` the library's text and the modules that name
/// their own lines. The shipped image is the host's, with neither.
pub const Variant = struct {
    target: Target,
    /// Null for the text the compiler carries, which its identity covers.
    texts: ?[]const []const u8 = null,
    internals: []const []const u8 = &.{},

    fn add(v: Variant, key: anytype) void {
        key.add(v.target.name());
        key.add(if (v.texts == null) "carried" else "replaced");
        if (v.texts) |texts| for (texts) |text| key.add(text);
        for (v.internals) |m| key.add(m);
    }
};

fn stamp(v: Variant) store.Key {
    var key = artifact.stamp("std declarations", "6");
    // prepareStd produces the same complete lowering inputs for both tiers.
    key.add("fast,require_std,emit,export_facts");
    v.add(&key);
    return key.finish();
}

pub const Section = enum {
    scopes,
    link,
    indexes,
    import_members,
    by_name,
    type_by_name,
    constants_index,
    first_paired,
    attached,
    value_fns,
    operators,
    context_methods,
    made,
    candidate_top,
    candidate_attached,
    types,
    signatures,
    constants,
    layouts,
    stubs,
    objects,
    templates,
};
pub const Sections = std.EnumArray(Section, []const u8);
const count = std.enums.values(Section).len;
const payload = artifact.header + count * 4;

// Store just the exclusive ends. Each section starts where the last ended,
// so references cannot overlap, leave gaps or point back into the directory.
pub fn encode(a: std.mem.Allocator, v: Variant, headers: *const HeaderHashes, sections: Sections) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try artifact.writeHeader(w, stamp(v), count, headers);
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

fn read(bytes: []const u8, v: Variant, headers: *const HeaderHashes) ?Sections {
    const n = artifact.directoryCount(bytes, stamp(v)) orelse return null;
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

    /// The image installed beside the compiler, for the host.
    pub fn open(a: std.mem.Allocator, io: Io) ?Installed {
        const dir = std.process.executableDirPathAlloc(io, a) catch return null;
        return openPath(io, std.fs.path.join(a, &.{ dir, "kova-runtime", "std-prefix.image" }) catch return null, .{ .target = @import("host/target.zig").target });
    }

    /// Check the outer directory first. The scope records identify the C
    /// inputs to bind and check with matchesHeaders before reading any row.
    pub fn openPath(io: Io, path: []const u8, v: Variant) ?Installed {
        const input = artifact.openPath(io, path) catch return null;
        defer input.file.close(io);
        const mm = files.mapReadOnly(input.file, input.size) orelse return null;
        const none: HeaderHashes = @splat(null);
        const sections = read(mm, v, &none) orelse {
            files.unmap(mm);
            return null;
        };
        return .{ .mapping = mm, .sections = sections };
    }

    pub fn matchesHeaders(image: Installed, headers: *const HeaderHashes) bool {
        return artifact.matchesHeaders(image.mapping, headers);
    }
};

/// A variant's image in the machine cache, named by its stamp: compilers side
/// by side never replace each other's file. A replaced library's name leaves
/// out its text, so each edit to a `--std` replaces the previous edit's file
/// rather than adding one; the full stamp inside still tells them apart.
pub const Cached = struct {
    dir: []const u8,
    name: []const u8,
    path: []const u8,

    /// Null without a cache directory, or one that can't be made: the
    /// library is then produced in memory, as with the cache off.
    pub fn of(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, v: Variant) !?Cached {
        const made = @import("store.zig").cacheDir(a, io, env, "std-prefix") catch |err| return if (err == error.OutOfMemory) err else null;
        const dir = made orelse return null;
        const slot: Variant = .{ .target = v.target, .texts = if (v.texts == null) null else &.{}, .internals = v.internals };
        const name = try std.fmt.allocPrint(a, "{s}-{x}.image", .{ v.target.name(), stamp(slot)[0..12] });
        return .{ .dir = dir, .name = name, .path = try std.fs.path.join(a, &.{ dir, name }) };
    }

    /// Mark the file used, at most once a day, as `sweep` reads it.
    pub fn touch(c: Cached, io: Io) void {
        const stat = Io.Dir.cwd().statFile(io, c.path, .{}) catch return;
        if (now(io) - stat.mtime.nanoseconds > day_ns) Io.Dir.cwd().setTimestampsNow(io, c.path, .{}) catch {};
    }

    /// After publishing: delete the images no build used for a week. A
    /// build that has one mapped keeps reading it after it is deleted.
    pub fn sweep(c: Cached, io: Io) void {
        const dir = Io.Dir.cwd().openDir(io, c.dir, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".image") or std.mem.eql(u8, e.name, c.name)) continue;
            const stat = dir.statFile(io, e.name, .{}) catch continue;
            if (now(io) - stat.mtime.nanoseconds > 7 * day_ns) dir.deleteFile(io, e.name) catch {};
        }
    }

    const day_ns = std.time.ns_per_day;

    fn now(io: Io) i96 {
        return Io.Timestamp.now(io, .real).nanoseconds;
    }
};

test {
    _ = @import("checker/std_prefix_rows.zig");
}

test "std declarations: row order, shared objects, damaged references and unread rows" {
    const wire = @import("checker/std_prefix_wire.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Node = struct { child: ?*const @This(), label: []const u8, size: u23 };
    const one: Node = .{ .child = null, .label = "leaf", .size = 3 };
    const two: Node = .{ .child = &one, .label = "branch", .size = 100 };
    var writer: wire.Encoder = .{ .a = a, .bindings = .{ .files = &.{} } };
    const bytes = try a.dupe(u8, try writer.rows(*const Node, &.{ &one, &two, &two }));
    const rows = try wire.Rows.open(bytes);
    var d: wire.Decoder = .{ .a = a, .bindings = writer.bindings, .objects = writer.objects.items };
    bytes[bytes.len - 1] ^= 1;
    const branch = try rows.row(&d, *const Node, 1);
    const leaf = try rows.row(&d, *const Node, 0);
    try std.testing.expect(branch.child.? == leaf);
    try std.testing.expectEqualStrings("leaf", leaf.label);
    try std.testing.expectEqual(100, branch.size);
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 2));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 3));
    var truncated: wire.Decoder = .{ .a = a, .bindings = d.bindings, .objects = d.objects[0 .. d.objects.len - 1] };
    try std.testing.expectError(error.BadImage, rows.row(&truncated, *const Node, 1));
    artifact.put(bytes, 4, std.math.maxInt(u32));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 0));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 1));
}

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
    const host: Variant = .{ .target = .x86_64_linux };
    const bytes = try a.dupe(u8, try encode(a, host, &headers, sections));
    const loaded = read(bytes, host, &headers).?;
    // Another target, library text or internals is another image.
    try std.testing.expect(read(bytes, .{ .target = .arm64_linux }, &headers) == null);
    try std.testing.expect(read(bytes, .{ .target = .x86_64_linux, .texts = &.{""} }, &headers) == null);
    try std.testing.expect(read(bytes, .{ .target = .x86_64_linux, .internals = &.{"std::io"} }, &headers) == null);
    for (sections.values, loaded.values) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(loaded.get(.types).ptr == bytes[payload..].ptr);
    // A changed declaration matters only when this build reads that header.
    headers[0] = @splat(2);
    try std.testing.expect(read(bytes, host, &headers) == null);
    try std.testing.expect(read(bytes, host, &none) != null);
    for (0..bytes.len) |len| try std.testing.expect(read(bytes[0..len], host, &none) == null);
    bytes[0] ^= 1;
    try std.testing.expect(read(bytes, host, &none) == null);
    bytes[0] ^= 1;
    artifact.put(bytes, 36, count + 1);
    try std.testing.expect(read(bytes, host, &none) == null);
    artifact.put(bytes, 36, count);
    for ([_]usize{ payload - 1, payload + 1, std.math.maxInt(u32) }) |bad| {
        artifact.put(bytes, artifact.header, bad);
        try std.testing.expect(read(bytes, host, &none) == null);
    }
    artifact.put(bytes, artifact.header, payload);
    artifact.put(bytes, payload - 4, bytes.len - 1);
    try std.testing.expect(read(bytes, host, &none) == null);
}
