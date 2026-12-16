//! Compiler-supplied leaf entries. Recipes consume realized private ABI inputs.
const std = @import("std");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const targets = @import("../target.zig");

pub const Math = enum {
    abs,
    sqrt,
    floor,
    ceil,
    round,
    round_even,
    trunc,
    copysign,
    fma,
    is_nan,
    is_inf,
    is_finite,

    pub fn arity(op: Math) usize {
        return switch (op) {
            .copysign => 2,
            .fma => 3,
            else => 1,
        };
    }

    fn libm(op: Math, lane: G.Ty) ?G.Runtime {
        const single = lane == .f32;
        return switch (op) {
            .floor => if (single) .libm_floorf else .libm_floor,
            .ceil => if (single) .libm_ceilf else .libm_ceil,
            .round => if (single) .libm_roundf else .libm_round,
            .round_even => if (single) .libm_rintf else .libm_rint,
            .trunc => if (single) .libm_truncf else .libm_trunc,
            .fma => if (single) .libm_fmaf else .libm_fma,
            else => null,
        };
    }
};

pub const Recipe = union(enum) {
    vector: Vector,
    run: G.Runtime,
    math: struct { op: Math, lane: G.Ty },
    endian: struct { read: bool, big: bool, lane: G.Ty },
    /// `math::rotate_left(x, n)` or `rotate_right` of an integer lane: one rotate.
    rotate: struct { left: bool, lane: G.Ty },
};

pub fn body(a: std.mem.Allocator, types: V.Types, shape: G.Shape, result: F.ValueTypeId, recipe: Recipe, sanitize: G.Sanitizer, checks: bool) !G.Graph {
    var g = try G.Graph.init(a, shape);
    g.sanitize = sanitize;
    g.checks = checks;
    const first: G.Value = @fromBackingInt(0);
    const second: G.Value = @fromBackingInt(1);
    const at: G.Value = @fromBackingInt(@intCast(shape.params.len));
    switch (recipe) {
        .vector => |spec| g.end(.{ .ret = try spec.emit(&g, types, result, at) }),
        .math => |spec| g.end(.{ .ret = try scalarMath(&g, spec.op, spec.lane, &.{ first, second, @fromBackingInt(2) }) }),
        .rotate => |spec| g.end(.{ .ret = try arithmetic(&g, spec.lane, if (spec.left) .rotl else .rotr, first, second) }),
        .run => |rt| {
            const data = try V.read(&g, .ptr, first);
            const count = try V.read(&g, G.word, try V.itemAddress(&g, first, 8));
            const args = if (rt == .utf8_decode)
                try a.dupe(G.Value, &.{ data, count, second, at })
            else
                try a.dupe(G.Value, &.{ data, count, at });
            g.end(.{ .ret = try g.emit(shape.result.?, .{ .runtime_call = .{ .callee = rt, .args = args } }) });
        },
        // One load or store of the whole field, at any alignment, its bytes swapped for
        // the order the target doesn't have; a read checks the count first. Spliced
        // where the count is known, the check goes at selection (`exactCount`).
        .endian => |spec| {
            const swap = spec.big == targets.little_endian;
            if (spec.read) {
                const count = try V.read(&g, G.word, try V.itemAddress(&g, first, 8));
                _ = try g.check(.{ .byte_order = .{ .count = count, .width = spec.lane.bytes() } }, inherited);
                const bits = try V.read(&g, spec.lane, try V.read(&g, .ptr, first));
                g.end(.{ .ret = if (swap) try g.emit(spec.lane, .{ .byte_swap = bits }) else bits });
            } else {
                try V.write(&g, first, if (swap) try g.emit(spec.lane, .{ .byte_swap = second }) else second);
                g.end(.{ .ret = null });
            }
        },
    }
    return g;
}

const inherited: G.Site = .{ .file = "", .line = 0, .col = 0, .inherited = true };

fn arithmetic(g: *G.Graph, ty: G.Ty, op: G.Arithmetic, a: G.Value, b: G.Value) !G.Value {
    return g.emit(ty, .{ .arithmetic = .{ .op = op, .operands = .{ a, b } } });
}

fn compare(g: *G.Graph, op: G.Comparison, a: G.Value, b: G.Value) !G.Value {
    return g.emit(.bool_, .{ .compare = .{ .op = op, .operands = .{ a, b } } });
}

fn scalarMath(g: *G.Graph, op: Math, lane: G.Ty, args: []const G.Value) !G.Value {
    const x = args[0];
    if (lane == .int) {
        std.debug.assert(op == .abs and lane.int.signed);
        const zero = try g.emit(lane, .{ .iconst = 0 });
        const negative = try g.block();
        const nonnegative = try g.block();
        const done = try g.blockWith(&.{lane});
        g.end(.{ .branch = .{ .cond = try compare(g, .lt, x, zero), .yes = negative, .no = nonnegative } });
        g.begin(negative);
        const check = try g.check(.{ .fits = .{ .op = .sub, .operands = .{ zero, x } } }, inherited);
        const abs = try g.emit(lane, .{ .arithmetic = .{ .op = .sub, .operands = .{ zero, x }, .checked_at = check } });
        try g.jumpWith(done, &.{abs});
        g.begin(nonnegative);
        try g.jumpWith(done, &.{x});
        g.begin(done);
        return g.param(done, 0);
    }
    if (op == .sqrt) return g.emit(lane, .{ .float_sqrt = x });
    if (op.libm(lane)) |rt| return g.emit(lane, .{ .runtime_call = .{ .callee = rt, .args = try g.a.dupe(G.Value, args[0..op.arity()]) } });

    // Classify and manipulate the bits without quieting a NaN or changing its payload.
    const raw = lane.floatBits();
    const sign: u64 = @as(u64, 1) << @intCast(raw.int.bits - 1);
    const x_bits = try g.emit(raw, .{ .bitcast = x });
    const magnitude = try arithmetic(g, raw, .bit_and, x_bits, try g.emit(raw, .{ .iconst = sign - 1 }));
    switch (op) {
        .abs => return g.emit(lane, .{ .bitcast = magnitude }),
        .copysign => {
            const y = try g.emit(raw, .{ .bitcast = args[1] });
            const y_sign = try arithmetic(g, raw, .bit_and, y, try g.emit(raw, .{ .iconst = sign }));
            return g.emit(lane, .{ .bitcast = try arithmetic(g, raw, .bit_or, magnitude, y_sign) });
        },
        .is_nan, .is_inf, .is_finite => {
            const infinity = try g.emit(raw, .{ .iconst = if (lane == .f32) 0x7f80_0000 else 0x7ff0_0000_0000_0000 });
            return compare(g, switch (op) {
                .is_nan => .gt,
                .is_inf => .eq,
                .is_finite => .lt,
                else => unreachable,
            }, magnitude, infinity);
        },
        else => unreachable,
    }
}

pub const Vector = struct {
    op: Op,
    lanes: V.Lanes,
    name: []const u8,
    lane_name: []const u8,

    pub const Op = enum {
        load,
        load_padded,
        store,
        store_partial,
        lanes_below,
        filled,
        sum,
        min,
        max,
        count,
        any,
        all,
        first,
        lane_abs,
        lane_sqrt,
        lane_floor,
        lane_ceil,
        lane_round,
        lane_trunc,
        lane_copysign,
        lane_fma,
        lane_min,
        lane_max,
        lane_saturating_add,
        lane_saturating_sub,

        pub fn laneMath(op: Op) ?Math {
            return switch (op) {
                .lane_abs => .abs,
                .lane_sqrt => .sqrt,
                .lane_floor => .floor,
                .lane_ceil => .ceil,
                .lane_round => .round,
                .lane_trunc => .trunc,
                .lane_copysign => .copysign,
                .lane_fma => .fma,
                else => null,
            };
        }
    };

    fn checkLength(v: Vector, g: *G.Graph, count: G.Value, at: G.Value) !void {
        // The runtime only checks the count. Actual reads and writes are in
        // the graph so the sanitizer sees each lane access at its width.
        const operation: u64 = switch (v.op) {
            .load => 0,
            .load_padded => 1,
            .store => 2,
            .store_partial => 3,
            .lanes_below => 4,
            else => unreachable,
        };
        try g.effect(.{ .runtime_call = .{ .callee = .vector_length, .args = try g.a.dupe(G.Value, &.{
            try word(g, operation), try g.emit(.ptr, .{ .data_addr = v.name }), try word(g, v.lanes.count), count, at,
        }) } });
    }

    fn transfer(v: Vector, g: *G.Graph, at: G.Value) !void {
        const writing = v.op == .store or v.op == .store_partial;
        const padded = v.op == .load_padded;
        const vector: G.Value = @fromBackingInt(0);
        const descriptor: G.Value = @fromBackingInt(1);
        const count = try runCount(g, descriptor);
        try v.checkLength(g, count, at);
        const items = try V.read(g, .ptr, descriptor);
        // Pre-fill a padded result, then overwrite just the existing items.
        if (padded) for (0..v.lanes.count) |i| try v.lanes.writeLane(g, vector, i, @fromBackingInt(2));
        const tail = padded or v.op == .store_partial;
        const done = if (tail) try g.block() else null;
        for (0..v.lanes.count) |i| {
            if (done) |end| {
                const lane_block = try g.block();
                g.end(.{ .branch = .{ .cond = try compare(g, .lt, try word(g, i), count), .yes = lane_block, .no = end } });
                g.begin(lane_block);
            }
            const source, const dest = if (writing) .{ vector, items } else .{ items, vector };
            try v.lanes.writeLane(g, dest, i, try v.lanes.readLane(g, source, i));
        }
        if (done) |end| {
            g.end(.{ .jump = .{ .to = end } });
            g.begin(end);
        }
    }

    fn reduce(v: Vector, g: *G.Graph, base: G.Value, at: G.Value) !G.Value {
        const sum = v.op == .sum;
        if (sum and v.lanes.lane == .int and v.lanes.lane.int.bits == 64) {
            const wide = try g.emit(G.word, .{ .runtime_call = .{ .callee = .vector_sum_wide, .args = try g.a.dupe(G.Value, &.{
                base,                                       try word(g, v.lanes.count), try g.emit(.bool_, .{ .iconst = @intFromBool(v.lanes.lane.int.signed) }),
                try g.emit(.ptr, .{ .data_addr = v.name }), at,
            }) } });
            return g.emit(v.lanes.lane, .{ .convert = wide });
        }
        const total: G.Ty = if (sum and v.lanes.lane == .int) .{ .int = .{ .bits = 64, .signed = v.lanes.lane.int.signed } } else v.lanes.lane;
        var lanes: [32]G.Value = undefined;
        for (lanes[0..v.lanes.count], 0..) |*out, i| {
            const item = try v.lanes.readLane(g, base, i);
            out.* = if (sum and v.lanes.lane == .int) try g.emit(total, .{ .convert = item }) else item;
        }
        var half: usize = v.lanes.count / 2;
        while (half != 0) : (half /= 2) {
            for (lanes[0..half], lanes[half..][0..half]) |*x, y| {
                x.* = if (sum) try arithmetic(g, total, .add, x.*, y) else try minMax(g, v.lanes.lane, v.op == .min, x.*, y);
            }
        }
        return lanes[0];
    }

    fn maskResult(v: Vector, g: *G.Graph, types: V.Types, result: F.ValueTypeId, base: G.Value) !?G.Value {
        var count = try word(g, 0);
        const zero = try g.emit(v.lanes.lane, .{ .iconst = 0 });
        var first = count;
        // Overwrite a candidate in reverse order so the lowest true lane wins.
        for (0..v.lanes.count) |offset| {
            const i = v.lanes.count - 1 - offset;
            const on = try compare(g, .ne, try v.lanes.readLane(g, base, i), zero);
            count = try arithmetic(g, G.word, .add, count, try g.emit(G.word, .{ .convert = on }));
            if (v.op == .first) first = try choose(g, G.word, on, try word(g, i), first);
        }
        return switch (v.op) {
            .count => count,
            .all => try compare(g, .eq, count, try word(g, v.lanes.count)),
            .any => try compare(g, .ne, count, try word(g, 0)),
            .first => blk: {
                const some = try compare(g, .ne, count, try word(g, 0));
                const home = try V.optionalLane(g, types, result, .{ .condition = some }, .{ .value = first });
                try V.install(g, types, result, @fromBackingInt(0), .{ .type = result, .repr = .{ .object = home } });
                break :blk null;
            },
            else => unreachable,
        };
    }

    fn emit(v: Vector, g: *G.Graph, types: V.Types, result: F.ValueTypeId, at: G.Value) !?G.Value {
        const first: G.Value = @fromBackingInt(0);
        const second: G.Value = @fromBackingInt(1);
        switch (v.op) {
            .load, .load_padded, .store, .store_partial => try v.transfer(g, at),
            .filled => for (0..v.lanes.count) |i| try v.lanes.writeLane(g, first, i, second),
            .lanes_below => {
                try v.checkLength(g, second, at);
                for (0..v.lanes.count) |i| try v.lanes.writeLane(g, first, i, try maskBits(g, v.lanes.lane, try compare(g, .lt, try word(g, i), second)));
            },
            .min, .max, .sum => return try v.reduce(g, first, at),
            .any, .all, .count, .first => return v.maskResult(g, types, result, if (v.op == .first) second else first),
            .lane_saturating_add, .lane_saturating_sub => for (0..v.lanes.count) |i| {
                const x = try v.lanes.readLane(g, second, i);
                const y = try v.lanes.readLane(g, @fromBackingInt(2), i);
                try v.lanes.writeLane(g, first, i, try saturating(g, v.lanes.lane, v.op == .lane_saturating_add, x, y));
            },
            else => {
                const math = v.op.laneMath();
                if (math == .abs and v.lanes.lane == .int and g.checks) {
                    // Find a MIN lane before constructing any result. With checks
                    // off, `scalarMath` wraps a MIN lane's magnitude to MIN.
                    const bad = try g.block();
                    const min = try g.emit(v.lanes.lane, .{ .iconst = @truncate(@as(u128, @bitCast(v.lanes.lane.int.min()))) });
                    const pass = try g.block();
                    for (0..v.lanes.count) |i| {
                        const last = i + 1 == v.lanes.count;
                        const next = if (last) pass else try g.block();
                        g.end(.{ .branch = .{ .cond = try compare(g, .eq, try v.lanes.readLane(g, second, i), min), .yes = bad, .no = next } });
                        if (!last) g.begin(next);
                    }
                    g.begin(bad);
                    g.end(.{ .panic = .{ .site = inherited, .reason = .{ .message = try std.fmt.allocPrint(g.a, "integer overflow: `simd::abs` of a lane of `{s}.MIN`, whose magnitude no `{s}` holds", .{ v.lane_name, v.lane_name }) } } });
                    g.begin(pass);
                }
                for (0..v.lanes.count) |i| {
                    var args: [3]G.Value = undefined;
                    for (args[0..if (math) |op| op.arity() else 2], 1..) |*arg, j| arg.* = try v.lanes.readLane(g, @fromBackingInt(@intCast(j)), i);
                    const value = if (math) |op| try scalarMath(g, op, v.lanes.lane, &args) else try minMax(g, v.lanes.lane, v.op == .lane_min, args[0], args[1]);
                    try v.lanes.writeLane(g, first, i, value);
                }
            },
        }
        return null;
    }
};

fn word(g: *G.Graph, n: u64) !G.Value {
    return g.emit(G.word, .{ .iconst = n });
}

fn runCount(g: *G.Graph, descriptor: G.Value) !G.Value {
    return V.read(g, G.word, try V.itemAddress(g, descriptor, 8));
}

fn maskBits(g: *G.Graph, lane: G.Ty, bit: G.Value) !G.Value {
    return arithmetic(g, lane, .sub, try g.emit(lane, .{ .iconst = 0 }), try g.emit(lane, .{ .convert = bit }));
}

fn choose(g: *G.Graph, lane: G.Ty, cond: G.Value, yes: G.Value, no: G.Value) !G.Value {
    const set = try g.block();
    const keep = try g.block();
    const done = try g.blockWith(&.{lane});
    g.end(.{ .branch = .{ .cond = cond, .yes = set, .no = keep } });
    g.begin(set);
    try g.jumpWith(done, &.{yes});
    g.begin(keep);
    try g.jumpWith(done, &.{no});
    g.begin(done);
    return g.param(done, 0);
}

/// `x + y` or `x - y` held at the lane type's bounds. The wrapped result
/// is exact unless the operation overflowed, which its sign bits reveal.
fn saturating(g: *G.Graph, lane: G.Ty, add: bool, x: G.Value, y: G.Value) !G.Value {
    const int = lane.int;
    const wrapped = try arithmetic(g, lane, if (add) .add else .sub, x, y);
    const min = try g.emit(lane, .{ .iconst = @truncate(@as(u128, @bitCast(int.min()))) });
    const max = try g.emit(lane, .{ .iconst = @truncate(@as(u128, @bitCast(int.max()))) });
    if (!int.signed) {
        // Unsigned: an add wraps below its first operand, a sub borrows.
        const over = try compare(g, .lt, if (add) wrapped else x, if (add) x else y);
        return choose(g, lane, over, if (add) max else min, wrapped);
    }
    // Signed: overflow leaves a result whose sign differs from `x`'s while
    // the operands' signs agree (add) or differ (sub).
    const zero = try g.emit(lane, .{ .iconst = 0 });
    const away = try arithmetic(g, lane, .bit_xor, x, wrapped);
    const operands = try arithmetic(g, lane, .bit_xor, x, y);
    const flips = if (add)
        try arithmetic(g, lane, .bit_and, away, try arithmetic(g, lane, .bit_xor, y, wrapped))
    else
        try arithmetic(g, lane, .bit_and, away, operands);
    const over = try compare(g, .lt, flips, zero);
    const bound = try choose(g, lane, try compare(g, .lt, x, zero), min, max);
    return choose(g, lane, over, bound, wrapped);
}

fn minMax(g: *G.Graph, lane: G.Ty, min: bool, x: G.Value, y: G.Value) !G.Value {
    // Both operations first choose x on an ordered comparison; only the
    // comparison's direction and tie rule differ. On an unordered pair,
    // a lone NaN wins; with two NaNs min takes y, max x.
    const ordered = try compare(g, if (min) .le else .gt, x, y);
    if (!lane.isFloat()) return choose(g, lane, ordered, x, y);
    const nan_side = if (min) y else x;
    const other = if (min) x else y;
    const lone = try scalarMath(g, .is_nan, lane, &.{other});
    const prefer_nan = try scalarMath(g, .is_nan, lane, &.{nan_side});
    const result = try choose(g, lane, ordered, x, y);
    const with_other = try choose(g, lane, lone, other, result);
    return choose(g, lane, prefer_nan, nan_side, with_other);
}

pub const Operator = union(enum) { compare: G.Comparison, arithmetic: G.Arithmetic };
const Repr = @FieldType(V.Value, "repr");

pub fn vectorBinary(g: *G.Graph, types: V.Types, result: F.ValueTypeId, op: Operator, x: V.Value, y: V.Value, site: G.Site) !Repr {
    const inputs = V.lanes(x.type.source).?;
    const outputs = V.lanes(result.source).?;
    const home = try V.freshHome(g, types, result, .binding);
    for (0..inputs.count) |i| {
        const a = try inputs.readLane(g, V.address(x), i);
        const b = try inputs.readLane(g, V.address(y), i);
        const lane = switch (op) {
            .compare => |c| try maskBits(g, outputs.lane, try compare(g, c, a, b)),
            .arithmetic => |code| blk: {
                const checked_at = if (code == .shl or code == .shr)
                    try g.check(.{ .unsigned_limit = .{ .value = b, .bound = inputs.lane.int.bits - 1 } }, site)
                else
                    null;
                break :blk try g.emit(inputs.lane, .{ .arithmetic = .{ .op = code, .operands = .{ a, b }, .checked_at = checked_at } });
            },
        };
        try outputs.writeLane(g, home.address, i, lane);
    }
    return .{ .object = home };
}

pub fn vectorSelect(g: *G.Graph, types: V.Types, result: F.ValueTypeId, mask: V.Value, yes: V.Value, no: V.Value) !Repr {
    const lanes = V.lanes(result.source).?;
    const bits = V.lanes(mask.type.source).?;
    const zero = try g.emit(bits.lane, .{ .iconst = 0 });
    const home = try V.freshHome(g, types, result, .binding);
    for (0..lanes.count) |i| {
        const cond = try compare(g, .ne, try bits.readLane(g, V.address(mask), i), zero);
        const x = try lanes.readLane(g, V.address(yes), i);
        const y = try lanes.readLane(g, V.address(no), i);
        try lanes.writeLane(g, home.address, i, try choose(g, lanes.lane, cond, x, y));
    }
    return .{ .object = home };
}

pub fn vectorUnary(g: *G.Graph, types: V.Types, result: F.ValueTypeId, input: V.Value, op: enum { negate, bit_not }) !Repr {
    const lanes = V.lanes(result.source).?;
    const home = try V.freshHome(g, types, result, .binding);
    for (0..lanes.count) |i| {
        const lane = try lanes.readLane(g, V.address(input), i);
        try lanes.writeLane(g, home.address, i, switch (op) {
            .negate => try flipSign(g, lane),
            .bit_not => try bitNot(g, lane),
        });
    }
    return .{ .object = home };
}

pub fn flipSign(g: *G.Graph, value: G.Value) !G.Value {
    const ty = g.ty(value);
    const raw = ty.floatBits();
    const bits = try g.emit(raw, .{ .bitcast = value });
    const sign = try g.emit(raw, .{ .iconst = @as(u64, 1) << @intCast(raw.int.bits - 1) });
    return g.emit(ty, .{ .bitcast = try arithmetic(g, raw, .bit_xor, bits, sign) });
}

pub fn bitNot(g: *G.Graph, value: G.Value) !G.Value {
    const ty = g.ty(value);
    const mask = try g.emit(ty, .{ .iconst = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - ty.int.bits) });
    return arithmetic(g, ty, .bit_xor, value, mask);
}
