//! Switch to table: a body whose every path returns constants chosen by one
//! input key, as a `match` on an enum whose arms return literal records or
//! scalars, reads its result from a read-only table instead. The body is
//! evaluated once for every key larger than the constants it compares the key
//! with and once for each key up to them; its new form reads the key, clamps
//! it to the rows and reads each part of the result that differs between
//! rows from that part's array. The new body is small enough to splice, so a caller that reads
//! one field reads one table entry, and promotion takes the result home.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const A = std.mem.Allocator;

/// Bounds: instructions evaluated over all keys, the largest key, the result
/// home's bytes, the slot bytes the evaluation tracks, and the table.
const fuel_limit = 16 * 1024;
const max_key = 255;
const max_home = 256;
const max_slot_bytes = 4096;
const max_table = 8 * 1024;

/// A cheap screen: no call, check or panic, and at least two tests.
pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.shape.foreign or g.sanitize != .none or g.trace != .none) return false;
    if (g.insts.items.len > fuel_limit) return false;
    var tests: u32 = 0;
    for (g.blocks.items) |b| switch (b.term orelse continue) {
        .switch_ => tests += 2,
        .branch => tests += 1,
        .check, .panic => return false,
        else => {},
    };
    if (tests < 2) return false;
    for (g.insts.items) |inst| if (!evaluable(inst.op)) return false;
    return true;
}

fn evaluable(op: G.Op) bool {
    return switch (op) {
        .iconst, .fconst, .pnull, .slot_addr, .ptr_add, .data_addr, .load, .store, .mem_copy, .mem_fill, .lifetime, .convert, .bitcast, .arithmetic, .compare, .select => true,
        else => false,
    };
}

/// The new body, or null when the body is not one key's table.
pub fn run(a: A, ix: *const Ix.Index, result_home: bool, count: *u32) A.Error!?G.Graph {
    const out = tabulate(a, ix.g, result_home) catch |err| switch (err) {
        error.Bail => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (out != null) count.* += 1;
    return out;
}

/// A value during evaluation. `key` is a key larger than every constant the
/// body compares it with (the default path): an equality test or an
/// unsigned order against a constant decides on it.
const Abs = union(enum) {
    unset,
    int: u64,
    key,
    /// The address of literal text `texts[i]`.
    text: u16,
    /// An address in a tracked region (the result home, or a slot) or, at
    /// `region` = `regions() + i`, into input `i`.
    addr: struct { region: u32, offset: u32 },
};

/// A byte of a tracked region: unwritten, a value, or byte `k` of a text's
/// address.
const Byte = packed struct(u32) {
    kind: enum(u2) { undef, value, text } = .undef,
    k: u3 = 0,
    pad: u3 = 0,
    value: u8 = 0,
    text: u16 = 0,
};

const Lane = struct { offset: u32, bytes: u32, ty: ?G.Ty };
/// The key: an unsigned scalar input, or one read at `offset` of an input address.
const KeySource = struct { param: u32, offset: ?u32, ty: G.Ty };
/// One evaluation's result: the result home's bytes, or the returned lanes.
const Row = union(enum) { home: []const Byte, value: [G.Leaves.max]Abs };

const Bail = error{Bail} || A.Error;

const Eval = struct {
    g: *const G.Graph,
    a: A,
    vals: []Abs,
    mem: []Byte,
    /// Region 0 is the result home; region `1 + s` slot `s`.
    starts: []u32,
    sizes: []u32,
    result_home: bool,
    fuel: usize = fuel_limit,
    key_source: ?KeySource = null,
    /// This evaluation's key; null for every key the body doesn't test.
    key: ?u64 = null,
    /// The largest constant the default path compares the key with.
    top: ?u64 = null,
    /// What the result home's writes cover, over every evaluation.
    lanes: std.ArrayList(Lane) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
    returned: [G.Leaves.max]Abs = @splat(.unset),
    /// The result home was written in this evaluation: the key is read
    /// first, as the new body reads it, in case the home overlaps its input.
    wrote_home: bool = false,

    fn regions(e: *const Eval) u32 {
        return @intCast(e.starts.len);
    }

    fn get(e: *Eval, v: G.Value) Bail!Abs {
        const i = n(v);
        if (i < e.g.shape.inputs()) {
            if (e.result_home and i == 0) return .{ .addr = .{ .region = 0, .offset = 0 } };
            const ty = e.g.ty(v);
            if (ty == .ptr) return .{ .addr = .{ .region = e.regions() + i, .offset = 0 } };
            return e.keyValue(.{ .param = i, .offset = null, .ty = ty });
        }
        const x = e.vals[i];
        if (x == .unset) return error.Bail;
        return x;
    }

    fn keyValue(e: *Eval, source: KeySource) Bail!Abs {
        if (source.ty != .int or source.ty.int.signed or e.wrote_home) return error.Bail;
        if (e.key_source) |known| {
            if (!std.meta.eql(known, source)) return error.Bail;
        } else e.key_source = source;
        return if (e.key) |k| .{ .int = k } else .key;
    }

    fn int(e: *Eval, v: G.Value) Bail!u64 {
        return switch (try e.get(v)) {
            .int => |x| x,
            else => error.Bail,
        };
    }

    fn spend(e: *Eval, count: usize) Bail!void {
        if (count > e.fuel) return error.Bail;
        e.fuel -= count;
    }

    /// The tracked bytes at `addr`, or null for an input's.
    fn bytesAt(e: *Eval, addr: Abs, len: u32) Bail!?[]Byte {
        const at = switch (addr) {
            .addr => |x| x,
            else => return error.Bail,
        };
        if (at.region >= e.regions()) return null;
        if (@as(u64, at.offset) + len > e.sizes[at.region]) return error.Bail;
        return e.mem[e.starts[at.region] + at.offset ..][0..len];
    }

    fn written(e: *Eval, addr: Abs, bytes: u32, ty: ?G.Ty) Bail!void {
        if (addr.addr.region != 0) return;
        e.wrote_home = true;
        for (e.lanes.items) |l| if (l.offset == addr.addr.offset and l.bytes == bytes) return;
        try e.lanes.append(e.a, .{ .offset = addr.addr.offset, .bytes = bytes, .ty = ty });
    }

    /// A copy or fill writes untyped bytes: aligned lanes of up to a word.
    fn writtenBytes(e: *Eval, addr: Abs, bytes: u32) Bail!void {
        var at: u32 = 0;
        while (at < bytes) {
            const width = laneWidth(addr.addr.offset + at, bytes - at);
            try e.written(.{ .addr = .{ .region = addr.addr.region, .offset = addr.addr.offset + at } }, width, null);
            at += width;
        }
    }

    fn text(e: *Eval, bytes: []const u8) Bail!u16 {
        for (e.texts.items, 0..) |t, i| if (std.mem.eql(u8, t, bytes)) return @intCast(i);
        if (e.texts.items.len == std.math.maxInt(u16)) return error.Bail;
        try e.texts.append(e.a, bytes);
        return @intCast(e.texts.items.len - 1);
    }

    /// Evaluate the body for `key`.
    fn output(e: *Eval) Bail!Row {
        try e.run();
        return if (e.result_home) .{ .home = try e.a.dupe(Byte, e.mem[0..e.sizes[0]]) } else .{ .value = e.returned };
    }

    fn run(e: *Eval) Bail!void {
        @memset(e.mem, .{});
        @memset(e.vals, .unset);
        e.wrote_home = false;
        var b: G.Block = .entry;
        while (true) {
            const basic = e.g.basic(b);
            try e.spend(basic.count + 1);
            for (e.g.insts.items[basic.start..][0..basic.count]) |inst| try e.step(inst);
            switch (basic.term.?) {
                .jump => |j| {
                    const params = e.g.basic(j.to).params;
                    var args: [G.max_params]Abs = undefined;
                    for (j.args, 0..) |arg, i| args[i] = try e.get(arg);
                    for (0..params.len) |i| e.vals[params.start + i] = args[i];
                    b = j.to;
                },
                .branch => |br| b = if (try e.int(br.cond) != 0) br.yes else br.no,
                .switch_ => |sw| switch (try e.get(sw.value)) {
                    .int => |x| b = for (sw.keys, 0..) |k, i| {
                        if (k == x) break sw.targets[i];
                    } else sw.default(),
                    .key => {
                        for (sw.keys) |k| _ = try e.tested(k);
                        b = sw.default();
                    },
                    else => return error.Bail,
                },
                .ret => |r| {
                    if (e.result_home) {
                        if (r != null and r.? != @as(G.Value, @fromBackingInt(0))) return error.Bail;
                    } else e.returned[0] = try e.get(r orelse return error.Bail);
                    return;
                },
                .ret_lanes => |values| {
                    for (values, e.returned[0..values.len]) |v, *x| x.* = try e.get(v);
                    return;
                },
                .check, .panic => return error.Bail,
            }
        }
    }

    /// A constant the default path compares the key with: every key up to
    /// it is a row of its own. Null when the key can't reach it: then the
    /// key is less.
    fn tested(e: *Eval, k: u64) Bail!?void {
        if (e.key != null) return {};
        const source = e.key_source orelse return error.Bail;
        if (k > source.ty.int.mask()) return null;
        if (k > max_key) return error.Bail;
        e.top = @max(e.top orelse 0, k);
        return {};
    }

    fn step(e: *Eval, inst: G.Inst) Bail!void {
        const out: Abs = switch (inst.op) {
            .iconst, .fconst => |x| .{ .int = x },
            .pnull => .{ .int = 0 },
            .slot_addr => |s| .{ .addr = .{ .region = 1 + n(s), .offset = 0 } },
            .data_addr => |bytes| .{ .text = try e.text(bytes) },
            // What a slot held before its extent begins or after it ends is
            // no value.
            .lifetime => |l| {
                const at = 1 + n(l.slot);
                @memset(e.mem[e.starts[at]..][0..e.sizes[at]], .{});
                return;
            },
            .ptr_add => |p| switch (try e.get(p[0])) {
                .addr => |x| .{ .addr = .{ .region = x.region, .offset = std.math.cast(u32, @as(u64, x.offset) + try e.int(p[1])) orelse return error.Bail } },
                else => return error.Bail,
            },
            .load => |l| try e.load(try e.get(l.pointer), e.g.ty(inst.result.?)),
            .store => |s| {
                const addr = try e.get(s.pointer);
                const ty = e.g.ty(s.value);
                const dest = try e.bytesAt(addr, ty.bytes()) orelse return error.Bail;
                try put(dest, try e.get(s.value));
                try e.written(addr, ty.bytes(), ty);
                return;
            },
            .mem_copy => |c| {
                const src = try e.bytesAt(try e.get(c.src), c.bytes) orelse return error.Bail;
                const dest_addr = try e.get(c.dest);
                const dest = try e.bytesAt(dest_addr, c.bytes) orelse return error.Bail;
                std.mem.copyForwards(Byte, dest, src);
                try e.writtenBytes(dest_addr, c.bytes);
                return;
            },
            .mem_fill => |f| {
                const dest_addr = try e.get(f.dest);
                const dest = try e.bytesAt(dest_addr, f.bytes) orelse return error.Bail;
                const byte = try e.int(f.byte);
                @memset(dest, .{ .kind = .value, .value = @truncate(byte) });
                try e.writtenBytes(dest_addr, f.bytes);
                return;
            },
            .convert => |v| try convert(try e.get(v), e.g.ty(v), e.g.ty(inst.result.?)),
            .bitcast => |v| switch (try e.get(v)) {
                .int => |x| .{ .int = canonical(e.g.ty(inst.result.?), x) },
                .text => |t| .{ .text = t },
                else => return error.Bail,
            },
            .arithmetic => |x| .{ .int = try arithmetic(x.op, try e.int(x.operands[0]), try e.int(x.operands[1]), e.g.ty(inst.result.?)) },
            .compare => |c| try e.compare(c, e.g.ty(c.operands[0])),
            .select => |s| if (try e.int(s.cond) != 0) try e.get(s.yes) else try e.get(s.no),
            else => return error.Bail,
        };
        e.vals[n(inst.result.?)] = out;
    }

    fn load(e: *Eval, addr: Abs, ty: G.Ty) Bail!Abs {
        const bytes = try e.bytesAt(addr, ty.bytes()) orelse {
            // A read of an input's bytes: the key.
            const at = addr.addr;
            return e.keyValue(.{ .param = at.region - e.regions(), .offset = at.offset, .ty = ty });
        };
        // Bytes no write reached, as an absent optional's payload, read as zero.
        return switch (try readLane(bytes)) {
            .int => |x| .{ .int = canonical(ty, x) },
            else => |x| x,
        };
    }

    fn compare(e: *Eval, c: @FieldType(G.Op, "compare"), ty: G.Ty) Bail!Abs {
        const x = try e.get(c.operands[0]);
        const y = try e.get(c.operands[1]);
        if (x == .key or y == .key) {
            const k = switch (if (x == .key) y else x) {
                .int => |k| k,
                else => return error.Bail,
            };
            // The key's order is its own only as an unsigned value.
            if (c.op != .eq and c.op != .ne and (ty != .int or ty.int.signed)) return error.Bail;
            // As `key op k`: the key is larger than `k`, or `k` is past every key.
            const op: G.Comparison = if (x == .key) c.op else switch (c.op) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
                else => c.op,
            };
            const larger = try e.tested(k) != null;
            return .{ .int = @intFromBool(switch (op) {
                .eq => false,
                .ne => true,
                .lt, .le => !larger,
                .gt, .ge => larger,
            }) };
        }
        if (x != .int or y != .int) return error.Bail;
        const order: u64, const other: u64 = switch (ty) {
            .int => |i| .{ i.orderKey(x.int & i.mask()), i.orderKey(y.int & i.mask()) },
            .bool_, .ptr => .{ x.int, y.int },
            else => return error.Bail,
        };
        return .{ .int = @intFromBool(switch (c.op) {
            .eq => order == other,
            .ne => order != other,
            .lt => order < other,
            .le => order <= other,
            .gt => order > other,
            .ge => order >= other,
        }) };
    }
};

fn put(dest: []Byte, value: Abs) Bail!void {
    switch (value) {
        .int => |x| for (dest, 0..) |*b, i| {
            b.* = .{ .kind = .value, .value = @truncate(x >> @intCast(8 * i)) };
        },
        .text => |t| {
            if (dest.len != 8) return error.Bail;
            for (dest, 0..) |*b, i| b.* = .{ .kind = .text, .k = @intCast(i), .text = t };
        },
        else => return error.Bail,
    }
}

fn convert(x: Abs, from: G.Ty, to: G.Ty) Bail!Abs {
    switch (x) {
        .int => |bits| {
            const extended = switch (from) {
                .int => |i| i.extend(bits & i.mask()),
                .bool_ => bits & 1,
                else => return error.Bail,
            };
            return .{ .int = canonical(to, extended) };
        },
        // Only a type that holds every value of the key's keeps the key
        // what it is: `i8.wrap` of a byte key 255 is -1, which the default
        // path would take for larger than every constant.
        .key => return if (to == .int and from == .int and holds(to.int, from.int)) .key else error.Bail,
        else => return error.Bail,
    }
}

fn holds(to: G.Ty.Int, from: G.Ty.Int) bool {
    return (to.signed or !from.signed) and to.bits - @intFromBool(to.signed) >= from.bits - @intFromBool(from.signed);
}

fn readBytes(bytes: []const Byte) Bail!Abs {
    if (bytes[0].kind == .text) {
        if (bytes.len != 8) return error.Bail;
        for (bytes, 0..) |b, i| if (b.kind != .text or b.text != bytes[0].text or b.k != i) return error.Bail;
        return .{ .text = bytes[0].text };
    }
    var x: u64 = 0;
    for (bytes, 0..) |b, i| {
        if (b.kind != .value) return error.Bail;
        x |= @as(u64, b.value) << @intCast(8 * i);
    }
    return .{ .int = x };
}

fn arithmetic(op: G.Arithmetic, x: u64, y: u64, ty: G.Ty) Bail!u64 {
    const i: G.Ty.Int = switch (ty) {
        .int => |i| i,
        .bool_ => .{ .bits = 1, .signed = false },
        else => return error.Bail,
    };
    const m = i.mask();
    const out = switch (op) {
        .add => x +% y,
        .sub => x -% y,
        .mul => x *% y,
        .bit_and => x & y,
        .bit_or => x | y,
        .bit_xor => x ^ y,
        .shl, .shr => out: {
            const amount = y & m;
            if (amount >= i.bits) return error.Bail;
            const shift: u6 = @intCast(amount);
            if (op == .shl) break :out x << shift;
            break :out if (i.signed) @as(u64, @bitCast(@as(i64, @bitCast(i.extend(x & m))) >> shift)) else (x & m) >> shift;
        },
        .rotl, .rotr => out: {
            const amount: u6 = @intCast(y % i.bits);
            const v = x & m;
            if (amount == 0) break :out v;
            const back: u6 = @intCast(i.bits - amount);
            break :out if (op == .rotl) v << amount | v >> back else v >> amount | v << back;
        },
        .div, .rem => return error.Bail,
    };
    return canonical(ty, out);
}

/// `bits` at type `ty` as literals hold it: a signed integer sign-extended,
/// any other value zero-extended.
fn canonical(ty: G.Ty, bits: u64) u64 {
    return switch (ty) {
        .int => |i| if (i.signed) i.extend(bits & i.mask()) else bits & i.mask(),
        else => bits & mask(ty),
    };
}

fn mask(ty: G.Ty) u64 {
    return switch (ty) {
        .int => |i| i.mask(),
        .bool_ => 1,
        else => std.math.maxInt(u64),
    };
}

/// The widest aligned lane of at most a word at `offset`, within `left` bytes.
fn laneWidth(at: u32, left: u32) u32 {
    var width: u32 = 8;
    while (width > left or at % width != 0) width /= 2;
    return width;
}

fn tabulate(a: A, g: *const G.Graph, result_home: bool) Bail!?G.Graph {
    if (result_home) {
        if (g.shape.params.len == 0 or g.shape.params[0] != .ptr) return null;
    } else if (g.shape.result == null) return null;
    const sizes = try a.alloc(u32, 1 + g.slots.items.len);
    const starts = try a.alloc(u32, sizes.len);
    sizes[0] = if (result_home) max_home else 0;
    starts[0] = 0;
    var total: u32 = sizes[0];
    for (g.slots.items, 1..) |s, i| {
        starts[i] = total;
        sizes[i] = s.size;
        total += s.size;
        if (total > max_home + max_slot_bytes) return null;
    }
    var e: Eval = .{
        .g = g,
        .a = a,
        .vals = try a.alloc(Abs, g.types.items.len),
        .mem = try a.alloc(Byte, total),
        .starts = starts,
        .sizes = sizes,
        .result_home = result_home,
    };
    // A key larger than every constant the default path compares it with
    // takes that path; every key up to the largest is evaluated for its
    // own row. A byte key the default path can't follow (arithmetic on it)
    // is evaluated for each of its values instead.
    const default: ?Row = e.output() catch |err| switch (err) {
        error.Bail => null,
        else => |x| return x,
    };
    const source = e.key_source orelse return null;
    const key_mask = source.ty.int.mask();
    const byte_key = key_mask <= max_key;
    const top: u64 = if (default != null) e.top orelse return null else if (byte_key) key_mask else return null;
    if (default == null) e.lanes.clearRetainingCapacity();
    const rows = try a.alloc(Row, top + 1);
    for (rows, 0..) |*row, k| {
        e.key = k;
        row.* = try e.output();
    }

    const columns: []const Lane = if (result_home) try homeColumns(a, e.lanes.items) else try laneColumns(a, g.shape);
    if (columns.len == 0) return null;

    // Rows: every key a byte holds, or the keys up to the largest compared
    // one and the default row, which a larger key reads.
    const all_rows: u32 = @intCast(if (byte_key) key_mask + 1 else top + 2);
    const cells = try a.alloc(Abs, all_rows * columns.len);
    for (0..all_rows) |r| {
        const row = if (r <= top) rows[r] else default.?;
        for (columns, 0..) |lane, c| cells[r * columns.len + c] = switch (row) {
            .value => |v| v[c],
            .home => |home| try readLane(home[lane.offset..][0..lane.bytes]),
        };
    }

    // A column the rows differ in is a read-only array of its own, one item
    // a row; an address of text is a relocated word.
    const varies = try a.alloc(bool, columns.len);
    const lane_types = try a.alloc(G.Ty, columns.len);
    var row_bytes: u32 = 0;
    for (columns, varies, lane_types, 0..) |lane, *changes, *ty, c| {
        var text = false;
        changes.* = false;
        for (0..all_rows) |r| {
            const cell = cells[r * columns.len + c];
            if (cell != .int and cell != .text) return null;
            text = text or cell == .text;
            changes.* = changes.* or !std.meta.eql(cell, cells[c]);
        }
        if (text) {
            if (lane.bytes != 8) return null;
            // A null among addresses is a zero; no other integer is an address.
            for (0..all_rows) |r| switch (cells[r * columns.len + c]) {
                .int => |x| if (x != 0) return null,
                else => {},
            };
        }
        ty.* = if (text) .ptr else lane.ty orelse .{ .int = .{ .bits = @intCast(lane.bytes * 8), .signed = false } };
        if (ty.bytes() != lane.bytes) return null;
        if (changes.*) row_bytes += lane.bytes;
    }
    // A byte's table of bytes, as hand-written ones are, needs no clamp.
    // Otherwise the rows end at the last that differs from the final one,
    // which every larger key reads.
    const clamp = !byte_key or row_bytes > 1;
    var count_rows = all_rows;
    if (clamp) {
        const final = (all_rows - 1) * columns.len;
        var last = all_rows - 1;
        while (last > 0 and sameCells(cells[(last - 1) * columns.len ..][0..columns.len], cells[final..][0..columns.len])) last -= 1;
        count_rows = last + 1;
    }
    if (@as(u64, row_bytes) * count_rows > max_table) return null;
    const arrays = try a.alloc(?G.Static, columns.len);
    for (columns, varies, arrays, 0..) |lane, changes, *array, c| {
        array.* = null;
        if (!changes) continue;
        const bytes = try a.alloc(u8, lane.bytes * count_rows);
        var texts: std.ArrayList(G.Static.Text) = .empty;
        for (0..count_rows) |r| {
            const at: u32 = @as(u32, @intCast(r)) * lane.bytes;
            switch (cells[r * columns.len + c]) {
                .int => |x| for (bytes[at..][0..lane.bytes], 0..) |*byte, i| {
                    byte.* = @truncate(x >> @intCast(8 * i));
                },
                .text => |t| {
                    @memset(bytes[at..][0..8], 0);
                    try texts.append(a, .{ .offset = at, .bytes = e.texts.items[t] });
                },
                else => unreachable,
            }
        }
        array.* = .{ .bytes = bytes, .alignment = lane.bytes, .texts = texts.items };
    }

    var out = try G.Graph.init(a, g.shape);
    out.sanitize = g.sanitize;
    out.trace = g.trace;
    out.checks = g.checks;
    out.compact_copies = g.compact_copies;
    out.layout_types = g.layout_types;
    out.input_homes = g.input_homes;
    const index = if (row_bytes != 0) try rowIndex(&out, source, count_rows, clamp) else undefined;
    const values = try a.alloc(G.Value, columns.len);
    for (columns, arrays, lane_types, values, 0..) |lane, array, ty, *v, c| {
        v.* = if (array) |items| item: {
            // One scaled-index load from the array's address.
            const scaled = if (lane.bytes == 1) index else try out.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, try out.emit(G.word, .{ .iconst = lane.bytes }) } } });
            const base = try out.emit(.ptr, .{ .static_addr = items });
            break :item try out.emit(ty, .{ .load = .{ .pointer = try out.emit(.ptr, .{ .ptr_add = .{ base, scaled } }) } });
        } else switch (cells[c]) {
            .text => |t| try out.emit(.ptr, .{ .data_addr = e.texts.items[t] }),
            .int => |x| try constant(&out, ty, x),
            else => unreachable,
        };
    }
    if (result_home) {
        const home: G.Value = @fromBackingInt(0);
        for (columns, values) |lane, v| try out.effect(.{ .store = .{ .pointer = try offset(&out, home, lane.offset), .value = v } });
        out.end(.{ .ret = if (g.shape.result != null) home else null });
    } else out.end(if (values.len == 1) .{ .ret = values[0] } else .{ .ret_lanes = values });
    return out;
}

/// A returned value's columns: one per lane.
fn laneColumns(a: A, shape: G.Shape) A.Error![]const Lane {
    const out = try a.alloc(Lane, 1 + shape.results.len);
    for (out, 0..) |*lane, i| {
        const ty = if (i == 0) shape.result.? else shape.results[i - 1];
        lane.* = .{ .offset = 0, .bytes = ty.bytes(), .ty = ty };
    }
    return out;
}

/// The result home's columns: the lanes its writes cover, in offset order.
/// Lanes that overlap become the aligned lanes of up to a word over the
/// bytes they cover together.
fn homeColumns(a: A, lanes: []Lane) A.Error![]const Lane {
    std.mem.sort(Lane, lanes, {}, struct {
        fn less(_: void, x: Lane, y: Lane) bool {
            return x.offset < y.offset or x.offset == y.offset and x.bytes > y.bytes;
        }
    }.less);
    var out: std.ArrayList(Lane) = .empty;
    var i: usize = 0;
    while (i < lanes.len) {
        var end = lanes[i].offset + lanes[i].bytes;
        var j = i + 1;
        while (j < lanes.len and lanes[j].offset < end) : (j += 1) end = @max(end, lanes[j].offset + lanes[j].bytes);
        if (j == i + 1) {
            try out.append(a, lanes[i]);
        } else {
            var at = lanes[i].offset;
            while (at < end) {
                const width = laneWidth(at, end - at);
                try out.append(a, .{ .offset = at, .bytes = width, .ty = null });
                at += width;
            }
        }
        i = j;
    }
    return out.items;
}

/// The row of the key, as a word: an input lane, or a word read from an
/// input's bytes; with `clamp`, a larger key reads the last row, the default.
fn rowIndex(g: *G.Graph, source: KeySource, count_rows: u32, clamp: bool) A.Error!G.Value {
    const input: G.Value = @fromBackingInt(source.param);
    const key = if (source.offset) |at| try g.emit(source.ty, .{ .load = .{ .pointer = try offset(g, input, at) } }) else input;
    const word = if (source.ty.int.bits == 64) key else try g.emit(G.word, .{ .convert = key });
    if (!clamp) return word;
    const limit = try g.emit(G.word, .{ .iconst = count_rows - 1 });
    const inside = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ word, limit } } });
    return g.emit(G.word, .{ .select = .{ .cond = inside, .yes = word, .no = limit } });
}

fn sameCells(x: []const Abs, y: []const Abs) bool {
    for (x, y) |p, q| if (!std.meta.eql(p, q)) return false;
    return true;
}

fn offset(g: *G.Graph, base: G.Value, bytes: u32) A.Error!G.Value {
    if (bytes == 0) return base;
    return g.emit(.ptr, .{ .ptr_add = .{ base, try g.emit(G.word, .{ .iconst = bytes }) } });
}

fn constant(g: *G.Graph, ty: G.Ty, bits: u64) Bail!G.Value {
    return switch (ty) {
        .ptr => if (bits == 0) g.emit(.ptr, .pnull) else error.Bail,
        .f32, .f64 => g.emit(ty, .{ .fconst = bits }),
        .int, .bool_ => g.emit(ty, .{ .iconst = canonical(ty, bits) }),
    };
}

/// A column's bytes in one row; bytes no write reached on that row's path
/// are zero.
fn readLane(bytes: []const Byte) Bail!Abs {
    var copy: [8]Byte = undefined;
    if (bytes.len > copy.len) return error.Bail;
    for (bytes, copy[0..bytes.len]) |b, *c| c.* = if (b.kind == .undef) .{ .kind = .value } else b;
    return readBytes(copy[0..bytes.len]);
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
