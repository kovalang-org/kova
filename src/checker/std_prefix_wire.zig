//! Wire records for the closed library. A row owns its fields and slices;
//! pointers name separately addressable objects, shared even across rows. A
//! reader can start at any row without replaying an earlier declaration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const artifact = @import("../std_artifact.zig");
const diag = @import("../diag.zig");
const c = @import("../c_header_table.zig");
const tables = @import("tables.zig");
const C = @import("../checked.zig");
const Buffer = std.ArrayList(u8);
pub const Error = Allocator.Error || error{BadImage};
const max_depth = 256;

/// External objects never enter the graph. Files are in canonical source
/// order; each C table is identified by its importing file and ordered slot.
pub const Bindings = struct {
    files: []const tables.FileScope,

    fn external(comptime T: type) bool {
        return T == diag.Source or T == tables.FileScope or T == C.Header or T == c.Table or T == c.Function;
    }

    fn identify(b: Bindings, comptime T: type, obj: *const T) Error!u32 {
        for (b.files, 0..) |*f, i| {
            if (T == diag.Source) {
                if (f.src == obj) return @intCast(i);
            } else if (T == tables.FileScope) {
                if (f == obj) return @intCast(i);
            } else {
                const h = f.c orelse continue;
                if (T == C.Header) {
                    if (h == obj) return @intCast(i);
                } else if (T == c.Table) {
                    if (&h.table.? == obj) return @intCast(i);
                } else {
                    const functions = &h.table.?.functions;
                    for (functions.values(), 0..) |*entry, k| {
                        if (entry == obj and i <= 0xffff and k <= 0xffff) return @intCast((k << 16) | i);
                    }
                }
            }
        }
        return error.BadImage;
    }

    fn resolve(b: Bindings, comptime T: type, ref: u32) Error!*const T {
        const i = if (T == c.Function) ref & 0xffff else ref;
        if (i >= b.files.len) return error.BadImage;
        const f = &b.files[i];
        if (T == diag.Source) return f.src;
        if (T == tables.FileScope) return f;
        const h = f.c orelse return error.BadImage;
        if (T == C.Header) return h;
        const t = if (h.table) |*t| t else return error.BadImage;
        if (T == c.Table) return t;
        const prototypes = t.functions.values();
        if (ref >> 16 >= prototypes.len) return error.BadImage;
        return &prototypes[ref >> 16];
    }
};

fn word(a: Allocator, bytes: *Buffer, n: usize) Error!void {
    if (n > std.math.maxInt(u32)) return error.BadImage;
    try bytes.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n))));
}

fn wireInt(comptime T: type) type {
    return @Int(.unsigned, std.mem.alignForward(usize, @bitSizeOf(T), 8));
}

fn typeKey(comptime T: type) u64 {
    @setEvalBranchQuota(100_000);
    // Stored record checks retain the type names used before the checked modules merged.
    const facts_name = comptime wireTypeName(@typeName(T), "checked.facts.", "facts.");
    const name = comptime wireTypeName(&facts_name, "checked.value_types.", "value_types.");
    return comptime std.hash.Wyhash.hash(0, &name);
}

fn wireTypeName(comptime name: []const u8, comptime from: []const u8, comptime to: []const u8) [std.mem.replacementSize(u8, name, from, to)]u8 {
    var out: [std.mem.replacementSize(u8, name, from, to)]u8 = undefined;
    _ = std.mem.replace(u8, name, from, to, &out);
    return out;
}

/// A local check on each record, including its kind and position. No scan
/// over bodies (or even their offsets) to open the file.
fn check(key: u64, index: usize, data: []const u8) u64 {
    return std.hash.Wyhash.hash(key ^ index, data);
}

const Object = struct { address: usize, kind: u64 };

pub const Encoder = struct {
    a: Allocator,
    bindings: Bindings,
    objects: Buffer = .empty,
    ids: std.AutoHashMapUnmanaged(Object, u32) = .empty,
    scratch: Buffer = .empty,

    fn reference(e: *Encoder, comptime T: type, obj: *const T, depth: usize) Error!u32 {
        if (comptime Bindings.external(T)) return e.bindings.identify(T, obj);
        const key: Object = .{ .address = @intFromPtr(obj), .kind = typeKey(T) };
        if (e.ids.get(key)) |id| return id;
        // Children precede their parent. A reference can only point back,
        // never form a cycle or name an unfinished object.
        const start = e.scratch.items.len;
        try e.write(T, obj.*, depth);
        const data = e.scratch.items[start..];
        const offset = std.math.cast(u32, e.objects.items.len) orelse return error.BadImage;
        try word(e.a, &e.objects, data.len);
        try e.objects.appendSlice(e.a, &std.mem.toBytes(std.mem.nativeToLittle(u64, check(key.kind, offset, data))));
        try e.objects.appendSlice(e.a, data);
        e.scratch.shrinkRetainingCapacity(start);
        try e.ids.put(e.a, key, offset);
        return offset;
    }

    pub fn write(e: *Encoder, comptime T: type, value: T, depth: usize) Error!void {
        if (depth == max_depth) return error.BadImage;
        const d = depth + 1;
        if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "KV")) {
            try word(e.a, &e.scratch, value.count());
            var it = value.iterator();
            while (it.next()) |entry| try e.write(T.KV, .{ .key = entry.key_ptr.*, .value = entry.value_ptr.* }, d);
            return;
        }
        if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasDecl(T, "fromOwnedSlice")) {
            return e.write(@FieldType(T, "items"), value.items, d);
        }
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try e.scratch.append(e.a, @intFromBool(value)),
            .int, .float => {
                const U = wireInt(T);
                const bits: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(value);
                var buf: [@bitSizeOf(U) / 8]u8 = undefined;
                std.mem.writeInt(U, &buf, bits, .little);
                try e.scratch.appendSlice(e.a, &buf);
            },
            .@"enum" => |info| try e.write(info.tag_type, @backingInt(value), d),
            .@"union" => |info| {
                try e.write(info.tag_type.?, value, d);
                switch (value) {
                    inline else => |v| try e.write(@TypeOf(v), v, d),
                }
            },
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, F| {
                // A function pointer has an ABI shape, not a declaration site.
                // Only exported definitions initialize the parameter location.
                if (comptime T == C.ExportFn and std.mem.eql(u8, name, "kinds")) {
                    try word(e.a, &e.scratch, value.kinds.len);
                    for (value.kinds) |kind| {
                        var param = kind;
                        param.at = .{ .file = "", .line = 0, .col = 0 };
                        try e.write(C.Export.Param, param, d);
                    }
                } else try e.write(F, @field(value, name), d);
            },
            .optional => |info| {
                try e.write(bool, value != null, d);
                if (value) |v| try e.write(info.child, v, d);
            },
            .array => |info| for (value) |v| try e.write(info.child, v, d),
            .pointer => |info| switch (info.size) {
                .one => {
                    const id = try e.reference(info.child, value, d);
                    try word(e.a, &e.scratch, id);
                },
                .slice => {
                    try word(e.a, &e.scratch, value.len);
                    if (info.child == u8) try e.scratch.appendSlice(e.a, value) else for (value) |v| try e.write(info.child, v, d);
                },
                else => @compileError("unsupported pointer " ++ @typeName(T)),
            },
            else => @compileError("unsupported field " ++ @typeName(T)),
        }
    }

    pub fn rows(e: *Encoder, comptime T: type, values: []const T) Error![]const u8 {
        var section: Buffer = .empty;
        try word(e.a, &section, values.len);
        try section.resize(e.a, 4 + 4 * values.len);
        for (values, 0..) |*v, i| {
            const start = e.scratch.items.len;
            try e.write(T, v.*, 0);
            const bytes = e.scratch.items[start..];
            try section.appendSlice(e.a, &std.mem.toBytes(std.mem.nativeToLittle(u64, check(typeKey(T), i, bytes))));
            try section.appendSlice(e.a, bytes);
            if (section.items.len > std.math.maxInt(u32)) return error.BadImage;
            artifact.put(section.items, 4 + 4 * i, section.items.len);
            e.scratch.shrinkRetainingCapacity(start);
        }
        return section.items;
    }
};

fn checked(key: u64, index: usize, data: []const u8) Error![]const u8 {
    if (data.len < 8 or std.mem.readInt(u64, data[0..8], .little) != check(key, index, data[8..])) return error.BadImage;
    return data[8..];
}

pub const Rows = struct {
    data: []const u8,
    len: usize,

    pub fn open(data: []const u8) Error!Rows {
        if (data.len < 4) return error.BadImage;
        const n: usize = artifact.word(data, 0);
        if (n > (data.len - 4) / 12 or (if (n == 0) 4 else artifact.word(data, 4 * n)) != data.len) return error.BadImage;
        return .{ .data = data, .len = n };
    }

    pub fn row(r: Rows, d: *Decoder, comptime T: type, i: usize) Error!T {
        if (i >= r.len) return error.BadImage;
        const base = 4 + r.len * 4;
        const start = if (i == 0) base else artifact.word(r.data, i * 4);
        const end = artifact.word(r.data, i * 4 + 4);
        if (start < base or end < start or end > r.data.len) return error.BadImage;
        const bytes = try checked(typeKey(T), i, r.data[start..end]);
        var cursor: Cursor = .{ .rest = bytes, .limit = d.objects.len };
        const value = try cursor.read(d, T, 0);
        if (cursor.rest.len != 0) return error.BadImage;
        return value;
    }
};

pub const Decoder = struct {
    a: Allocator,
    bindings: Bindings,
    objects: []const u8,
    loaded: std.AutoHashMapUnmanaged(Object, *anyopaque) = .empty,
    budget: usize = 256 * 1024 * 1024,

    pub fn allocate(d: *Decoder, comptime T: type, n: usize) Error![]T {
        const size = @max(1, @sizeOf(T));
        if (n > d.budget / size) return error.BadImage;
        d.budget -= n * size;
        return d.a.alloc(T, n);
    }

    fn reference(d: *Decoder, comptime T: type, offset: usize, limit: usize, depth: usize) Error!*T {
        if (comptime Bindings.external(T)) return @constCast(try d.bindings.resolve(T, @intCast(offset)));
        if (offset > limit or limit - offset < 12) return error.BadImage;
        const key: Object = .{ .address = offset, .kind = typeKey(T) };
        if (d.loaded.get(key)) |p| return @ptrCast(@alignCast(p));
        const size = artifact.word(d.objects, offset);
        if (size > limit - offset - 12) return error.BadImage;
        const bytes = try checked(key.kind, offset, d.objects[offset + 4 .. offset + 12 + size]);
        var cursor: Cursor = .{ .rest = bytes, .limit = offset };
        const obj = &(try d.allocate(T, 1))[0];
        obj.* = try cursor.read(d, T, depth);
        if (cursor.rest.len != 0) return error.BadImage;
        try d.loaded.put(d.a, key, obj);
        return obj;
    }
};

const Cursor = struct {
    rest: []const u8,
    limit: usize,

    fn take(cur: *Cursor, n: usize) Error![]const u8 {
        if (n > cur.rest.len) return error.BadImage;
        const bytes = cur.rest[0..n];
        cur.rest = cur.rest[n..];
        return bytes;
    }

    fn read(cur: *Cursor, d: *Decoder, comptime T: type, depth: usize) Error!T {
        if (depth == max_depth) return error.BadImage;
        const next = depth + 1;
        if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "KV")) {
            const n = try cur.read(d, u32, next);
            const cost = 4 * (@sizeOf(T.KV) + 1);
            if (n > cur.rest.len or n > d.budget / cost) return error.BadImage;
            d.budget -= n * cost;
            var map: T = .empty;
            try map.ensureTotalCapacity(d.a, n);
            for (0..n) |_| {
                const kv = try cur.read(d, T.KV, next);
                const slot = map.getOrPutAssumeCapacity(kv.key);
                if (slot.found_existing) return error.BadImage;
                slot.value_ptr.* = kv.value;
            }
            return map;
        }
        if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasDecl(T, "fromOwnedSlice")) {
            return T.fromOwnedSlice(try cur.read(d, @FieldType(T, "items"), next));
        }
        return switch (@typeInfo(T)) {
            .void => {},
            .bool => switch ((try cur.take(1))[0]) {
                0 => false,
                1 => true,
                else => error.BadImage,
            },
            .int, .float => blk: {
                const U = wireInt(T);
                const n = @bitSizeOf(U) / 8;
                const bits = std.mem.readInt(U, (try cur.take(n))[0..n], .little);
                const V = @Int(.unsigned, @bitSizeOf(T));
                if (bits > std.math.maxInt(V)) return error.BadImage;
                break :blk @bitCast(@as(V, @intCast(bits)));
            },
            .@"enum" => |info| blk: {
                const bits = try cur.read(d, info.tag_type, next);
                break :blk std.enums.fromInt(T, bits) orelse return error.BadImage;
            },
            .@"union" => |info| switch (try cur.read(d, info.tag_type.?, next)) {
                inline else => |tag| @unionInit(T, @tagName(tag), try cur.read(d, @FieldType(T, @tagName(tag)), next)),
            },
            .@"struct" => |info| blk: {
                var value: T = undefined;
                inline for (info.field_names, info.field_types) |name, F| @field(value, name) = try cur.read(d, F, next);
                break :blk value;
            },
            .optional => |info| if (try cur.read(d, bool, next)) try cur.read(d, info.child, next) else null,
            .array => |info| blk: {
                var value: T = undefined;
                for (&value) |*v| v.* = try cur.read(d, info.child, next);
                break :blk value;
            },
            .pointer => |info| switch (info.size) {
                .one => d.reference(info.child, try cur.read(d, u32, next), cur.limit, next),
                .slice => blk: {
                    const n = try cur.read(d, u32, next);
                    if (T == []const u8) break :blk try cur.take(n);
                    if (info.child == u32) {
                        const raw = try cur.take(@as(usize, n) * 4);
                        const items = try d.allocate(u32, n);
                        @memcpy(std.mem.sliceAsBytes(items), raw);
                        for (items) |*item| item.* = std.mem.littleToNative(u32, item.*);
                        break :blk items;
                    }
                    if (n > cur.rest.len) return error.BadImage;
                    const items = try d.allocate(info.child, n);
                    for (items) |*v| v.* = try cur.read(d, info.child, next);
                    break :blk items;
                },
                else => @compileError("unsupported pointer " ++ @typeName(T)),
            },
            else => @compileError("unsupported field " ++ @typeName(T)),
        };
    }
};
