//! The memory-value pass: a value the program keeps in memory is read
//! from where it was last written. One preorder walk of the dominator tree
//! keeps a scoped table of what memory holds, keyed by root, offset and
//! width: stores, fills, copies and loads go in, and a load the table covers
//! becomes that value, a part of it, or a read of a copy's source. Writes,
//! calls and lifetime markers take out what they may change, by one alias
//! query on roots. Then the writes to frame slots nothing reads go, with
//! what only they used; promotion takes what is left.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const V = @import("../values.zig");
const ForwardSnapshots = @import("forward_snapshots.zig");
const Lanes = @import("lanes.zig");
const mask = Lanes.mask;
const A = std.mem.Allocator;
const none = Ix.unset;

pub const Counts = struct {
    /// Loads that became a stored or loaded value of their type.
    loads: u32 = 0,
    /// Loads that became a part of a wider value, or a filled constant.
    parts: u32 = 0,
    /// Loads that read a copy's source instead of its destination.
    sources: u32 = 0,
    /// Copies that read an earlier copy's source.
    copies: u32 = 0,
    /// Call arguments passed as the source of their copy.
    args: u32 = 0,
    /// Writes to frame slots that nothing reads.
    dead: u32 = 0,
    /// Frame slots left with no access in the rebuilt bodies.
    slots: u32 = 0,
    /// Bodies left as they were when the walk ran out of work.
    bounded: u32 = 0,
};

/// Entries one block may see; older ones are forgotten, which is safe.
const max_scope = 64;
const max_work = 1 << 20;
/// Copies followed from a load back to the source it reads.
const max_chase = 4;

pub fn hasCandidate(g: *const G.Graph) bool {
    if (g.sanitize != .none) return false;
    // Without a copy, promotion and simplify's reuse leave little: the 100k
    // program's 3,849 bodies with escaping slots gave nothing to forward
    // that simplify wouldn't, for 1.1% of its compile instructions.
    for (g.insts.items) |row| if (row.op == .mem_copy) return true;
    return false;
}

/// The output, or null when nothing was forwarded or removed.
pub fn run(a: A, ix: *Ix.Index, resolver: anytype, counts: *Counts) !?G.Graph {
    try ix.analyse(a);
    const g = ix.g;
    const private = if (@TypeOf(resolver) != void) try ForwardSnapshots.privateSlots(a, ix, resolver) else blk: {
        const out = try a.alloc(bool, g.slots.items.len);
        for (out, ix.slot_use) |*p, use| p.* = use != .escaping;
        break :blk out;
    };
    for (private, g.slots.items) |*p, s| p.* = p.* and !s.exposed;
    var m: Memory = try .init(a, ix, private, resolver);
    var local: Counts = .{};
    m.walk(&local) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkLimit => {
            counts.bounded += 1;
            return null;
        },
    };
    // A body whose loads only take whole values of their type along one
    // chain is left to simplify's reuse, which does that in a walk it makes
    // anyway; promotion removes the writes to its slots nothing reads.
    if (local.parts + local.sources + local.copies + local.args == 0) return null;
    const keep = try m.mark(&local);
    inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(counts, f) += @field(local, f);
    return try m.emit(keep);
}

/// Where an access lands: a slot, or a base value, and a byte offset from
/// it. Not `exact` past the projection walk: the offset is unknown.
const Root = struct {
    slot: bool,
    id: u32,
    offset: i64,
    exact: bool = true,

    fn at(r: Root, delta: i64) Root {
        var out = r;
        out.offset += delta;
        return out;
    }
};

const Entry = struct {
    root: Root,
    bytes: u32,
    what: union(enum) {
        /// A value of the input, `bytes` wide, defined where the entry is.
        value: G.Value,
        fill: u8,
        /// The bytes equal the source's, which is unchanged while the entry lives.
        copy: struct { src: G.Value, delta: u32, root: Root, reread: bool },
    },
    dead: bool = false,
};

/// What becomes of an input instruction.
const Act = union(enum) {
    keep,
    /// A load becomes this value of the input.
    value: G.Value,
    /// A load becomes the bytes `shift` above the low end of this value.
    part: struct { value: G.Value, shift: u32 },
    /// A load becomes these bits.
    bits: u64,
    /// A load or a copy reads `delta` bytes past `src` instead.
    source: struct { src: G.Value, delta: u32 },
    /// A call passes these sources (`Memory.passed`) in place of arguments.
    args: struct { start: u32, len: u32 },
};

/// An argument a call reads only, passed as `delta` bytes past `src`.
const Passed = struct { lane: u32, src: G.Value, delta: u32 };

const Found = union(enum) {
    value: G.Value,
    part: struct { value: G.Value, shift: u32 },
    bits: u64,
    source: struct { src: G.Value, delta: u32, root: Root },
};

const Frame = struct { block: G.Block, entries: usize, kills: usize, floor: usize };

const Memory = struct {
    a: A,
    g: *const G.Graph,
    ix: *const Ix.Index,
    private: []const bool,
    /// Slots left to promotion: no escaping use and no copy in or out.
    /// The walk records nothing for them: promotion forwards their bytes
    /// as SSA values, across joins too, at less cost.
    promoted: []const bool,
    pinned: []const bool,
    /// Per value, the bytes from it that stay readable: a checked item's
    /// stride, or an input home's extent; else 0.
    extent: []const u32,
    acts: []Act,
    entries: std.ArrayList(Entry) = .empty,
    kills: std.ArrayList(u32) = .empty,
    floor: usize = 0,
    left: usize = max_work,
    access: Access,
    passed: std.ArrayList(Passed) = .empty,
    /// Per input instruction, after `mark`: emitted.
    live: []const bool = &.{},

    const Access = struct {
        ctx: *const anyopaque,
        get: *const fn (*const anyopaque, G.Entry) ForwardSnapshots.Access,
    };

    fn init(a: A, ix: *const Ix.Index, private: []const bool, resolver: anytype) A.Error!Memory {
        const g = ix.g;
        const extent = try a.alloc(u32, g.types.items.len);
        @memset(extent, 0);
        for (g.item_bounds.items) |item| extent[n(item.pointer)] = item.stride;
        for (g.input_homes.items) |home| extent[n(home.address)] = home.bytes;
        const acts = try a.alloc(Act, g.insts.items.len);
        @memset(acts, .keep);
        const R = @TypeOf(resolver);
        const access: Access = if (R == void) .{ .ctx = undefined, .get = unknownAccess } else .{
            .ctx = @ptrCast(resolver),
            .get = struct {
                fn get(ctx: *const anyopaque, e: G.Entry) ForwardSnapshots.Access {
                    const r: R = @ptrCast(@alignCast(@constCast(ctx)));
                    return r.access(e);
                }
            }.get,
        };
        const promoted = try a.alloc(bool, g.slots.items.len);
        for (promoted, ix.slot_use) |*p, use| p.* = use != .escaping;
        for (g.insts.items) |row| if (row.op == .mem_copy) for ([_]G.Value{ row.op.mem_copy.dest, row.op.mem_copy.src }) |v| {
            const slot = ix.slot_root[n(v)];
            if (slot != none) promoted[slot] = false;
        };
        return .{ .a = a, .g = g, .ix = ix, .private = private, .promoted = promoted, .pinned = try Ix.shapeUses(ix, a), .extent = extent, .acts = acts, .access = access };
    }

    fn unknownAccess(_: *const anyopaque, _: G.Entry) ForwardSnapshots.Access {
        return .unknown;
    }

    fn root(m: *const Memory, pointer: G.Value) Root {
        const slot = m.ix.slot_root[n(pointer)];
        var v = pointer;
        var offset: i64 = 0;
        for (0..16) |_| {
            const op = m.ix.op(v) orelse break;
            switch (op.*) {
                .slot_addr => |s| return .{ .slot = true, .id = n(s), .offset = offset },
                .ptr_add => |p| {
                    const bits = m.ix.constant(p[1]) orelse break;
                    offset +%= @bitCast(bits);
                    v = p[0];
                },
                else => break,
            }
        } else return if (slot != none) .{ .slot = true, .id = slot, .offset = 0, .exact = false } else .{ .slot = false, .id = n(v), .offset = 0, .exact = false };
        return .{ .slot = false, .id = n(v), .offset = offset };
    }

    /// The alias query: storage identity and slot privacy. Accesses rooted
    /// in different slots, or in disjoint ranges of one root, are apart; a
    /// private slot is apart from every access not rooted in it.
    fn mayAlias(m: *const Memory, x: Root, xb: u64, y: Root, yb: u64) bool {
        if (x.slot == y.slot and x.id == y.id) {
            if (!x.exact or !y.exact) return true;
            return x.offset < y.offset + @as(i64, @intCast(yb)) and y.offset < x.offset + @as(i64, @intCast(xb));
        }
        if (x.slot and y.slot) return false;
        if (x.slot and m.private[x.id]) return false;
        if (y.slot and m.private[y.id]) return false;
        return true;
    }

    /// An access to a slot left to promotion.
    fn promotes(m: *const Memory, pointer: G.Value) bool {
        const slot = m.ix.slot_root[n(pointer)];
        return slot != none and m.promoted[slot];
    }

    fn spend(m: *Memory, count: usize) error{WorkLimit}!void {
        return Ix.spend(&m.left, count);
    }

    fn scope(m: *const Memory) []Entry {
        return m.entries.items[m.floor..];
    }

    fn add(m: *Memory, e: Entry) A.Error!void {
        if (!e.root.exact or e.bytes == 0) return;
        if (m.entries.items.len - m.floor >= max_scope) m.floor += 1;
        try m.entries.append(m.a, e);
    }

    fn kill(m: *Memory, k: usize) A.Error!void {
        m.entries.items[k].dead = true;
        try m.kills.append(m.a, @intCast(k));
    }

    /// Take out what a write of `bytes` at `at` may change.
    fn write(m: *Memory, at: Root, bytes: u64) (A.Error || error{WorkLimit})!void {
        if (bytes == 0) return;
        try m.spend(m.entries.items.len - m.floor);
        for (m.scope(), m.floor..) |e, k| {
            if (e.dead) continue;
            const hit = m.mayAlias(at, bytes, e.root, e.bytes) or
                (e.what == .copy and m.mayAlias(at, bytes, e.what.copy.root, e.bytes));
            if (hit) try m.kill(k);
        }
    }

    /// A call reaches everything but private slots.
    fn call(m: *Memory) (A.Error || error{WorkLimit})!void {
        try m.spend(m.entries.items.len - m.floor);
        for (m.scope(), m.floor..) |e, k| {
            if (e.dead) continue;
            const kept = e.root.slot and m.private[e.root.id] and
                (e.what != .copy or (e.what.copy.root.slot and m.private[e.what.copy.root.id]));
            if (!kept) try m.kill(k);
        }
    }

    fn marker(m: *Memory, slot: u32) A.Error!void {
        for (m.scope(), m.floor..) |e, k| {
            if (e.dead) continue;
            const hit = (e.root.slot and e.root.id == slot) or
                (e.what == .copy and e.what.copy.root.slot and e.what.copy.root.id == slot);
            if (hit) try m.kill(k);
        }
    }

    /// A load of `ty` at `at`, from what the table holds.
    fn lookup(m: *Memory, at: Root, ty: G.Ty, depth: u32) error{WorkLimit}!?Found {
        if (!at.exact) return null;
        const bytes = ty.bytes();
        try m.spend(m.entries.items.len - m.floor);
        var copy: ?Entry = null;
        var k = m.entries.items.len;
        while (k > m.floor) {
            k -= 1;
            const e = m.entries.items[k];
            if (e.dead or e.root.slot != at.slot or e.root.id != at.id) continue;
            if (e.root.offset > at.offset or at.offset + bytes > e.root.offset + e.bytes) continue;
            const shift: u32 = @intCast(at.offset - e.root.offset);
            switch (e.what) {
                .value => |v| if (Lanes.fits(m.g.ty(v), shift, ty)) {
                    return if (shift == 0 and std.meta.eql(m.g.ty(v), ty)) .{ .value = v } else .{ .part = .{ .value = v, .shift = shift } };
                },
                .fill => |byte| if (fillBits(ty, byte)) |bits| return .{ .bits = bits },
                .copy => if (copy == null) {
                    copy = e;
                },
            }
        }
        const e = copy orelse return null;
        const c = e.what.copy;
        const delta: u32 = @intCast(at.offset - e.root.offset);
        const from = c.root.at(delta);
        if (depth < max_chase) if (try m.lookup(from, ty, depth + 1)) |found| return found;
        return if (c.reread) .{ .source = .{ .src = c.src, .delta = c.delta + delta, .root = from } } else null;
    }

    /// Whether the source of a copy may be read again later instead of the
    /// copy: the program's own storage (a slot, an input home, a checked
    /// item, or a binding or item read lowering marked as a snapshot). Raw
    /// memory outside it keeps its copy: it can change with no write here.
    fn rereadable(m: *const Memory, c: @FieldType(G.Op, "mem_copy"), from: Root) bool {
        if (c.snapshot or from.slot) return true;
        if (!from.exact) return false;
        return m.within(from, c.bytes);
    }

    /// Whether `bytes` at `at` lie in a checked item or an input home.
    fn within(m: *const Memory, at: Root, bytes: u32) bool {
        return !at.slot and at.exact and at.offset >= 0 and at.offset + bytes <= m.extent[at.id];
    }

    fn walk(m: *Memory, counts: *Counts) (A.Error || error{WorkLimit})!void {
        const ix = m.ix;
        const g = m.g;
        const preorder = try m.a.alloc(G.Block, ix.rpo.len);
        for (ix.rpo) |b| preorder[ix.dom[n(b)].enter - 1] = b;
        var stack: std.ArrayList(Frame) = .empty;
        for (preorder) |b| {
            while (stack.items.len != 0 and !ix.dominates(stack.items[stack.items.len - 1].block, b)) {
                const frame = stack.pop().?;
                while (m.kills.items.len > frame.kills) m.entries.items[m.kills.pop().?].dead = false;
                m.entries.shrinkRetainingCapacity(frame.entries);
                m.floor = frame.floor;
            }
            // Nothing survives a join: only a block with one way in sees
            // what its dominator left.
            const saved_floor = m.floor;
            if (ix.preds(b).len != 1) m.floor = m.entries.items.len;
            try stack.append(m.a, .{ .block = b, .entries = m.entries.items.len, .kills = m.kills.items.len, .floor = saved_floor });
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, i| switch (inst.op) {
                .load => |l| {
                    if (m.promotes(l.pointer)) continue;
                    const r = inst.result.?;
                    const ty = g.ty(r);
                    const at = m.root(l.pointer);
                    if (!m.pinned[n(r)]) if (try m.lookup(at, ty, 0)) |found| {
                        switch (found) {
                            .value => |v| m.acts[i] = .{ .value = v },
                            .part => |p| m.acts[i] = .{ .part = .{ .value = p.value, .shift = p.shift } },
                            .bits => |bits| m.acts[i] = .{ .bits = bits },
                            .source => |s| {
                                m.acts[i] = .{ .source = .{ .src = s.src, .delta = s.delta } };
                                try m.add(.{ .root = s.root, .bytes = ty.bytes(), .what = .{ .value = r } });
                                counts.sources += 1;
                            },
                        }
                        switch (found) {
                            .value => counts.loads += 1,
                            .part, .bits => counts.parts += 1,
                            .source => {},
                        }
                    };
                    try m.add(.{ .root = at, .bytes = ty.bytes(), .what = .{ .value = r } });
                },
                .store => |s| {
                    if (m.promotes(s.pointer)) continue;
                    const at = m.root(s.pointer);
                    const ty = g.ty(s.value);
                    try m.write(at, ty.bytes());
                    try m.add(.{ .root = at, .bytes = ty.bytes(), .what = .{ .value = s.value } });
                    // A narrow value stored over the padding after it reads
                    // back at its own width.
                    if (ty == .int and !ty.int.signed and ty.int.bits > 8) if (V.widened(m.ix, s.value)) |w| {
                        try m.add(.{ .root = at, .bytes = g.ty(w.bits).bytes(), .what = .{ .value = w.bits } });
                        if (w.source) |x| try m.add(.{ .root = at, .bytes = g.ty(x).bytes(), .what = .{ .value = x } });
                    };
                },
                .mem_fill => |f| {
                    if (m.promotes(f.dest)) continue;
                    const at = m.root(f.dest);
                    try m.write(at, f.bytes);
                    if (m.ix.constant(f.byte)) |byte| try m.add(.{ .root = at, .bytes = f.bytes, .what = .{ .fill = @truncate(byte) } });
                },
                .mem_copy => |c| {
                    const dest = m.root(c.dest);
                    var src = c.src;
                    var delta: u32 = 0;
                    var from = m.root(c.src);
                    var reread = m.rereadable(c, from);
                    // A copy of a copy reads the first one's source.
                    if (try m.copyOf(from, c.bytes)) |e| {
                        const inner: u32 = @intCast(from.offset - e.root.offset);
                        src = e.what.copy.src;
                        delta = e.what.copy.delta + inner;
                        from = e.what.copy.root.at(inner);
                        reread = true;
                        if (!m.mayAlias(dest, c.bytes, from, c.bytes)) {
                            m.acts[i] = .{ .source = .{ .src = src, .delta = delta } };
                            counts.copies += 1;
                        } else {
                            src = c.src;
                            delta = 0;
                            from = m.root(c.src);
                            reread = m.rereadable(c, from);
                        }
                    }
                    try m.write(dest, c.bytes);
                    if (!m.mayAlias(dest, c.bytes, from, c.bytes))
                        try m.add(.{ .root = dest, .bytes = c.bytes, .what = .{ .copy = .{ .src = src, .delta = delta, .root = from, .reread = reread } } });
                },
                .lifetime => |l| try m.marker(n(l.slot)),
                .call => |c| {
                    const access = m.access.get(m.access.ctx, c.callee);
                    try m.forwardArgs(i, c.args, access, counts);
                    switch (access.memory) {
                        .read => {},
                        .result => try m.write(m.root(c.args[0]), std.math.maxInt(u32)),
                        .unknown => try m.call(),
                    }
                },
                .runtime_call, .foreign_call, .call_indirect => if (G.effects(inst.op) == .call) try m.call(),
                else => {},
            };
        }
    }

    /// Which instructions stay: what a terminator, a call, a receipt, a write
    /// outside a candidate slot or a read that may fault needs, and the
    /// writes to a candidate slot something reads, with what they need. A
    /// candidate is a slot whose address only loads, stores, copies, fills
    /// and markers use. The slots to keep.
    fn mark(m: *Memory, counts: *Counts) A.Error![]bool {
        const g = m.g;
        const ix = m.ix;
        var l: Live = .{
            .m = m,
            .insts = try m.a.alloc(bool, g.insts.items.len),
            .values = try m.a.alloc(bool, g.types.items.len),
            .read = try m.a.alloc(bool, g.slots.items.len),
            .candidate = try m.a.alloc(bool, g.slots.items.len),
            .first = try m.a.alloc(u32, g.slots.items.len),
            .next = try m.a.alloc(u32, g.insts.items.len),
            .work = try .initCapacity(m.a, 2 * g.insts.items.len + g.types.items.len),
        };
        @memset(l.insts, false);
        @memset(l.values, false);
        @memset(l.read, false);
        @memset(l.first, none);
        for (l.candidate, ix.slot_use, g.slots.items) |*c, use, s| c.* = use != .escaping and !s.exposed;
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, i| {
                const dest: ?G.Value = switch (inst.op) {
                    .store => |s| s.pointer,
                    .mem_copy => |c| c.dest,
                    .mem_fill => |f| f.dest,
                    .lifetime => null,
                    // A read can't fault in a slot, a checked item, an
                    // input home or a static object; elsewhere it stays.
                    .load => |x| {
                        const bytes = g.ty(inst.result.?).bytes();
                        if (ix.slot_root[n(x.pointer)] == none and !m.within(m.root(x.pointer), bytes) and !ix.inStatic(x.pointer, bytes))
                            l.work.appendAssumeCapacity(@intCast(i));
                        continue;
                    },
                    else => {
                        if (G.effects(inst.op) == .call) l.work.appendAssumeCapacity(@intCast(i));
                        continue;
                    },
                };
                const slot = if (dest) |d| ix.slot_root[n(d)] else n(inst.op.lifetime.slot);
                if (slot != none and l.candidate[slot]) {
                    l.next[i] = l.first[slot];
                    l.first[slot] = @intCast(i);
                } else l.work.appendAssumeCapacity(@intCast(i));
            }
            _ = G.mapTerm(basic.term.?, &l, null) catch unreachable;
        }
        for (g.item_bounds.items) |item| {
            _ = l.value(item.pointer);
            if (item.backing == .descriptor) _ = l.value(item.backing.descriptor.base);
        }
        while (l.work.pop()) |i| l.inst(i);

        const keep = try m.a.alloc(bool, g.slots.items.len);
        @memset(keep, false);
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, i| {
                switch (inst.op) {
                    .slot_addr => |s| if (l.insts[i]) {
                        keep[n(s)] = true;
                    },
                    .lifetime => |x| if (l.insts[i]) {
                        keep[n(x.slot)] = true;
                    },
                    .store, .mem_copy, .mem_fill => if (!l.insts[i]) {
                        counts.dead += 1;
                    },
                    else => {},
                }
            }
        }
        for (keep) |k| counts.slots += @intFromBool(!k);
        m.live = l.insts;
        return keep;
    }

    fn emit(m: *Memory, keep: []const bool) A.Error!G.Graph {
        const g = m.g;
        const ix = m.ix;
        var w = try Rebuild.Writer.init(m.a, g, ix.rpo.len, keep);
        for (ix.rpo) |b| try w.addBlock(b, &.{});
        for (ix.rpo) |b| {
            if (b != .entry) w.g.begin(w.m.block(b));
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |*inst, i| {
                if (!m.live[i]) continue;
                switch (m.acts[i]) {
                    .keep => try w.write(inst.result, &inst.op),
                    .value => |v| w.bind(inst.result.?, w.m.value(v)),
                    .part => |p| w.bind(inst.result.?, try Lanes.extract(&w.g, w.m.value(p.value), g.ty(p.value), p.shift, g.ty(inst.result.?))),
                    .bits => |bits| w.bind(inst.result.?, try w.g.emit(g.ty(inst.result.?), literal(g.ty(inst.result.?), bits))),
                    .args => |x| {
                        const c = inst.op.call;
                        const args = try w.g.a.alloc(G.Value, c.args.len);
                        for (args, c.args) |*to, from| to.* = w.m.value(from);
                        for (m.passed.items[x.start..][0..x.len]) |p| args[p.lane] = try V.itemAddress(&w.g, w.m.value(p.src), p.delta);
                        const op: G.Op = .{ .call = .{ .callee = c.callee, .args = args, .site = c.site } };
                        const row = try w.g.appendMapped(if (inst.result) |r| g.ty(r) else null, &op, &Same{});
                        if (inst.result) |r| w.bind(r, row.result.?);
                    },
                    .source => |s| {
                        const pointer = try V.itemAddress(&w.g, w.m.value(s.src), s.delta);
                        switch (inst.op) {
                            .load => w.bind(inst.result.?, try w.g.emit(g.ty(inst.result.?), .{ .load = .{ .pointer = pointer } })),
                            .mem_copy => |c| try w.g.effect(.{ .mem_copy = .{ .dest = w.m.value(c.dest), .src = pointer, .bytes = c.bytes, .snapshot = c.snapshot } }),
                            else => unreachable,
                        }
                    },
                }
            }
            try w.end(basic.term.?, &.{});
        }
        return w.finish();
    }

    /// A whole slot copied from a source the call can't change, passed to
    /// a lane the callee only reads through, is passed as that source: the
    /// callee writes nothing, or only its result home apart from it, or the
    /// source is a private slot no call reaches.
    fn forwardArgs(m: *Memory, i: usize, args: []const G.Value, access: ForwardSnapshots.Access, counts: *Counts) (A.Error || error{WorkLimit})!void {
        const start: u32 = @intCast(m.passed.items.len);
        for (args, 0..) |arg, lane| {
            if (!access.readsArg(lane)) continue;
            const at = m.root(arg);
            if (!at.slot or !at.exact or at.offset != 0) continue;
            const size = m.g.slots.items[at.id].size;
            const e = try m.copyOf(at, size) orelse continue;
            const c = e.what.copy;
            const inner: u32 = @intCast(at.offset - e.root.offset);
            const from = c.root.at(inner);
            const safe = switch (access.memory) {
                .read => true,
                .result => !m.mayAlias(m.root(args[0]), std.math.maxInt(u32), from, size),
                .unknown => from.slot and m.private[from.id],
            };
            if (!safe) continue;
            try m.passed.append(m.a, .{ .lane = @intCast(lane), .src = c.src, .delta = c.delta + inner });
            counts.args += 1;
        }
        const len: u32 = @intCast(m.passed.items.len - start);
        if (len != 0) m.acts[i] = .{ .args = .{ .start = start, .len = len } };
    }

    /// A live copy entry whose destination holds `bytes` at `at`, if its
    /// source may be read again.
    fn copyOf(m: *Memory, at: Root, bytes: u32) error{WorkLimit}!?Entry {
        if (!at.exact) return null;
        try m.spend(m.entries.items.len - m.floor);
        for (m.scope()) |e| {
            if (e.dead or e.what != .copy or !e.what.copy.reread) continue;
            if (e.root.slot != at.slot or e.root.id != at.id) continue;
            if (e.root.offset <= at.offset and at.offset + bytes <= e.root.offset + e.bytes) return e;
        }
        return null;
    }
};

/// A mapper that leaves output values as they are.
const Same = struct {
    pub fn value(_: *const Same, v: G.Value) G.Value {
        return v;
    }
    pub fn block(_: *const Same, b: G.Block) G.Block {
        return b;
    }
};

const Live = struct {
    m: *const Memory,
    insts: []bool,
    values: []bool,
    /// A candidate slot something reads: its writes stay.
    read: []bool,
    candidate: []bool,
    /// Per candidate slot, its writes and markers as a list through `next`.
    first: []u32,
    next: []u32,
    work: std.ArrayList(u32),

    /// A use that reads what `v` addresses, or uses `v` as a value.
    pub fn value(l: *Live, v: G.Value) G.Value {
        const slot = l.m.ix.slot_root[n(v)];
        if (slot != none and l.candidate[slot] and !l.read[slot]) {
            l.read[slot] = true;
            var k = l.first[slot];
            while (k != none) : (k = l.next[k]) l.work.appendAssumeCapacity(k);
        }
        l.address(v);
        return v;
    }

    pub fn block(_: *Live, b: G.Block) G.Block {
        return b;
    }

    /// A use of `v` as the address a write changes.
    fn address(l: *Live, v: G.Value) void {
        if (l.values[n(v)]) return;
        l.values[n(v)] = true;
        const d = l.m.ix.def(v) orelse return;
        if (d.order == 0) return;
        l.work.appendAssumeCapacity(l.m.g.basic(d.block).start + d.order - 1);
    }

    fn inst(l: *Live, i: u32) void {
        if (l.insts[i]) return;
        l.insts[i] = true;
        const op = l.m.g.insts.items[i].op;
        switch (l.m.acts[i]) {
            .keep => switch (op) {
                .store => |s| {
                    l.address(s.pointer);
                    _ = l.value(s.value);
                },
                .mem_copy => |c| {
                    l.address(c.dest);
                    _ = l.value(c.src);
                },
                .mem_fill => |f| {
                    l.address(f.dest);
                    _ = l.value(f.byte);
                },
                .lifetime => {},
                else => _ = G.mapOp(op, l, null) catch unreachable,
            },
            .value => |v| _ = l.value(v),
            .part => |p| _ = l.value(p.value),
            .bits => {},
            .args => |x| {
                const passed = l.m.passed.items[x.start..][0..x.len];
                for (op.call.args, 0..) |arg, lane| {
                    for (passed) |p| {
                        if (p.lane == lane) {
                            _ = l.value(p.src);
                            break;
                        }
                    } else _ = l.value(arg);
                }
            },
            .source => |s| {
                _ = l.value(s.src);
                if (op == .mem_copy) l.address(op.mem_copy.dest);
            },
        }
    }
};

fn literal(ty: G.Ty, bits: u64) G.Op {
    return switch (ty) {
        .ptr => .pnull,
        .f32, .f64 => .{ .fconst = bits },
        .bool_ => .{ .iconst = bits },
        .int => |int| .{ .iconst = if (int.signed and bits >> @as(u6, @intCast(int.bits - 1)) != 0) bits | ~mask(ty) else bits },
    };
}

fn fillBits(ty: G.Ty, byte: u8) ?u64 {
    const bits = (@as(u64, byte) * 0x0101_0101_0101_0101) & mask(ty);
    return switch (ty) {
        .ptr => if (bits == 0) 0 else null,
        .bool_ => if (bits <= 1) bits else null,
        else => bits,
    };
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
