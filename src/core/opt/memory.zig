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
const CallAccess = @import("access.zig");
const Lanes = @import("lanes.zig");
const Words = @import("../descriptor_words.zig");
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
    /// Copies moved to the blocks and edges that read their destination.
    sunk: u32 = 0,
    /// Loads that read a lane loaded where a copy was moved instead.
    lanes: u32 = 0,
    /// Copies out of a home built at their destinations instead.
    built: u32 = 0,
    /// Writes to frame slots that nothing reads.
    dead: u32 = 0,
    /// Fills narrowed to the bytes something reads.
    narrowed: u32 = 0,
    /// Frame slots left with no access in the rebuilt bodies.
    slots: u32 = 0,
    /// Bodies left as they were when the walk ran out of work.
    bounded: u32 = 0,
};

/// Entries one block may see; older ones are forgotten, as if written.
const max_scope = 64;
const max_work = 1 << 20;
/// Copies followed from a load back to the source it reads.
const max_chase = 4;

pub fn hasCandidate(g: *const G.Graph, all: bool) bool {
    if (g.sanitize != .none) return false;
    if (all) for (g.insts.items) |row| if (row.op == .load) return true;
    // Without a copy, promotion and simplify's reuse leave little: the 100k
    // program's 3,849 bodies with escaping slots gave nothing to forward
    // that simplify wouldn't, for 1.1% of its compile instructions.
    for (g.insts.items) |row| if (row.op == .mem_copy) return true;
    return false;
}

/// The output, or null when nothing was forwarded or removed.
pub fn run(a: A, ix: *Ix.Index, resolver: anytype, all: bool, counts: *Counts) !?G.Graph {
    try ix.analyse(a);
    const g = ix.g;
    const private = if (@TypeOf(resolver) != void) try CallAccess.privateSlots(a, ix, resolver) else blk: {
        const out = try a.alloc(bool, g.slots.items.len);
        for (out, ix.slot_use) |*p, use| p.* = use != .escaping;
        break :blk out;
    };
    for (private, g.slots.items) |*p, s| p.* = p.* and !s.exposed;
    var m: Memory = try .init(a, ix, private, resolver);
    try m.inputs(resolver);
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
    m.sink(&local) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkLimit => {
            counts.bounded += 1;
            return null;
        },
    };
    if (local.parts + local.sources + local.copies + local.args + local.sunk + local.lanes + local.built + (if (all) local.loads else 0) == 0) return null;
    var keep = try m.mark(&local);
    // A home something still reads keeps its copies out: built at the
    // destination too, its writes would be made twice.
    var undone = false;
    // A home whose one write is a copy moved to its readers keeps its built
    // copies: it is written once either way, and the moved copies don't
    // cover this one.
    for (m.tracks.items) |t| m.read_slots[t.slot] = false;
    for (m.acts, 0..) |*act, i| if (act.* == .recipe and m.read_slots[ix.slot_root[n(g.insts.items[i].op.mem_copy.src)]]) {
        act.* = .keep;
        local.built -= 1;
        undone = true;
    };
    if (undone) {
        local.dead = 0;
        local.slots = 0;
        keep = try m.mark(&local);
    }
    inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(counts, f) += @field(local, f);
    return try m.emit(keep);
}

/// Late, after threading has split the joins a tag test reads: the writes
/// to slots whose bytes no path reads before they are written again go,
/// and a fill narrows to the bytes read after it, as an absent optional's
/// zero fill does to its tag where only the tag is tested.
pub fn deadWrites(a: A, ix: *Ix.Index, counts: *Counts) !?G.Graph {
    try ix.analyse(a);
    const g = ix.g;
    if (!try leftFill(a, ix)) return null;
    const private = try a.alloc(bool, g.slots.items.len);
    @memset(private, false);
    var m: Memory = try .init(a, ix, private, {});
    m.bytes = true;
    var local: Counts = .{};
    const keep = try m.mark(&local);
    if (local.dead + local.narrowed == 0) return null;
    inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(counts, f) += @field(local, f);
    return try m.emit(keep);
}

/// A fill and a slot: a fill nothing reads lies in a slot that promotion
/// left in memory (`leftFill`).
pub fn hasFill(g: *const G.Graph) bool {
    if (g.sanitize != .none or g.slots.items.len == 0) return false;
    for (g.insts.items) |row| if (row.op == .mem_fill) return true;
    return false;
}

/// Promotion may have left a fill in memory: a copy into or out of a slot
/// keeps the slot there, and so do its cells' parameters at a join past
/// the budget, as an optional's lanes read after its tag test, when
/// another path fills it. Such a slot only loads, stores, copies, fills
/// and markers use, and something reads it, else promotion took its
/// writes. Without either, the mark would find nothing to remove.
fn leftFill(a: A, ix: *const Ix.Index) A.Error!bool {
    const g = ix.g;
    const filled = try a.alloc(bool, g.slots.items.len);
    @memset(filled, false);
    var any = false;
    for (g.insts.items) |row| switch (row.op) {
        .mem_copy => return true,
        .mem_fill => |f| {
            const slot = ix.slot_root[n(f.dest)];
            if (slot == none or ix.slot_use[slot] == .escaping or g.slots.items[slot].exposed) continue;
            filled[slot] = true;
            any = true;
        },
        else => {},
    };
    if (!any) return false;
    for (g.insts.items) |row| if (row.op == .load) {
        const slot = ix.slot_root[n(row.op.load.pointer)];
        if (slot != none and filled[slot]) return true;
    };
    return false;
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
    /// Another view of the same store, narrower or wider: it shadows
    /// nothing.
    derived: bool = false,
    /// A value past a join: true still, but no load takes it (`enter`).
    far: bool = false,
    /// A value a load read: the bytes an older entry may already tell.
    loaded: bool = false,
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
    /// A copy moves to its sinks (`Memory.tracks`).
    sunk: u32,
    /// A copy becomes these writes (`Memory.pieces`).
    recipe: struct { start: u32, len: u32 },
    /// A load becomes a lane a sink loaded (`Memory.lane_values`).
    lane: u32,
};

/// One write of a built copy: `bytes` at `at` past its destination.
const Piece = struct {
    at: u32,
    bytes: u32,
    what: union(enum) { value: G.Value, fill: u8, copy: struct { src: G.Value, delta: u32, root: Root } },
};
/// A built copy writes at most 64 pieces, zeros as word stores over at
/// most 512 bytes; a piece copied from other storage is one copy however
/// wide, so the home may be larger.
const max_pieces = 64;
pub const max_zeros = 512;
const max_built = 4096;

/// A whole copy into a slot it alone writes, whose source the walk
/// followed: `src` at `delta`, unchanged while `entry` lives.
const Track = struct { inst: u32, block: G.Block, slot: u32, entry: u32, src: G.Value, delta: u32, bytes: u32, sinks: u32 = 0 };

/// Where a moved copy goes: the top of `block`, or its edge to `to`.
const Place = struct { block: G.Block, to: ?G.Block = null };
const Lane = struct { offset: u32, ty: G.Ty };
/// A moved copy, or with lanes only those lanes' loads.
const Sink = struct { at: Place, track: u32, lanes: []const Lane = &.{}, first: u32 = 0 };
/// A use of a tracked copy's destination the walk didn't forward: its
/// instruction (`none` for a terminator) and its block's dominator
/// interval position.
const Need = struct {
    track: u32,
    enter: u32,
    at: u32,
    block: G.Block,
    fn less(_: void, x: Need, y: Need) bool {
        if (x.track != y.track) return x.track < y.track;
        return if (x.enter != y.enter) x.enter < y.enter else x.at < y.at;
    }
};

/// An argument a call reads only, passed as `delta` bytes past `src`.
const Passed = struct { lane: u32, src: G.Value, delta: u32 };

const Found = union(enum) {
    value: G.Value,
    part: struct { value: G.Value, shift: u32 },
    bits: u64,
    source: struct { src: G.Value, delta: u32, root: Root },
};

const Frame = struct { block: G.Block, entries: usize, kills: usize, fars: usize, floor: usize, open: usize };

/// Per join, what its forward ways in took out of its dominator's table.
const Join = struct { edges: u32 = 0, kills: std.ArrayList(u32) = .empty };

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
    fars: std.ArrayList(u32) = .empty,
    floor: usize = 0,
    left: usize = max_work,
    access: Access,
    passed: std.ArrayList(Passed) = .empty,
    joins: []Join = &.{},
    /// Per block, the header of the loop whose body is being collected.
    stamp: []u32 = &.{},
    /// Per input instruction, after `mark`: emitted.
    live: []const bool = &.{},
    /// Per slot, after `mark`: something reads it.
    read_slots: []bool = &.{},
    /// Per slot, its one write if that is a whole copy into it and nothing
    /// else names it as storage (a marker, a receipt); else `none`.
    sole: []const u32,
    tracks: std.ArrayList(Track) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    /// Per slot: only loads, stores, copies, fills and markers use it.
    candidate: []const bool,
    /// The tracks whose entries are in scope.
    open: std.ArrayList(u32) = .empty,
    /// Per track and block: bit 0, its source unchanged at the block's
    /// start; bit 1, at its end.
    alive: std.AutoHashMapUnmanaged(u64, u2) = .empty,
    /// The dominator tree's children of each block, in reverse postorder.
    kids_start: []u32 = &.{},
    kids: []G.Block = &.{},
    sinks: std.ArrayList(Sink) = .empty,
    /// Per block, whether a sink is placed at it.
    sunk_at: []bool = &.{},
    /// Per sink lane, its value in the output while emitting.
    lane_values: []?G.Value = &.{},
    lane_live: []bool = &.{},
    lane_track: []u32 = &.{},
    /// Per value, the first value computing the same: roots compare by it.
    canon: []const u32,
    /// Per value, whether it addresses storage nothing changes while the
    /// body runs: a read-only input, or for a read-only view, what it
    /// names, deeply (`inputs`).
    unchanging: []bool = &.{},
    /// The hidden result home is fresh caller storage no other pointer
    /// reaches.
    fresh_result: bool = false,
    /// Writes take out whole entries, as a loop body's do at its header.
    strict: bool = false,
    /// Decide writes to slots by the bytes read after them (`deadBytes`).
    bytes: bool = false,
    /// Fills narrowed to the bytes read after them: offset and bytes.
    narrowed: std.AutoHashMapUnmanaged(u32, [2]u32) = .empty,
    /// Per candidate slot asked about, which bytes some write gives a value.
    written: std.AutoHashMapUnmanaged(u32, []bool) = .empty,

    const Access = struct {
        ctx: *const anyopaque,
        get: *const fn (*const anyopaque, G.Entry) CallAccess.Access,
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
                fn get(ctx: *const anyopaque, e: G.Entry) CallAccess.Access {
                    const r: R = @ptrCast(@alignCast(@constCast(ctx)));
                    return r.access(e);
                }
            }.get,
        };
        const candidate = try a.alloc(bool, g.slots.items.len);
        for (candidate, ix.slot_use, g.slots.items) |*c, use, st| c.* = use != .escaping and !st.exposed;
        const promoted = try a.alloc(bool, g.slots.items.len);
        for (promoted, ix.slot_use) |*p, use| p.* = use != .escaping;
        for (g.insts.items) |row| if (row.op == .mem_copy) for ([_]G.Value{ row.op.mem_copy.dest, row.op.mem_copy.src }) |v| {
            const slot = ix.slot_root[n(v)];
            if (slot != none) promoted[slot] = false;
        };
        const canon = try numbering(a, ix);
        for (g.item_bounds.items) |item| extent[canon[n(item.pointer)]] = @max(extent[canon[n(item.pointer)]], item.stride);
        for (g.input_homes.items) |home| extent[canon[n(home.address)]] = @max(extent[canon[n(home.address)]], home.bytes);
        return .{ .a = a, .g = g, .ix = ix, .canon = canon, .private = private, .promoted = promoted, .pinned = try Ix.shapeUses(ix, a), .extent = extent, .acts = acts, .access = access, .sole = try soleCopies(a, ix), .candidate = candidate };
    }

    fn unknownAccess(_: *const anyopaque, _: G.Entry) CallAccess.Access {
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
        } else return if (slot != none) .{ .slot = true, .id = slot, .offset = 0, .exact = false } else .{ .slot = false, .id = m.canon[n(v)], .offset = 0, .exact = false };
        return .{ .slot = false, .id = m.canon[n(v)], .offset = offset };
    }

    /// The alias query: storage identity, slot privacy and what the
    /// parameter modes say. Accesses rooted in different slots, or in
    /// disjoint ranges of one root, are apart; a private slot is apart from
    /// every access not rooted in it; storage nothing changes during the
    /// call (a read-only input, or what a read-only view names) is apart
    /// from every write, and the hidden result home, fresh caller storage,
    /// from every other root.
    fn mayAlias(m: *const Memory, x: Root, xb: u64, y: Root, yb: u64) bool {
        if (x.slot == y.slot and x.id == y.id) {
            if (!x.exact or !y.exact) return true;
            return x.offset < y.offset + @as(i64, @intCast(yb)) and y.offset < x.offset + @as(i64, @intCast(xb));
        }
        if (x.slot and y.slot) return false;
        if (x.slot and m.private[x.id]) return false;
        if (y.slot and m.private[y.id]) return false;
        if (m.unchangingRoot(x) or m.unchangingRoot(y)) return false;
        if (m.fresh_result and ((!x.slot and x.id == 0) or (!y.slot and y.id == 0))) return false;
        return true;
    }

    fn unchangingRoot(m: *const Memory, r: Root) bool {
        return !r.slot and m.unchanging.len != 0 and m.unchanging[r.id];
    }

    /// What the parameter modes say about this body's inputs: which values
    /// address storage nothing changes while it runs (`unchanging`), and
    /// whether its result home is fresh.
    fn inputs(m: *Memory, resolver: anytype) A.Error!void {
        const g = m.g;
        const ix = m.ix;
        if (@TypeOf(resolver) != void) m.fresh_result = resolver.ownResultHome() and freshResult(m.a, ix, resolver);
        if (g.input_homes.items.len == 0) return;
        const ok = try Words.readOnlyInputs(m.a, ix);
        if (std.mem.indexOfScalar(bool, ok, true) == null) return;
        m.unchanging = try m.a.alloc(bool, g.types.items.len);
        @memset(m.unchanging, false);
        // Per value, whether it addresses what a read-only view names,
        // deeply: a pointer read from there names it too.
        const deep = try m.a.alloc(bool, g.types.items.len);
        @memset(deep, false);
        for (g.input_homes.items, ok) |home, yes| if (yes) {
            m.unchanging[n(home.address)] = true;
            deep[n(home.address)] = home.view;
        };
        var broken = false;
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count]) |row| switch (row.op) {
                .ptr_add => |p| {
                    m.unchanging[n(row.result.?)] = m.unchanging[n(p[0])];
                    deep[n(row.result.?)] = deep[n(p[0])];
                },
                .load => |l| if (deep[n(l.pointer)] and g.ty(row.result.?) == .ptr) {
                    m.unchanging[n(row.result.?)] = true;
                    deep[n(row.result.?)] = true;
                },
                // The language keeps it unchanged; a write through it, or
                // a C or runtime call given it, would be outside the
                // language's view: then only the inputs themselves hold.
                .store => |x| broken = broken or deep[n(x.pointer)],
                .mem_copy => |x| broken = broken or deep[n(x.dest)],
                .mem_fill => |x| broken = broken or deep[n(x.dest)],
                .foreign_call, .runtime_call => {
                    var visit: Deep = .{ .deep = deep };
                    _ = G.mapOp(row.op, &visit, null) catch unreachable;
                    broken = broken or visit.found;
                },
                else => {},
            };
        }
        if (broken) for (m.unchanging, deep) |*f, d| {
            if (d) f.* = false;
        };
        for (g.input_homes.items, ok) |home, yes| if (yes) {
            m.unchanging[n(home.address)] = true;
        };
        for (m.unchanging, 0..) |f, v| if (f) {
            m.unchanging[m.canon[v]] = true;
        };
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
        // The oldest entry is forgotten: taken out as a write would, so a
        // join below, which sees its dominator's table again, doesn't
        // take it back after a write here it never saw.
        if (m.entries.items.len - m.floor >= max_scope) {
            const k = m.floor;
            m.floor += 1;
            if (!m.entries.items[k].dead) {
                m.entries.items[k].dead = true;
                try m.kills.append(m.a, @intCast(k));
            }
        }
        try m.entries.append(m.a, e);
    }

    /// Take out entry `k` and what it shadows: an older fill or copy it
    /// overlaps at its own root holds no longer for the bytes the newer
    /// one wrote, so neither stays.
    fn kill(m: *Memory, k: usize) A.Error!void {
        const e = m.entries.items[k];
        m.entries.items[k].dead = true;
        try m.kills.append(m.a, @intCast(k));
        if (!e.root.exact) return;
        for (m.entries.items[m.floor..k], m.floor..) |o, j| {
            if (o.dead or o.what == .value or o.root.slot != e.root.slot or o.root.id != e.root.id) continue;
            if (o.root.offset >= e.root.offset + e.bytes or e.root.offset >= o.root.offset + o.bytes) continue;
            m.entries.items[j].dead = true;
            try m.kills.append(m.a, @intCast(j));
        }
    }

    /// Take out what a write of `bytes` at `at` may change.
    /// A fill or a copy that a write at its own root changes only in part
    /// stays for the rest of its bytes, the newer entry shadowing it (a
    /// record's fields written over its clearing fill); the kill log
    /// still names it, so a join that one way in reaches through the
    /// write takes it out.
    fn write(m: *Memory, at: Root, bytes: u64) (A.Error || error{WorkLimit})!void {
        return m.writeCovered(at, bytes, false);
    }

    /// `write`, for a write whose own entry, added next, covers its bytes:
    /// only then may it shadow what it overlaps of an older entry.
    fn writeCovered(m: *Memory, at: Root, bytes: u64, covered: bool) (A.Error || error{WorkLimit})!void {
        if (bytes == 0) return;
        try m.spend(m.entries.items.len - m.floor);
        for (m.scope(), m.floor..) |e, k| {
            if (e.dead) continue;
            if (e.what == .copy and m.mayAlias(at, bytes, e.what.copy.root, e.bytes)) {
                try m.kill(k);
                continue;
            }
            if (!m.mayAlias(at, bytes, e.root, e.bytes)) continue;
            const partial = covered and !m.strict and e.what != .value and at.exact and e.root.exact and at.slot == e.root.slot and at.id == e.root.id and
                (at.offset > e.root.offset or at.offset + @as(i64, @intCast(bytes)) < e.root.offset + e.bytes);
            if (partial) try m.kills.append(m.a, @intCast(k)) else try m.kill(k);
        }
    }

    /// A call reaches everything but private slots and storage nothing
    /// changes during the call.
    fn call(m: *Memory) (A.Error || error{WorkLimit})!void {
        try m.spend(m.entries.items.len - m.floor);
        for (m.scope(), m.floor..) |e, k| {
            if (e.dead) continue;
            const kept = m.untouched(e.root) and (e.what != .copy or m.untouched(e.what.copy.root));
            if (!kept) try m.kill(k);
        }
    }

    /// Storage no call reaches.
    fn untouched(m: *const Memory, r: Root) bool {
        return (r.slot and m.private[r.id]) or m.unchangingRoot(r);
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
        // The newest entry the read overlaps decides: a newer write shadows
        // what it overlaps of an older fill or copy.
        var k = m.entries.items.len;
        const e = while (k > m.floor) {
            k -= 1;
            const e = m.entries.items[k];
            if (e.dead or e.root.slot != at.slot or e.root.id != at.id) continue;
            if (at.offset >= e.root.offset + e.bytes or e.root.offset >= at.offset + bytes) continue;
            // A load's record changes nothing: what it doesn't tell, an
            // older entry may.
            if (e.root.offset > at.offset or at.offset + bytes > e.root.offset + e.bytes) {
                if (e.derived or e.loaded) continue;
                return null;
            }
            const shift: u32 = @intCast(at.offset - e.root.offset);
            switch (e.what) {
                // The views of one store a widened store adds are older.
                .value => |v| {
                    if (!e.far and Lanes.fits(m.g.ty(v), shift, ty))
                        return if (shift == 0 and std.meta.eql(m.g.ty(v), ty)) .{ .value = v } else .{ .part = .{ .value = v, .shift = shift } };
                    // Past a join no load takes a value, but a copy older
                    // than a load's record still reads its source there.
                    if (e.derived or e.loaded) continue;
                    return null;
                },
                .fill => |byte| return if (fillBits(ty, byte)) |bits| .{ .bits = bits } else null,
                .copy => break e,
            }
        } else return null;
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

    /// The dominator tree in preorder, each block's children in reverse
    /// postorder: every way into a join that its dominator doesn't reach
    /// through the join itself is walked before the join.
    fn preorder(m: *Memory) A.Error![]G.Block {
        const ix = m.ix;
        const count = m.g.blocks.items.len;
        const start = try m.a.alloc(u32, count + 1);
        @memset(start, 0);
        for (ix.rpo[1..]) |b| start[n(ix.idom[n(b)]) + 1] += 1;
        for (1..count + 1) |i| start[i] += start[i - 1];
        const fill = try m.a.dupe(u32, start[0..count]);
        const children = try m.a.alloc(G.Block, ix.rpo.len);
        for (ix.rpo[1..]) |b| {
            const p = n(ix.idom[n(b)]);
            children[fill[p]] = b;
            fill[p] += 1;
        }
        m.kids_start = start;
        m.kids = children;
        const out = try m.a.alloc(G.Block, ix.rpo.len);
        var stack: std.ArrayList(G.Block) = try .initCapacity(m.a, ix.rpo.len);
        stack.appendAssumeCapacity(.entry);
        var k: usize = 0;
        while (stack.pop()) |b| {
            out[k] = b;
            k += 1;
            const kids = children[start[n(b)]..start[n(b) + 1]];
            var j = kids.len;
            while (j > 0) {
                j -= 1;
                stack.appendAssumeCapacity(kids[j]);
            }
        }
        return out[0..k];
    }

    /// What a block with more than one way in sees of its dominator's
    /// table: what no way in may change. A forward way in reports what it
    /// took out on its path from the dominator (`leave`); a loop's back
    /// edges bring every write, call and marker of the loop's body. A join
    /// whose ways in didn't all report, as into an irreducible region,
    /// starts empty.
    fn enter(m: *Memory, b: G.Block) (A.Error || error{WorkLimit})!void {
        const ix = m.ix;
        var forward: u32 = 0;
        var loop = false;
        for (ix.preds(b)) |p| {
            if (!ix.reachable(p)) continue;
            if (ix.dominates(b, p)) loop = true else forward += 1;
        }
        const j = &m.joins[n(b)];
        if (b == .entry or forward != j.edges) return m.forget();
        const len = m.entries.items.len;
        try m.spend(j.kills.items.len + len - m.floor);
        for (j.kills.items) |k| if (k >= m.floor and k < len and !m.entries.items[k].dead) try m.kill(k);
        // No load takes a value past a join: forwarded there, it would
        // live across every way in, and the allocator gives a value one
        // register for its whole life or a home at each use (raytrace's
        // sphere fields, read again after its hit test, spilled the ray in
        // the loop: +17% instructions). Promotion carries a closed slot's
        // values across joins as parameters. A copy or a fill is read again
        // where its reader is, so it lengthens no value's life. A copy out
        // of a home built at its destination (`construct`) still writes a
        // value from before the join, as the home's own store would have.
        for (m.entries.items[m.floor..len], m.floor..) |*e, k| if (!e.dead and !e.far and e.what == .value) {
            e.far = true;
            try m.fars.append(m.a, @intCast(k));
        };
        if (loop) m.loopBody(b) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WorkLimit => try m.forget(),
        };
    }

    /// Start the block with an empty table. What it had is taken out as a
    /// write would, so a join this block leads into, whose dominator's
    /// table holds it still, hears that a way in may have changed it: an
    /// irreducible region's first block writes what it can't see.
    fn forget(m: *Memory) A.Error!void {
        for (m.scope(), m.floor..) |*e, k| if (!e.dead) {
            e.dead = true;
            try m.kills.append(m.a, @intCast(k));
        };
        m.floor = m.entries.items.len;
    }

    /// Take out what the natural loop headed by `h` may change.
    fn loopBody(m: *Memory, h: G.Block) (A.Error || error{WorkLimit})!void {
        const ix = m.ix;
        const g = m.g;
        if (m.stamp.len == 0) {
            m.stamp = try m.a.alloc(u32, g.blocks.items.len);
            @memset(m.stamp, none);
        }
        var work: std.ArrayList(G.Block) = .empty;
        m.stamp[n(h)] = n(h);
        try work.append(m.a, h);
        for (ix.preds(h)) |p| if (ix.reachable(p) and ix.dominates(h, p) and m.stamp[n(p)] != n(h)) {
            m.stamp[n(p)] = n(h);
            try work.append(m.a, p);
        };
        var k: usize = 1;
        while (k < work.items.len) : (k += 1) {
            const b = work.items[k];
            try m.spend(ix.preds(b).len);
            for (ix.preds(b)) |p| if (ix.reachable(p) and m.stamp[n(p)] != n(h)) {
                m.stamp[n(p)] = n(h);
                try work.append(m.a, p);
            };
        }
        m.strict = true;
        defer m.strict = false;
        for (work.items) |b| {
            const basic = g.basic(b);
            try m.spend(basic.count);
            for (g.insts.items[basic.start..][0..basic.count]) |inst| try m.clobber(inst.op);
        }
        // The loop's own blocks are stamped by their header; a later loop
        // with the same blocks restamps them.
        for (work.items) |b| m.stamp[n(b)] = none;
    }

    /// At the end of `b`, report to each join it leads into what its path
    /// from the join's dominator took out.
    fn leave(m: *Memory, b: G.Block, stack: []const Frame) A.Error!void {
        const Edges = struct {
            m: *Memory,
            from: G.Block,
            stack: []const Frame,
            failed: bool = false,

            pub fn edge(e: *@This(), to: G.Block) error{}!void {
                const ix = e.m.ix;
                if (ix.preds(to).len < 2 or ix.dominates(to, e.from)) return;
                const d = ix.idom[n(to)];
                var k = e.stack.len;
                const frame = while (k > 0) {
                    k -= 1;
                    if (e.stack[k].block == d) break e.stack[k];
                } else return;
                const j = &e.m.joins[n(to)];
                j.kills.appendSlice(e.m.a, e.m.kills.items[frame.kills..]) catch {
                    e.failed = true;
                    return;
                };
                j.edges += 1;
            }
        };
        var edges: Edges = .{ .m = m, .from = b, .stack = stack };
        m.g.basic(b).term.?.eachSuccessor(&edges) catch unreachable;
        if (edges.failed) return error.OutOfMemory;
    }

    /// Take out what an instruction may change.
    fn clobber(m: *Memory, op: G.Op) (A.Error || error{WorkLimit})!void {
        switch (op) {
            .store => |s| if (!m.promotes(s.pointer)) try m.write(m.root(s.pointer), m.g.ty(s.value).bytes()),
            .mem_fill => |f| if (!m.promotes(f.dest)) try m.write(m.root(f.dest), f.bytes),
            .mem_copy => |c| try m.write(m.root(c.dest), c.bytes),
            .lifetime => |l| try m.marker(n(l.slot)),
            .call => |c| switch (m.access.get(m.access.ctx, c.callee).memory) {
                .read => {},
                .result => try m.write(m.root(c.args[0]), std.math.maxInt(u32)),
                .unknown => try m.call(),
            },
            .runtime_call, .foreign_call, .call_indirect => if (G.effects(op) == .call) try m.call(),
            else => {},
        }
    }

    fn walk(m: *Memory, counts: *Counts) (A.Error || error{WorkLimit})!void {
        const ix = m.ix;
        const g = m.g;
        const order = try m.preorder();
        m.joins = try m.a.alloc(Join, g.blocks.items.len);
        @memset(m.joins, .{});
        var stack: std.ArrayList(Frame) = .empty;
        for (order) |b| {
            while (stack.items.len != 0 and !ix.dominates(stack.items[stack.items.len - 1].block, b)) {
                const frame = stack.pop().?;
                while (m.kills.items.len > frame.kills) m.entries.items[m.kills.pop().?].dead = false;
                while (m.fars.items.len > frame.fars) m.entries.items[m.fars.pop().?].far = false;
                m.entries.shrinkRetainingCapacity(frame.entries);
                m.floor = frame.floor;
                m.open.shrinkRetainingCapacity(frame.open);
            }
            try stack.append(m.a, .{ .block = b, .entries = m.entries.items.len, .kills = m.kills.items.len, .fars = m.fars.items.len, .floor = m.floor, .open = m.open.items.len });
            if (ix.preds(b).len != 1) try m.enter(b);
            try m.note(b, 1);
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
                                try m.add(.{ .root = s.root, .bytes = ty.bytes(), .what = .{ .value = r }, .loaded = true });
                                counts.sources += 1;
                            },
                        }
                        switch (found) {
                            .value => counts.loads += 1,
                            .part, .bits => counts.parts += 1,
                            .source => {},
                        }
                    };
                    try m.add(.{ .root = at, .bytes = ty.bytes(), .what = .{ .value = r }, .loaded = true });
                },
                .store => |s| {
                    if (m.promotes(s.pointer)) continue;
                    const at = m.root(s.pointer);
                    const ty = g.ty(s.value);
                    try m.writeCovered(at, ty.bytes(), true);
                    try m.add(.{ .root = at, .bytes = ty.bytes(), .what = .{ .value = s.value } });
                    // A narrow value stored over the padding after it reads
                    // back at its own width.
                    if (ty == .int and !ty.int.signed and ty.int.bits > 8) if (V.widened(m.ix, s.value)) |w| {
                        try m.add(.{ .root = at, .bytes = g.ty(w.bits).bytes(), .what = .{ .value = w.bits }, .derived = true });
                        if (w.source) |x| try m.add(.{ .root = at, .bytes = g.ty(x).bytes(), .what = .{ .value = x }, .derived = true });
                    };
                },
                .mem_fill => |f| {
                    if (m.promotes(f.dest)) continue;
                    const at = m.root(f.dest);
                    try m.writeCovered(at, f.bytes, m.ix.constant(f.byte) != null);
                    if (m.ix.constant(f.byte)) |byte| try m.add(.{ .root = at, .bytes = f.bytes, .what = .{ .fill = @truncate(byte) } });
                },
                .mem_copy => |c| {
                    const dest = m.root(c.dest);
                    if (try m.construct(i, c, dest, counts)) continue;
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
                    try m.writeCovered(dest, c.bytes, !m.mayAlias(dest, c.bytes, from, c.bytes));
                    if (!m.mayAlias(dest, c.bytes, from, c.bytes)) {
                        const before = m.entries.items.len;
                        try m.add(.{ .root = dest, .bytes = c.bytes, .what = .{ .copy = .{ .src = src, .delta = delta, .root = from, .reread = reread } } });
                        // A copy into a slot it alone writes may move to
                        // where its destination is read, while the source
                        // it reads stays as it was here.
                        if (reread and m.entries.items.len > before and dest.slot and m.sole[dest.id] == i) {
                            try m.open.append(m.a, @intCast(m.tracks.items.len));
                            try m.tracks.append(m.a, .{ .inst = @intCast(i), .block = b, .slot = dest.id, .entry = @intCast(before), .src = src, .delta = delta, .bytes = c.bytes });
                        }
                    }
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
            try m.note(b, 2);
            try m.leave(b, stack.items);
        }
    }

    /// A whole copy out of a frame slot whose bytes the table knows, as
    /// values, constant fills and copies of other storage, becomes those
    /// writes at the copy's destination: a record built in a home and
    /// copied out is built where it is kept, nested records and copies of
    /// other slots included, and the home goes when nothing else reads it
    /// (`mark` takes the copy back if something does). The writes' values
    /// are where they were; only the writes move.
    fn construct(m: *Memory, i: usize, c: @FieldType(G.Op, "mem_copy"), dest: Root, counts: *Counts) (A.Error || error{WorkLimit})!bool {
        const from = m.root(c.src);
        if (!from.slot or !from.exact or !dest.exact or c.bytes > max_built or c.bytes == 0) return false;
        if (!m.candidate[from.id] or (dest.slot and dest.id == from.id)) return false;
        const start = m.pieces.items.len;
        const ok = try m.recipe(from, c.bytes, 0, 0) and m.pieces.items.len - start <= max_pieces;
        const pieces = m.pieces.items[start..];
        var built = false;
        var zeros: u32 = 0;
        if (ok) for (pieces) |p| switch (p.what) {
            .copy => |x| if (m.mayAlias(dest, c.bytes, x.root, p.bytes)) break,
            .fill => |byte| {
                if (byte == 0) zeros += p.bytes;
                built = true;
            },
            .value => built = true,
        } else if (built and zeros <= max_zeros) {
            m.acts[i] = .{ .recipe = .{ .start = @intCast(start), .len = @intCast(pieces.len) } };
            counts.built += 1;
            try m.writeCovered(dest, c.bytes, true);
            for (pieces) |p| try m.add(.{ .root = dest.at(p.at), .bytes = p.bytes, .what = switch (p.what) {
                .value => |v| .{ .value = v },
                .fill => |byte| .{ .fill = byte },
                .copy => |x| .{ .copy = .{ .src = x.src, .delta = x.delta, .root = x.root, .reread = true } },
            } });
            return true;
        };
        m.pieces.shrinkRetainingCapacity(start);
        return false;
    }

    /// The writes that give `bytes` at `at` what the table says they hold,
    /// at `base` past the destination; false if some byte is unknown.
    fn recipe(m: *Memory, at: Root, bytes: u32, base: u32, depth: u32) (A.Error || error{WorkLimit})!bool {
        const owner = try m.a.alloc(u32, bytes);
        @memset(owner, none);
        try m.spend(m.entries.items.len - m.floor);
        var left = bytes;
        // A value a load read gives way to a copy that may be read again
        // for the same bytes: in its place it would cut a copied word into
        // two writes, which a word read after them can't take from the
        // store buffer (an interpreter's node passed on with its tag read).
        for ([_]bool{ false, true }) |loaded| {
            var k = m.entries.items.len;
            while (k > m.floor and left != 0) {
                k -= 1;
                const e = m.entries.items[k];
                if (e.dead or e.derived or e.root.slot != at.slot or e.root.id != at.id) continue;
                if (!loaded and e.loaded) continue;
                const lo = @max(e.root.offset, at.offset);
                const hi = @min(e.root.offset + e.bytes, at.offset + bytes);
                if (!loaded and e.what == .copy and !e.what.copy.reread) {
                    // Its loaded values, if any, are what a recipe can use.
                    continue;
                }
                var x = lo;
                while (x < hi) : (x += 1) {
                    const o = &owner[@intCast(x - at.offset)];
                    if (o.* == none) {
                        o.* = @intCast(k);
                        left -= 1;
                    }
                }
            }
        }
        // A byte no write in the body gives the slot (a tag's padding)
        // holds nothing the copy must carry: the destination keeps its own.
        if (left != 0) {
            if (!at.slot or !m.candidate[at.id]) return false;
            const written = try m.writtenBytes(at.id);
            for (owner, 0..) |o, x| if (o == none) {
                const b = at.offset + @as(i64, @intCast(x));
                if (b < 0 or b >= written.len or written[@intCast(b)]) return false;
            };
        }
        var lo: u32 = 0;
        while (lo < bytes) {
            var hi = lo + 1;
            while (hi < bytes and owner[hi] == owner[lo]) hi += 1;
            if (owner[lo] == none) {
                lo = hi;
                continue;
            }
            const e = m.entries.items[owner[lo]];
            const off: u32 = @intCast(at.offset + lo - e.root.offset);
            const len = hi - lo;
            switch (e.what) {
                .value => |v| if (!m.isZero(v)) {
                    if (off != 0 or len != e.bytes) return false;
                    try m.pieces.append(m.a, .{ .at = base + lo, .bytes = len, .what = .{ .value = v } });
                } else try m.fillPiece(base + lo, len, 0),
                .fill => |byte| try m.fillPiece(base + lo, len, byte),
                .copy => |c| {
                    const from = c.root.at(off);
                    const undo = m.pieces.items.len;
                    if (depth < max_chase and from.slot and try m.recipe(from, len, base + lo, depth + 1)) {} else {
                        m.pieces.shrinkRetainingCapacity(undo);
                        if (!c.reread) return false;
                        try m.pieces.append(m.a, .{ .at = base + lo, .bytes = len, .what = .{ .copy = .{ .src = c.src, .delta = c.delta + off, .root = from } } });
                    }
                },
            }
            lo = hi;
        }
        return true;
    }

    /// Per byte of a candidate slot, whether any write in the body gives
    /// it a value.
    fn writtenBytes(m: *Memory, slot: u32) A.Error![]const bool {
        const got = try m.written.getOrPut(m.a, slot);
        if (got.found_existing) return got.value_ptr.*;
        const out = try m.a.alloc(bool, m.g.slots.items[slot].size);
        @memset(out, false);
        got.value_ptr.* = out;
        for (m.g.insts.items) |row| {
            const dest, const bytes = switch (row.op) {
                .store => |x| .{ x.pointer, m.g.ty(x.value).bytes() },
                .mem_fill => |x| .{ x.dest, x.bytes },
                .mem_copy => |x| .{ x.dest, x.bytes },
                else => continue,
            };
            if (m.ix.slot_root[n(dest)] != slot) continue;
            const r = m.root(dest);
            if (!r.exact) {
                @memset(out, true);
                break;
            }
            const lo: usize = @intCast(std.math.clamp(r.offset, 0, @as(i64, @intCast(out.len))));
            const hi: usize = @intCast(std.math.clamp(r.offset + @as(i64, @intCast(bytes)), 0, @as(i64, @intCast(out.len))));
            @memset(out[lo..hi], true);
        }
        return out;
    }

    fn isZero(m: *const Memory, v: G.Value) bool {
        return switch ((m.ix.op(v) orelse return false).*) {
            .iconst, .fconst => |raw| raw == 0,
            .pnull => true,
            else => false,
        };
    }

    /// A constant fill piece, joined to the one before it when they meet.
    fn fillPiece(m: *Memory, at: u32, bytes: u32, byte: u8) A.Error!void {
        if (m.pieces.items.len != 0) {
            const last = &m.pieces.items[m.pieces.items.len - 1];
            if (last.what == .fill and last.what.fill == byte and last.at + last.bytes == at) {
                last.bytes += bytes;
                return;
            }
        }
        try m.pieces.append(m.a, .{ .at = at, .bytes = bytes, .what = .{ .fill = byte } });
    }

    /// Record which open tracks' sources are unchanged at this point of
    /// `b` (bit 1: its start, bit 2: its end).
    fn note(m: *Memory, b: G.Block, bit: u2) (A.Error || error{WorkLimit})!void {
        try m.spend(m.open.items.len);
        for (m.open.items) |t| {
            const k = m.tracks.items[t].entry;
            if (k < m.floor or k >= m.entries.items.len or m.entries.items[k].dead) continue;
            const slot = try m.alive.getOrPut(m.a, @as(u64, t) << 32 | n(b));
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* |= bit;
        }
    }

    fn aliveAt(m: *const Memory, t: u32, b: G.Block, bit: u2) bool {
        const v = m.alive.get(@as(u64, t) << 32 | n(b)) orelse return false;
        return v & bit != 0;
    }

    fn kidsOf(m: *const Memory, b: G.Block) []const G.Block {
        return m.kids[m.kids_start[n(b)]..m.kids_start[n(b) + 1]];
    }

    /// Move each tracked copy that something still reads after forwarding
    /// to the blocks that read its destination, at the top of the first
    /// block of each path that reads it while the copy's source is still
    /// what it was at the copy. A loop, or a join some way into which
    /// changes the source, takes the copy on its one edge in from above,
    /// or the copy stays where its last block above the join is. Where
    /// what lies below a moved copy only loads a few sparse lanes, it
    /// loads those lanes instead.
    fn sink(m: *Memory, counts: *Counts) (A.Error || error{WorkLimit})!void {
        if (m.tracks.items.len == 0) return;
        const g = m.g;
        const ix = m.ix;
        const track_of = try m.a.alloc(u32, g.slots.items.len);
        @memset(track_of, none);
        for (m.tracks.items, 0..) |t, k| track_of[t.slot] = @intCast(k);
        var scan: NeedScan = .{ .m = m, .track_of = track_of };
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            try m.spend(basic.count + 1);
            scan.enter = ix.dom[n(b)].enter;
            scan.in = b;
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, i| {
                scan.at = @intCast(i);
                switch (inst.op) {
                    .ptr_add => |p| if (ix.constant(p[1]) == null) scan.use(p[0]),
                    .load => |l| switch (m.acts[i]) {
                        .keep => scan.use(l.pointer),
                        // A read moved to a source reads it here.
                        .source => |x| scan.use(x.src),
                        else => {},
                    },
                    .mem_copy => |c| {
                        if (m.acts[i] == .recipe) {
                            // A built copy out of a moved copy's slot is
                            // never taken back (`run`): it reads no source.
                            const x = m.acts[i].recipe;
                            for (m.pieces.items[x.start..][0..x.len]) |p| if (p.what == .copy) scan.use(p.what.copy.src);
                        } else if (m.acts[i] == .source) scan.use(m.acts[i].source.src) else scan.use(c.src);
                        const slot = ix.slot_root[n(c.dest)];
                        if (slot == none or track_of[slot] == none or m.tracks.items[track_of[slot]].inst != i) scan.use(c.dest);
                    },
                    .call => |c| for (c.args, 0..) |arg, lane| {
                        if (m.acts[i] == .args) {
                            const x = m.acts[i].args;
                            for (m.passed.items[x.start..][0..x.len]) |p| {
                                if (p.lane == lane) {
                                    scan.use(p.src);
                                    break;
                                }
                            } else scan.use(arg);
                        } else scan.use(arg);
                    },
                    else => _ = G.mapOp(inst.op, &scan, null) catch unreachable,
                }
            }
            scan.at = none;
            _ = G.mapTerm(basic.term.?, &scan, null) catch unreachable;
        }
        if (scan.failed) return error.OutOfMemory;
        const needs = scan.needs.items;
        std.mem.sortUnstable(Need, needs, {}, Need.less);
        var start: usize = 0;
        for (m.tracks.items, 0..) |_, t| {
            var end = start;
            while (end < needs.len and needs[end].track == t) end += 1;
            defer start = end;
            if (end > start) try m.place(@intCast(t), needs[start..end], counts);
        }
        var lanes: usize = 0;
        for (m.sinks.items) |*x| {
            x.first = @intCast(lanes);
            lanes += x.lanes.len;
        }
        m.lane_values = try m.a.alloc(?G.Value, lanes);
        @memset(m.lane_values, null);
        m.lane_live = try m.a.alloc(bool, lanes);
        @memset(m.lane_live, false);
        m.lane_track = try m.a.alloc(u32, lanes);
        for (m.sinks.items) |x| @memset(m.lane_track[x.first..][0..x.lanes.len], x.track);
        // Lanes were numbered per sink while placing; make them global.
        for (m.acts) |*act| if (act.* == .lane) {
            act.lane = m.sinks.items[act.lane >> 8].first + (act.lane & 0xff);
        };
    }

    fn place(m: *Memory, t: u32, needs: []const Need, counts: *Counts) (A.Error || error{WorkLimit})!void {
        const ix = m.ix;
        const g = m.g;
        const track = m.tracks.items[t];
        const c = track.block;
        // Every read follows the copy.
        for (needs) |x| {
            const b = x.block;
            if (!ix.dominates(c, b) or (b == c and x.at != none and x.at < track.inst)) return;
        }
        var places: std.ArrayList(Place) = .empty;
        var stack: std.ArrayList(G.Block) = .empty;
        try stack.append(m.a, c);
        while (stack.pop()) |b| {
            try m.spend(1 + m.kidsOf(b).len);
            const range = ix.dom[n(b)];
            var need = for (needs) |x| {
                if (x.enter == range.enter) break true;
            } else false;
            const dirty = !m.aliveAt(t, b, 2);
            const before = places.items.len;
            if (!need) for (m.kidsOf(b)) |child| {
                if (!usedBelow(needs, ix.dom[n(child)])) continue;
                if (m.aliveAt(t, child, 1) and !ix.header[n(child)]) continue;
                if (!dirty and ix.preds(child).len != 1 and entered(ix, b, child)) {
                    try places.append(m.a, .{ .block = b, .to = child });
                } else need = true;
            };
            if (need) {
                // At the copy itself the source may differ before it.
                if (b == c) return;
                places.shrinkRetainingCapacity(before);
                try places.append(m.a, .{ .block = b });
                continue;
            }
            for (m.kidsOf(b)) |child| {
                if (usedBelow(needs, ix.dom[n(child)]) and m.aliveAt(t, child, 1) and !ix.header[n(child)]) try stack.append(m.a, child);
            }
        }
        const copy = g.insts.items[track.inst].op.mem_copy;
        m.acts[track.inst] = .{ .sunk = t };
        var whole = false;
        for (places.items) |at| {
            const k: u32 = @intCast(m.sinks.items.len);
            const range = ix.dom[n(at.to orelse at.block)];
            const lanes = try m.lanesBelow(needs, range, copy.bytes);
            try m.sinks.append(m.a, .{ .at = at, .track = t, .lanes = lanes orelse &.{} });
            m.tracks.items[t].sinks += 1;
            if (m.sunk_at.len == 0) {
                m.sunk_at = try m.a.alloc(bool, g.blocks.items.len);
                @memset(m.sunk_at, false);
            }
            m.sunk_at[n(at.block)] = true;
            const ls = lanes orelse {
                whole = true;
                continue;
            };
            counts.lanes += @intCast(ls.len);
            for (below(needs, range)) |x| {
                const load = g.insts.items[x.at];
                const lane: Lane = .{ .offset = @intCast(ix.slotOffset(load.op.load.pointer).?), .ty = g.ty(load.result.?) };
                const j = for (ls, 0..) |y, j| {
                    if (y.offset == lane.offset and std.meta.eql(y.ty, lane.ty)) break j;
                } else unreachable;
                m.acts[x.at] = .{ .lane = k << 8 | @as(u32, @intCast(j)) };
            }
        }
        if (whole) counts.sunk += 1;
    }

    /// The lanes the reads below a moved copy load, if they are only loads
    /// that cover at most half of the copy's bytes: denser reads keep one
    /// bulk move rather than many lanes live from that point on.
    fn lanesBelow(m: *const Memory, needs: []const Need, range: Ix.Interval, bytes: u32) A.Error!?[]const Lane {
        const g = m.g;
        var lanes: std.ArrayList(Lane) = .empty;
        var covered: u32 = 0;
        for (below(needs, range)) |x| {
            if (x.at == none) return null;
            const row = g.insts.items[x.at];
            if (row.op != .load or m.pinned[n(row.result.?)]) return null;
            const offset = m.ix.slotOffset(row.op.load.pointer) orelse return null;
            const lane: Lane = .{ .offset = @intCast(offset), .ty = g.ty(row.result.?) };
            for (lanes.items) |y| {
                if (y.offset == lane.offset and std.meta.eql(y.ty, lane.ty)) break;
            } else {
                if (lanes.items.len == max_lanes) return null;
                try lanes.append(m.a, lane);
                covered += lane.ty.bytes();
            }
        }
        if (covered * 2 > bytes) return null;
        return lanes.items;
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
        if (m.bytes) try m.deadBytes(&l, counts);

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
        m.read_slots = l.read;
        return keep;
    }

    /// Writes to a candidate slot whose bytes no path reads before they
    /// are written again or the body ends: a write that no read sees goes,
    /// and a fill only some of whose bytes are read narrows to them, as an
    /// absent optional's zero fill does to its tag when only the tag is
    /// tested. Backward liveness of each slot's bytes over the blocks.
    fn deadBytes(m: *Memory, l: *Live, counts: *Counts) A.Error!void {
        const g = m.g;
        const ix = m.ix;
        // Which slots: candidates something reads, with a fill or a copy
        // into them, whose reads are all plain (no moved copy, lane or
        // passed source takes their bytes at another point).
        const pick = try m.a.alloc(bool, g.slots.items.len);
        for (pick, l.candidate, l.read, g.slots.items) |*p, c, r, storage| p.* = c and r and storage.size <= Bytes.max;
        // An access at no known offset (a projection deeper than
        // `slotOffset` follows) or past the slot's end names bytes the
        // sweep can't, so its slot is left as it is.
        var filled = false;
        for (g.insts.items, 0..) |inst, i| {
            if (!l.insts[i]) continue;
            const first: G.Value, const second: ?G.Value, const bytes: u64 = switch (inst.op) {
                .load => |x| .{ x.pointer, null, g.ty(inst.result.?).bytes() },
                .store => |x| .{ x.pointer, null, g.ty(x.value).bytes() },
                .mem_fill => |x| .{ x.dest, null, x.bytes },
                .mem_copy => |x| .{ x.dest, x.src, x.bytes },
                else => continue,
            };
            for ([_]?G.Value{ first, second }) |p| {
                const slot = ix.slot_root[n(p orelse continue)];
                if (slot == none or !pick[slot]) continue;
                const at = ix.slotOffset(p.?) orelse std.math.maxInt(u64);
                if (at > g.slots.items[slot].size or bytes > g.slots.items[slot].size - at) pick[slot] = false;
            }
        }
        for (g.insts.items, 0..) |inst, i| {
            if (!l.insts[i] or inst.op != .mem_fill) continue;
            const slot = ix.slot_root[n(inst.op.mem_fill.dest)];
            if (slot != none and pick[slot]) filled = true;
        }
        if (!filled) return;
        for (m.tracks.items) |t| {
            pick[t.slot] = false;
            const from = ix.slot_root[n(t.src)];
            if (from != none) pick[from] = false;
        }
        for (m.passed.items) |p| {
            const from = ix.slot_root[n(p.src)];
            if (from != none) pick[from] = false;
        }
        for (g.item_bounds.items) |item| for ([_]?G.Value{ item.pointer, if (item.backing == .descriptor) item.backing.descriptor.base else null }) |v| {
            const slot = ix.slot_root[n(v orelse continue)];
            if (slot != none) pick[slot] = false;
        };
        const post = try m.a.alloc(G.Block, ix.rpo.len);
        for (ix.rpo, 0..) |b, k| post[ix.rpo.len - 1 - k] = b;
        const live_in = try m.a.alloc(Bytes, g.blocks.items.len);
        for (pick, 0..) |p, slot| {
            if (!p) continue;
            @memset(live_in, .{});
            // To a fixed point: each round is one backward sweep, and a
            // loop's back edges need at most one more round per nesting.
            var rounds: u32 = 0;
            while (true) : (rounds += 1) {
                if (rounds == 8) break;
                var changed = false;
                for (post) |b| {
                    m.spend(g.basic(b).count + 1) catch return;
                    var live = m.liveOut(live_in, b);
                    m.sweep(l, @intCast(slot), b, &live, null, counts);
                    if (!std.meta.eql(live, live_in[n(b)])) {
                        live_in[n(b)] = live;
                        changed = true;
                    }
                }
                if (!changed) break;
            } else unreachable;
            if (rounds == 8) continue;
            for (post) |b| {
                var live = m.liveOut(live_in, b);
                m.sweep(l, @intCast(slot), b, &live, live_in, counts);
            }
        }
    }

    fn liveOut(m: *const Memory, live_in: []const Bytes, b: G.Block) Bytes {
        const Union = struct {
            live: Bytes = .{},
            in: []const Bytes,
            pub fn edge(j: *@This(), to: G.Block) error{}!void {
                j.live.join(j.in[n(to)]);
            }
        };
        var j: Union = .{ .in = live_in };
        m.g.basic(b).term.?.eachSuccessor(&j) catch unreachable;
        return j.live;
    }

    /// Walk `b` backward from `live` at its end. With `apply`, decide each
    /// write to `slot` against the bytes read after it.
    fn sweep(m: *Memory, l: *Live, slot: u32, b: G.Block, live: *Bytes, apply: ?[]const Bytes, counts: *Counts) void {
        const g = m.g;
        const ix = m.ix;
        const basic = g.basic(b);
        var i = basic.start + basic.count;
        while (i > basic.start) {
            i -= 1;
            if (!l.insts[i]) continue;
            const inst = g.insts.items[i];
            const pointer: G.Value, const delta: u32 = switch (m.acts[i]) {
                .source => |x| .{ x.src, x.delta },
                .keep => switch (inst.op) {
                    .load => |x| .{ x.pointer, 0 },
                    .mem_copy => |c| .{ c.src, 0 },
                    else => .{ undefined, none },
                },
                else => .{ undefined, none },
            };
            // The write's bytes first: a copy reads its source before it
            // writes, and a copy within the slot reads what it overwrites.
            switch (inst.op) {
                .store, .mem_fill, .mem_copy => {
                    const dest, const bytes = switch (inst.op) {
                        .store => |x| .{ x.pointer, g.ty(x.value).bytes() },
                        .mem_fill => |x| .{ x.dest, x.bytes },
                        .mem_copy => |x| .{ x.dest, x.bytes },
                        else => unreachable,
                    };
                    if (ix.slot_root[n(dest)] == slot) {
                        const at: u32 = @intCast(ix.slotOffset(dest).?);
                        if (apply != null) {
                            const read = live.within(at, bytes);
                            if (read == null) {
                                l.insts[i] = false;
                                counts.dead += 1;
                            } else if (inst.op == .mem_fill and (read.?[0] != at or read.?[1] != bytes)) {
                                m.narrowed.put(m.a, @intCast(i), .{ read.?[0], read.?[1] }) catch {};
                                counts.narrowed += 1;
                            }
                        }
                        live.clear(at, bytes);
                    }
                },
                .lifetime => |x| if (n(x.slot) == slot) {
                    live.* = .{};
                },
                else => {},
            }
            if (delta != none and ix.slot_root[n(pointer)] == slot) {
                const at: u32 = @intCast(ix.slotOffset(pointer).? + delta);
                const bytes = switch (inst.op) {
                    .load => g.ty(inst.result.?).bytes(),
                    .mem_copy => |c| c.bytes,
                    else => unreachable,
                };
                live.set(at, bytes);
            }
        }
    }

    fn emit(m: *Memory, keep: []const bool) A.Error!G.Graph {
        const g = m.g;
        const ix = m.ix;
        var w = try Rebuild.Writer.init(m.a, g, ix.rpo.len, keep);
        for (ix.rpo) |b| try w.addBlock(b, &.{});
        for (ix.rpo) |b| {
            if (b != .entry) w.g.begin(w.m.block(b));
            const sunk = m.sunk_at.len != 0 and m.sunk_at[n(b)];
            if (sunk) for (m.sinks.items) |x| if (x.at.block == b and x.at.to == null) try m.emitSink(&w, x);
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |*inst, i| {
                if (!m.live[i]) continue;
                switch (m.acts[i]) {
                    .keep => if (m.narrowed.get(@intCast(i))) |x| {
                        const f = inst.op.mem_fill;
                        const at = m.ix.slotOffset(f.dest).?;
                        const dest = try V.itemAddress(&w.g, w.m.value(f.dest), x[0] - at);
                        try w.g.effect(.{ .mem_fill = .{ .dest = dest, .byte = w.m.value(f.byte), .bytes = x[1] } });
                    } else try w.write(inst.result, &inst.op),
                    .sunk => {},
                    .lane => |k| w.bind(inst.result.?, m.lane_values[k].?),
                    .recipe => |x| {
                        const dest = w.m.value(inst.op.mem_copy.dest);
                        for (m.pieces.items[x.start..][0..x.len]) |p| {
                            const at = try V.itemAddress(&w.g, dest, p.at);
                            switch (p.what) {
                                .value => |v| try V.write(&w.g, at, w.m.value(v)),
                                // Zeros as word stores, as a construction writes them.
                                .fill => |byte| if (byte == 0)
                                    try V.zeroPadding(&w.g, dest, p.at, p.at + p.bytes, G.word.bytes())
                                else
                                    try w.g.effect(.{ .mem_fill = .{ .dest = at, .bytes = p.bytes, .byte = try w.g.emit(G.status, .{ .iconst = byte }) } }),
                                .copy => |y| try w.g.effect(.{ .mem_copy = .{ .dest = at, .src = try V.itemAddress(&w.g, w.m.value(y.src), y.delta), .bytes = p.bytes } }),
                            }
                        }
                    },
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
            if (sunk and try m.endInto(&w, b, basic.term.?)) continue;
            try w.end(basic.term.?, &.{});
        }
        return w.finish();
    }

    /// End `b` with the copies moved onto its edges; false if it has none.
    fn endInto(m: *Memory, w: *Rebuild.Writer, b: G.Block, term: G.Term) A.Error!bool {
        var out = try G.mapTerm(term, &w.m, w.g.a);
        // A branch edge gets a block of its own, filled after this one ends.
        var edges: [2]?G.Block = .{ null, null };
        var edged = false;
        for (m.sinks.items) |x| if (x.at.block == b) if (x.at.to) |to| {
            edged = true;
            switch (out) {
                .jump => try m.emitSink(w, x),
                .branch => |*br| {
                    // `entered` admits only one edge from `b` to `to`.
                    const side: usize = if (term.branch.yes == to) 0 else 1;
                    if (edges[side] == null) edges[side] = try w.g.block();
                    if (side == 0) br.yes = edges[side].? else br.no = edges[side].?;
                },
                else => unreachable,
            }
        };
        if (!edged) return false;
        w.g.end(out);
        if (term != .branch) return true;
        for (edges, [2]G.Block{ term.branch.yes, term.branch.no }) |edge, to| if (edge) |block| {
            w.g.begin(block);
            for (m.sinks.items) |x| if (x.at.block == b and x.at.to == to) try m.emitSink(w, x);
            w.g.end(.{ .jump = .{ .to = w.m.block(to) } });
        };
        return true;
    }

    fn emitSink(m: *Memory, w: *Rebuild.Writer, x: Sink) A.Error!void {
        const t = m.tracks.items[x.track];
        if (x.lanes.len == 0) {
            if (!m.live[t.inst]) return;
            const c = m.g.insts.items[t.inst].op.mem_copy;
            const src = try V.itemAddress(&w.g, w.m.value(t.src), t.delta);
            return w.g.effect(.{ .mem_copy = .{ .dest = w.m.value(c.dest), .src = src, .bytes = c.bytes, .snapshot = c.snapshot } });
        }
        for (x.lanes, x.first..) |lane, k| {
            if (!m.lane_live[k]) continue;
            m.lane_values[k] = try V.read(&w.g, lane.ty, try V.itemAddress(&w.g, w.m.value(t.src), t.delta + lane.offset));
        }
    }

    /// A whole slot copied from a source the call can't change, passed to
    /// a lane the callee only reads through, is passed as that source: the
    /// callee writes nothing, or only its result home apart from it, or the
    /// source is a private slot no call reaches.
    fn forwardArgs(m: *Memory, i: usize, args: []const G.Value, access: CallAccess.Access, counts: *Counts) (A.Error || error{WorkLimit})!void {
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
        var k = m.entries.items.len;
        while (k > m.floor) {
            k -= 1;
            const e = m.entries.items[k];
            // A load changed nothing under it.
            if (e.dead or e.loaded or e.root.slot != at.slot or e.root.id != at.id) continue;
            if (at.offset >= e.root.offset + e.bytes or e.root.offset >= at.offset + bytes) continue;
            if (e.what != .copy or !e.what.copy.reread) return null;
            return if (e.root.offset <= at.offset and at.offset + bytes <= e.root.offset + e.bytes) e else null;
        }
        return null;
    }
};

/// Which bytes of a slot are read later.
const Bytes = struct {
    words: [4]u64 = @splat(0),
    const max = 256;

    fn bits(at: u32, bytes: u32, word: u32) u64 {
        const lo = @max(at, word * 64);
        const hi = @min(at + bytes, word * 64 + 64);
        if (lo >= hi) return 0;
        const len: u7 = @intCast(hi - lo);
        const ones: u64 = if (len == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(len)) - 1;
        return ones << @intCast(lo - word * 64);
    }

    fn set(x: *Bytes, at: u32, bytes: u32) void {
        for (&x.words, 0..) |*w, k| w.* |= bits(at, bytes, @intCast(k));
    }

    fn clear(x: *Bytes, at: u32, bytes: u32) void {
        for (&x.words, 0..) |*w, k| w.* &= ~bits(at, bytes, @intCast(k));
    }

    fn join(x: *Bytes, y: Bytes) void {
        for (&x.words, y.words) |*w, v| w.* |= v;
    }

    /// The first and the span of the bytes read in `at`..`at + bytes`.
    fn within(x: Bytes, at: u32, bytes: u32) ?[2]u32 {
        var lo: ?u32 = null;
        var hi: u32 = 0;
        for (x.words, 0..) |w, k| {
            const hit = w & bits(at, bytes, @intCast(k));
            if (hit == 0) continue;
            const first: u32 = @intCast(k * 64 + @ctz(hit));
            if (lo == null) lo = first;
            hi = @intCast(k * 64 + 64 - @clz(hit));
        }
        return if (lo) |first| .{ first, hi - first } else null;
    }
};

const Deep = struct {
    deep: []const bool,
    found: bool = false,
    pub fn value(d: *Deep, v: G.Value) G.Value {
        if (d.deep[n(v)]) d.found = true;
        return v;
    }
    pub fn block(_: *Deep, b: G.Block) G.Block {
        return b;
    }
};

/// The hidden result pointer is input 0. Fresh when every use of an
/// address based on it is a fixed projection, the address of a load or
/// write, or the result lane of a direct call with a result home.
fn freshResult(a: A, ix: *const Ix.Index, resolver: anytype) bool {
    const g = ix.g;
    const based = a.alloc(bool, g.types.items.len) catch return false;
    @memset(based, false);
    based[0] = true;
    var check: Based = .{ .based = based };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| {
            switch (row.op) {
                .ptr_add => |x| if (ix.constant(x[1]) != null) {
                    based[n(row.result.?)] = based[n(x[0])];
                    continue;
                } else {
                    _ = check.value(x[0]);
                },
                .load, .mem_copy, .mem_fill => continue,
                .store => |x| _ = check.value(x.value),
                .call => |c| for (c.args, 0..) |arg, lane| {
                    if (lane != 0 or !resolver.resultHome(c.callee)) _ = check.value(arg);
                },
                else => _ = G.mapOp(row.op, &check, null) catch unreachable,
            }
            if (check.found) return false;
        }
        _ = G.mapTerm(basic.term.?, &check, null) catch unreachable;
        if (check.found) return false;
    }
    return true;
}

const Based = struct {
    based: []const bool,
    found: bool = false,
    pub fn value(c: *Based, v: G.Value) G.Value {
        if (c.based[n(v)]) c.found = true;
        return v;
    }
    pub fn block(_: *Based, b: G.Block) G.Block {
        return b;
    }
};

/// Value numbering: per value, the first value in reverse postorder that
/// computes the same pure operation of the same numbered operands, so the
/// walk sees addresses equal however often they were computed (a spliced
/// callee's projection of the caller's base). SSA values don't change, so
/// one table for the body is sound.
fn numbering(a: A, ix: *const Ix.Index) A.Error![]u32 {
    const g = ix.g;
    const canon = try a.alloc(u32, g.types.items.len);
    for (canon, 0..) |*c, v| c.* = @intCast(v);
    const Key = struct { tag: u8, sub: u8, ty: u16, x: u64, y: u32 };
    var table: std.AutoHashMapUnmanaged(Key, u32) = .empty;
    try table.ensureTotalCapacity(a, @intCast(@min(g.insts.items.len, 1 << 16)));
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| {
            const r = row.result orelse continue;
            const ty: u16 = switch (g.ty(r)) {
                .int => |int| @as(u16, int.bits) << 1 | @intFromBool(int.signed),
                .ptr => 1 << 12,
                .bool_ => 2 << 12,
                .f32 => 3 << 12,
                .f64 => 4 << 12,
            };
            const key: Key = switch (row.op) {
                .iconst => |bits| .{ .tag = 1, .sub = 0, .ty = ty, .x = bits, .y = 0 },
                .ptr_add => |p| .{ .tag = 2, .sub = 0, .ty = ty, .x = canon[n(p[0])], .y = canon[n(p[1])] },
                .arithmetic => |x| blk: {
                    var l = canon[n(x.operands[0])];
                    var o = canon[n(x.operands[1])];
                    switch (x.op) {
                        .add, .mul, .bit_and, .bit_or, .bit_xor => if (l > o) std.mem.swap(u32, &l, &o),
                        else => {},
                    }
                    break :blk .{ .tag = 3, .sub = @backingInt(x.op), .ty = ty, .x = l, .y = o };
                },
                .convert => |v| .{ .tag = 4, .sub = 0, .ty = ty, .x = canon[n(v)], .y = 0 },
                else => continue,
            };
            const slot = try table.getOrPut(a, key);
            if (slot.found_existing) canon[n(r)] = slot.value_ptr.* else slot.value_ptr.* = n(r);
        }
    }
    return canon;
}

/// Lanes a moved copy loads instead of copying.
const max_lanes = 8;

/// The needs in a dominator subtree.
fn below(needs: []const Need, range: Ix.Interval) []const Need {
    const lo = firstNeed(needs, range.enter);
    var hi = lo;
    while (hi < needs.len and needs[hi].enter <= range.leave) hi += 1;
    return needs[lo..hi];
}

fn usedBelow(needs: []const Need, range: Ix.Interval) bool {
    const lo = firstNeed(needs, range.enter);
    return lo < needs.len and needs[lo].enter <= range.leave;
}

fn firstNeed(needs: []const Need, enter: u32) usize {
    var lo: usize = 0;
    var hi = needs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (needs[mid].enter < enter) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The only way into `child` from outside its subtree is one edge from
/// `b`, which ends in a jump or a branch.
fn entered(ix: *const Ix.Index, b: G.Block, child: G.Block) bool {
    switch (ix.g.basic(b).term.?) {
        .jump, .branch => {},
        else => return false,
    }
    var from_b: u32 = 0;
    for (ix.preds(child)) |pred| {
        if (pred == b) from_b += 1 else if (ix.reachable(pred) and !ix.dominates(child, pred)) return false;
    }
    return from_b == 1;
}

/// Uses of tracked copies' destinations the walk didn't forward.
const NeedScan = struct {
    m: *const Memory,
    track_of: []const u32,
    needs: std.ArrayList(Need) = .empty,
    enter: u32 = 0,
    in: G.Block = .entry,
    at: u32 = 0,
    failed: bool = false,

    fn use(s: *NeedScan, v: G.Value) void {
        const slot = s.m.ix.slot_root[n(v)];
        if (slot == none or s.track_of[slot] == none) return;
        s.needs.append(s.m.a, .{ .track = s.track_of[slot], .enter = s.enter, .at = s.at, .block = s.in }) catch {
            s.failed = true;
        };
    }

    pub fn value(s: *NeedScan, v: G.Value) G.Value {
        s.use(v);
        return v;
    }

    pub fn block(_: *NeedScan, b: G.Block) G.Block {
        return b;
    }
};

/// Per slot, its one write if that is a whole copy into it at offset 0
/// and no marker or receipt names the slot; else `none`.
fn soleCopies(a: A, ix: *const Ix.Index) A.Error![]u32 {
    const g = ix.g;
    const sole = try a.alloc(u32, g.slots.items.len);
    @memset(sole, none);
    const writes = try a.alloc(u8, g.slots.items.len);
    @memset(writes, 0);
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, i| {
            const dest = switch (inst.op) {
                .store => |x| x.pointer,
                .mem_fill => |x| x.dest,
                .mem_copy => |x| x.dest,
                .lifetime => |l| {
                    writes[n(l.slot)] = 2;
                    continue;
                },
                else => continue,
            };
            const slot = ix.slot_root[n(dest)];
            if (slot == none) continue;
            writes[slot] +|= 1;
            if (inst.op != .mem_copy) continue;
            const c = inst.op.mem_copy;
            if (ix.slotOffset(c.dest) == 0 and c.bytes == g.slots.items[slot].size and ix.slot_root[n(c.src)] != slot) sole[slot] = @intCast(i);
        }
    }
    for (g.item_bounds.items) |item| {
        for ([_]?G.Value{ item.pointer, if (item.backing == .descriptor) item.backing.descriptor.base else null }) |v| {
            const slot = ix.slot_root[n(v orelse continue)];
            if (slot != none) writes[slot] = 2;
        }
    }
    for (sole, writes, g.slots.items) |*x, w, storage| if (w != 1 or storage.exposed) {
        x.* = none;
    };
    return sole;
}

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
            .recipe => |x| {
                l.address(op.mem_copy.dest);
                for (l.m.pieces.items[x.start..][0..x.len]) |p| switch (p.what) {
                    .value => |v| _ = l.value(v),
                    .copy => |y| _ = l.value(y.src),
                    .fill => {},
                };
            },
            .sunk => |t| {
                l.address(op.mem_copy.dest);
                _ = l.value(l.m.tracks.items[t].src);
            },
            .lane => |k| {
                l.m.lane_live[k] = true;
                _ = l.value(l.m.tracks.items[l.m.lane_track[k]].src);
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
