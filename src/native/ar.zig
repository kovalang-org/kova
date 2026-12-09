//! An archive's symbol index, for the static linker: GNU's (`/`, big-endian offsets, ELF
//! members), as the pinned Linux bundles are written, or BSD's (`__.SYMDEF`, little-endian,
//! Mach-O members), as `ranlib` and Zig's archiver write them for macOS. Members are read
//! lazily, by offset; filenames (including long filenames) are immaterial.
const std = @import("std");
const input = @import("static_input.zig");
const elf_object = @import("elf_object.zig");
const macho_object = @import("macho_object.zig");
const Allocator = std.mem.Allocator;
const Error = input.ReadError;

pub const Member = struct { name: []const u8, body: []const u8 };

/// The member whose 60-byte header is at `off`. A BSD name `#1/<length>` is the body's first
/// bytes, which aren't the member's.
fn member(file: []const u8, off: usize) Error!Member {
    if (off < 8 or off > file.len or file.len - off < 60) return error.InvalidObject;
    const h = file[off..][0..60];
    if (!std.mem.eql(u8, h[58..60], "`\n")) return error.InvalidObject;
    const n = std.fmt.parseInt(usize, std.mem.trimEnd(u8, h[48..58], " "), 10) catch return error.InvalidObject;
    if (n > file.len - off - 60) return error.InvalidObject;
    const body = file[off + 60 ..][0..n];
    const field = std.mem.trimEnd(u8, h[0..16], " ");
    const long = if (std.mem.cutPrefix(u8, field, "#1/")) |len| std.fmt.parseInt(usize, len, 10) catch return error.InvalidObject else return .{ .name = field, .body = body };
    if (long > n) return error.InvalidObject;
    return .{ .name = std.mem.sliceTo(body[0..long], 0), .body = body[long..] };
}

/// Each member of the archive `file` that is no symbol index or names table, by its name:
/// what the check of a program's C names reads of a static library member the link took.
pub const Members = struct {
    file: []const u8,
    at: usize = 8,
    /// GNU's long names (`//`), which a name `/<offset>` is in.
    names: []const u8 = &.{},
    /// The place of the member `next` returned last, counted from 1 with the symbol index
    /// and the names table, as Apple's linker names a member (`libx.a[2](x.o)`).
    position: usize = 0,

    pub fn init(file: []const u8) Error!Members {
        if (!std.mem.startsWith(u8, file, "!<arch>\n")) return error.UnsupportedObject;
        return .{ .file = file };
    }

    pub fn next(m: *Members) Error!?Member {
        while (m.at < m.file.len) {
            const found = try member(m.file, m.at);
            m.position += 1;
            // A member starts at an even offset.
            const end = @intFromPtr(found.body.ptr) - @intFromPtr(m.file.ptr) + found.body.len;
            m.at = end + end % 2;
            const name = found.name;
            if (std.mem.eql(u8, name, "//")) {
                m.names = found.body;
                continue;
            }
            if (std.mem.eql(u8, name, "/") or std.mem.eql(u8, name, "/SYM64/") or std.mem.startsWith(u8, name, "__.SYMDEF")) continue;
            const long = if (std.mem.cutPrefix(u8, name, "/")) |offset| long: {
                const at = std.fmt.parseInt(usize, offset, 10) catch return error.InvalidObject;
                if (at >= m.names.len) return error.InvalidObject;
                const stop = std.mem.indexOfScalarPos(u8, m.names, at, '\n') orelse m.names.len;
                break :long m.names[at..stop];
            } else name;
            // GNU's names end in `/`.
            return .{ .name = std.mem.cutSuffix(u8, long, "/") orelse long, .body = found.body };
        }
        return null;
    }
};

fn readElf(a: Allocator, file: []const u8, off: usize) Error!input.Object {
    return elf_object.read(a, (try member(file, off)).body);
}

fn readMachO(a: Allocator, file: []const u8, off: usize) Error!input.Object {
    return macho_object.read(a, (try member(file, off)).body);
}

pub fn open(a: Allocator, file: []const u8) Error!input.Archive {
    if (!std.mem.startsWith(u8, file, "!<arch>\n")) return error.UnsupportedObject;
    const table = try member(file, 8);
    const index = if (std.mem.eql(u8, table.name, "/"))
        try gnuIndex(a, table.body)
    else
        try bsdIndex(a, table);
    // The archive symbol table need not be in physical member order.
    std.mem.sort(input.Archive.Entry, index, {}, memberLessThan);
    return .{ .bytes = file, .index = index, .read = if (std.mem.eql(u8, table.name, "/")) readElf else readMachO };
}

fn gnuIndex(a: Allocator, table: []const u8) Error![]input.Archive.Entry {
    if (table.len < 4) return error.InvalidObject;
    const n = std.mem.readInt(u32, table[0..4], .big);
    if (n > (table.len - 4) / 4) return error.InvalidObject;
    const index = try a.alloc(input.Archive.Entry, n);
    var cursor = 4 + @as(usize, n) * 4;
    for (index, 0..) |*entry, i| {
        const end = std.mem.indexOfScalarPos(u8, table, cursor, 0) orelse return error.InvalidObject;
        const off = std.mem.readInt(u32, table[4 + i * 4 ..][0..4], .big);
        entry.* = .{ .member = off, .name = input.cName(table[cursor..end :0]) };
        cursor = end + 1;
    }
    return index;
}

/// The entries' byte count, the entries (name offset, member offset), the names' byte count
/// and the names, each a word: 32 bits, or 64 in `__.SYMDEF_64`. Names are Mach-O's, as
/// `_kova_alloc`.
fn bsdIndex(a: Allocator, table: Member) Error![]input.Archive.Entry {
    const wide = std.mem.eql(u8, table.name, "__.SYMDEF_64") or std.mem.eql(u8, table.name, "__.SYMDEF_64 SORTED");
    if (!wide and !std.mem.eql(u8, table.name, "__.SYMDEF") and !std.mem.eql(u8, table.name, "__.SYMDEF SORTED")) return error.UnsupportedObject;
    const Words = struct {
        bytes: []const u8,
        wide: bool,

        /// The next word as a byte count of what follows it, which it must not pass.
        fn count(t: *@This()) Error![]const u8 {
            const n = try t.word();
            if (n > t.bytes.len) return error.InvalidObject;
            defer t.bytes = t.bytes[n..];
            return t.bytes[0..n];
        }

        fn word(t: *@This()) Error!usize {
            const len: usize = if (t.wide) 8 else 4;
            if (t.bytes.len < len) return error.InvalidObject;
            defer t.bytes = t.bytes[len..];
            const n = if (t.wide) std.mem.readInt(u64, t.bytes[0..8], .little) else std.mem.readInt(u32, t.bytes[0..4], .little);
            return std.math.cast(usize, n) orelse error.InvalidObject;
        }
    };
    var words: Words = .{ .bytes = table.body, .wide = wide };
    var entries: Words = .{ .bytes = try words.count(), .wide = wide };
    const strings = try words.count();
    const index = try a.alloc(input.Archive.Entry, entries.bytes.len / (if (wide) @as(usize, 16) else 8));
    for (index) |*entry| {
        const at = try entries.word();
        const off = try entries.word();
        if (at >= strings.len) return error.InvalidObject;
        const end = std.mem.indexOfScalarPos(u8, strings, at, 0) orelse return error.InvalidObject;
        entry.* = .{ .member = off, .name = macho_object.name(strings[at..end :0]) };
    }
    if (entries.bytes.len != 0) return error.InvalidObject;
    return index;
}

fn memberLessThan(_: void, lhs: input.Archive.Entry, rhs: input.Archive.Entry) bool {
    return lhs.member < rhs.member;
}

test "GNU archive index uses big-endian offsets and restores physical member order" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const header = "/               " ++ "0           " ++ "0     " ++ "0     " ++ "0       " ++ "16        " ++ "`\n";
    const bytes = "!<arch>\n" ++ header ++ "\x00\x00\x00\x02\x00\x00\x56\x78\x00\x00\x12\x34x\x00y\x00";
    const archive = try open(arena.allocator(), bytes);
    try t.expectEqual(2, archive.index.len);
    try t.expectEqualStrings("x", archive.index[1].name.spelling);
    try t.expectEqual(0x1234, archive.index[0].member);
    try t.expectEqual(0x5678, archive.index[1].member);
    try t.expectError(error.InvalidObject, open(arena.allocator(), bytes[0 .. bytes.len - 1]));
}

test "BSD archive index: Zig's, `ar`'s and 64-bit words, C names without Mach-O's prefix" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const archive = struct {
        /// An archive whose first member, named `name` in its header, has `body`.
        fn of(gpa: Allocator, name: []const u8, body: []const u8) ![]const u8 {
            var header: [60]u8 = @splat(' ');
            @memcpy(header[0..name.len], name);
            _ = try std.fmt.bufPrint(header[48..58], "{d}", .{body.len});
            @memcpy(header[58..60], "`\n");
            return std.mem.concat(gpa, u8, &.{ "!<arch>\n", &header, body });
        }
    };
    // Two entries, the names `_kova_free` and `_kova_alloc`, as Zig's archiver writes them.
    const strings = "_kova_alloc\x00_kova_free\x00";
    const table = "\x10\x00\x00\x00" ++ "\x0c\x00\x00\x00\x68\x00\x00\x00" ++ "\x00\x00\x00\x00\x58\x00\x00\x00" ++ "\x17\x00\x00\x00" ++ strings;
    const body = "__.SYMDEF\x00\x00\x00" ++ table;
    const zig = try archive.of(a, "#1/12", body);
    for ([_][]const u8{ zig, try archive.of(a, "__.SYMDEF", table) }) |bytes| {
        const index = (try open(a, bytes)).index;
        try t.expectEqual(2, index.len);
        try t.expectEqualStrings("kova_alloc", index[0].name.spelling);
        try t.expectEqualStrings("C", index[0].name.scope);
        try t.expectEqual(0x58, index[0].member);
        try t.expectEqualStrings("kova_free", index[1].name.spelling);
    }
    var wide: [6 * 8 + strings.len]u8 = undefined;
    for ([_]u64{ 32, 0, 0x58, 0x0c, 0x68, strings.len }, 0..) |word, i| std.mem.writeInt(u64, wide[i * 8 ..][0..8], word, .little);
    @memcpy(wide[6 * 8 ..], strings);
    const index = (try open(a, try archive.of(a, "#1/20", try std.mem.concat(a, u8, &.{ "__.SYMDEF_64 SORTED\x00", &wide })))).index;
    try t.expectEqualStrings("kova_free", index[1].name.spelling);
    // Each cut short, and counts past the end, fail without reading past it.
    for (0..zig.len) |end| try t.expect(std.meta.isError(open(a, zig[0..end])));
    try t.expectError(error.InvalidObject, open(a, try archive.of(a, "#1/12", "__.SYMDEF\x00\x00\x00" ++ "\xff\xff\xff\xff" ++ table[4..])));
    try t.expectError(error.InvalidObject, open(a, try archive.of(a, "#1/99", body)));
    try t.expectError(error.UnsupportedObject, open(a, try archive.of(a, "#1/12", "object.o\x00\x00\x00\x00" ++ table)));
}

test "members by name: GNU's short and long names, BSD's, past the index and an odd member's padding" {
    const t = std.testing;
    const a = t.allocator;
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(a);
    try file.appendSlice(a, "!<arch>\n");
    const Entry = struct { name: []const u8, body: []const u8 };
    for ([_]Entry{
        .{ .name = "/", .body = "\x00\x00\x00\x00" },
        .{ .name = "//", .body = "a_long_member_name.o/\n" },
        .{ .name = "/0", .body = "odd" },
        .{ .name = "short.o/", .body = "body" },
        .{ .name = "#1/8", .body = "bsd.o\x00\x00\x00bsd" },
    }) |e| {
        var header: [60]u8 = @splat(' ');
        @memcpy(header[0..e.name.len], e.name);
        _ = try std.fmt.bufPrint(header[48..58], "{d}", .{e.body.len});
        @memcpy(header[58..60], "`\n");
        try file.appendSlice(a, &header);
        try file.appendSlice(a, e.body);
        if (e.body.len % 2 != 0) try file.append(a, '\n');
    }
    var members: Members = try .init(file.items);
    for ([_]struct { name: []const u8, body: []const u8, position: usize }{
        .{ .name = "a_long_member_name.o", .body = "odd", .position = 3 },
        .{ .name = "short.o", .body = "body", .position = 4 },
        .{ .name = "bsd.o", .body = "bsd", .position = 5 },
    }) |want| {
        const got = (try members.next()).?;
        try t.expectEqual(want.position, members.position);
        try t.expectEqualStrings(want.name, got.name);
        try t.expectEqualStrings(want.body, got.body);
    }
    try t.expectEqual(null, try members.next());
    try t.expectError(error.UnsupportedObject, Members.init("!<thin>\n"));
}
