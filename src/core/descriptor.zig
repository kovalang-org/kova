//! Typed contiguous runs. A descriptor home transports a pointer/count pair;
//! only the pointer in that pair, or an inline array's source place, backs items.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const F = @import("../checked.zig").facts;
const target = @import("../target.zig");
const G = @import("graph.zig");
const V = @import("values.zig");
const Types = @typeInfo(@TypeOf(F.layout)).@"fn".param_types[0].?;
const Error = std.mem.Allocator.Error;

pub const Layout = struct {
    item: F.ValueTypeId,
    /// Null when the item has no realized layout: the run can still be
    /// counted and viewed, but not subscripted or sliced from a start.
    stride: ?u32,
    backing: union(enum) {
        inline_array: u32,
        descriptor: struct { items: u32, count: u32 },
    },

    pub fn count(l: Layout, g: *G.Graph, base: G.Value) Error!G.Value {
        return switch (l.backing) {
            .inline_array => |n| g.emit(G.word, .{ .iconst = n }),
            .descriptor => |d| V.read(g, G.word, try V.itemAddress(g, base, d.count)),
        };
    }

    pub fn items(l: Layout, g: *G.Graph, base: G.Value) Error!G.Value {
        return switch (l.backing) {
            .inline_array => base,
            .descriptor => |d| V.read(g, .ptr, try V.itemAddress(g, base, d.items)),
        };
    }

    pub fn project(l: Layout, g: *G.Graph, base: G.Value) Error!Run {
        return .{ .items = try l.items(g, base), .count = try l.count(g, base), .layout = l };
    }
};

pub fn layout(types: Types, ty: F.ValueTypeId) ?Layout {
    const stored = V.layout(types, ty) orelse return null;
    return switch (F.layout(types, ty)) {
        .address => |value| layout(types, value),
        .string => .{ .item = .{ .source = .u8 }, .stride = 1, .backing = .{ .descriptor = .{ .items = 0, .count = 8 } } },
        // This projects the carrier, not the ownership obligation or its
        // consumption state. Taking or dropping items is a separate action.
        .item_run => layout(types, ty.withMode(.read_view)),
        .slice, .object, .copy_view => blk: {
            if (stored == .array) {
                const item: F.ValueTypeId = .{ .source = declAt(types, ty.source.namedIndex().?).fields[0].type };
                break :blk .{ .item = item, .stride = stored.array.item.size, .backing = .{ .inline_array = stored.array.count } };
            }
            const d = V.list(types, ty) orelse break :blk null;
            const stride = if (V.layout(types, d.item)) |element| element.bytes().size else null;
            break :blk .{ .item = d.item, .stride = stride, .backing = .{ .descriptor = .{ .items = d.items.offset, .count = d.count.offset } } };
        },
        else => null,
    };
}

/// A stable address derived by the place resolver, without evaluating an
/// index again or borrowing a field of a transport copy.
pub fn inlinePlace(body: *const F.Body, place: F.PlaceId) bool {
    return switch (body.place(place)) {
        .binding, .selection, .synthetic => true,
        .projected => |p| p.base == .place and p.step == .field and inlinePlace(body, p.base.place),
    };
}

pub fn byteList(types: Types, ty: F.ValueTypeId) bool {
    const d = V.list(types, ty) orelse return false;
    return d.item.source == .u8 and declAt(types, ty.source.namedIndex().?).fields.len == 4;
}

pub const Range = struct { start: ?G.Value = null, end: ?G.Value = null, inclusive: bool = false };
pub const Run = struct {
    items: G.Value,
    count: G.Value,
    layout: Layout,

    pub fn item(r: Run, g: *G.Graph, index: G.Value) Error!G.Value {
        const stride = try g.emit(G.word, .{ .iconst = r.layout.stride.? });
        const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, stride } } });
        return g.emit(.ptr, .{ .ptr_add = .{ r.items, offset } });
    }

    /// Normalize only after evaluating both bounds. The check tests the
    /// written end before one is added, and its panic reports the written range.
    pub fn checkedRange(r: Run, g: *G.Graph, bounds: Range, site: G.Site) Error!Run {
        if (bounds.start == null and bounds.end == null) return r;
        const stop = if (bounds.end) |end| if (bounds.inclusive)
            try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ end, try g.emit(G.word, .{ .iconst = 1 }) } } })
        else
            end else r.count;
        _ = try g.check(.{ .slice = .{ .count = r.count, .start = bounds.start, .end = bounds.end, .stop = stop, .inclusive = bounds.inclusive } }, site);
        const start = bounds.start orelse return .{ .items = r.items, .count = stop, .layout = r.layout };
        const count = try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ stop, start } } });
        return .{ .items = try r.item(g, start), .count = count, .layout = r.layout };
    }

    pub fn copyFrom(to: Run, g: *G.Graph, from: Run, fix: []const u8, at: G.Value) Error!void {
        std.debug.assert(std.meta.eql(to.layout.item, from.layout.item));
        const args = try g.a.dupe(G.Value, &.{
            to.items,                                              to.count,                                from.items, from.count,
            try g.emit(G.word, .{ .iconst = to.layout.stride.? }), try g.emit(.ptr, .{ .data_addr = fix }), at,
        });
        try g.effect(.{ .runtime_call = .{ .callee = .copy_run, .args = args } });
    }

    /// Write a non-owning run. A String has a non-null pointer even when
    /// empty, and its capacity is zero.
    pub fn view(r: Run, g: *G.Graph, types: Types, dest: F.ValueTypeId) Error!V.Home {
        const d = layout(types, dest).?;
        std.debug.assert(std.meta.eql(r.layout.item, d.item));
        const fields = d.backing.descriptor;
        const l = V.layout(types, dest).?;
        const shape = F.layout(types, dest);
        // Promotion only needs the slice layout in the non-compact graph.
        const stored: F.ValueTypeId = if (!g.compact_copies and shape == .slice) dest else .{ .source = .void };
        const home = try V.reserveTyped(g, l, stored);
        var items = r.items;
        if (shape == .string) {
            std.debug.assert(shape.string == .non_owning);
            try V.zeroBytes(g, home, l.bytes());
            const nonempty = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ r.count, try g.emit(G.word, .{ .iconst = 0 }) } } });
            items = try g.emit(.ptr, .{ .select = .{ .cond = nonempty, .yes = items, .no = try g.emit(.ptr, .{ .data_addr = "" }) } });
        }
        try V.write(g, try V.itemAddress(g, home, fields.items), items);
        try V.write(g, try V.itemAddress(g, home, fields.count), r.count);
        return .{ .address = home };
    }
};

/// A literal this long or longer is laid out once in the image's pool (`constant.Pool`),
/// however many bodies read it, inline it, or name the `const` String it is: a table
/// of data read in eight functions was eight copies. A shorter one stays with its body,
/// where a copy costs less than an object of its own (a symbol, its name, alignment).
const pooled_literal = 1024;

/// The address of a literal's bytes, NUL-terminated as a text's are.
fn literalBytes(g: *G.Graph, bytes: []const u8) Error!G.Op {
    if (bytes.len < pooled_literal) return .{ .data_addr = bytes };
    const stored = try g.a.alloc(u8, bytes.len + 1);
    @memcpy(stored[0..bytes.len], bytes);
    stored[bytes.len] = 0;
    return .{ .static_addr = .{ .bytes = stored, .alignment = 1 } };
}

/// A nonempty byte run on the taken edge of an exact length test. Its
/// literals share the first load. Only a prefix hit compares the rest.
pub const LiteralRun = struct {
    items: G.Value,
    head: G.Value,
    len: usize,

    const max_width = target.pointer_bits / 8;
    pub const inline_limit = 2 * max_width;

    pub fn begin(g: *G.Graph, items: G.Value, len: usize) Error!LiteralRun {
        std.debug.assert(len != 0);
        const width = std.math.floorPowerOfTwo(usize, @min(len, max_width));
        const lane: G.Ty = .{ .int = .{ .bits = @intCast(width * 8), .signed = false } };
        return .{ .items = items, .head = try V.read(g, lane, items), .len = len };
    }

    pub fn branch(run: LiteralRun, g: *G.Graph, bytes: []const u8, hit: G.Block, miss: G.Block) Error!void {
        std.debug.assert(bytes.len == run.len);
        const word = g.ty(run.head);
        const width = word.bytes();
        const prefix = try equalWord(g, run.head, bytes[0..width]);
        if (run.len == width) {
            g.end(.{ .branch = .{ .cond = prefix, .yes = hit, .no = miss } });
            return;
        }
        const tail = try g.block();
        g.end(.{ .branch = .{ .cond = prefix, .yes = tail, .no = miss } });
        g.begin(tail);
        const fits = if (run.len <= inline_limit) blk: {
            // The second load may overlap the first, but ends at the last byte.
            const offset = run.len - width;
            const value = try V.read(g, word, try V.itemAddress(g, run.items, offset));
            break :blk try equalWord(g, value, bytes[offset..]);
        } else blk: {
            const literal = try g.emit(.ptr, try literalBytes(g, bytes[width..]));
            const items = try V.itemAddress(g, run.items, width);
            const len = try g.emit(G.word, .{ .iconst = run.len - width });
            break :blk try V.equalByteRuns(g, items, literal, len);
        };
        g.end(.{ .branch = .{ .cond = fits, .yes = hit, .no = miss } });
    }

    fn equalWord(g: *G.Graph, word: G.Value, bytes: []const u8) Error!G.Value {
        const bits = std.mem.readVarInt(u64, bytes, if (target.little_endian) .little else .big);
        return V.equalLanes(g, word, try g.emit(g.ty(word), .{ .iconst = bits }));
    }
};

pub fn stringLiteral(g: *G.Graph, bytes: []const u8) Error!V.Home {
    // Each lane once, the pointer as a pointer: a word of zero under it would
    // keep promotion from making the literal's home values.
    const home = try V.slot(g, V.string_extent);
    try V.write(g, home, try g.emit(.ptr, try literalBytes(g, bytes)));
    try V.write(g, try V.itemAddress(g, home, 8), try g.emit(G.word, .{ .iconst = bytes.len }));
    try V.write(g, try V.itemAddress(g, home, V.string_cap_offset), try g.emit(G.word, .{ .iconst = 0 }));
    return .{ .address = home };
}

pub fn stringFromList(g: *G.Graph, types: Types, dest: F.ValueTypeId, buffer: G.Value) Error!V.Home {
    std.debug.assert(F.layout(types, dest).string == .owned);
    const l = V.layout(types, dest).?;
    const home = try V.reserve(g, l);
    try g.effect(.{ .runtime_call = .{ .callee = .string_from_list, .args = try g.a.dupe(G.Value, &.{ home, buffer }) } });
    return .{ .address = home };
}
