//! Readable ELF display names, independent of native binding keys.
const std = @import("std");
const image = @import("image.zig");
const Writer = std.Io.Writer;

pub fn write(w: *Writer, name: image.Name) Writer.Error!void {
    const scope = name.scope;
    if (std.mem.eql(u8, scope, "C")) return w.writeAll(name.spelling);
    if (std.mem.eql(u8, scope, "kova")) {
        if (Declaration.parse(name.spelling)) |d| return d.writeName(w, name.hash);
    }
    const specialization = std.mem.eql(u8, scope, "kova specialization");
    const closure = std.mem.eql(u8, scope, "kova closure");
    const iterator = std.mem.eql(u8, scope, "kova iterator private v1");
    if (specialization or closure or iterator) {
        var key: Key = .{ .rest = name.spelling };
        const parent = if (specialization) key.part() else lexicalParent(&key);
        if (parent) |p| if (Declaration.parse(p)) |d| {
            try d.writeName(w, digest(p));
            return w.print("${s}.{x}", .{ if (specialization) "spec" else if (closure) "closure" else "loop", name.hash });
        };
        return w.print("{s}.{x}", .{ if (specialization) "kova.spec" else if (closure) "kova.closure" else "kova.loop", name.hash });
    }
    try word(w, scope);
    try w.writeByte('.');
    try word(w, name.spelling);
}

/// The digest of a spelling, as its name carries it (`image.Name.hash`).
fn digest(bytes: []const u8) u64 {
    return image.Name.hashOf(bytes);
}

fn word(w: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |c| try w.writeByte(if (c == ' ') '_' else c);
}

// Only decode the declaration prefix from checker/body_identity.zig. Type
// arguments and callback keys stay opaque; their digest distinguishes copies.
const Key = struct {
    rest: []const u8,

    fn tag(k: *Key) ?u8 {
        if (k.rest.len == 0) return null;
        const c = k.rest[0];
        k.rest = k.rest[1..];
        return c;
    }

    fn count(k: *Key) ?usize {
        const colon = std.mem.indexOfScalar(u8, k.rest, ':') orelse return null;
        const n = std.fmt.parseInt(usize, k.rest[0..colon], 10) catch return null;
        k.rest = k.rest[colon + 1 ..];
        return n;
    }

    fn part(k: *Key) ?[]const u8 {
        const n = k.count() orelse return null;
        if (n > k.rest.len) return null;
        const text = k.rest[0..n];
        k.rest = k.rest[n..];
        return text;
    }
};

fn lexicalParent(k: *Key) ?[]const u8 {
    while (k.tag()) |c| switch (c) {
        'C', 'L' => _ = k.count() orelse return null,
        'D' => return k.part(),
        else => return null,
    };
    return null;
}

fn namespace(k: *Key) ?[]const u8 {
    const pkg = switch (k.tag() orelse return null) {
        'S' => "std",
        'A' => "app",
        'P' => k.part() orelse return null,
        else => return null,
    };
    const module = k.part() orelse return null;
    // In a package or std the checked module is already fully qualified.
    return if (module.len == 0) pkg else module;
}

const Declaration = struct {
    module: []const u8,
    owner: []const u8,
    function: []const u8,
    kind: u8,
    instance: bool,

    fn parse(bytes: []const u8) ?Declaration {
        var k: Key = .{ .rest = bytes };
        const instance = k.rest.len != 0 and k.rest[0] == 'I';
        if (instance) {
            _ = k.tag();
            k.rest = k.part() orelse return null;
        }
        const kind = k.tag() orelse return null;
        if (std.mem.indexOfScalar(u8, "FWGVYRX", kind) == null) return null;
        const module = namespace(&k) orelse return null;
        // A test (`X`) has no owner; its name is any text.
        const owner = if (kind == 'X') "" else switch (k.tag() orelse return null) {
            'N' => "",
            'M' => blk: {
                _ = namespace(&k) orelse return null;
                break :blk k.part() orelse return null;
            },
            'B' => switch (k.tag() orelse return null) {
                '?' => "optional",
                'B' => k.part() orelse return null,
                else => return null,
            },
            else => return null,
        };
        const function = k.part() orelse return null;
        if (k.rest.len != 0) return null;
        return .{ .module = module, .owner = owner, .function = function, .kind = kind, .instance = instance };
    }

    /// `key_digest`: the digest of the whole key, which tells instances apart.
    fn writeName(d: Declaration, w: *Writer, key_digest: u64) Writer.Error!void {
        try w.print("{s}::", .{d.module});
        if (d.owner.len != 0) try w.print("{s}.", .{d.owner});
        if (d.kind == 'X') {
            try w.writeAll("test.");
            try word(w, d.function);
        } else try w.writeAll(d.function);
        switch (d.kind) {
            'W' => try w.writeAll("$mut"),
            'G' => try w.writeAll("$written"),
            'V' => try w.writeAll("$dispatch"),
            else => {},
        }
        if (d.instance) try w.print("${x}", .{key_digest});
    }
};

test "symbol names keep the readable declaration and distinguish instances" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const plain = "FS9:std::sortMS9:std::sort4:List4:sort";
    try write(&out.writer, .init("kova", plain));
    try std.testing.expectEqualStrings("std::sort::List.sort", out.written());
    out.clearRetainingCapacity();
    try write(&out.writer, .init("kova", "FP3:pkg8:pkg::modN4:func"));
    try std.testing.expectEqualStrings("pkg::mod::func", out.written());
    out.clearRetainingCapacity();
    try write(&out.writer, .init("kova", "XP5:probe5:probe10:a bad read"));
    try std.testing.expectEqualStrings("probe::test.a_bad_read", out.written());
    out.clearRetainingCapacity();
    const one = std.fmt.comptimePrint("I{d}:{s}1:B2:u8", .{ plain.len, plain });
    try write(&out.writer, .init("kova", one));
    const len = out.written().len;
    try out.writer.writeByte(0);
    try write(&out.writer, .init("kova", std.fmt.comptimePrint("I{d}:{s}1:B3:u16", .{ plain.len, plain })));
    const first = out.written()[0..len];
    const second = out.written()[len + 1 ..];
    try std.testing.expect(std.mem.startsWith(u8, first, "std::sort::List.sort$"));
    try std.testing.expect(std.mem.startsWith(u8, second, "std::sort::List.sort$"));
    try std.testing.expect(!std.mem.eql(u8, first, second));
}
