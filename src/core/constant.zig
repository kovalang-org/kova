//! A constant folded to literals, laid out once as read-only storage with the
//! program's extent. A view of it, or of a row in it, outlives any frame.
//! The image owns that storage (`Pool`); a body names it, never holds a copy.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const image = @import("../native/image.zig");
const C = @import("../checked.zig");
const F = @import("../facts.zig");
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Error = std.mem.Allocator.Error;

/// The storage of constant `x` laid out as `ty` holds it, or null when a
/// part of it has no static layout.
pub fn object(a: std.mem.Allocator, types: V.Types, ty: F.ValueTypeId, x: *const C.Expr) Error!?G.Static {
    const extent = (V.layout(types, ty) orelse return null).bytes();
    var b: Builder = .{ .a = a, .types = types, .bytes = try a.alloc(u8, extent.size) };
    @memset(b.bytes, 0);
    if (!try b.put(ty, 0, x)) return null;
    return .{ .bytes = b.bytes, .alignment = extent.alignment, .texts = b.texts.items };
}

const Builder = struct {
    a: std.mem.Allocator,
    types: V.Types,
    bytes: []u8,
    texts: std.ArrayList(G.Static.Text) = .empty,

    fn put(b: *Builder, ty: F.ValueTypeId, offset: u32, x: *const C.Expr) Error!bool {
        const value = x.constantValue() orelse return false;
        const l = V.layout(b.types, ty) orelse return false;
        if (l == .array) {
            if (value != .array or value.array.len != l.array.count) return false;
            const item = D.layout(b.types, ty).?.item;
            for (value.array, 0..) |item_value, i| {
                if (!try b.put(item, offset + @as(u32, @intCast(i)) * l.array.item.size, item_value)) return false;
            }
            return true;
        }
        switch (F.layout(b.types, ty)) {
            .string => {
                if (value != .string) return false;
                // A non-owning String: its bytes' address and length,
                // with capacity left zero.
                const text = value.string;
                try b.texts.append(b.a, .{ .offset = offset, .bytes = text });
                std.mem.writeInt(u64, b.bytes[offset + 8 ..][0..8], text.len, .little);
                return true;
            },
            .lane => |lane| return lane == .scalar and b.scalar(l.lane, offset, value),
            .object => |source| {
                const d = declAt(b.types, source.namedIndex() orelse return false).*;
                if (d.c_record != null or value != .record) return false;
                const r = value.record;
                const fields = if (r.variant) |index| variant: {
                    const arms = d.variants orelse return false;
                    if (index >= arms.len) return false;
                    const tag = offset + V.sumTagOffset(l.bytes());
                    std.mem.writeInt(u32, b.bytes[tag..][0..4], index, .little);
                    break :variant arms[index].fields;
                } else if (d.variants == null) d.fields else return false;
                if (fields.len != r.fields.len) return false;
                var cursor: V.MemberCursor = .{};
                for (fields, r.fields) |field, field_value| {
                    if (field.indirect or field.c_at != null) return false;
                    const member = cursor.next(b.types, field);
                    if (!try b.put(.{ .source = member.source }, offset + member.offset, field_value)) return false;
                }
                return true;
            },
            else => return false,
        }
    }

    fn scalar(b: *Builder, lane: G.Ty, offset: u32, value: C.Expr.Constant) bool {
        const out = b.bytes[offset..];
        switch (lane) {
            .bool_ => out[0] = @intFromBool(switch (value) {
                .bool => |v| v,
                else => return false,
            }),
            .int => |int| {
                if (value != .int) return false;
                const bits: u128 = @bitCast(value.int);
                for (0..int.bits / 8) |i| out[i] = @truncate(bits >> @intCast(8 * i));
            },
            .f32, .f64 => {
                const v: f64 = switch (value) {
                    .float => |f| f,
                    .int => |n| @floatFromInt(n),
                    else => return false,
                };
                if (lane == .f32) std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, @floatCast(v))), .little) else std.mem.writeInt(u64, out[0..8], @bitCast(v), .little);
            },
            .ptr => return false,
        }
        return true;
    }
};

/// The image's read-only objects, one fragment each, named by every body that reads
/// one: a constant read in many bodies, inlined or specialised into others, is laid
/// out once. Keyed by contents, so equal objects are one, which no read can tell apart.
pub const Pool = struct {
    a: std.mem.Allocator,
    /// The machine's fixup of an address in a pointer-sized slot.
    pointer: image.Kind,
    objects: std.ArrayHashMapUnmanaged(G.Static, image.Name, Contents, true) = .empty,
    /// The digests the objects' names spell.
    spelled: std.StringHashMapUnmanaged(usize) = .empty,

    pub const scope = "core constant";

    /// The name of the object holding `s`'s contents, which may live only as long as
    /// the caller's body: a new object keeps a copy. The name spells a digest of the
    /// contents, not the order bodies named objects in, so a body's fragment is the same
    /// bytes whatever other bodies the image holds (a test's pass is keyed by the
    /// fragments it reaches). Independent pools in the compiler and the std pack
    /// must agree on names without consulting each other's insertion order.
    pub fn name(p: *Pool, s: G.Static) Error!image.Name {
        const slot = try p.objects.getOrPut(p.a, s);
        if (!slot.found_existing) {
            const texts = try p.a.alloc(G.Static.Text, s.texts.len);
            for (texts, s.texts) |*to, from| to.* = .{ .offset = from.offset, .bytes = try p.a.dupe(u8, from.bytes) };
            slot.key_ptr.* = .{ .bytes = try p.a.dupe(u8, s.bytes), .alignment = s.alignment, .texts = texts };
            // Delimit each part: raw data can itself end with an offset and text.
            var key = @import("../store.zig").KeyBuilder.init(@splat(0), scope, "1");
            key.add(std.mem.asBytes(&s.alignment));
            key.add(s.bytes);
            for (s.texts) |t| {
                key.add(std.mem.asBytes(&t.offset));
                key.add(t.bytes);
            }
            const spelling = try std.fmt.allocPrintSentinel(p.a, "{x}", .{&key.finish()}, 0);
            try p.spelled.putNoClobber(p.a, spelling, slot.index);
            slot.value_ptr.* = .{ .scope = scope, .spelling = spelling };
        }
        return slot.value_ptr.*;
    }

    /// Each object's fragment, in the order bodies first named them: its bytes, then
    /// each text NUL-terminated, its slot holding the text's address.
    pub fn fragments(p: *const Pool, out: *std.ArrayList(image.Fragment)) Error!void {
        for (p.objects.keys(), p.objects.values()) |s, n| {
            var size = s.bytes.len;
            for (s.texts) |t| size += t.bytes.len + 1;
            // Even an empty array needs an address. Give it a byte of storage so
            // Mach-O has an atom to name, without changing the symbol's size.
            const bytes = try p.a.alloc(u8, @max(1, size));
            if (size == 0) bytes[0] = 0;
            @memcpy(bytes[0..s.bytes.len], s.bytes);
            const symbols = try p.a.alloc(image.Symbol, 1 + s.texts.len);
            const fixups = try p.a.alloc(image.Fixup, s.texts.len);
            symbols[0] = .{ .linkage = .{ .global = .{ .name = n, .range = .{ .section = 0, .size = s.bytes.len } } } };
            var at = s.bytes.len;
            for (s.texts, symbols[1..], fixups, 1..) |t, *symbol, *fixup, i| {
                @memcpy(bytes[at..][0..t.bytes.len], t.bytes);
                bytes[at + t.bytes.len] = 0;
                symbol.* = .{ .linkage = .{ .local = .{ .section = 0, .offset = at, .size = t.bytes.len + 1 } } };
                fixup.* = .{ .section = 0, .offset = t.offset, .symbol = i, .kind = p.pointer };
                at += t.bytes.len + 1;
            }
            try out.append(p.a, .{
                .sections = try p.a.dupe(image.Section, &.{.{ .permissions = .read_only, .alignment = .fromByteUnits(s.alignment), .bytes = bytes }}),
                .symbols = symbols,
                .fixups = fixups,
            });
        }
    }

    const Contents = struct {
        pub fn hash(_: Contents, s: G.Static) u32 {
            var h = std.hash.Wyhash.init(s.alignment);
            h.update(s.bytes);
            for (s.texts) |t| {
                h.update(std.mem.asBytes(&t.offset));
                h.update(t.bytes);
            }
            return @truncate(h.final());
        }
        pub fn eql(_: Contents, x: G.Static, y: G.Static, _: usize) bool {
            if (x.alignment != y.alignment or x.texts.len != y.texts.len or !std.mem.eql(u8, x.bytes, y.bytes)) return false;
            for (x.texts, y.texts) |t, u| if (t.offset != u.offset or !std.mem.eql(u8, t.bytes, u.bytes)) return false;
            return true;
        }
    };
};

test "separate constant pools distinguish raw bytes from a trace string fixup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pack: Pool = .{ .a = arena.allocator(), .pointer = @fromBackingInt(0) };
    var caller = pack;
    const zeros: [12]u8 = @splat(0);
    const trace = try pack.name(.{ .alignment = 8, .bytes = zeros[0..8], .texts = &.{.{ .offset = 0, .bytes = "site" }} });
    const data = try caller.name(.{ .alignment = 8, .bytes = &zeros ++ "site" });
    try std.testing.expect(!std.mem.eql(u8, trace.spelling, data.spelling));
}
