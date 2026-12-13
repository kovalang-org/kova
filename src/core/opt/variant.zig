//! Compact image-owned copies of final graphs, never their build arenas or indexes.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Mir = @import("../mir.zig");
const Runtime = @import("../runtime.zig");
const A = std.mem.Allocator;

const Size = enum { small, large, outside };
const small_ops = 80;
const large_ops = 256;

fn size(g: *const G.Graph) Size {
    const blocks = g.blocks.items.len;
    const ops = g.insts.items.len;
    if (blocks <= 24 and ops <= small_ops) return .small;
    // Core spells out address arithmetic, loads and stores. Calibrate the
    // large instruction limit against the final lookup variants.
    if (blocks <= 40 and ops <= large_ops) return .large;
    return .outside;
}

pub fn small(g: *const G.Graph) bool {
    return size(g) == .small;
}

pub fn fits(g: *const G.Graph) bool {
    return size(g) != .outside;
}

/// Constructors used to compose whole values; a flat graph also spells
/// out their address operands, lifetime markers and now-unused offsets.
/// Price only work in a straight-line, fixed-projection constructor with
/// inputs. Zero-argument factories keep the ordinary size rule: repeating
/// large default initializers grows callers without specializing any input.
fn smallConstructor(ix: *const Ix.Index) bool {
    const g = ix.g;
    if (g.blocks.items.len != 1 or g.shape.params.len <= 1) return false;
    var data: std.StaticBitSet(large_ops) = .empty;
    var ops: usize = 0;
    var writes_result = false;
    for (g.insts.items) |inst| {
        const dest: G.Value = switch (inst.op) {
            .ptr_add => |p| {
                if (ix.constant(p[1]) == null) return false;
                continue;
            },
            .slot_addr, .lifetime, .iconst, .pnull, .fconst => continue,
            .load => {
                ops += 1;
                continue;
            },
            .mem_copy => |c| c.dest,
            inline .store, .mem_fill => |x, tag| dest: {
                const v = if (tag == .store) x.value else x.byte;
                const d = ix.def(v) orelse return false;
                if (d.order != 0 and ix.op(v).?.* != .load) data.set(d.order - 1);
                break :dest if (tag == .store) x.pointer else x.dest;
            },
            else => return false,
        };
        const to_result = writesResult(ix, dest) orelse return false;
        writes_result = writes_result or to_result;
        ops += 1;
    }
    return writes_result and ops + data.count() <= small_ops;
}

/// Only construction writes: into the hidden result or a private home.
fn writesResult(ix: *const Ix.Index, address: G.Value) ?bool {
    var v = address;
    for (0..16) |_| {
        if (v == @as(G.Value, @fromBackingInt(0))) return true;
        const op = ix.op(v) orelse return null;
        switch (op.*) {
            .slot_addr => return false,
            .ptr_add => |p| v = p[0], // all offsets were screened above their uses
            else => return null,
        }
    }
    return null;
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
    small: bool,
    slot_bytes: usize,
    arrays: []const ArrayFormal,
    /// Receipt addresses whose items word is read before their check
    /// succeeds, from a read-only input: a splice reads it again.
    early_items: []const G.Value,
    activation_homes: []const G.Slot,
    end_homes: []const G.Slot,

    const ArrayFormal = struct { formal: u32, count: u32, stride: u32 };
};

pub const Store = struct {
    arena: std.heap.ArenaAllocator = .init(@import("../../arena_backing.zig").allocator),
    bytes: usize = 0, // physical payload, for the report only
    units: u64 = 0,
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

    pub fn keepForCall(s: *Store, ix: *const Ix.Index, result_home: bool) A.Error!?*const Variant {
        if (ix.g.trace != .none or !fits(ix.g)) return null;
        return s.keepGraph(ix, result_home, s.limit - s.units);
    }

    pub fn keepOperator(s: *Store, ix: *const Ix.Index) A.Error!?*const Variant {
        const g = ix.g;
        if (g.trace != .linked or g.trace.linked == null or !small(g) or g.sanitize != .none) return null;
        // Only a call-free body can defer linking its frame to the panic edge.
        for (g.insts.items) |inst| {
            const calls = switch (inst.op) {
                .mem_copy => |c| Mir.copyNeedsCall(c.bytes),
                .mem_fill => |f| f.bytes != 0,
                .lifetime => |l| !g.slots.items[n(l.slot)].bounded and g.slots.items[n(l.slot)].exposed,
                else => G.effects(inst.op) == .call,
            };
            if (calls) return null;
        }
        for (ix.rpo) |b| {
            const term = g.basic(b).term.?;
            if (term == .panic and (term.panic.reason != .message or term.panic.site.inherited)) return null;
            var buf: [2]G.Block = undefined;
            for (Ix.successors(term, &buf)) |to| if (ix.rank[n(to)] <= ix.rank[n(b)]) return null;
        }
        // Bound retained literals per leaf, not per image: unrelated
        // operators must not change which calls a development body splices.
        return s.keepGraph(ix, false, 32 * 1024);
    }

    fn keepGraph(s: *Store, ix: *const Ix.Index, result_home: bool, limit: u64) A.Error!?*const Variant {
        const g = ix.g;
        if (g.shape.foreign or g.sanitize != .none) return null;
        var slot_bytes: u64 = 0;
        for (g.slots.items) |slot| slot_bytes += slotCost(slot);
        if (slot_bytes > 4096) return null;
        var returns = false;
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
            returns = returns or term == .ret;
            var buf: [2]G.Block = undefined;
            for (Ix.successors(term, &buf)) |to| {
                // A backward edge not dominated by its target enters a cycle
                // from two sides. Don't import irreducible control flow.
                if (ix.rank[n(to)] <= ix.rank[n(b)] and !ix.dominates(to, b)) return null;
            }
            uses.at = b;
            for (g.insts.items[basic.start..][0..basic.count]) |inst| uses.visit(ix, inst);
            _ = G.mapTerm(term, &uses, null) catch unreachable;
        }
        // The splice's continuation needs at least one predecessor.
        if (!returns) return null;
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
            .small = small(g) or (result_home and smallConstructor(ix)),
            .slot_bytes = @intCast(slot_bytes),
            .arrays = arrays.items,
            .early_items = early_items.items,
            .activation_homes = activation_homes.items,
            .end_homes = end_homes.items,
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
        s.units += count.units;
        s.kept += 1;
        return out;
    }
};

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
            if (count > (f.limit - f.units) / unit_weight) return error.Full;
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
            .trace = in.g.trace, // the declaration name is image-owned
            // Slots keep their stored layouts; a late splice checks an array
            // actual against them. The module's table outlives the image.
            .layout_types = in.g.layout_types,
        };
        v.order = try f.walk(in.order);
        v.arrays = try f.walk(in.arrays);
        v.early_items = try f.walk(in.early_items);
        v.activation_homes = try f.walk(in.activation_homes);
        v.end_homes = try f.walk(in.end_homes);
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
