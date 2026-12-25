//! Binary encoding shared by the C reader ABI, C cache and embedded std tables.
//! Integers are little endian; slices carry a count, and unions a checked tag. No Zig padding,
//! machine pointers or hash-map internals are written. Location paths under the header
//! directory are relative to it.
const std = @import("std");
const h = @import("c_header_table.zig");
const Target = @import("target.zig").Target;
const Io = std.Io;
const table_magic = "KCR\x01";
const receipt_magic = "KCP\x01";

/// The profile used by the read, so a cache miss can only publish under a matching key.
pub const Profile = struct {
    triple: []const u8,
    cpu: ?Cpu,
    includes: []const Include,

    pub const Cpu = struct {
        triple: []const u8,
        features: []const u8,

        pub fn of(a: Allocator, target: std.Target) !Cpu {
            const query = std.Target.Query.fromTarget(&target);
            return .{ .triple = try query.zigTriple(a), .features = try query.serializeCpuAlloc(a) };
        }
    };
    pub const Include = struct { path: []const u8, present: bool };

    pub fn eql(a: Profile, b: Profile) bool {
        const same = std.mem.eql;
        if (!same(u8, a.triple, b.triple) or (a.cpu == null) != (b.cpu == null) or a.includes.len != b.includes.len) return false;
        if (a.cpu) |cpu| {
            if (!same(u8, cpu.triple, b.cpu.?.triple) or !same(u8, cpu.features, b.cpu.?.features)) return false;
        }
        for (a.includes, b.includes) |left, right| {
            if (left.present != right.present or !same(u8, left.path, right.path)) return false;
        }
        return true;
    }
};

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
        if (s.kind == .directory) return .{ .kind = s.kind, .inode = @bitCast(s.inode), .size = 0, .mtime = 0, .ctime = 0 };
        return full(s);
    }

    pub fn full(s: Io.File.Stat) Stamp {
        return .{ .kind = s.kind, .inode = @bitCast(s.inode), .size = s.size, .mtime = s.mtime.nanoseconds, .ctime = s.ctime.nanoseconds };
    }
};

pub const Source = struct { stamp: Stamp, digest: ?[32]u8 = null };
pub const Observation = struct {
    path: Path,
    source: ?Source,
    directory_listing: bool = false,
    fixed_path: bool = false,
};

pub const Trace = struct { portable: bool, observations: []Observation };
pub const Receipt = struct { profile: Profile, trace: ?Trace };

pub fn appendReceipt(e: *Encoder, receipt: Receipt) Error!void {
    try e.add(receipt_magic);
    try e.write(Receipt, receipt, 0);
}

/// Receipt strings borrow `bytes`; only the cache reads or expands observation paths.
pub fn readReceipt(a: Allocator, bytes: []const u8) !Receipt {
    var d = Decoder.init(a, bytes, "");
    if (!std.mem.eql(u8, try d.take(receipt_magic.len), receipt_magic)) return error.BadEntry;
    const receipt = try d.read(Receipt, 0);
    if (d.rest.len != 0) return error.BadEntry;
    return receipt;
}
const Allocator = std.mem.Allocator;
// A C pointer adds several wire levels. Leave room for deep declarators while
// bounding the stack on a malformed recursive value.
const max_depth = 1024;
const Error = Allocator.Error || error{BadEntry};

pub fn rootOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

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
        return p.join(a, root);
    }

    fn join(p: Path, a: Allocator, root: []const u8) Allocator.Error![]const u8 {
        if (!p.local) return p.name;
        const sep = if (std.mem.endsWith(u8, root, "/")) "" else "/";
        return std.mem.concat(a, u8, &.{ root, sep, p.name });
    }
};

pub const Encoder = struct {
    a: Allocator,
    root: []const u8,
    bytes: std.ArrayList(u8) = .empty,

    limit: ?usize = null,

    inline fn reserve(e: *Encoder, n: usize) Error![]u8 {
        if (e.limit) |limit| if (n > limit - e.bytes.items.len) return error.BadEntry;
        if (n > e.bytes.capacity - e.bytes.items.len) try e.grow(n);
        return e.bytes.addManyAsSliceAssumeCapacity(n);
    }

    noinline fn grow(e: *Encoder, n: usize) Allocator.Error!void {
        try e.bytes.ensureUnusedCapacity(e.a, n);
    }

    fn add(e: *Encoder, bytes: []const u8) Error!void {
        @memcpy(try e.reserve(bytes.len), bytes);
    }

    pub fn write(e: *Encoder, comptime T: type, value: T, depth: usize) Error!void {
        const d = depth + 1;
        switch (@typeInfo(T)) {
            .void => {},
            .bool => (try e.reserve(1))[0] = @intFromBool(value),
            .int => {
                const size = @bitSizeOf(T) / 8;
                std.mem.writeInt(T, (try e.reserve(size))[0..size], value, .little);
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
                if (comptime (T == h.Where or T == h.Error) and std.mem.eql(u8, name, "file")) {
                    try e.write(Path, .from(e.root, value.file), d);
                } else try e.write(F, @field(value, name), d);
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
                .one => {
                    if (depth >= max_depth) return error.BadEntry;
                    try e.write(info.child, value.*, d);
                },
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
    virtual_paths: bool = false,

    pub fn init(a: Allocator, bytes: []const u8, root: []const u8) Decoder {
        return .{ .a = a, .root = root, .rest = bytes };
    }

    fn take(d: *Decoder, n: usize) Error![]const u8 {
        if (n > d.rest.len) return error.BadEntry;
        const out = d.rest[0..n];
        d.rest = d.rest[n..];
        return out;
    }

    inline fn spend(d: *Decoder, n: usize, comptime size: usize) Error!void {
        if (n > d.budget / @max(size, 1)) return error.BadEntry;
        d.budget -= n * size;
    }

    fn path(d: *Decoder, p: Path) Error![]const u8 {
        if (p.local) try d.spend(d.root.len + 1 + p.name.len, 1);
        // A fresh table may carry virtual locations from `#line`, not filesystem paths.
        return if (d.virtual_paths) p.join(d.a, d.root) else p.expand(d.a, d.root);
    }

    pub fn read(d: *Decoder, comptime T: type, depth: usize) Error!T {
        const next = depth + 1;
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
                inline for (info.field_names, info.field_types) |name, F| {
                    @field(value, name) = if (comptime (T == h.Where or T == h.Error) and std.mem.eql(u8, name, "file"))
                        try d.path(try d.read(Path, next))
                    else
                        try d.read(F, next);
                }
                break :structure value;
            },
            .optional => |info| if (try d.read(bool, next)) try d.read(info.child, next) else null,
            .array => |info| (try d.take(info.len))[0..info.len].*,
            .pointer => |info| switch (info.size) {
                .one => item: {
                    if (depth >= max_depth) return error.BadEntry;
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
    var e: Encoder = .{ .a = a, .root = root };
    try appendTable(&e, table);
    return e.bytes.items;
}

pub fn appendTable(e: *Encoder, table: *const h.Table) Error!void {
    try e.add(table_magic);
    try e.write(Target, table.target, 0);
    inline for (maps) |field| {
        const map = &@field(table, field);
        try e.write([]const []const u8, map.keys(), 0);
        for (map.values()) |value| try e.write(@TypeOf(value), value, 0);
    }
    try e.write([]const []const u8, table.symbols, 0);
    try e.write(u32, std.math.cast(u32, table.files.len) orelse return error.BadEntry, 0);
    for (table.files) |file| try e.write(Path, .from(e.root, file), 0);
    try e.write([]const h.Error, table.errors, 0);
}

// Decoded strings borrow a single copy of the encoded bytes in the table's arena.
pub fn readTable(a: Allocator, root: []const u8, data: []const u8, target: Target) !h.Table {
    return read(a, root, data, target, false);
}

pub fn readFreshTable(a: Allocator, root: []const u8, data: []const u8, target: Target) !h.Table {
    return read(a, root, data, target, true);
}

fn read(a: Allocator, root: []const u8, data: []const u8, target: Target, fresh: bool) !h.Table {
    var d = Decoder.init(a, data, root);
    if (!std.mem.eql(u8, try d.take(table_magic.len), table_magic)) return error.BadEntry;
    if (!(try d.read(Target, 0)).eql(target)) return error.BadEntry;
    if (fresh) {
        // Charge allocations to the input size without imposing the cache's entry cap.
        // A short relative location may expand to the whole header directory.
        d.budget = data.len *| (128 +| root.len);
        d.virtual_paths = true;
    }
    d.rest = try a.dupe(u8, d.rest);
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
    t.errors = try d.read([]const h.Error, 0);
    if (d.rest.len != 0) return error.BadEntry;
    return t;
}
