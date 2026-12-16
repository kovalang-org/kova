//! Compact image-owned copies of final graphs, never their build arenas or indexes.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Policy = @import("../code_policy.zig");
const Runtime = @import("../runtime.zig");
const A = std.mem.Allocator;

const Size = enum { small, large, outside };
pub const small_ops = 80;
pub const small_blocks = 24;
// Core spells out address arithmetic, loads and stores. Calibrate the
// large instruction limit against the final lookup variants.
pub const large_ops = 256;
pub const large_blocks = 40;
/// A caller's growth caps: what one caller may splice in all.
pub const splice_insts = 4096;
pub const splice_blocks = 512;

fn size(g: *const G.Graph) Size {
    const blocks = g.blocks.items.len;
    const ops = g.insts.items.len;
    if (blocks <= small_blocks and ops <= small_ops) return .small;
    if (blocks <= large_blocks and ops <= large_ops) return .large;
    return .outside;
}

pub fn small(g: *const G.Graph) bool {
    return size(g) == .small;
}

pub fn fits(g: *const G.Graph) bool {
    return size(g) != .outside;
}

pub fn slotCost(s: G.Storage) u64 {
    return @as(u64, @max(s.size, 1)) + s.alignment - 1;
}

pub const Variant = struct {
    g: G.Graph,
    order: []const G.Block,
    /// The block dominating every use of the inherited site, if it has one:
    /// a splice makes the call's site text there, often only on a rare path.
    site_block: ?G.Block,
    slot_bytes: usize,
    arrays: []const ArrayFormal,
    /// Receipt addresses whose items word is read before their check
    /// succeeds, from a read-only input: a splice reads it again.
    early_items: []const G.Value,
    activation_homes: []const G.Slot,
    end_homes: []const G.Slot,
    /// Per formal, the words the body reads and writes directly through it
    /// (a load, store, copy or fill at a fixed offset): what a splice onto
    /// a caller's slot turns into values.
    homes: []const u32,
    /// Branches and switches on a formal, or on a fixed-offset read through
    /// one: a literal actual there decides them.
    tests: []const Test,
    /// Blocks that end in a return.
    returns: u32,

    const ArrayFormal = struct { formal: u32, count: u32, stride: u32 };

    /// A test of `formal`'s value, or of the `width`-byte read at `offset`
    /// through it. `arms[i]` counts the instructions only the successor for
    /// a value equal to `keys[i]` reaches, and the last arm those only the
    /// successor for any other value reaches.
    pub const Test = struct {
        formal: u32,
        offset: ?u32,
        width: u8,
        keys: []const u64,
        arms: []const u32,

        /// What a literal subject removes: the test and every arm it doesn't take.
        pub fn removed(t: Test, value: u64) u32 {
            const taken = std.mem.indexOfScalar(u64, t.keys, value) orelse t.keys.len;
            var sum: u32 = 1;
            for (t.arms, 0..) |arm, i| {
                if (i != taken) sum += arm;
            }
            return sum;
        }
    };
};

pub const Store = struct {
    arena: std.heap.ArenaAllocator = .init(@import("../../arena_backing.zig").allocator),
    bytes: usize = 0, // physical payload, for the report only
    /// Units charged to the budget, of variants kept past it, and of those
    /// past the large size kept for the one call that can splice them.
    units: u64 = 0,
    unbudgeted: u64 = 0,
    once_units: u64 = 0,
    kept: usize = 0,
    capped: usize = 0,
    limit: u64 = min_limit,

    const min_limit = 8 * 1024 * 1024;

    pub fn init(bodies: usize) Store {
        // Repeated modules need room for their own copies. Budget by the
        // number of candidate bodies, with headroom for small images.
        return .{ .limit = @max(min_limit, @as(u64, bodies) *| (2 * 1024)) };
    }

    pub fn deinit(s: *Store) void {
        s.arena.deinit();
    }

    pub fn keep(s: *Store, ix: *const Ix.Index) A.Error!?*const Variant {
        return s.keepForCall(ix, false);
    }

    /// `once`: the program calls the body from one site, which may splice
    /// it at any size the per-caller caps allow.
    pub fn keepForCall(s: *Store, ix: *const Ix.Index, once: bool) A.Error!?*const Variant {
        const g = ix.g;
        if (g.trace != .none) return null;
        if (!fits(g) and !(once and g.insts.items.len <= splice_insts and g.blocks.items.len < splice_blocks)) return null;
        // One within the small size is kept past the budget: the size
        // bounds it, so the store stays linear in the bodies, and a trivial
        // callee built late is never left a call. One past the large size
        // called from one site draws on a budget of its own, so the larger
        // variants loops splice keep theirs.
        if (small(g)) return s.keepGraph(ix, std.math.maxInt(u64), &s.unbudgeted);
        if (!fits(g)) return s.keepGraph(ix, s.limit -| s.once_units, &s.once_units);
        return s.keepGraph(ix, s.limit -| s.units, &s.units);
    }

    pub fn keepOperator(s: *Store, ix: *const Ix.Index) A.Error!?*const Variant {
        const g = ix.g;
        if (g.trace != .linked or g.trace.linked == null or !small(g) or g.sanitize != .none) return null;
        // Only a call-free body can defer linking its frame to the panic edge.
        for (g.insts.items) |inst| {
            const calls = switch (inst.op) {
                .mem_copy => |c| Policy.copyNeedsCall(c.bytes),
                .mem_fill => |f| f.bytes != 0,
                .lifetime => |l| !g.slots.items[n(l.slot)].bounded and g.slots.items[n(l.slot)].exposed,
                else => G.effects(inst.op) == .call,
            };
            if (calls) return null;
        }
        for (ix.rpo) |b| {
            const term = g.basic(b).term.?;
            if (term == .panic and (term.panic.reason != .message or term.panic.site.inherited)) return null;
            var short: [2]G.Block = undefined;
            for (term.successors(&short)) |to| if (ix.rank[n(to)] <= ix.rank[n(b)]) return null;
        }
        // Bound retained literals per leaf, not per image: unrelated
        // operators must not change which calls a development body splices.
        return s.keepGraph(ix, 32 * 1024, &s.units);
    }

    /// `limit`: the units this variant may charge to `account`.
    fn keepGraph(s: *Store, ix: *const Ix.Index, limit: u64, account: *u64) A.Error!?*const Variant {
        const g = ix.g;
        if (g.shape.foreign or g.sanitize != .none) return null;
        var slot_bytes: u64 = 0;
        for (g.slots.items) |slot| slot_bytes += slotCost(slot);
        if (slot_bytes > 4096) return null;
        var returns: u32 = 0;
        var uses: Uses = .{ .ix = ix, .site = @fromBackingInt(@intCast(g.shape.params.len)) };
        if (g.slots.items.len != 0) {
            uses.homes = try g.a.alloc(Uses.Home, g.slots.items.len);
            @memset(uses.homes, .unseen);
            uses.roots = try g.a.alloc(?G.Slot, g.types.items.len);
            @memset(uses.roots, null);
        }
        for (ix.rpo) |b| {
            const basic = g.basic(b);
            const term = basic.term.?;
            returns += @intFromBool(term == .ret or term == .ret_lanes);
            var short: [2]G.Block = undefined;
            for (term.successors(&short)) |to| {
                // A backward edge not dominated by its target enters a cycle
                // from two sides. Don't import irreducible control flow.
                if (ix.rank[n(to)] <= ix.rank[n(b)] and !ix.dominates(to, b)) return null;
            }
            uses.at = b;
            for (g.insts.items[basic.start..][0..basic.count]) |inst| uses.visit(ix, inst);
            _ = G.mapTerm(term, &uses, null) catch unreachable;
        }
        // The splice's continuation needs at least one predecessor.
        if (returns == 0) return null;
        var arrays: std.ArrayList(Variant.ArrayFormal) = .empty;
        for (g.item_bounds.items) |receipt| {
            if (receipt.backing != .array) continue;
            const base = ix.op(receipt.pointer).?.ptr_add[0];
            if (n(base) < g.shape.params.len) try arrays.append(g.a, .{ .formal = n(base), .count = receipt.backing.array, .stride = receipt.stride });
        }
        var early_items: std.ArrayList(G.Value) = .empty;
        for (g.item_bounds.items) |receipt| {
            if (receipt.backing != .descriptor) continue;
            const items = ix.op(receipt.pointer).?.ptr_add[0];
            const success = g.basic(receipt.guard).term.?.check.success;
            if (!ix.dominates(success, ix.def(items).?.block)) try early_items.append(g.a, receipt.pointer);
        }
        var activation_homes: std.ArrayList(G.Slot) = .empty;
        var end_homes: std.ArrayList(G.Slot) = .empty;
        for (g.slots.items, uses.homes, 0..) |slot, home, i| {
            const id: G.Slot = @fromBackingInt(@intCast(i));
            if (slot.bounded) {
                try end_homes.append(g.a, id);
            } else if (home == .borrowed) {
                try activation_homes.append(g.a, id);
                try end_homes.append(g.a, id);
            }
        }
        const variant: Variant = .{
            .g = g.*,
            .order = ix.rpo,
            .site_block = uses.site_block,
            .slot_bytes = @intCast(slot_bytes),
            .arrays = arrays.items,
            .early_items = early_items.items,
            .activation_homes = activation_homes.items,
            .end_homes = end_homes.items,
            .homes = try directAccesses(g.a, ix),
            .tests = try formalTests(g.a, ix),
            .returns = returns,
        };
        // Size the allocation and charge the graph budget in the same walk.
        // A giant static literal can fit the instruction limit, not this cap.
        var count: Freeze = .{ .limit = limit };
        _ = count.save(variant, s.arena.allocator()) catch {
            s.capped += 1;
            return null;
        };
        const buffer = try s.arena.allocator().alignedAlloc(u8, .of(Variant), count.pos);
        var copy: Freeze = .{ .data = buffer };
        const out = copy.save(variant, s.arena.allocator()) catch unreachable;
        s.bytes += copy.pos;
        account.* += count.units;
        s.kept += 1;
        return out;
    }
};

/// Words accessed directly through each formal (see `Variant.homes`).
fn directAccesses(a: A, ix: *const Ix.Index) A.Error![]const u32 {
    const g = ix.g;
    const formals = g.shape.params.len;
    if (formals == 0) return &.{};
    const words = try a.alloc(u32, formals);
    @memset(words, 0);
    const roots = try a.alloc(u32, g.types.items.len);
    @memset(roots, std.math.maxInt(u32));
    for (0..formals) |i| roots[i] = @intCast(i);
    const Words = struct {
        fn of(bytes: u32) u32 {
            return @max(1, (bytes + 7) / 8);
        }
    };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |inst| {
            const access: struct { G.Value, u32 } = switch (inst.op) {
                .ptr_add => |p| {
                    if (ix.constant(p[1]) != null) roots[n(inst.result.?)] = roots[n(p[0])];
                    continue;
                },
                .load => |l| .{ l.pointer, 1 },
                .store => |st| .{ st.pointer, 1 },
                .mem_fill => |f| .{ f.dest, Words.of(f.bytes) },
                .mem_copy => |c| copy: {
                    const src = roots[n(c.src)];
                    if (src < formals) words[src] += Words.of(c.bytes);
                    break :copy .{ c.dest, Words.of(c.bytes) };
                },
                else => continue,
            };
            const root = roots[n(access[0])];
            if (root < formals) words[root] += access[1];
        }
    }
    return words;
}

const max_tests = 16;

/// The variant's tests on its formals (`Variant.Test`).
fn formalTests(a: A, ix: *const Ix.Index) A.Error![]const Variant.Test {
    const g = ix.g;
    if (g.shape.params.len == 0) return &.{};
    var tests: std.ArrayList(Variant.Test) = .empty;
    var sizes: []u32 = &.{};
    for (ix.rpo) |b| {
        if (tests.items.len == max_tests) break;
        const term = g.basic(b).term.?;
        var keys: [1]u64 = undefined;
        var targets: [2]G.Block = undefined;
        const tested: struct { G.Value, []const u64, []const G.Block } = switch (term) {
            .branch => |br| branch: {
                const op = ix.op(br.cond) orelse {
                    // A `bool` formal: zero takes `no`.
                    keys[0] = 0;
                    targets = .{ br.no, br.yes };
                    break :branch .{ br.cond, &keys, &targets };
                };
                if (op.* != .compare or (op.compare.op != .eq and op.compare.op != .ne)) continue;
                const x, const k = if (ix.constant(op.compare.operands[1])) |k| .{ op.compare.operands[0], k } else if (ix.constant(op.compare.operands[0])) |k| .{ op.compare.operands[1], k } else continue;
                keys[0] = k;
                targets = if (op.compare.op == .eq) .{ br.yes, br.no } else .{ br.no, br.yes };
                break :branch .{ x, &keys, &targets };
            },
            .switch_ => |sw| .{ sw.value, sw.keys, sw.targets },
            else => continue,
        };
        const subject = subjectOf(ix, tested[0]) orelse continue;
        if (sizes.len == 0) sizes = try subtreeSizes(a, ix);
        const arms = try a.alloc(u32, tested[2].len);
        for (tested[2], arms) |to, *arm| arm.* = if (ix.preds(to).len == 1) sizes[n(to)] else 0;
        try tests.append(a, .{ .formal = subject.formal, .offset = subject.offset, .width = subject.width, .keys = try a.dupe(u64, tested[1]), .arms = arms });
    }
    return tests.items;
}

const Subject = struct { formal: u32, offset: ?u32, width: u8 };

/// A formal's value, or a read at a fixed offset through a formal, widened
/// or not.
fn subjectOf(ix: *const Ix.Index, v: G.Value) ?Subject {
    const formals = ix.g.shape.params.len;
    var x = v;
    if (ix.op(x)) |op| switch (op.*) {
        .convert => |c| x = c,
        else => {},
    };
    if (n(x) < formals) return .{ .formal = n(x), .offset = null, .width = 0 };
    const read = ix.op(x) orelse return null;
    if (read.* != .load) return null;
    const ty = ix.g.ty(x);
    if (ty != .int) return null;
    var p = read.load.pointer;
    var offset: u64 = 0;
    for (0..4) |_| {
        if (n(p) < formals) return .{ .formal = n(p), .offset = std.math.cast(u32, offset) orelse return null, .width = @intCast(ty.int.bits / 8) };
        const op = ix.op(p) orelse return null;
        if (op.* != .ptr_add) return null;
        offset +%= ix.constant(op.ptr_add[1]) orelse return null;
        p = op.ptr_add[0];
    }
    return null;
}

/// Per block, the instructions of the blocks it dominates, its own too.
fn subtreeSizes(a: A, ix: *const Ix.Index) A.Error![]u32 {
    const g = ix.g;
    const sizes = try a.alloc(u32, g.blocks.items.len);
    @memset(sizes, 0);
    var i = ix.rpo.len;
    while (i > 0) {
        i -= 1;
        const b = ix.rpo[i];
        sizes[n(b)] += g.basic(b).count;
        if (b != .entry) sizes[n(ix.idom[n(b)])] += sizes[n(b)];
    }
    return sizes;
}

/// Find homes borrowed by the runtime but otherwise private. Ordinary closed
/// slots keep their marker-free form so later passes can still promote them.
const Uses = struct {
    ix: *const Ix.Index,
    site: G.Value,
    /// The block being visited, and the nearest common dominator of the
    /// blocks that use `site` so far.
    at: G.Block = .entry,
    site_block: ?G.Block = null,
    homes: []Home = &.{},
    roots: []?G.Slot = &.{},

    const Home = enum { unseen, borrowed, pinned };

    fn visit(u: *Uses, ix: *const Ix.Index, inst: G.Inst) void {
        if (u.homes.len != 0) switch (inst.op) {
            .slot_addr => |s| {
                u.roots[n(inst.result.?)] = s;
                return;
            },
            .ptr_add => |p| if (ix.constant(p[1]) != null) {
                u.roots[n(inst.result.?)] = u.roots[n(p[0])];
                u.use(p[0]);
                return;
            },
            .load => |l| {
                u.use(l.pointer);
                return;
            },
            .store => |s| {
                u.use(s.pointer);
                _ = u.value(s.value);
                return;
            },
            .mem_copy => |c| {
                u.use(c.dest);
                u.use(c.src);
                return;
            },
            .mem_fill => |f| {
                u.use(f.dest);
                _ = u.value(f.byte);
                return;
            },
            .lifetime => |l| {
                // Unbounded homes with markers were deliberately excluded
                // from their original extents; don't infer a new extent.
                u.homes[n(l.slot)] = .pinned;
                return;
            },
            .runtime_call => |c| {
                const prefix = Runtime.frameBorrowPrefix(c.callee);
                for (c.args[0..prefix]) |arg| {
                    u.use(arg);
                    if (u.roots[n(arg)]) |s| {
                        if (u.homes[n(s)] == .unseen) u.homes[n(s)] = .borrowed;
                    }
                }
                for (c.args[prefix..]) |arg| _ = u.value(arg);
                return;
            },
            else => {},
        };
        _ = G.mapOp(inst.op, u, null) catch unreachable;
    }

    fn use(u: *Uses, v: G.Value) void {
        if (v != u.site) return;
        u.site_block = if (u.site_block) |b| Ix.common(u.ix.idom, u.ix.rank, b, u.at) else u.at;
    }

    pub fn value(u: *Uses, v: G.Value) G.Value {
        u.use(v);
        if (u.roots.len != 0) if (u.roots[n(v)]) |s| {
            u.homes[n(s)] = .pinned;
        };
        return v;
    }

    pub fn block(_: *Uses, b: G.Block) G.Block {
        return b;
    }
};

/// Run the same layout in count and copy mode. All graph payloads are values
/// and slices; walk them rather than orphaning a new payload in body scratch.
const Freeze = struct {
    limit: u64 = 0,
    units: u64 = 0,
    pos: usize = 0,
    data: ?[]align(@alignOf(Variant)) u8 = null,
    const Error = error{Full};

    // Fixed weights approximate retained memory without making admission
    // depend on Zig's sizes or padding. Count every payload slice, including
    // literal bytes and variable-length operand lists.
    fn weight(comptime T: type) u64 {
        return switch (T) {
            Variant => 384, // per body
            G.Inst => 128,
            G.Basic => 96,
            G.Block, G.Value, G.Ty => 4,
            // A few words a body, kept so an emitted held body verifies
            // as it did; weighed as nothing, so admission is unchanged.
            G.InputHome => 0,
            u8 => 1,
            else => 32, // slot rows, bounds receipts, and other metadata
        };
    }

    fn reserve(f: *Freeze, comptime T: type, count: usize) Error!?[]T {
        if (count == 0) return null;
        comptime std.debug.assert(@alignOf(T) <= @alignOf(Variant));
        const start = std.mem.alignForward(usize, f.pos, @alignOf(T));
        f.pos = start +| (count *| @sizeOf(T));
        const data = f.data orelse {
            const unit_weight = comptime weight(T);
            if (unit_weight != 0 and count > (f.limit - f.units) / unit_weight) return error.Full;
            f.units += @as(u64, count) * unit_weight;
            return null;
        };
        const ptr: [*]T = @ptrCast(@alignCast(data[start..f.pos].ptr));
        return ptr[0..count];
    }

    fn save(f: *Freeze, in: Variant, a: A) Error!?*const Variant {
        const out = try f.reserve(Variant, 1);
        var v = in;
        v.g = .{
            .a = a,
            .shape = try f.walk(in.g.shape),
            .types = .fromOwnedSlice(try f.slice(in.g.types.items)),
            .insts = .fromOwnedSlice(try f.slice(in.g.insts.items)),
            .blocks = .fromOwnedSlice(try f.slice(in.g.blocks.items)),
            .slots = .fromOwnedSlice(try f.slice(in.g.slots.items)),
            .item_bounds = .fromOwnedSlice(try f.slice(in.g.item_bounds.items)),
            .input_homes = .fromOwnedSlice(try f.slice(in.g.input_homes.items)),
            .trace = in.g.trace, // the declaration name is image-owned
            .checks = in.g.checks,
            // Slots keep their stored layouts; a late splice checks an array
            // actual against them. The module's table outlives the image.
            .layout_types = in.g.layout_types,
        };
        v.order = try f.walk(in.order);
        v.arrays = try f.walk(in.arrays);
        v.early_items = try f.walk(in.early_items);
        v.activation_homes = try f.walk(in.activation_homes);
        v.end_homes = try f.walk(in.end_homes);
        v.homes = try f.walk(in.homes);
        v.tests = try f.walk(in.tests);
        if (out) |o| {
            o[0] = v;
            return &o[0];
        }
        return null;
    }

    fn slice(f: *Freeze, items: anytype) Error![]@typeInfo(@TypeOf(items)).pointer.child {
        const T = @typeInfo(@TypeOf(items)).pointer.child;
        const out = try f.reserve(T, items.len);
        if (comptime hasSlices(T)) {
            for (items, 0..) |x, i| {
                const y = try f.walk(x);
                if (out) |dest| dest[i] = y;
            }
        } else if (out) |dest| @memcpy(dest, items);
        // Count mode doesn't publish the graph.
        return out orelse &.{};
    }

    fn walk(f: *Freeze, x: anytype) Error!@TypeOf(x) {
        const T = @TypeOf(x);
        if (comptime !hasSlices(T)) return x;
        return switch (@typeInfo(T)) {
            .pointer => |p| if (p.size == .one) ptr: {
                const out = try f.reserve(p.child, 1);
                const y = try f.walk(x.*);
                if (out) |dest| {
                    dest[0] = y;
                    break :ptr &dest[0];
                }
                break :ptr x; // count mode never publishes it
            } else try f.slice(x),
            .array => |arr| blk: {
                var out: T = undefined;
                for (0..arr.len) |i| out[i] = try f.walk(x[i]);
                break :blk out;
            },
            .optional => if (x) |y| try f.walk(y) else null,
            .@"struct" => |info| blk: {
                var out: T = undefined;
                inline for (info.field_names) |field| @field(out, field) = try f.walk(@field(x, field));
                break :blk out;
            },
            .@"union" => switch (x) {
                inline else => |y, tag| @unionInit(T, @tagName(tag), try f.walk(y)),
            },
            else => unreachable,
        };
    }

    fn hasSlices(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .pointer => |p| blk: {
                if ((p.size != .slice and p.size != .one) or p.sentinel() != null or (p.attrs.@"align" orelse @alignOf(p.child)) != @alignOf(p.child)) @compileError("expected an ordinary graph pointer");
                break :blk true;
            },
            .array => |x| hasSlices(x.child),
            .optional => |x| hasSlices(x.child),
            .@"struct" => |x| blk: {
                for (x.field_types) |field| if (hasSlices(field)) break :blk true;
                break :blk false;
            },
            .@"union" => |x| blk: {
                for (x.field_types) |field| if (hasSlices(field)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }
};

fn n(id: anytype) u32 {
    return @backingInt(id);
}
