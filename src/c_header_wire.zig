//! Private binary encoding of the C cache schema. Integers are little endian; slices
//! carry a count, and unions a checked tag. No Zig padding, machine pointers or hash-map
//! internals are written. Location paths under the package root are stored relative to it.
const std = @import("std");
const h = @import("c_header.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const max_depth = 128;
const Error = Allocator.Error || error{BadEntry};

pub const Path = struct {
    local: bool,
    name: []const u8,

    pub fn isWithin(root: []const u8, path: []const u8) bool {
        return std.mem.eql(u8, root, path) or suffix(root, path) != null;
    }

    fn suffix(root: []const u8, path: []const u8) ?[]const u8 {
        const tail = std.mem.cutPrefix(u8, path, root) orelse return null;
        if (std.mem.endsWith(u8, root, "/")) return tail;
        return std.mem.cutPrefix(u8, tail, "/");
    }

    pub fn from(root: []const u8, path: []const u8) Path {
        if (suffix(root, path)) |name| return .{ .local = true, .name = name };
        return .{ .local = false, .name = path };
    }

    pub fn expand(p: Path, a: Allocator, root: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, p.name, 0) != null) return error.BadEntry;
        if (!p.local) return p.name;
        const sep = if (std.mem.endsWith(u8, root, "/")) "" else "/";
        return std.mem.concat(a, u8, &.{ root, sep, p.name });
    }
};

pub const Encoder = struct {
    a: Allocator,
    root: []const u8,
    bytes: std.ArrayList(u8) = .empty,

    fn add(e: *Encoder, bytes: []const u8) Error!void {
        if (bytes.len > store.max_payload - e.bytes.items.len) return error.BadEntry;
        try e.bytes.appendSlice(e.a, bytes);
    }

    pub fn write(e: *Encoder, comptime T: type, value: T, depth: usize) Error!void {
        if (depth == max_depth) return error.BadEntry;
        const d = depth + 1;
        if (T == h.Where) {
            try e.write(Path, .from(e.root, value.file), d);
            try e.write(u32, value.line, d);
            try e.write(u32, value.col, d);
            try e.write([]const u8, value.text, d);
            return;
        }
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try e.add(&.{@intFromBool(value)}),
            .int => {
                // Round up types such as i96 exactly to their byte width.
                var buf: [@bitSizeOf(T) / 8]u8 = undefined;
                std.mem.writeInt(T, &buf, value, .little);
                try e.add(&buf);
            },
            .float => try e.write(u64, @bitCast(value), d),
            .@"enum" => try e.write(u8, @intCast(@backingInt(value)), d),
            .@"union" => |info| {
                const Tag = info.tag_type.?;
                try e.write(Tag, value, d);
                switch (value) {
                    inline else => |part| try e.write(@TypeOf(part), part, d),
                }
            },
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, F| {
                try e.write(F, @field(value, name), d);
            },
            .optional => |info| {
                try e.write(bool, value != null, d);
                if (value) |v| try e.write(info.child, v, d);
            },
            .array => |info| {
                if (info.child != u8) @compileError("unexpected fixed array");
                try e.add(&value);
            },
            .pointer => |info| switch (info.size) {
                .one => try e.write(info.child, value.*, d),
                .slice => {
                    try e.write(u32, std.math.cast(u32, value.len) orelse return error.BadEntry, d);
                    if (info.child == u8) try e.add(value) else for (value) |part| try e.write(info.child, part, d);
                },
                else => @compileError("unexpected pointer"),
            },
            else => @compileError("unsupported C cache field " ++ @typeName(T)),
        }
    }
};

pub const Decoder = struct {
    a: Allocator,
    root: []const u8,
    rest: []const u8,
    /// Bound allocation even on a structurally invalid payload with a valid envelope.
    budget: usize = 32 * 1024 * 1024,

    pub fn init(a: Allocator, bytes: []const u8, root: []const u8) Decoder {
        return .{ .a = a, .root = root, .rest = bytes };
    }

    fn take(d: *Decoder, n: usize) Error![]const u8 {
        if (n > d.rest.len) return error.BadEntry;
        const out = d.rest[0..n];
        d.rest = d.rest[n..];
        return out;
    }

    fn spend(d: *Decoder, n: usize, size: usize) Error!void {
        if (n > d.budget / @max(size, 1)) return error.BadEntry;
        d.budget -= n * size;
    }

    fn path(d: *Decoder, p: Path) Error![]const u8 {
        if (p.local) try d.spend(1, d.root.len + 1 + p.name.len);
        return p.expand(d.a, d.root);
    }

    pub fn read(d: *Decoder, comptime T: type, depth: usize) Error!T {
        if (depth == max_depth) return error.BadEntry;
        const next = depth + 1;
        if (T == h.Where) return .{
            .file = try d.path(try d.read(Path, next)),
            .line = try d.read(u32, next),
            .col = try d.read(u32, next),
            .text = try d.read([]const u8, next),
        };
        return switch (@typeInfo(T)) {
            .void => {},
            .bool => switch ((try d.take(1))[0]) {
                0 => false,
                1 => true,
                else => error.BadEntry,
            },
            .int => std.mem.readInt(T, (try d.take(@bitSizeOf(T) / 8))[0 .. @bitSizeOf(T) / 8], .little),
            .float => @bitCast(try d.read(u64, next)),
            .@"enum" => tag: {
                const n = try d.read(u8, next);
                const info = @typeInfo(T).@"enum";
                inline for (info.field_names, info.field_values) |name, value| {
                    if (n == value) break :tag @field(T, name);
                }
                return error.BadEntry;
            },
            .@"union" => |info| union_value: {
                const Tag = info.tag_type.?;
                switch (try d.read(Tag, next)) {
                    inline else => |tag| break :union_value @unionInit(T, @tagName(tag), try d.read(@FieldType(T, @tagName(tag)), next)),
                }
            },
            .@"struct" => |info| structure: {
                var value: T = undefined;
                inline for (info.field_names, info.field_types) |name, F| @field(value, name) = try d.read(F, next);
                break :structure value;
            },
            .optional => |info| if (try d.read(bool, next)) try d.read(info.child, next) else null,
            .array => |info| (try d.take(info.len))[0..info.len].*,
            .pointer => |info| switch (info.size) {
                .one => item: {
                    try d.spend(1, @sizeOf(info.child));
                    const ptr = try d.a.create(info.child);
                    ptr.* = try d.read(info.child, next);
                    break :item ptr;
                },
                .slice => list: {
                    const n = try d.read(u32, next);
                    if (n > d.rest.len) return error.BadEntry;
                    if (info.child == u8) break :list try d.take(n);
                    try d.spend(n, @sizeOf(info.child));
                    const items = try d.a.alloc(info.child, n);
                    for (items) |*v| v.* = try d.read(info.child, next);
                    break :list items;
                },
                else => @compileError("unexpected pointer"),
            },
            else => @compileError("unsupported C cache field " ++ @typeName(T)),
        };
    }
};

const maps = .{ "functions", "typedefs", "records", "enums", "constants", "macros", "globals" };
// When adding a field to Table, choose how it is represented (especially locations).
comptime {
    if (@typeInfo(h.Table).@"struct".field_names.len != maps.len + 4) @compileError("update C cache table encoding");
}

pub fn writeTable(a: Allocator, root: []const u8, table: *const h.Table) ![]const u8 {
    std.debug.assert(table.errors.len == 0);
    var e: Encoder = .{ .a = a, .root = root };
    inline for (maps) |field| {
        const map = &@field(table, field);
        try e.write([]const []const u8, map.keys(), 0);
        for (map.values()) |value| try e.write(@TypeOf(value), value, 0);
    }
    try e.write([]const []const u8, table.symbols, 0);
    try e.write(u32, @intCast(table.files.len), 0);
    for (table.files) |file| try e.write(Path, .from(root, file), 0);
    return e.bytes.items;
}

// The slices in the decoded table borrow the encoded strings, not the lookup's scratch. The
// target isn't encoded: it is in the table's key, and the reader gives it.
pub fn readTable(a: Allocator, root: []const u8, data: []const u8, target: @import("target.zig").Target) !h.Table {
    var d = Decoder.init(a, try a.dupe(u8, data), root);
    var t: h.Table = .{ .target = target };
    inline for (maps) |field| {
        const map = &@field(t, field);
        const V = @typeInfo(@TypeOf(map.values())).pointer.child;
        const keys = try d.read([]const []const u8, 0);
        try d.spend(keys.len, @sizeOf(V) + 32);
        try map.ensureTotalCapacity(a, keys.len);
        for (keys) |key| {
            const entry = map.getOrPutAssumeCapacity(key);
            if (entry.found_existing) return error.BadEntry;
            entry.value_ptr.* = try d.read(V, 0);
        }
    }
    t.symbols = try d.read([]const []const u8, 0);
    const n = try d.read(u32, 0);
    if (n > d.rest.len) return error.BadEntry;
    try d.spend(n, @sizeOf([]const u8));
    const files = try a.alloc([]const u8, n);
    for (files) |*file| file.* = try d.path(try d.read(Path, 0));
    t.files = files;
    if (d.rest.len != 0) return error.BadEntry;
    return t;
}
