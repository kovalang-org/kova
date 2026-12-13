//! Types too big to make (`type-too-big`): a value of any type takes fewer than
//! `targets.max_size` bytes (a provisional limit). The checked
//! module's layouts (`checked.zig`'s `layOut`) stop at that size, and each type that reaches it
//! is reported once, where it is first too big: a declaration, or a type the source writes,
//! as `[4611686018427387904]u64` or `Many<[64]u8>`; never a type that only holds one already
//! reported, nor one made from a generic declaration's fields, which the instance written
//! stands for.

const Infos = @import("tables.zig").Infos;
const declAt = @import("../checked.zig").declAt;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const TypeInfo = @import("types.zig").TypeInfo;
const typeNameIn = @import("types.zig").typeNameIn;
const max_size = @import("../target.zig").max_size;

const limit = "2^50 bytes (1 PiB) or more, past any machine's memory, and no value may";
comptime {
    // The messages name the limit.
    std.debug.assert(max_size == 1 << 50);
}

/// Reports each type of `types`, laid out, that is too big (see the file's header). `infos`:
/// the checker's types, by the same index, with a nominal run per side.
pub fn report(arena: Allocator, diags: *diag.List, infos: Infos, declared: @import("tables.zig").Runs, types: C.Decls) !void {
    for (declared.start..types.len) |i| {
        if (C.tooBig(types, Type.ofNamed(@intCast(i)))) break;
    } else return;
    var s: Sizes = .{ .arena = arena, .diags = diags, .infos = infos, .declared = declared, .types = types, .states = try arena.alloc(State, types.len) };
    @memset(s.states, .unknown);
    for (0..types.len) |i| _ = try s.state(@intCast(i));
    // What nothing written places, as an instance a generic body makes or a C struct a body
    // names: the outermost, where it was first made, else at the module's first source.
    const inner = try arena.alloc(bool, types.len);
    @memset(inner, false);
    for (s.states, 0..) |st, i| if (st == .uncovered) {
        var parts = s.held(@intCast(i));
        while (parts.next()) |k| inner[k] = true;
    };
    for (s.states, inner, 0..) |st, held_, i| if (st == .uncovered and !held_) {
        const seen = infoAt(infos, i).seen orelse TypeInfo.Seen{ .src = infoAt(infos, if (declared.start < infos.len) declared.start else 0).src, .at = 0, .written = false };
        try s.tooBigError(@intCast(i), seen.src, seen.at);
        s.cover(@intCast(i));
    };
}

/// Of a type: not too big (or not yet known, `walking`, on a cycle of an erred module);
/// too big and reported, itself or a type it holds (`covered`); too big, and left to what
/// holds it (`uncovered`).
const State = enum { unknown, walking, fits, covered, uncovered };

const Sizes = struct {
    arena: Allocator,
    diags: *diag.List,
    infos: Infos,
    declared: @import("tables.zig").Runs,
    types: C.Decls,
    states: []State,

    fn state(s: *Sizes, i: u32) !State {
        switch (s.states[i]) {
            .unknown => {},
            .walking => return .fits,
            else => |st| return st,
        }
        if (!C.tooBig(s.types, Type.ofNamed(i))) {
            s.states[i] = .fits;
            return .fits;
        }
        s.states[i] = .walking;
        var covered = false;
        var parts = s.held(i);
        while (parts.next()) |k| if (try s.state(k) == .covered) {
            covered = true;
        };
        const info = infoAt(s.infos, i).*;
        const seen = info.seen;
        s.states[i] = .uncovered;
        if (covered) {
            s.states[i] = .covered;
        } else if (s.declared.contains(i)) {
            try s.tooBigError(i, info.src, info.name_start);
            s.cover(i);
        } else if (seen != null and seen.?.written) {
            try s.tooBigError(i, seen.?.src, seen.?.at);
            s.cover(i);
        }
        return s.states[i];
    }

    /// Marks `i`, reported, and what it holds that is left to it, covered.
    fn cover(s: *Sizes, i: u32) void {
        s.states[i] = .covered;
        var parts = s.held(i);
        while (parts.next()) |k| if (s.states[k] == .uncovered) s.cover(k);
    }

    fn held(s: *const Sizes, i: u32) Held {
        return .{ .d = declAt(s.types, i).* };
    }

    /// The named types `d` holds in place: those of its fields and its variants' fields
    /// but `indirect` ones, a `T!E`'s two sides each.
    const Held = struct {
        d: C.TypeDecl,
        variant: usize = 0,
        field: usize = 0,
        side: u2 = 0,

        fn next(h: *Held) ?u32 {
            while (true) {
                const fields = if (h.variant == 0) h.d.fields else h.d.variants.?[h.variant - 1].fields;
                if (h.field == fields.len) {
                    if (h.variant == (if (h.d.variants) |vs| vs.len else 0)) return null;
                    h.variant += 1;
                    h.field = 0;
                    continue;
                }
                const f = fields[h.field];
                const b = f.type.base();
                const t = if (!b.isUnion()) b else if (h.side == 0) b.unionValue().base() else b.unionError();
                if (b.isUnion() and h.side == 0) h.side = 1 else {
                    h.side = 0;
                    h.field += 1;
                }
                if (f.indirect) continue;
                return t.namedIndex() orelse continue;
            }
        }
    };

    /// The size of a value of `t`, as a message says it.
    fn sizeText(s: *const Sizes, t: Type) ![]const u8 {
        if (C.tooBig(s.types, t)) return "2^50 bytes or more";
        const n = C.sizeOf(s.types, t);
        return std.fmt.allocPrint(s.arena, "{d} byte{s}", .{ n, if (n == 1) "" else "s" });
    }

    fn tooBigError(s: *Sizes, i: u32, src: *const diag.Source, at: u32) !void {
        const d = declAt(s.types, i).*;
        const name = try typeNameIn(s.arena, s.infos, Type.ofNamed(i), src);
        if (d.c_record) |r| return s.diags.add(src, at, "type-too-big", try s.diags.print("`{s}` takes {d} bytes, {s}", .{ name, r.size, limit }), try s.diags.print("hold the pointer C hands over, `?Ptr<{s}>`", .{name}));
        if (d.array) |n| {
            const item = d.fields[0].type;
            const item_name = try typeNameIn(s.arena, s.infos, item, src);
            return s.diags.add(src, at, "type-too-big", try s.diags.print("`{s}` is {d} items of {s}, {s}", .{ name, n, try s.sizeText(item), limit }), try s.diags.print("hold so many items in a `List<{s}>`, which grows as the program runs", .{item_name}));
        }
        // Its biggest field, the first of that size, says what to change.
        var big: ?C.TypeDecl.Field = null;
        var big_variant: usize = 0;
        var big_index: usize = 0;
        var big_size: u64 = 0;
        for (0..1 + if (d.variants) |vs| vs.len else 0) |v| {
            const fields = if (v == 0) d.fields else d.variants.?[v - 1].fields;
            for (fields, 0..) |f, j| {
                const size = if (f.indirect) 8 else C.sizeOf(s.types, f.type);
                if (big != null and size <= big_size) continue;
                big = f;
                big_variant = v;
                big_index = j;
                big_size = size;
            }
        }
        const f = big orelse return s.diags.add(src, at, "type-too-big", try s.diags.print("`{s}` takes {s}", .{ name, limit }), null);
        const fields = if (big_variant == 0) d.fields else d.variants.?[big_variant - 1].fields;
        const field = if (big_variant == 0) try s.diags.print("`{s}`", .{f.name}) else try s.diags.print("`{s}` of `{s}`", .{ f.name, d.variants.?[big_variant - 1].name });
        const message = try s.diags.print("`{s}` takes {s}: its biggest field, {s}, {f}, takes {s}", .{ name, limit, field, diag.an(try typeNameIn(s.arena, s.infos, f.type, src)), try s.sizeText(f.type) });
        // The fix edits the field where it is written: of an instance, in its generic
        // declaration, as `items: [100000000000000]T`.
        const g = infoAt(s.infos, i).generic orelse i;
        const decl = infoAt(s.infos, g).*;
        const written = (if (big_variant == 0) decl.fields else decl.variants.?[big_variant - 1].fields)[big_index].type;
        const where = if (g == i) field else try s.diags.print("{s}, where `{s}` declares it,", .{ field, try typeNameIn(s.arena, s.infos, Type.ofNamed(g), src) });
        const array = if (f.indirect) null else if (written.base().namedIndex()) |k| if (infoAt(s.infos, k).array != null) infoAt(s.infos, k).fields[0].type else null else null;
        // A level of a tree, as `a: L46, b: L46`, holds two or more of one type.
        var same: usize = 0;
        for (fields) |o| same += @intFromBool(!o.indirect and o.type == f.type);
        const fix = if (array) |item|
            try s.diags.print("make {s} a `List<{s}>`, which grows as the program runs", .{ where, try typeNameIn(s.arena, s.infos, item, src) })
        else if (same > 1)
            try s.diags.print("hold {s} `indirect`, on the heap; a tree is one type that holds its branches through `indirect` fields, not a type for each level", .{where})
        else
            try s.diags.print("hold {s} `indirect`, on the heap", .{where});
        try s.diags.add(src, at, "type-too-big", message, fix);
    }
};
