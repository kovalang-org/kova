//! Framing for inputs that carry checker rows. The object and row codec is shared with std.
const std = @import("std");
const wire = @import("../checker/std_prefix_wire.zig");
const Io = std.Io;
const A = std.mem.Allocator;
pub const Sink = @import("../seam_wire.zig").Sink;
pub const failed = @import("../seam_wire.zig").failed;
const Bindings = wire.Bindings;

/// One fixture file: its magic and its row sections in storage order, given as
/// the fields of `Rows`, each named for its section and typed as its row. The
/// writer and the reader follow it section by section; the schema printer
/// (`fixture_schema.zig`) reads it.
pub fn Format(comptime magic_bytes: *const [4]u8, comptime RowTypes: type) type {
    return struct {
        pub const magic = magic_bytes;
        pub const Rows = RowTypes;
        pub const layout: Layout = .{ .magic = magic_bytes, .keys = &keys };
        const keys = blk: {
            const types = @typeInfo(RowTypes).@"struct".field_types;
            var out: [types.len]u64 = undefined;
            for (types, &out) |T, *key| key.* = wire.typeKey(T);
            break :blk out;
        };
    };
}

pub const Layout = struct {
    magic: *const [4]u8,
    keys: []const u64,

    fn next(l: Layout, comptime T: type, i: usize) !void {
        if (i >= l.keys.len or l.keys[i] != wire.typeKey(T)) return error.SectionOrder;
    }
};

pub const Encoder = struct {
    rows: wire.Encoder,
    layout: Layout,
    sections: std.ArrayList([]const u8) = .empty,

    pub fn init(a: A, bindings: Bindings, layout: Layout) Encoder {
        return .{ .rows = .{ .a = a, .bindings = bindings, .pending = .empty }, .layout = layout };
    }

    pub fn add(e: *Encoder, comptime T: type, values: []const T) !void {
        try e.layout.next(T, e.sections.items.len);
        try e.sections.append(e.rows.a, try e.rows.rows(T, values));
    }

    pub fn save(e: *Encoder, sink: Sink, name: []const u8) !void {
        if (e.sections.items.len != e.layout.keys.len) return error.SectionOrder;
        const path = try std.fs.path.join(e.rows.a, &.{ sink.dir, name });
        var file = try Io.Dir.cwd().createFileAtomic(sink.io, path, .{});
        defer file.deinit(sink.io);
        var buf: [16384]u8 = undefined;
        var stream = file.file.writerStreaming(sink.io, &buf);
        const w = &stream.interface;
        const offsets = try e.rows.drain();
        try w.writeAll(e.layout.magic);
        try w.writeInt(u32, @intCast(offsets.len * 4), .little);
        for (offsets) |offset| try w.writeInt(u32, offset, .little);
        try w.writeInt(u32, @intCast(e.rows.objects.items.len), .little);
        try w.writeAll(e.rows.objects.items);
        for (e.sections.items) |section| {
            try w.writeInt(u32, @intCast(section.len), .little);
            try w.writeAll(section);
        }
        try w.flush();
        try file.link(sink.io);
    }
};

pub const Decoder = struct {
    rows: wire.Decoder,
    rest: []const u8,
    layout: Layout,
    section: usize = 0,

    pub fn open(a: A, bytes: []const u8, layout: Layout) !Decoder {
        if (!std.mem.startsWith(u8, bytes, layout.magic)) return error.BadFixture;
        var rest = bytes[layout.magic.len..];
        const directory = try blob(&rest);
        if (directory.len % 4 != 0) return error.BadFixture;
        const objects = try blob(&rest);
        const offsets = try a.alloc(u32, directory.len / 4);
        var next: usize = 0;
        for (offsets, 0..) |*offset, i| {
            offset.* = std.mem.readInt(u32, directory[i * 4 ..][0..4], .little);
            if (offset.* != next or objects.len - next < 12) return error.BadFixture;
            const n = std.mem.readInt(u32, objects[next..][0..4], .little);
            if (n > objects.len - next - 12) return error.BadFixture;
            next += 12 + @as(usize, n);
        }
        if (next != objects.len) return error.BadFixture;
        return .{ .rows = .{ .a = a, .objects = objects, .bindings = .{ .files = &.{} }, .offsets = offsets }, .rest = rest, .layout = layout };
    }

    pub fn read(d: *Decoder, comptime T: type) ![]T {
        try d.layout.next(T, d.section);
        d.section += 1;
        const rows = try wire.Rows.open(try blob(&d.rest));
        const out = try d.rows.allocate(T, rows.len);
        for (out, 0..) |*r, i| r.* = try rows.row(&d.rows, T, i);
        return out;
    }

    pub fn one(d: *Decoder, comptime T: type) !T {
        try d.layout.next(T, d.section);
        d.section += 1;
        const rows = try wire.Rows.open(try blob(&d.rest));
        if (rows.len != 1) return error.BadFixture;
        return rows.row(&d.rows, T, 0);
    }

    pub fn end(d: Decoder) !void {
        if (d.rest.len != 0 or d.section != d.layout.keys.len) return error.BadFixture;
    }
};

fn blob(rest: *[]const u8) ![]const u8 {
    if (rest.len < 4) return error.BadFixture;
    const n = std.mem.readInt(u32, rest.*[0..4], .little);
    if (n > rest.len - 4) return error.BadFixture;
    const bytes = rest.*[4..][0..n];
    rest.* = rest.*[4 + @as(usize, n) ..];
    return bytes;
}
