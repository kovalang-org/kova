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
    /// A checked image carries C inputs directly, without checker scopes.
    c_tables: ?[]const *const c.Table = null,

    /// Where an external object is bound: a file or C table ordinal, and
    /// for a C prototype its position in that table's function map.
    const Place = struct { table: u32, item: u32 = 0 };

    /// A fixture's reference to an object that is either bound (to a file or
    /// C table) or written into the file as a standalone object. Bound
    /// prototypes carry the table ordinal, then the position in the table.
    pub fn Ref(comptime T: type) type {
        return union(enum) { bound: if (T == c.Function) [2]u32 else u32, object: u32 };
    }

    pub fn external(comptime T: type) bool {
        return T == diag.Source or T == tables.FileScope or T == C.Header or T == c.Table or T == c.Function;
    }

    /// Sources and prototypes need not be bound; a fixture writes the
    /// unbound ones as objects.
    pub fn optional(comptime T: type) bool {
        return T == diag.Source or T == c.Function;
    }

    fn cPlace(tables_: []const *const c.Table, comptime T: type, obj: *const T) ?Place {
        for (tables_, 0..) |table, i| {
            if (T == c.Table) {
                if (table == obj) return .{ .table = @intCast(i) };
            } else {
                for (table.functions.values(), 0..) |*entry, k| {
                    if (entry == obj) return .{ .table = @intCast(i), .item = @intCast(k) };
                }
            }
        }
        return null;
    }

    fn place(b: Bindings, comptime T: type, obj: *const T) ?Place {
        if (comptime T == c.Table or T == c.Function) if (b.c_tables) |rows_| return cPlace(rows_, T, obj);
        for (b.files, 0..) |*f, i| {
            const at: Place = .{ .table = @intCast(i) };
            if (T == diag.Source) {
                if (f.src == obj) return at;
            } else if (T == tables.FileScope) {
                if (f == obj) return at;
            } else {
                const h = f.c orelse continue;
                if (T == C.Header) {
                    if (h == obj) return at;
                } else if (T == c.Table) {
                    if (&h.table.? == obj) return at;
                } else {
                    for (h.table.?.functions.values(), 0..) |*entry, k| {
                        if (entry == obj) return .{ .table = at.table, .item = @intCast(k) };
                    }
                }
            }
        }
        return null;
    }

    /// The single-word form: a prototype is `(fn << 16) | table`. Used by
    /// the installed prefix and for bindings that are never standalone.
    fn identify(b: Bindings, comptime T: type, obj: *const T) Error!u32 {
        const at = b.place(T, obj) orelse return error.BadImage;
        if (T != c.Function) return at.table;
        if (at.table > 0xffff or at.item > 0xffff) return error.BadImage;
        return at.item << 16 | at.table;
    }

    fn unpack(comptime T: type, ref: u32) Place {
        return if (T == c.Function) .{ .table = ref & 0xffff, .item = ref >> 16 } else .{ .table = ref };
    }

    fn resolve(b: Bindings, comptime T: type, at: Place) Error!*const T {
        if (comptime T == c.Table or T == c.Function) if (b.c_tables) |rows_| {
            if (at.table >= rows_.len) return error.BadImage;
            const table = rows_[at.table];
            if (T == c.Table) return table;
            if (at.item >= table.functions.count()) return error.BadImage;
            return &table.functions.values()[at.item];
        };
        if (at.table >= b.files.len) return error.BadImage;
        const f = &b.files[at.table];
        if (T == diag.Source) return f.src;
        if (T == tables.FileScope) return f;
        const h = f.c orelse return error.BadImage;
        if (T == C.Header) return h;
        const t = if (h.table) |*t| t else return error.BadImage;
        if (T == c.Table) return t;
        const prototypes = t.functions.values();
        if (at.item >= prototypes.len) return error.BadImage;
        return &prototypes[at.item];
    }
};

fn word(a: Allocator, bytes: *Buffer, n: usize) Error!void {
    if (n > std.math.maxInt(u32)) return error.BadImage;
    try bytes.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n))));
}

fn wireInt(comptime T: type) type {
    return @Int(.unsigned, std.mem.alignForward(usize, @bitSizeOf(T), 8));
}

/// The bytes an int or float takes on the wire: its bits rounded up to whole bytes, so a
/// `u21` takes 3, not the 4 of `@sizeOf(u24)`.
pub fn wireBytes(comptime T: type) comptime_int {
    return @bitSizeOf(wireInt(T)) / 8;
}

pub fn typeKey(comptime T: type) u64 {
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

pub const Items = []*C.Expr;

/// A function pointer has an ABI shape, not a declaration site. Only exported
/// definitions initialize the parameter location, so this field's parameters
/// are written with an empty `at` (file "", line 0, column 0).
pub fn unplaced(comptime T: type, comptime field: []const u8) bool {
    return T == C.ExportFn and std.mem.eql(u8, field, "kinds");
}

/// Every object read or written passes through a map with this key: at 16
/// bytes it stays on the hash's short path.
const Object = struct { address: usize, kind: u64 };

pub const Encoder = struct {
    a: Allocator,
    bindings: Bindings,
    objects: Buffer = .empty,
    ids: std.AutoHashMapUnmanaged(Object, u32) = .empty,
    scratch: Buffer = .empty,
    pending: ?std.ArrayList(WriteObject) = null,
    /// A fixture's item runs, by first item and length.
    runs: std.AutoHashMapUnmanaged(Run, u32) = .empty,

    const Run = struct { address: usize, len: usize };

    const WriteObject = struct {
        obj: *const anyopaque,
        count: usize = 0,
        write: *const fn (*Encoder, WriteObject) Error!void,

        fn items(value: Items) WriteObject {
            return .{ .obj = @ptrCast(value.ptr), .count = value.len, .write = struct {
                fn run(e: *Encoder, task: WriteObject) Error!void {
                    try word(e.a, &e.scratch, task.count);
                    if (task.count != 0) {
                        const ptr: [*]const *C.Expr = @ptrCast(@alignCast(task.obj));
                        for (ptr[0..task.count]) |item| try e.write(*C.Expr, item, 0);
                    }
                    try e.object(typeKey(Items), e.scratch.items);
                }
            }.run };
        }

        fn of(comptime T: type, obj: *const T) WriteObject {
            return .{ .obj = obj, .write = struct {
                fn run(e: *Encoder, task: WriteObject) Error!void {
                    const value: *const T = @ptrCast(@alignCast(task.obj));
                    try e.write(T, value.*, 0);
                    try e.object(typeKey(T), e.scratch.items);
                }
            }.run };
        }
    };

    /// Fixture references are resolved in encounter order, using a row queue
    /// rather than recursing down an expression spine. The installed prefix
    /// keeps its existing lazy, backward-reference format.
    pub fn drain(e: *Encoder) Error![]const u32 {
        var offsets: std.ArrayList(u32) = .empty;
        var i: usize = 0;
        while (i < e.pending.?.items.len) : (i += 1) {
            const next = e.pending.?.items[i];
            try offsets.append(e.a, std.math.cast(u32, e.objects.items.len) orelse return error.BadImage);
            e.scratch.clearRetainingCapacity();
            try next.write(e, next);
        }
        return offsets.items;
    }

    fn object(e: *Encoder, kind: u64, data: []const u8) Error!void {
        const offset = e.objects.items.len;
        try word(e.a, &e.objects, data.len);
        try e.objects.appendSlice(e.a, &std.mem.toBytes(std.mem.nativeToLittle(u64, check(kind, offset, data))));
        try e.objects.appendSlice(e.a, data);
    }

    fn reference(e: *Encoder, comptime T: type, obj: *const T, depth: usize) Error!u32 {
        if (comptime Bindings.external(T) and !Bindings.optional(T)) return e.bindings.identify(T, obj);
        if (comptime Bindings.optional(T)) if (e.pending == null) return e.bindings.identify(T, obj);
        const key: Object = .{ .address = @intFromPtr(obj), .kind = typeKey(T) };
        if (e.ids.get(key)) |id| return id;
        if (e.pending != null) {
            const id = try e.enqueue(.of(T, obj));
            try e.ids.put(e.a, key, id);
            return id;
        }
        // Children precede their parent. A reference can only point back,
        // never form a cycle or name an unfinished object.
        const start = e.scratch.items.len;
        try e.write(T, obj.*, depth);
        const data = e.scratch.items[start..];
        const offset = std.math.cast(u32, e.objects.items.len) orelse return error.BadImage;
        try e.object(key.kind, data);
        e.scratch.shrinkRetainingCapacity(start);
        try e.ids.put(e.a, key, offset);
        return offset;
    }

    /// In a fixture, a source or prototype outside the bindings is written
    /// as an object. A tag tells the two apart, so neither form limits the
    /// other's range.
    fn optionalRef(e: *Encoder, comptime T: type, obj: *const T, depth: usize) Error!Bindings.Ref(T) {
        const at = e.bindings.place(T, obj) orelse return .{ .object = try e.reference(T, obj, depth) };
        return .{ .bound = if (T == c.Function) .{ at.table, at.item } else at.table };
    }

    fn enqueue(e: *Encoder, task: WriteObject) Error!u32 {
        const queue = &e.pending.?;
        const id = std.math.cast(u32, queue.items.len) orelse return error.BadImage;
        try queue.append(e.a, task);
        return id;
    }

    /// Folded array reads share their item run, not necessarily the Expr
    /// header. Plan interns the run on its first read. Keep that sharing.
    /// An empty run has no items to share and its address is arbitrary, so
    /// every empty run is the same object.
    fn itemRun(e: *Encoder, value: Items) Error!void {
        const address = if (value.len == 0) 0 else @intFromPtr(value.ptr);
        const key: Run = .{ .address = address, .len = value.len };
        const id = e.runs.get(key) orelse id: {
            const id = try e.enqueue(.items(value));
            try e.runs.put(e.a, key, id);
            break :id id;
        };
        try word(e.a, &e.scratch, id);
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
                var buf: [wireBytes(T)]u8 = undefined;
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
                if (comptime unplaced(T, name)) {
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
                    if (comptime Bindings.optional(info.child)) if (e.pending != null) return e.write(Bindings.Ref(info.child), try e.optionalRef(info.child, value, d), d);
                    try word(e.a, &e.scratch, try e.reference(info.child, value, d));
                },
                .slice => {
                    if (T == Items and e.pending != null) return e.itemRun(value);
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
        try d.drain();
        return value;
    }
};

pub const Decoder = struct {
    a: Allocator,
    bindings: Bindings,
    objects: []const u8,
    /// By image offset, which already tells item runs apart.
    loaded: std.AutoHashMapUnmanaged(Object, *anyopaque) = .empty,
    budget: usize = 256 * 1024 * 1024,
    offsets: ?[]const u32 = null,
    pending: std.ArrayList(ReadObject) = .empty,

    const ReadObject = struct {
        obj: *anyopaque,
        cursor: Cursor,
        read: *const fn (*Decoder, *anyopaque, *Cursor) Error!void,

        fn of(comptime T: type, obj: *T, cursor: Cursor) ReadObject {
            return .{ .obj = obj, .cursor = cursor, .read = struct {
                fn run(d: *Decoder, raw: *anyopaque, at: *Cursor) Error!void {
                    const dst: *T = @ptrCast(@alignCast(raw));
                    dst.* = try at.read(d, T, 0);
                }
            }.run };
        }
    };

    fn drain(d: *Decoder) Error!void {
        var i: usize = 0;
        while (i < d.pending.items.len) : (i += 1) {
            var next = d.pending.items[i];
            try next.read(d, next.obj, &next.cursor);
            if (next.cursor.rest.len != 0) return error.BadImage;
        }
        d.pending.clearRetainingCapacity();
    }

    pub fn allocate(d: *Decoder, comptime T: type, n: usize) Error![]T {
        const size = @max(1, @sizeOf(T));
        if (n > d.budget / size) return error.BadImage;
        d.budget -= n * size;
        return d.a.alloc(T, n);
    }

    fn reference(d: *Decoder, comptime T: type, ref: usize, limit: usize, depth: usize) Error!*T {
        if (comptime Bindings.external(T) and !Bindings.optional(T)) return @constCast(try d.bindings.resolve(T, Bindings.unpack(T, @intCast(ref))));
        if (d.offsets) |offsets| return d.queued(T, offsets, ref, limit);
        if (comptime Bindings.optional(T)) return @constCast(try d.bindings.resolve(T, Bindings.unpack(T, @intCast(ref))));
        // Children precede their parent: a reference points back, never forward.
        if (ref > limit or limit - ref < 12) return error.BadImage;
        const key: Object = .{ .address = ref, .kind = typeKey(T) };
        if (d.loaded.get(key)) |p| return @ptrCast(@alignCast(p));
        var cursor: Cursor = .{ .rest = try d.payload(key, limit), .limit = ref };
        const obj = &(try d.allocate(T, 1))[0];
        obj.* = try cursor.read(d, T, depth);
        if (cursor.rest.len != 0) return error.BadImage;
        try d.loaded.put(d.a, key, obj);
        return obj;
    }

    /// A fixture names objects by ordinal and reads them in encounter order:
    /// the object is reserved now and filled by `drain`.
    noinline fn queued(d: *Decoder, comptime T: type, offsets: []const u32, ordinal: usize, limit: usize) Error!*T {
        if (ordinal >= offsets.len) return error.BadImage;
        const offset = offsets[ordinal];
        if (offset > limit or limit - offset < 12) return error.BadImage;
        const key: Object = .{ .address = offset, .kind = typeKey(T) };
        if (d.loaded.get(key)) |p| return @ptrCast(@alignCast(p));
        const cursor: Cursor = .{ .rest = try d.payload(key, limit), .limit = limit };
        const obj = &(try d.allocate(T, 1))[0];
        try d.loaded.put(d.a, key, obj);
        try d.pending.append(d.a, .of(T, obj, cursor));
        return obj;
    }

    fn optionalRef(d: *Decoder, comptime T: type, cur: *Cursor, depth: usize) Error!*T {
        if (d.offsets == null) return d.reference(T, try cur.read(d, u32, depth), cur.limit, depth);
        return switch (try cur.read(d, Bindings.Ref(T), depth)) {
            .bound => |at| @constCast(try d.bindings.resolve(T, if (T == c.Function) .{ .table = at[0], .item = at[1] } else .{ .table = at })),
            .object => |ordinal| d.reference(T, ordinal, cur.limit, depth),
        };
    }

    fn payload(d: *Decoder, key: Object, limit: usize) Error![]const u8 {
        const offset = key.address;
        if (offset > limit or limit - offset < 12) return error.BadImage;
        const size = artifact.word(d.objects, offset);
        if (size > limit - offset - 12) return error.BadImage;
        return checked(key.kind, offset, d.objects[offset + 4 .. offset + 12 + size]);
    }

    fn itemRun(d: *Decoder, ordinal: u32, limit: usize) Error!Items {
        const offsets = d.offsets.?;
        if (ordinal >= offsets.len) return error.BadImage;
        const key: Object = .{ .address = offsets[ordinal], .kind = typeKey(Items) };
        var cursor: Cursor = .{ .rest = try d.payload(key, limit), .limit = limit };
        const count = try cursor.read(d, u32, 0);
        if (count != cursor.rest.len / 4 or cursor.rest.len % 4 != 0) return error.BadImage;
        if (d.loaded.get(key)) |p| return @as([*]*C.Expr, @ptrCast(@alignCast(p)))[0..count];
        const items = try d.allocate(*C.Expr, count);
        try d.loaded.put(d.a, key, @ptrCast(items.ptr));
        for (items) |*item| item.* = try cursor.read(d, *C.Expr, 0);
        return items;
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
                const n = wireBytes(T);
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
                .one => if (comptime Bindings.optional(info.child)) d.optionalRef(info.child, cur, next) else d.reference(info.child, try cur.read(d, u32, next), cur.limit, next),
                .slice => blk: {
                    const n = try cur.read(d, u32, next);
                    if (T == Items and d.offsets != null) break :blk try d.itemRun(n, cur.limit);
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
