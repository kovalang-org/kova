//! Private, little-endian fixture wire for the graph replay pilots.
//! Node rows separate references the kernel rewrites from immutable metadata.
const std = @import("std");
const G = @import("../graph.zig");
const Name = @import("../../image/image.zig").Name;
const A = std.mem.Allocator;

pub const magic: u32 = 0x31474b53; // SKG1
pub const transport_magic: u32 = 0x31544743; // CGT1
pub const none: u32 = std.math.maxInt(u32);

pub const Tape = struct {
    a: A,
    bytes: std.ArrayList(u8) = .empty,
    meta: std.ArrayList(u8) = .empty,

    pub fn deinit(t: *Tape) void {
        t.bytes.deinit(t.a);
        t.meta.deinit(t.a);
    }

    pub fn word(t: *Tape, x: u32) A.Error!void {
        try put(t.a, &t.bytes, x);
    }

    pub fn len(t: *Tape, n: usize) A.Error!void {
        try t.word(@intCast(n));
    }

    pub fn lane(t: *Tape, ty: G.Ty) A.Error!void {
        try t.word(tyWord(ty));
    }

    pub fn block(t: *Tape, b: G.Basic) A.Error!void {
        try t.word(b.start);
        try t.word(b.count);
        try t.word(b.params.start);
        try t.word(b.params.len);
    }

    pub fn inst(t: *Tape, i: *const G.Inst) A.Error!void {
        try t.word(if (i.result) |v| @backingInt(v) else none);
        try t.node(i.op);
    }

    /// Record a fixture row in field order, without the pilot's remap split.
    pub fn flat(t: *Tape, v: anytype) A.Error!void {
        var enc: Encode = .{ .a = t.a, .meta = &t.bytes, .flat = true };
        try enc.walk(v);
    }

    /// `flat`, with link names as their scope and spelling alone: a row
    /// another implementation writes byte for byte (`graph_receipt.zig`).
    pub fn neutral(t: *Tape, v: anytype) A.Error!void {
        var enc: Encode = .{ .a = t.a, .meta = &t.bytes, .flat = true, .names = true };
        try enc.walk(v);
    }

    pub fn patch(t: *Tape, at: usize, x: usize) void {
        std.mem.writeInt(u32, t.bytes.items[at..][0..4], @intCast(x), .little);
    }

    pub fn node(t: *Tape, v: anytype) A.Error!void {
        t.meta.clearRetainingCapacity();
        var enc: Encode = .{ .a = t.a, .meta = &t.meta };
        try enc.walk(v);
        try t.word(@as(u32, enc.nv) | @as(u32, enc.nb) << 8 | @as(u32, enc.run_kind) << 16);
        try t.len(t.meta.items.len);
        try t.len(enc.run.len);
        try t.len(enc.keys.len);
        for (enc.vs[0..enc.nv]) |r| try t.word(r);
        for (enc.bs[0..enc.nb]) |r| try t.word(r);
        for (enc.run) |r| try t.word(r);
        for (enc.keys) |k| {
            try t.word(@truncate(k));
            try t.word(@intCast(k >> 32));
        }
        try t.bytes.appendSlice(t.a, t.meta.items);
    }
};

fn put(a: A, out: *std.ArrayList(u8), x: u32) A.Error!void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, x, .little);
    try out.appendSlice(a, &tmp);
}

fn tyWord(ty: G.Ty) u32 {
    return switch (ty) {
        .int => |i| 1 | @as(u32, i.bits) << 8 | @as(u32, @intFromBool(i.signed)) << 16,
        else => @backingInt(std.meta.activeTag(ty)),
    };
}

const Encode = struct {
    a: A,
    meta: *std.ArrayList(u8),
    flat: bool = false,
    /// A link name as its scope and spelling, without the hash.
    names: bool = false,
    vs: [4]u32 = undefined,
    bs: [2]u32 = undefined,
    nv: u8 = 0,
    nb: u8 = 0,
    run_kind: u8 = 0, // 1: SSA operands; 2: switch successors
    run: []const u32 = &.{},
    keys: []const u64 = &.{},

    fn word(e: *Encode, w: u32) A.Error!void {
        try put(e.a, e.meta, w);
    }

    fn walk(e: *Encode, x: anytype) A.Error!void {
        const T = @TypeOf(x);
        if (T == G.Shape and e.flat) {
            const at = e.meta.items.len;
            try e.word(0);
            inline for (@typeInfo(T).@"struct".field_names) |field| try e.walk(@field(x, field));
            std.mem.writeInt(u32, e.meta.items[at..][0..4], @intCast(e.meta.items.len - at - 4), .little);
        } else if (T == Name and e.names) {
            // Its hash is this compiler's, worked out from the spelling.
            try e.walk(x.scope);
            try e.walk(@as([]const u8, x.spelling));
        } else if (T == G.Leaves and e.flat) {
            // Only the live lanes are initialized.
            try e.walk(x.size);
            try e.walk(x.alignment);
            try e.walk(x.lanes());
        } else if (!e.flat and T == G.Value) {
            e.vs[e.nv] = @backingInt(x);
            e.nv += 1;
        } else if (!e.flat and T == G.Block) {
            e.bs[e.nb] = @backingInt(x);
            e.nb += 1;
        } else if (!e.flat and (T == []const G.Value or T == []const G.Block)) {
            std.debug.assert(e.run_kind == 0);
            e.run_kind = if (T == []const G.Value) 1 else 2;
            e.run = @ptrCast(x);
        } else if (!e.flat and T == []const u64) {
            e.keys = x;
        } else if (T == G.Ty) {
            try e.word(tyWord(x));
        } else switch (@typeInfo(T)) {
            .void => {},
            .bool => try e.word(@intFromBool(x)),
            .@"enum" => try e.walk(@backingInt(x)),
            .int => |i| {
                const bits: @Int(.unsigned, i.bits) = @bitCast(x);
                try e.word(@intCast(bits & std.math.maxInt(@Int(.unsigned, @min(i.bits, 32)))));
                if (i.bits > 32) try e.word(@intCast(bits >> 32));
            },
            .optional => {
                try e.word(@intFromBool(x != null));
                if (x) |v| try e.walk(v);
            },
            .array => for (x) |v| try e.walk(v),
            .@"struct" => |s| if (s.layout == .@"packed") {
                try e.walk(@as(s.backing_integer.?, @bitCast(x)));
            } else inline for (s.field_names) |name| {
                try e.walk(@field(x, name));
            },
            .@"union" => {
                try e.walk(std.meta.activeTag(x));
                switch (x) {
                    inline else => |v| try e.walk(v),
                }
            },
            .pointer => |p| switch (p.size) {
                .one => try e.walk(x.*),
                .slice => {
                    try e.word(@intCast(x.len));
                    if (p.child == u8) {
                        try e.meta.appendSlice(e.a, x);
                    } else for (x) |v| try e.walk(v);
                },
                else => @compileError("unsupported graph fixture pointer"),
            },
            else => @compileError("unsupported graph fixture type: " ++ @typeName(T)),
        }
    }
};

pub fn graph(t: *Tape, g: *const G.Graph, terms: []const ?G.Term) A.Error!void {
    try t.len(g.types.items.len);
    try t.len(g.blocks.items.len);
    try t.len(g.insts.items.len);
    try t.len(g.slots.items.len);
    try t.len(g.item_bounds.items.len);
    for (g.types.items) |ty| try t.lane(ty);
    for (g.blocks.items, 0..) |b, i| {
        try t.block(b);
        const term = if (terms.len != 0) terms[i] else b.term;
        try t.word(@intFromBool(term != null));
        if (term) |x| try t.node(x);
    }
    for (g.insts.items) |*i| try t.inst(i);
    for (g.slots.items) |s| try storage(t, s);
    for (g.item_bounds.items) |x| try t.node(x);
}

fn storage(t: *Tape, s: G.Storage) A.Error!void {
    try t.word(s.size);
    try t.word(s.alignment);
    try t.word(@as(u32, @intFromBool(s.exposed)) | @as(u32, @intFromBool(s.source)) << 1 |
        @as(u32, @intFromBool(s.bounded)) << 2 | @as(u32, @intFromBool(s.temporary_flag)) << 3 |
        @as(u32, @backingInt(s.stored.mode)) << 8);
    const key: u64 = @bitCast(s.stored.source);
    try t.word(@truncate(key));
    try t.word(@intCast(key >> 32));
}

pub fn layout(t: *Tape, lay: anytype) A.Error!void {
    try t.len(lay.rpo.len);
    try t.word(lay.merges);
    for (lay.rpo) |b| {
        try t.word(@backingInt(b));
        try t.word(@intFromBool(lay.merged[@backingInt(b)]));
    }
}

pub const Reader = struct {
    bytes: []const u8,

    fn take(r: *Reader, n: usize) []const u8 {
        if (n > r.bytes.len) @panic("truncated graph kernel trace");
        const out = r.bytes[0..n];
        r.bytes = r.bytes[n..];
        return out;
    }

    pub fn word(r: *Reader) u32 {
        return std.mem.readInt(u32, r.take(4)[0..4], .little);
    }

    pub fn lane(r: *Reader) G.Ty {
        const bits = r.word();
        return switch (bits & 0xff) {
            0 => .bool_,
            1 => .{ .int = .{ .bits = @truncate(bits >> 8), .signed = bits & 0x10000 != 0 } },
            2 => .ptr,
            3 => .f32,
            4 => .f64,
            else => @panic("unknown graph lane"),
        };
    }

    pub fn node(r: *Reader, a: A, comptime T: type) A.Error!T {
        const flags = r.word();
        const meta = r.word();
        const run = r.word();
        const keys = r.word();
        var d: Decode = .{
            .a = a,
            .vs = .{ .bytes = r.take((flags & 0xff) * 4) },
            .bs = .{ .bytes = r.take((flags >> 8 & 0xff) * 4) },
            .run = .{ .bytes = r.take(@as(usize, run) * 4) },
            .keys = .{ .bytes = r.take(@as(usize, keys) * 8) },
            .meta = .{ .bytes = r.take(meta) },
        };
        const v = try d.walk(T);
        if (d.meta.bytes.len != 0 or d.vs.bytes.len != 0 or d.bs.bytes.len != 0 or d.run.bytes.len != 0 or d.keys.bytes.len != 0)
            @panic("wrong graph node shape");
        return v;
    }

    pub fn flat(r: *Reader, a: A, comptime T: type) A.Error!T {
        var d: Decode = .{ .a = a, .meta = r.*, .flat = true };
        const value = try d.walk(T);
        r.* = d.meta;
        return value;
    }

    pub fn graph(in: *Reader, a: A) !G.Graph {
        const lanes = try a.alloc(G.Ty, in.word());
        const blocks = try a.alloc(G.Basic, in.word());
        const insts = try a.alloc(G.Inst, in.word());
        const slots = try a.alloc(G.Storage, in.word());
        const items = try a.alloc(G.ItemBounds, in.word());
        for (lanes) |*ty| ty.* = in.lane();
        for (blocks) |*b| {
            b.* = .{ .start = in.word(), .count = in.word(), .params = .{ .start = in.word(), .len = in.word() } };
            b.term = if (in.word() != 0) try in.node(a, G.Term) else null;
        }
        for (insts) |*i| {
            const result = in.word();
            i.* = .{ .result = if (result == none) null else @fromBackingInt(result), .op = try in.node(a, G.Op) };
        }
        for (slots) |*s| s.* = in.storageRow();
        for (items) |*i| i.* = try in.node(a, G.ItemBounds);
        return .{
            .a = a,
            .shape = .{ .params = &.{}, .result = null, .foreign = true },
            .types = .fromOwnedSlice(lanes),
            .blocks = .fromOwnedSlice(blocks),
            .insts = .fromOwnedSlice(insts),
            .slots = .fromOwnedSlice(slots),
            .item_bounds = .fromOwnedSlice(items),
        };
    }

    pub fn storageRow(r: *Reader) G.Storage {
        const size = r.word();
        const alignment = r.word();
        const flags = r.word();
        const low: u64 = r.word();
        const high: u64 = r.word();
        return .{
            .size = size,
            .alignment = alignment,
            .exposed = flags & 1 != 0,
            .source = flags & 2 != 0,
            .bounded = flags & 4 != 0,
            .temporary_flag = flags & 8 != 0,
            .stored = .{ .source = @bitCast(low | high << 32), .mode = @fromBackingInt(@intCast(flags >> 8)) },
        };
    }
};

const Decode = struct {
    a: A,
    vs: Reader = .{ .bytes = &.{} },
    bs: Reader = .{ .bytes = &.{} },
    run: Reader = .{ .bytes = &.{} },
    keys: Reader = .{ .bytes = &.{} },
    flat: bool = false,
    meta: Reader,

    fn walk(d: *Decode, comptime T: type) A.Error!T {
        if (T == G.Shape and d.flat) {
            const len = d.meta.word();
            const before = d.meta.bytes.len;
            var shape: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names) |name| @field(shape, name) = try d.walk(@FieldType(T, name));
            if (before - d.meta.bytes.len != len) @panic("wrong shape length");
            return shape;
        }
        if (T == G.Leaves and d.flat) {
            var leaves: G.Leaves = .{ .size = d.meta.word(), .alignment = d.meta.word() };
            const len = d.meta.word();
            if (len > G.Leaves.max) @panic("wrong number of ABI leaves");
            leaves.len = @intCast(len);
            for (leaves.parts[0..len]) |*leaf| leaf.* = try d.walk(G.Leaves.Leaf);
            return leaves;
        }
        if (!d.flat and T == G.Value) return @fromBackingInt(d.vs.word());
        if (!d.flat and T == G.Block) return @fromBackingInt(d.bs.word());
        if (!d.flat and (T == []const G.Value or T == []const G.Block)) {
            const out = try d.a.alloc(@typeInfo(T).pointer.child, d.run.bytes.len / 4);
            for (out) |*v| v.* = @fromBackingInt(d.run.word());
            return out;
        }
        if (!d.flat and T == []const u64) {
            const out = try d.a.alloc(u64, d.keys.bytes.len / 8);
            for (out) |*v| {
                const lo: u64 = d.keys.word();
                v.* = lo | (@as(u64, d.keys.word()) << 32);
            }
            return out;
        }
        if (T == G.Ty) return d.meta.lane();
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return d.meta.word() != 0,
            .@"enum" => |e| return @fromBackingInt(try d.walk(e.tag_type)),
            .int => |i| {
                const U = @Int(.unsigned, i.bits);
                const low: U = @truncate(@as(u64, d.meta.word()));
                if (i.bits <= 32) return @bitCast(low);
                const high: U = @truncate(@as(u64, d.meta.word()));
                return @bitCast(low | high << 32);
            },
            .optional => |o| return if (d.meta.word() == 0) null else try d.walk(o.child),
            .array => |x| {
                var out: T = undefined;
                for (&out) |*v| v.* = try d.walk(x.child);
                return out;
            },
            .@"struct" => |s| {
                if (s.layout == .@"packed") return @bitCast(try d.walk(s.backing_integer.?));
                var out: T = undefined;
                inline for (s.field_names, s.field_types) |name, F| @field(out, name) = try d.walk(F);
                return out;
            },
            .@"union" => |u| {
                const tag = try d.walk(u.tag_type.?);
                inline for (u.field_names, u.field_types) |name, F| {
                    if (tag == @field(u.tag_type.?, name)) return @unionInit(T, name, try d.walk(F));
                }
                @panic("unknown graph node tag");
            },
            .pointer => |p| switch (p.size) {
                .one => {
                    const out = try d.a.create(p.child);
                    out.* = try d.walk(p.child);
                    return out;
                },
                .slice => {
                    const n = d.meta.word();
                    if (p.child == u8) {
                        const bytes = d.meta.take(n);
                        if (comptime std.meta.sentinel(T)) |end| {
                            const out = try d.a.allocSentinel(u8, n, end);
                            @memcpy(out, bytes);
                            return out;
                        }
                        return bytes;
                    }
                    const out = try d.a.alloc(p.child, n);
                    for (out) |*v| v.* = try d.walk(p.child);
                    return out;
                },
                else => @compileError("unsupported graph fixture pointer"),
            },
            else => @compileError("unsupported graph fixture type: " ++ @typeName(T)),
        }
    }
};
