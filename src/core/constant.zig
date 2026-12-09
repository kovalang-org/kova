//! A constant folded to literals, laid out once as read-only storage with the
//! program's extent. A view of it, or of a row in it, outlives any frame.
const std = @import("std");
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
                const d = b.types[source.namedIndex() orelse return false];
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
