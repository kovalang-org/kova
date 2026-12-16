//! Verify lane definitions, control flow, and the scalar and fixed-array witnesses.
const declAt = @import("../checked.zig").declAt;
const G = @import("graph.zig");
const V = @import("values.zig");
const F = @import("../checked.zig").facts;
const std = @import("std");
const image = @import("../native/image.zig");
const Ix = @import("index.zig");
const Index = Ix.Index;

/// The body and position being verified, kept per thread so that a failed
/// check reports its body, operation and site as an internal compiler error.
const Context = struct {
    name: image.Name = .init("core", "body"),
    g: ?*const G.Graph = null,
    /// Block index, or null before the per-block walk (control flow, witnesses).
    block: ?u32 = null,
    /// 1-based instruction in the block; past the last one, the terminator.
    order: u32 = 0,
};
threadlocal var context: Context = .{};
/// Debug and `-Dverify-lowered` compilers: also require what only a trace's quality needs.
const checked = @import("builtin").mode == .debug or @import("build_options").verify_lowered;
/// The optimiser pass whose output is being verified, named in a failure.
pub threadlocal var after_pass: ?[]const u8 = null;

const Verifier = struct {
    g: *const G.Graph,
    ix: *const Index,
    /// The stride a receipt certifies for each value, `unset` without one;
    /// empty when the body has no receipts.
    item_bytes: []u32,
    /// Only constant projections reached from an item receipt need walking.
    /// Cache shared prefixes without a second per-value table on every body.
    projected: *std.AutoHashMapUnmanaged(G.Value, StorageAt),
    block: G.Block = .entry,
    order: u32 = 0,
    /// Per input home, whether the body only reads it; found on first need.
    read_only: ?[]const bool = null,

    fn dominates(v: Verifier, parent: G.Block, child: G.Block) bool {
        return v.ix.dominates(parent, child);
    }

    fn def(v: Verifier, lane: G.Value) ?Ix.Def {
        return v.ix.def(lane);
    }

    fn itemBytes(v: Verifier, lane: G.Value) ?u32 {
        if (v.item_bytes.len == 0) return null;
        const size = v.item_bytes[n(lane)];
        return if (size == Ix.unset) null else size;
    }

    fn op(v: Verifier, lane: G.Value, comptime tag: std.meta.Tag(G.Op)) ?@FieldType(G.Op, @tagName(tag)) {
        const inst = v.ix.op(lane) orelse return null;
        return switch (inst.*) {
            tag => |payload| payload,
            else => null,
        };
    }

    fn use(v: Verifier, lane: G.Value) G.Ty {
        const d = v.def(lane) orelse fail("use of an undefined value");
        require(if (d.block == v.block) d.order < v.order else v.dominates(d.block, v.block));
        return v.g.ty(lane);
    }

    /// A record result's destination, the declared lanes, then for a C
    /// prototype's `...` only promoted lanes. A record is a `.ptr` lane.
    fn arguments(v: Verifier, shape: G.Shape, all: []const G.Value) void {
        if (shape.records) |r| {
            require(shape.foreign and r.params.len <= shape.params.len);
            for (r.params, shape.params[0..r.params.len]) |r_, lane| if (r_) |x| require(lane == .ptr and x.record and x.size != 0 and std.math.isPowerOfTwo(x.alignment));
            if (r.result) |x| require(shape.result != null and shape.result.? == .ptr and x.record and x.size != 0);
        }
        const hidden = shape.hidden();
        require(all.len >= hidden);
        for (all[0..hidden]) |dest| require(v.use(dest) == .ptr);
        const args = all[hidden..];
        require(if (shape.variadic) shape.foreign and args.len >= shape.params.len else args.len == shape.params.len);
        for (shape.params, args[0..shape.params.len]) |wanted, arg| require(same(wanted, v.use(arg)));
        for (args[shape.params.len..]) |arg| {
            const ty = v.use(arg);
            require(same(ty, @import("foreign.zig").promoted(ty)));
        }
    }

    fn bulkRange(v: Verifier, ptr: G.Value, bytes: u32) void {
        require(v.use(ptr) == .ptr);
        if (bytes == 0) return;
        // Check exact known ranges, without inferring provenance for calls,
        // loaded pointers or indexed addresses with dynamic offsets.
        var current = ptr;
        var offset: u64 = 0;
        while (v.def(current) != null) {
            // A checked item address bounds the bytes reached through it.
            if (v.itemBytes(current)) |size| return require(offset <= size and bytes <= size - offset);
            switch ((v.ix.op(current) orelse return).*) {
                .slot_addr => |slot| {
                    if (n(slot) >= v.g.slots.items.len) return;
                    const extent = v.g.slots.items[n(slot)].size;
                    return require(offset <= extent and bytes <= extent - offset);
                },
                .ptr_add => |p| {
                    offset +%= v.op(p[1], .iconst) orelse return;
                    current = p[0];
                },
                else => return,
            }
        }
    }

    fn pair(v: Verifier, p: G.Pair) G.Ty {
        const a = v.use(p[0]);
        require(same(a, v.use(p[1])));
        return a;
    }

    /// Words all; `stop` is the end the slice names (`G.Slice`).
    fn slice(v: Verifier, s: G.Slice) void {
        for ([_]?G.Value{ s.count, s.start, s.end, s.stop }) |lane| if (lane) |x| require(same(v.use(x), G.word));
        require(s.start != null or s.end != null);
        const end = s.end orelse return require(s.stop == s.count and !s.inclusive);
        if (!s.inclusive) return require(s.stop == end);
        const add = v.op(s.stop, .arithmetic) orelse fail("an inclusive slice's end is not its written end plus one");
        require(add.op == .add and add.operands[0] == end and v.op(add.operands[1], .iconst) == 1);
    }

    fn byteOrder(v: Verifier, b: G.ByteOrder) void {
        require(same(v.use(b.count), G.word) and (b.width == 2 or b.width == 4 or b.width == 8));
    }

    fn checkAt(v: Verifier, at: G.Block) ?@FieldType(G.Term, "check") {
        if (n(at) >= v.g.blocks.items.len) return null;
        const term = v.g.basic(at).term orelse return null;
        return if (term == .check) term.check else null;
    }

    fn guard(v: Verifier, at: G.Block, comptime tag: std.meta.Tag(G.Check)) @FieldType(G.Check, @tagName(tag)) {
        const c = v.checkAt(at) orelse fail("guard does not name a check");
        require(v.dominates(c.success, v.block));
        return switch (c.pred) {
            tag => |proof| proof,
            else => fail("guard checks another predicate"),
        };
    }

    fn addressAt(v: Verifier, pointer: G.Value, base: G.Value, offset: u32) bool {
        if (offset == 0 and pointer == base) return true;
        const add = v.op(pointer, .ptr_add) orelse return false;
        return add[0] == base and v.op(add[1], .iconst) == offset;
    }

    const StorageAt = union(enum) {
        /// An incoming, loaded or otherwise opaque address, not a known slot.
        opaque_address,
        invalid,
        cell: struct { ty: F.ValueTypeId, room: u32 },
    };

    fn storageAt(v: *Verifier, pointer: G.Value) std.mem.Allocator.Error!StorageAt {
        const op_ = v.ix.op(pointer) orelse return .opaque_address;
        return switch (op_.*) {
            .slot_addr => |slot| blk: {
                if (n(slot) >= v.g.slots.items.len) break :blk .invalid;
                const storage = v.g.slots.items[n(slot)];
                break :blk .{ .cell = .{ .ty = storage.stored, .room = storage.size } };
            },
            .ptr_add => |p| blk: {
                if (v.projected.get(pointer)) |known| break :blk known;
                const projection = v.g.projections.get(pointer);
                const bytes = v.ix.constant(p[1]) orelse break :blk if (projection == null) .opaque_address else .invalid;
                // The main use walk checks this too, but it runs after receipts.
                // A malformed definition chain must not loop during this walk.
                const d = v.def(pointer).?;
                const parent = v.def(p[0]) orelse break :blk .invalid;
                if (!(if (d.block == parent.block) parent.order < d.order else v.dominates(parent.block, d.block))) break :blk .invalid;
                const base = try v.storageAt(p[0]);
                const found: StorageAt = if (base == .cell) cell: {
                    if (bytes > base.cell.room) break :cell .invalid;
                    const ty = projectedType(v.g.layout_types orelse .{}, base.cell.ty, @intCast(bytes), projection) orelse break :cell .invalid;
                    break :cell .{ .cell = .{ .ty = ty, .room = base.cell.room - @as(u32, @intCast(bytes)) } };
                } else base;
                try v.projected.put(v.g.a, pointer, found);
                break :blk found;
            },
            else => .opaque_address,
        };
    }

    fn inlinePayload(types: V.Types, start: F.ValueTypeId) F.ValueTypeId {
        var ty = start;
        while (ty.source.isOptional()) {
            const shape = F.layout(types, ty);
            if (shape != .optional) break;
            ty = shape.optional.payload;
        }
        return ty;
    }

    fn projectedType(types: V.Types, parent: F.ValueTypeId, offset: u32, projection: ?G.Projection) ?F.ValueTypeId {
        const ty = inlinePayload(types, parent);
        const shape = F.layout(types, ty);
        if (projection) |step| if (step == .result_arm) {
            if (offset != 0 or shape != .result) return null;
            return if (step.result_arm == .ok) shape.result.ok else shape.result.err;
        };
        switch (shape) {
            .object, .copy_view, .c_object => {},
            else => return null,
        }
        const decl = declAt(types, ty.source.namedIndex() orelse return null).*;
        if (decl.array != null) return null;
        if (projection) |step| {
            const f = step.field;
            const member = if (decl.variants) |arms| blk: {
                const arm = f.arm orelse return null;
                if (arm >= arms.len or f.index >= arms[arm].fields.len) return null;
                break :blk V.variantField(types, ty, arm, f.index);
            } else blk: {
                if (f.arm != null or f.index >= decl.fields.len) return null;
                break :blk V.field(types, ty, f.index);
            };
            return if (member.offset == offset and !member.indirect) member.stored(types, ty) else null;
        }
        // Untagged constant projections may name a unique record field, but
        // never supply the identity of an arm in overlapping storage.
        if (decl.variants != null or decl.c_record != null) return null;
        var cursor: V.MemberCursor = .{};
        var found: ?F.ValueTypeId = null;
        for (decl.fields) |field| {
            const member = cursor.next(types, field);
            if (member.offset > offset) break;
            if (member.offset != offset) continue;
            if (found != null or member.indirect) return null;
            found = member.stored(types, ty);
        }
        return found;
    }

    fn validItem(v: *Verifier, item: G.ItemBounds) std.mem.Allocator.Error!bool {
        const d = v.def(item.pointer) orelse return false;
        const c = v.checkAt(item.guard) orelse return false;
        if (!c.fatal or c.pred != .index or !v.dominates(c.success, d.block)) return false;
        const index, const count = c.pred.index;
        const base, const offset = v.op(item.pointer, .ptr_add) orelse return false;
        const mul = v.op(offset, .arithmetic) orelse return false;
        if (mul.op != .mul or mul.operands[0] != index or v.op(mul.operands[1], .iconst) != item.stride) return false;
        switch (item.backing) {
            .array => |len| {
                if (v.op(count, .iconst) != len) return false;
                // Check the layout independently of the recipe that made
                // the witness. Rewriters preserve slot layouts and remap the
                // verified receipts, but do not carry projection identities.
                if (after_pass != null and v.op(base, .slot_addr) == null) return true;
                switch (try v.storageAt(base)) {
                    .opaque_address => {},
                    .invalid => return false,
                    .cell => |cell| if (!holdsArray(v.g.layout_types orelse .{}, cell.ty, cell.room, len, item.stride)) return false,
                }
            },
            .lanes => |l| {
                if (l.items != base or l.count != count or v.g.ty(base) != .ptr or !std.meta.eql(v.g.ty(count), G.word)) return false;
            },
            .descriptor => |desc| {
                const count_ptr = (v.op(count, .load) orelse return false).pointer;
                const items_ptr = (v.op(base, .load) orelse return false).pointer;
                if (desc.count == desc.items or !v.addressAt(count_ptr, desc.base, desc.count) or
                    !v.addressAt(items_ptr, desc.base, desc.items)) return false;
                // A changing descriptor is read on success, after the index.
                // A read-only input holds one value per word for the whole call.
                if (!v.dominates(c.success, (v.def(base) orelse return false).block) and !try v.readOnlyInput(desc)) return false;
            },
        }
        return true;
    }

    /// The descriptor lies in a read-only input home: at its address, or
    /// (not a slice copy's) at a constant offset into it, both words inside.
    fn readOnlyInput(v: *Verifier, desc: @FieldType(@FieldType(G.ItemBounds, "backing"), "descriptor")) std.mem.Allocator.Error!bool {
        var at = desc.base;
        var delta: u64 = 0;
        for (0..8) |_| {
            for (v.g.input_homes.items, 0..) |home, h| if (home.address == at) {
                if (home.slice and delta != 0) return false;
                if (delta + @max(desc.count, desc.items) + G.word.bytes() > home.bytes) return false;
                if (v.read_only == null) v.read_only = try @import("descriptor_words.zig").readOnlyInputs(v.g.a, v.ix);
                return v.read_only.?[h];
            };
            const base, const offset = v.op(at, .ptr_add) orelse return false;
            delta += v.ix.constant(offset) orelse return false;
            at = base;
        }
        return false;
    }

    /// Storage of `ty` with `room` bytes holds exactly a `len`-item array of
    /// `stride`-byte items at its address, an optional's payload included.
    fn holdsArray(types: V.Types, ty: F.ValueTypeId, room: u32, len: u32, stride: u32) bool {
        const layout = V.layout(types, inlinePayload(types, ty)) orelse return false;
        return layout == .array and layout.array.count == len and layout.array.item.size == stride and
            @as(u64, len) * stride <= room;
    }

    fn access(v: Verifier, pointer: G.Value, bytes: u8) error{InvalidBounds}!void {
        require(v.use(pointer) == .ptr);
        if (v.itemBytes(pointer)) |size| if (bytes > size) return error.InvalidBounds;
    }
};

const Bounds = @import("bounds.zig");
pub const Memory = @import("descriptor_words.zig").Memory;

/// Local premises for replacing a checked terminator. The original check
/// supplies the claim (including types, operands and destination), not the
/// producer of the proof. These receipts are consumed before IDs are remapped.
pub const CheckWitness = union(enum) {
    interval: Bounds.Edges,
    /// An index or slice check: its operands' definitions and at most one
    /// taken edge, with descriptor words compared by the observations.
    taken_bounds: ?G.Block,
};

/// The only success-edge rewrite of a reachable fatal check. Consume the
/// witness while the checked uses still name the original check and the
/// verifier can read exactly the graph on which the proof depends.
pub fn checkEdit(name: image.Name, ix: *const Index, b: G.Block, proposed: G.Term, witness: ?CheckWitness, memory: ?*const Memory) void {
    validateCheckEdit(ix, b, proposed, witness, memory) catch
        failEdit(name, ix, b, null, if (witness == null) "missing check witness" else "invalid check witness");
}

fn validateCheckEdit(ix: *const Index, b: G.Block, proposed: G.Term, witness: ?CheckWitness, memory: ?*const Memory) error{InvalidCheckWitness}!void {
    const success = try checkedSuccess(ix, b, witness, memory);
    if (proposed != .jump or proposed.jump.to != success or proposed.jump.args.len != 0) return error.InvalidCheckWitness;
}

fn checkedSuccess(ix: *const Index, b: G.Block, witness: ?CheckWitness, memory: ?*const Memory) error{InvalidCheckWitness}!G.Block {
    const term = ix.g.basic(b).term.?;
    if (term != .check or !term.check.fatal) return error.InvalidCheckWitness;
    const c = term.check;
    switch (witness orelse return error.InvalidCheckWitness) {
        .interval => |edges| {
            if (c.pred != .fits or c.pred.fits.op == .div) return error.InvalidCheckWitness;
            const facts = replay(ix, b, &edges) orelse return error.InvalidCheckWitness;
            if (!facts.fits(c.pred.fits.op, c.pred.fits.operands)) return error.InvalidCheckWitness;
        },
        .taken_bounds => |side| {
            const facts = Bounds.Facts.replay(ix, b, if (side) |s| &.{s} else &.{}) orelse return error.InvalidCheckWitness;
            const holds = if (memory) |observations|
                observations.ix == ix and bounded(&facts, c.pred, observations.*)
            else
                bounded(&facts, c.pred, Bounds.Values{ .ix = ix });
            if (!holds) return error.InvalidCheckWitness;
        },
    }
    return c.success;
}

fn bounded(facts: *const Bounds.Facts, pred: G.Check, equal: anytype) bool {
    return switch (pred) {
        .index => |pair| facts.indexEdge(pair, equal) != null or facts.below(pair[0], pair[1], true, equal),
        .slice => |s| facts.slice(s, equal),
        else => false,
    };
}

fn replay(ix: *const Index, b: G.Block, edges: *const Bounds.Edges) ?Bounds.Facts {
    if (edges.len > edges.blocks.len) return null;
    return Bounds.Facts.replay(ix, b, edges.blocks[0..edges.len]);
}

/// The same interval rules justify selecting a signed converter for a u64.
pub fn signedFloat(name: image.Name, ix: *const Index, b: G.Block, source: G.Value, edges: Bounds.Edges) void {
    const facts = replay(ix, b, &edges);
    if (facts == null or !same(ix.g.ty(source), G.word) or
        (facts.?.range(source) orelse unreachable).hi > std.math.maxInt(i64))
        failEdit(name, ix, b, null, "invalid signed conversion witness");
}

/// Word identity uses the same no-clobber evidence as the index proof, not
/// equality of descriptor addresses alone. The replacement must also be
/// available at the old read.
pub fn reuseWord(name: image.Name, memory: Memory, value: G.Value, replacement: G.Value) void {
    const ix = memory.ix;
    const at = ix.def(value).?;
    if (!available(ix, at, replacement) or !memory.same(value, replacement))
        failEdit(name, ix, at.block, at.order, "invalid descriptor word witness");
}

pub fn reuseItem(name: image.Name, memory: Memory, item: G.ItemBounds, prior: G.ItemBounds) void {
    const ix = memory.ix;
    const at = ix.def(item.pointer).?;
    const x = itemAddress(ix, item);
    const y = itemAddress(ix, prior);
    if (x == null or y == null or !available(ix, at, prior.pointer) or item.stride != prior.stride or
        x.?[1] != y.?[1] or !memory.same(x.?[0], y.?[0]))
        failEdit(name, ix, at.block, at.order, "invalid item address witness");
}

fn itemAddress(ix: *const Index, item: G.ItemBounds) ?G.Pair {
    const term = ix.g.basic(item.guard).term.?;
    if (term != .check or term.check.pred != .index) return null;
    const add = ix.op(item.pointer) orelse return null;
    if (add.* != .ptr_add) return null;
    const offset = ix.op(add.ptr_add[1]) orelse return null;
    const index = term.check.pred.index[0];
    if (offset.* != .arithmetic or offset.arithmetic.op != .mul or
        offset.arithmetic.operands[0] != index or ix.constant(offset.arithmetic.operands[1]) != item.stride) return null;
    return .{ add.ptr_add[0], index };
}

fn available(ix: *const Index, at: Ix.Def, value: G.Value) bool {
    const d = ix.def(value) orelse return false;
    return if (d.block == at.block) d.order < at.order else ix.dominates(d.block, at.block);
}

fn failEdit(name: image.Name, ix: *const Index, b: G.Block, order: ?u32, reason: []const u8) noreturn {
    context = .{ .name = name, .g = ix.g, .block = n(b), .order = order orelse ix.g.basic(b).count + 1 };
    fail(reason);
}

/// Whether an array receipt whose base is `slot` verifies against its stored
/// layout: a rewrite that moves a receipt onto a slot asks this first.
pub fn slotHoldsArray(g: *const G.Graph, slot: G.Slot, len: u32, stride: u32) bool {
    const storage = g.slots.items[n(slot)];
    return Verifier.holdsArray(g.layout_types orelse .{}, storage.stored, storage.size, len, stride);
}

pub fn body(g: *const G.Graph, entries: []const G.Shape, imports: []const G.Shape, callbacks: usize, outlines: usize, closures: usize) !void {
    return withWitnesses(.init("core", "body"), g, entries, imports, callbacks, outlines, closures, 0);
}

/// Verify one frozen body before selection. A failed check panics with an
/// internal compiler error; `error.InvalidBounds` and `error.InvalidEdge`
/// leave their position for `fail`.
pub fn withWitnesses(name: image.Name, g: *const G.Graph, entries: []const G.Shape, imports: []const G.Shape, callbacks: usize, outlines: usize, closures: usize, witnesses: usize) !void {
    _ = try indexed(name, g, entries, imports, callbacks, outlines, closures, witnesses);
}

/// `withWitnesses`, giving back the index it built, valid until `g` changes.
pub fn indexed(name: image.Name, g: *const G.Graph, entries: []const G.Shape, imports: []const G.Shape, callbacks: usize, outlines: usize, closures: usize, witnesses: usize) !Index {
    context = .{ .name = name, .g = g };
    const a = g.a;
    require(g.blocks.items.len != 0 and g.blocks.items[0].term != null and g.current == null);
    var fault: Ix.Fault = .{};
    const ix = Ix.build(a, g, &fault) catch |err| {
        context.block = fault.block;
        context.order = fault.order;
        switch (err) {
            error.InvalidGraph => fail("invalid graph"),
            else => |e| return e,
        }
    };
    var projected: std.AutoHashMapUnmanaged(G.Value, Verifier.StorageAt) = .empty;
    var graph: Verifier = .{ .g = g, .ix = &ix, .projected = &projected, .item_bytes = if (g.item_bounds.items.len == 0) &.{} else try a.alloc(u32, g.types.items.len) };
    @memset(graph.item_bytes, Ix.unset);
    for (g.item_bounds.items, 1..) |item, k| {
        context.order = @intCast(k);
        if (!try graph.validItem(item)) return error.InvalidBounds;
        if (graph.item_bytes[n(item.pointer)] != Ix.unset) return error.InvalidBounds;
        graph.item_bytes[n(item.pointer)] = item.stride;
    }
    const insts: []const G.Inst = g.insts.items;
    const named = checked and g.trace == .linked and g.trace.linked != null;
    for (g.blocks.items, ix.rank, 0..) |b, r, i| {
        context.block = @intCast(i);
        context.order = 0;
        require((r != Ix.unset) == (b.term != null));
        const term = b.term orelse continue;
        var v = graph;
        v.block = @fromBackingInt(@intCast(i));
        v.order = 1;
        // Read the payload of the dispatched opcode, not the whole wide row.
        for (insts[b.start..][0..b.count]) |*inst| {
            context.order = v.order;
            const out = if (inst.result) |id| g.ty(id) else null;
            switch (inst.op) {
                .lifetime, .store, .mem_copy, .mem_fill, .runtime_call, .foreign_call, .call, .call_indirect => {},
                else => require(out != null),
            }
            // A named frame of a development trace shows the line of the call it is in. A
            // checked compiler stops at a call without one; a release compiler's trace shows
            // the latest line the frame recorded instead, as the code itself is sound.
            if (named) switch (inst.op) {
                inline .call, .call_indirect, .foreign_call => |*c| if (!namesLine(c.site)) fail("a call in a named frame of the trace names no line"),
                else => {},
            };
            switch (inst.op) {
                .iconst => require(out != null and (out.? == .int or out.? == .bool_)),
                .fconst => |bits| require(out.?.isFloat() and (out.? == .f64 or bits <= std.math.maxInt(u32))),
                .slot_addr => |slot| require(out.? == .ptr and n(slot) < g.slots.items.len),
                .ptr_add => |p| require(out.? == .ptr and v.use(p[0]) == .ptr and same(v.use(p[1]), G.word)),
                .load => |l| {
                    require(out != null);
                    try v.access(l.pointer, out.?.bytes());
                },
                .store => |s| {
                    const bytes = v.use(s.value).bytes();
                    require(out == null and bytes <= 8);
                    try v.access(s.pointer, bytes);
                },
                .mem_copy => |c| {
                    require(out == null);
                    v.bulkRange(c.dest, c.bytes);
                    v.bulkRange(c.src, c.bytes);
                },
                .mem_fill => |f| {
                    require(out == null and same(v.use(f.byte), G.status));
                    v.bulkRange(f.dest, f.bytes);
                },
                .convert => |x| {
                    const from = v.use(x);
                    require(out.? == .int and (from == .int or from == .bool_));
                },
                .bitcast => |x| {
                    const from = v.use(x);
                    require((from.isFloat() and same(out.?, from.floatBits())) or (out.?.isFloat() and same(from, out.?.floatBits())) or
                        (from == .ptr and same(out.?, G.word)) or (out.? == .ptr and same(from, G.word)));
                },
                .float_sqrt => |x| {
                    const ty = v.use(x);
                    require(ty.isFloat() and same(out.?, ty));
                },
                .byte_swap => |x| {
                    const ty = v.use(x);
                    // Unsigned: the emitters leave the swapped bits zero-extended.
                    require(ty == .int and !ty.int.signed and (ty.int.bits == 16 or ty.int.bits == 32 or ty.int.bits == 64) and same(out.?, ty));
                },
                .numeric_convert => |x| {
                    const from = v.use(x.value);
                    const to = out.?;
                    require((to == .int and (from.isFloat() or from == .int or from == .bool_)) or
                        (to.isFloat() and (from == .int or (from.isFloat() and !same(to, from)))));
                    // Unchecked only where it can't fail, or with checks off.
                    if (x.checked_at == null) require(!g.checks or !to.needsConversionCheck(from)) else require(to.needsConversionCheck(from));
                    if (x.checked_at) |at| {
                        const proof = v.guard(at, .conversion);
                        require(proof.value == x.value and std.meta.eql(proof.to, to));
                    }
                },
                .arithmetic => |x| {
                    const ty = v.pair(x.operands);
                    require(same(out.?, ty));
                    if (ty.isFloat()) {
                        require(x.checked_at == null and x.overflow_at == null and
                            (x.op == .add or x.op == .sub or x.op == .mul or x.op == .div));
                    } else {
                        require(ty == .int);
                        if (x.op == .div or x.op == .rem or x.op == .shl or x.op == .shr) require(x.checked_at != null or !g.checks);
                        if (x.checked_at) |at| {
                            switch (x.op) {
                                .div, .rem => require(v.guard(at, .nonzero) == x.operands[1]),
                                .shl, .shr => {
                                    const proof = v.guard(at, .unsigned_limit);
                                    require(proof.value == x.operands[1] and proof.bound == ty.int.bits - 1);
                                },
                                .add, .sub, .mul => {
                                    const proof = v.guard(at, .fits);
                                    require(proof.op == x.op and std.meta.eql(proof.operands, x.operands));
                                },
                                else => require(false),
                            }
                        }
                        const signed_div = x.op == .div and ty.int.signed;
                        if (x.overflow_at == null) require(!signed_div or !g.checks) else require(signed_div);
                        if (x.overflow_at) |at| {
                            const proof = v.guard(at, .fits);
                            require(proof.op == .div and std.meta.eql(proof.operands, x.operands) and x.checked_at != null);
                            require(v.dominates(v.checkAt(x.checked_at.?).?.success, at));
                        }
                    }
                },
                .compare => |x| require(out.? == .bool_ and (v.pair(x.operands) != .ptr or x.op == .eq or x.op == .ne)),
                .pnull => require(out.? == .ptr),
                .closure_addr => |c| require(out.? == .ptr and n(c) < closures),
                .entry_addr => |entry| require(out.? == .ptr and n(entry) < entries.len),
                .outline_addr => |c| require(out.? == .ptr and n(c) < outlines),
                .call_indirect => |*c| {
                    require(v.use(c.code) == .ptr and std.meta.eql(c.shape.result, out));
                    v.arguments(c.shape, c.args);
                },
                .sym_addr => |c| require(out.? == .ptr and n(c) < callbacks),
                .import_addr => |c| require(out.? == .ptr and n(c) < imports.len),
                .witness_addr => |c| require(out.? == .ptr and n(c) < witnesses),
                .select => |x| require(validSelect(v.use(x.cond), v.use(x.yes), v.use(x.no), out.?)),
                .data_addr => require(out.? == .ptr),
                .static_addr => |*s| {
                    require(out.? == .ptr and std.math.isPowerOfTwo(s.alignment));
                    var end: u32 = 0;
                    for (s.texts) |text| {
                        require(text.offset % 8 == 0 and text.offset >= end and text.offset + 8 <= s.bytes.len);
                        end = text.offset + 8;
                    }
                },
                // A bounded home's markers are frame layout's to check (`core/frame.zig`).
                .lifetime => |l| require(out == null and n(l.slot) < g.slots.items.len and
                    (if (g.sanitize == .address) g.slots.items[n(l.slot)].source else g.sanitize == .none)),
                .runtime_call => |*c| {
                    const shape = @import("runtime.zig").shape(c.callee);
                    const args = shape.params;
                    const result = shape.result;
                    require(args.len == c.args.len and std.meta.eql(result, out));
                    for (args, c.args) |expected, arg| require(same(expected, v.use(arg)));
                },
                .foreign_call => |*c| {
                    require(n(c.callee) < imports.len);
                    const shape = imports[n(c.callee)];
                    require(shape.foreign and c.shape.foreign and std.meta.eql(shape.result, out) and @import("foreign.zig").sameLanes(shape, c.shape));
                    v.arguments(shape, c.args);
                },
                .call => |*c| {
                    require(n(c.callee) < entries.len);
                    const shape = entries[n(c.callee)];
                    require(std.meta.eql(shape.result, out) and shape.params.len == c.args.len);
                    for (shape.params, c.args) |wanted, arg| require(same(wanted, v.use(arg)));
                },
                // Another lane of a call's result, after the call.
                .call_lane => |c| {
                    _ = v.use(c.call);
                    const call = v.op(c.call, .call) orelse fail("a call lane of no call");
                    const results = entries[n(call.callee)].results;
                    require(c.index >= 1 and c.index <= results.len and std.meta.eql(results[c.index - 1], out.?));
                },
            }
            v.order += 1;
        }
        context.order = v.order;
        switch (term) {
            .jump => |edge| for (edge.args, 0..) |arg, k| {
                if (!same(v.use(arg), g.ty(g.param(edge.to, k)))) return error.InvalidEdge;
            },
            .branch => |br| require(v.use(br.cond) == .bool_),
            .switch_ => |sw| if (!validSwitch(sw, v.use(sw.value))) return error.InvalidEdge,
            .ret => |ret| require(g.shape.results.len == 0 and std.meta.eql(g.shape.result, if (ret) |id| @as(?G.Ty, v.use(id)) else null)),
            .ret_lanes => |lanes| {
                require(lanes.len == g.shape.results.len + 1 and std.meta.eql(g.shape.result, v.use(lanes[0])));
                for (lanes[1..], g.shape.results) |lane, ty| require(std.meta.eql(ty, v.use(lane)));
            },
            .panic => |p| switch (p.reason) {
                .index => |idx| require(same(v.pair(idx), G.word)),
                .slice => |s| v.slice(s),
                .byte_order => |order| v.byteOrder(order),
                .dynamic => |addr| require(v.use(addr) == .ptr),
                .message => {},
                .inline_message => |frame| {
                    require(g.trace != .none and !p.site.inherited);
                    require(frame.caller.recordsFrame());
                },
            },
            .check => |c| {
                require(ix.preds(c.success).len == 1 and ix.preds(c.failure).len == 1 and c.success != c.failure);
                if (c.fatal) {
                    const failed = g.basic(c.failure);
                    require(failed.count == 0 and failed.term.? == .panic);
                    require(validCheckFault(c.pred, failed.term.?.panic.reason));
                }
                switch (c.pred) {
                    .fits => |f| {
                        const ty = v.pair(f.operands);
                        require(ty == .int and
                            (f.op == .add or f.op == .sub or f.op == .mul or (f.op == .div and ty.int.signed)));
                    },
                    .conversion => |x| require(x.to.needsConversionCheck(v.use(x.value))),
                    .nonzero => |x| require(v.use(x) == .int),
                    .unsigned_limit => |x| require(v.use(x.value) == .int),
                    .index => |p| require(same(v.pair(p), G.word)),
                    .slice => |s| v.slice(s),
                    .byte_order => |order| v.byteOrder(order),
                }
            },
        }
    }
    context = .{};
    return ix;
}

fn validCheckFault(check: G.Check, reason: @FieldType(G.Panic, "reason")) bool {
    return switch (check.fault()) {
        .message => |msg| switch (reason) {
            .message => |text| std.mem.eql(u8, text, msg),
            .inline_message => |inlined| std.mem.eql(u8, inlined.message, msg),
            else => false,
        },
        .index => |p| reason == .index and std.meta.eql(p, reason.index),
        .slice => |p| reason == .slice and std.meta.eql(p, reason.slice),
        .byte_order => |p| reason == .byte_order and std.meta.eql(p, reason.byte_order),
        .dynamic, .inline_message => unreachable,
    };
}

test "conversion guards must check a partial conversion and report its fault" {
    const i8_lane: G.Ty = .{ .int = .{ .bits = 8, .signed = true } };
    const i64_lane: G.Ty = .{ .int = .{ .bits = 64, .signed = true } };
    const check: G.Check = .{ .conversion = .{ .value = @fromBackingInt(0), .to = i8_lane } };
    try std.testing.expect(i8_lane.int.needsConversionCheck(.f64));
    try std.testing.expect(i8_lane.int.needsConversionCheck(i64_lane));
    try std.testing.expect(!i64_lane.int.needsConversionCheck(i8_lane));
    try std.testing.expect(validCheckFault(check, .{ .message = "conversion out of range" }));
    try std.testing.expect(!validCheckFault(check, .{ .message = "division by zero" }));
}

test "division zero and overflow guards report distinct faults" {
    const lhs: G.Value = @fromBackingInt(0);
    const rhs: G.Value = @fromBackingInt(1);
    const nonzero: G.Check = .{ .nonzero = rhs };
    const fits: G.Check = .{ .fits = .{ .op = .div, .operands = .{ lhs, rhs } } };
    const overflow: @FieldType(G.Panic, "reason") = .{ .message = "integer overflow" };
    const zero: @FieldType(G.Panic, "reason") = .{ .message = "division by zero" };
    try std.testing.expect(validCheckFault(nonzero, zero));
    try std.testing.expect(validCheckFault(fits, overflow));
    try std.testing.expect(!validCheckFault(nonzero, overflow));
    try std.testing.expect(!validCheckFault(fits, zero));
}

/// Whether a call's return address has its own line in the PC table: a site of
/// the caller's source, not one it inherits, and not a whole file.
fn namesLine(site: ?G.Site) bool {
    const s = site orelse return false;
    return !s.inherited and s.line != 0;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
fn validSwitch(sw: G.Switch, ty: G.Ty) bool {
    if (ty != .int or sw.keys.len == 0 or sw.targets.len != sw.keys.len + 1) return false;
    var previous: ?u64 = null;
    for (sw.keys) |bits| {
        const key = ty.int.orderKey(bits);
        if (bits > ty.int.mask() or (previous != null and previous.? >= key)) return false;
        previous = key;
    }
    return true;
}

fn require(ok: bool) void {
    if (!ok) fail("invalid graph");
}

/// Report the failed check at the current body position. Every build runs
/// the verifier, so this is the release compiler's report too.
pub fn fail(reason: []const u8) noreturn {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    describe(&w, reason) catch {};
    std.debug.panic("internal compiler error: core verifier: {s}", .{w.buffered()});
}

/// The reason, body and operation or edge of the failed check, with the
/// operation's source site when it carries one.
fn describe(w: *std.Io.Writer, reason: []const u8) std.Io.Writer.Error!void {
    const c = context;
    try w.print("{s} in {s}:{s}", .{ reason, c.name.scope, c.name.spelling });
    if (after_pass) |pass| try w.print(" after {s}", .{pass});
    const g = c.g orelse return;
    const index = c.block orelse return if (c.order == 0)
        w.writeAll(", control flow")
    else
        w.print(", item bounds witness {d}", .{c.order - 1});
    try w.print(", block {d}", .{index});
    const b = g.blocks.items[index];
    const term = b.term orelse return;
    if (c.order == 0) return;
    var at: ?G.Site = null;
    if (c.order > b.count) {
        try w.print(" terminator ({s})", .{@tagName(term)});
        if (term == .panic) at = term.panic.site;
        if (term == .check and n(term.check.failure) < g.blocks.items.len) {
            const failure = g.basic(term.check.failure).term;
            if (failure != null and failure.? == .panic) at = failure.?.panic.site;
        }
    } else {
        const op = g.insts.items[b.start + c.order - 1].op;
        try w.print(" instruction {d} ({s})", .{ c.order, @tagName(op) });
        at = switch (op) {
            inline .call, .call_indirect, .foreign_call => |call| call.site,
            else => null,
        };
    }
    if (at) |site| try w.print(" at {s}:{d}:{d}", .{ site.file, site.line, site.col });
}
fn validSelect(cond: G.Ty, yes: G.Ty, no: G.Ty, out: G.Ty) bool {
    return cond == .bool_ and same(out, yes) and same(out, no);
}

test "select needs a bool condition and exactly matching choice and result lanes" {
    const s64: G.Ty = .{ .int = .{ .bits = 64, .signed = true } };
    try std.testing.expect(validSelect(.bool_, .ptr, .ptr, .ptr));
    try std.testing.expect(validSelect(.bool_, .f32, .f32, .f32));
    try std.testing.expect(!validSelect(G.status, .ptr, .ptr, .ptr));
    try std.testing.expect(!validSelect(.bool_, G.word, s64, G.word));
    try std.testing.expect(!validSelect(.bool_, .f32, .f32, .f64));
}

fn same(x: G.Ty, y: G.Ty) bool {
    return std.meta.eql(x, y);
}
const Source = @FieldType(F.ValueTypeId, "source");
const words: Source = .ofNamed(0);
const byte_array: Source = .ofNamed(1);
const rows: Source = .ofNamed(2);
const record: Source = .ofNamed(3);
const variant: Source = .ofNamed(4);
const halves: Source = .ofNamed(5);
const Field = @import("../checked.zig").TypeDecl.Field;
const fixture_types: V.Types = .init(&.{
    .{ .name = "words", .fields = @constCast(&[_]Field{.{ .name = "items", .type = .u64 }}), .variants = null, .array = 4 },
    .{ .name = "byte_array", .fields = @constCast(&[_]Field{.{ .name = "items", .type = .u8 }}), .variants = null, .array = 2 },
    .{ .name = "rows", .fields = @constCast(&[_]Field{.{ .name = "items", .type = halves }}), .variants = null, .array = 2 },
    .{ .name = "record", .fields = @constCast(&[_]Field{ .{ .name = "prefix", .type = .u64 }, .{ .name = "value", .type = byte_array.optional() } }), .variants = null },
    .{ .name = "variant", .fields = &.{}, .variants = &.{
        .{ .name = "short", .fields = &.{.{ .name = "value", .type = halves }} },
        .{ .name = "long", .fields = &.{.{ .name = "value", .type = words }} },
    } },
    .{ .name = "halves", .fields = @constCast(&[_]Field{.{ .name = "items", .type = .u64 }}), .variants = null, .array = 2 },
    .{ .name = "narrow", .fields = @constCast(&[_]Field{.{ .name = "items", .type = .u32 }}), .variants = null, .array = 8 },
});

const ItemFixture = struct {
    stored: Source = words,
    offset: ?u32 = null,
    projection: ?G.Projection = null,
    dynamic_offset: bool = false,
    aggregate: bool = false,
    stride: u32 = 8,
    declared_stride: ?u32 = null,
    guard_here: bool = true,
    count: u32 = 4,
    index: ?u32 = null,
};

fn testItem(f: ItemFixture) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try itemGraph(arena.allocator(), f);
    try body(&g, &.{}, &.{}, 0, 0, 0);
}

fn itemGraph(a: std.mem.Allocator, f: ItemFixture) !G.Graph {
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = null });
    g.layout_types = fixture_types;
    const index = if (f.index) |i| try g.emit(G.word, .{ .iconst = i }) else @as(G.Value, @fromBackingInt(0));
    const len = try g.emit(G.word, .{ .iconst = f.count });
    const ty: F.ValueTypeId = .{ .source = f.stored };
    const home = try V.reserveTyped(&g, V.layout(fixture_types, ty).?, ty);
    // Construct the graph under test directly, including explicit zero
    // projections and invalid offsets that a producer must not invent.
    const displacement = if (f.dynamic_offset) @as(G.Value, @fromBackingInt(0)) else if (f.offset) |offset| try g.emit(G.word, .{ .iconst = offset }) else null;
    const base = if (displacement) |d| try g.emit(.ptr, .{ .ptr_add = .{ home, d } }) else home;
    if (f.projection) |projection| try g.projections.put(g.a, base, projection);
    const scale = try g.emit(G.word, .{ .iconst = f.stride });
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, scale } } });
    const site: G.Site = .{ .file = "test.kova", .line = 1, .col = 1 };
    if (f.guard_here) _ = try g.guard(.{ .index = .{ index, len } }, site);
    const item = try g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
    try g.item_bounds.append(g.a, .{ .pointer = item, .guard = .entry, .stride = f.declared_stride orelse f.stride, .backing = .{ .array = f.count } });
    if (f.aggregate) {
        _ = try g.emit(G.word, .{ .load = .{ .pointer = item } });
        const eight = try g.emit(G.word, .{ .iconst = 8 });
        const field = try g.emit(.ptr, .{ .ptr_add = .{ item, eight } });
        _ = try g.emit(G.word, .{ .load = .{ .pointer = field } });
    } else {
        const value = if (f.stride == 1) try g.emit(G.status, .{ .iconst = 0 }) else scale;
        try g.effect(.{ .store = .{ .pointer = item, .value = value } });
    }
    if (!f.guard_here) _ = try g.guard(.{ .index = .{ index, len } }, site);
    g.end(.{ .ret = null });
    return g;
}

fn expectFailure(g: *const G.Graph, reason: []const u8, expected: []const u8) !void {
    try std.testing.expectError(error.InvalidBounds, withWitnesses(.init("test", "items"), g, &.{}, &.{}, 0, 0, 0, 0));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try describe(&w, reason);
    context = .{};
    try std.testing.expectEqualStrings(expected, w.buffered());
}

test "a verifier failure names the body and the operation or witness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wide = try itemGraph(arena.allocator(), .{ .stored = .ofNamed(6), .stride = 4, .count = 8 });
    try expectFailure(&wide, "wide store", "wide store in test:items, block 1 instruction 2 (store)");
    const unchecked = try itemGraph(arena.allocator(), .{ .guard_here = false });
    try expectFailure(&unchecked, "unchecked item", "unchecked item in test:items, item bounds witness 0");
}

test "array witnesses match the slot's array rather than its byte size" {
    try testItem(.{});
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .count = 3 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .count = 5 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stride = 4, .count = 8 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .guard_here = false }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stride = 16, .declared_stride = 8 }));
}

test "optional array bounds exclude both tags of a nested optional" {
    const optional = byte_array.optional().optional();
    try testItem(.{ .stored = words.optional() });
    try testItem(.{ .stored = optional, .stride = 1, .count = 2, .index = 1 });
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = optional, .stride = 1, .count = 3, .index = 2 }));
}

test "array bounds follow nonzero record field offsets" {
    try testItem(.{ .stored = record, .offset = 8, .stride = 1, .count = 2 });
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = record, .offset = 8, .stride = 1, .count = 3 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = record, .offset = 0, .stride = 1, .count = 2 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = record, .offset = 9, .stride = 1, .count = 2, .projection = .{ .field = .{ .index = 1, .arm = null } } }));
}

test "a recorded field projection needs a constant offset" {
    const raw: ItemFixture = .{ .stored = record, .dynamic_offset = true, .stride = 1, .count = 2 };
    try testItem(raw);
    var field = raw;
    field.projection = .{ .field = .{ .index = 1, .arm = null } };
    try std.testing.expectError(error.InvalidBounds, testItem(field));
}

test "array witnesses still match direct slot layouts after rewriting" {
    after_pass = "test rewrite";
    defer after_pass = null;
    try testItem(.{ .stored = words.optional() });
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .count = 3 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = byte_array.optional().optional(), .stride = 1, .count = 3, .index = 2 }));
}

test "array bounds require the selected arm in overlapping storage" {
    const result = Source.errorUnion(halves, words);
    try testItem(.{ .stored = variant, .offset = 0, .projection = .{ .field = .{ .index = 0, .arm = 0 } }, .count = 2 });
    try testItem(.{ .stored = variant, .offset = 0, .projection = .{ .field = .{ .index = 0, .arm = 1 } } });
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = variant, .offset = 0 }));
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = variant, .offset = 0, .projection = .{ .field = .{ .index = 0, .arm = 0 } } }));
    try testItem(.{ .stored = result, .offset = 0, .projection = .{ .result_arm = .ok }, .count = 2 });
    try testItem(.{ .stored = result, .offset = 0, .projection = .{ .result_arm = .err } });
    try std.testing.expectError(error.InvalidBounds, testItem(.{ .stored = result, .offset = 0, .projection = .{ .result_arm = .ok } }));
}

test "aggregate reads require a checked address with the full item stride" {
    const good: ItemFixture = .{ .stored = rows, .aggregate = true, .stride = 16, .count = 2 };
    try testItem(good);
    var bad = good;
    bad.guard_here = false;
    try std.testing.expectError(error.InvalidBounds, testItem(bad));
    bad.guard_here = true;
    bad.declared_stride = 8;
    try std.testing.expectError(error.InvalidBounds, testItem(bad));
}

test "descriptor item bounds use count and items from one descriptor, reading items on success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr, G.word }, .result = null });
    const base: G.Value = @fromBackingInt(0);
    const other: G.Value = @fromBackingInt(1);
    const index: G.Value = @fromBackingInt(2);
    const eight = try g.emit(G.word, .{ .iconst = 8 });
    const count_addr = try g.emit(.ptr, .{ .ptr_add = .{ base, eight } });
    const count = try g.emit(G.word, .{ .load = .{ .pointer = count_addr } });
    const early_items = try g.emit(.ptr, .{ .load = .{ .pointer = base } });
    const guard = try g.guard(.{ .index = .{ index, count } }, .{ .file = "test.kova", .line = 1, .col = 1 });
    const items = try g.emit(.ptr, .{ .load = .{ .pointer = base } });
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, eight } } });
    const pointer_inst = g.insts.items.len;
    const pointer = try g.emit(.ptr, .{ .ptr_add = .{ items, offset } });
    try g.effect(.{ .store = .{ .pointer = pointer, .value = index } });
    g.end(.{ .ret = null });
    try g.item_bounds.append(g.a, .{ .pointer = pointer, .guard = guard, .stride = 8, .backing = .{ .descriptor = .{ .base = base, .count = 8, .items = 0 } } });
    try body(&g, &.{}, &.{}, 0, 0, 0);
    g.item_bounds.items[0].backing.descriptor.base = other;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.item_bounds.items[0].backing.descriptor.base = base;
    g.insts.items[pointer_inst].op.ptr_add[0] = early_items;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    // A read-only slice input holds one descriptor for the whole call.
    try g.input_homes.append(g.a, .{ .address = base, .bytes = 16, .slice = true });
    try body(&g, &.{}, &.{}, 0, 0, 0);
    try expectReadOnly(&g, true);
    // Not a slice transport copy, or too short to hold one.
    g.input_homes.items[0].slice = false;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.input_homes.items[0] = .{ .address = base, .bytes = 8, .slice = true };
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.input_homes.items[0].bytes = 16;
    // Its address, or its count word's, stored where another body can reach it.
    const store = &g.insts.items[pointer_inst + 1].op.store;
    for ([_]G.Value{ base, count_addr }) |leak| {
        store.value = leak;
        try expectReadOnly(&g, false);
        try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    }
    store.value = index;
    try body(&g, &.{}, &.{}, 0, 0, 0);
    // The store through the item address doesn't write the home; one through the home does.
    store.pointer = base;
    try expectReadOnly(&g, false);
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
}

test "lane receipt names the exact items pointer and checked count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr, G.word, G.word }, .result = null });
    const items: G.Value = @fromBackingInt(0);
    const other: G.Value = @fromBackingInt(1);
    const index: G.Value = @fromBackingInt(2);
    const count: G.Value = @fromBackingInt(3);
    const guard = try g.guard(.{ .index = .{ index, count } }, .{ .file = "test.kova", .line = 1, .col = 1 });
    const stride = try g.emit(G.word, .{ .iconst = 8 });
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, stride } } });
    const pointer = try g.emit(.ptr, .{ .ptr_add = .{ items, offset } });
    try g.effect(.{ .store = .{ .pointer = pointer, .value = index } });
    g.end(.{ .ret = null });
    try g.item_bounds.append(g.a, .{ .pointer = pointer, .guard = guard, .stride = 8, .backing = .{ .lanes = .{ .items = items, .count = count } } });
    try body(&g, &.{}, &.{}, 0, 0, 0);
    const lanes = &g.item_bounds.items[0].backing.lanes;
    lanes.items = other;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    lanes.items = items;
    lanes.count = index;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
}

test "a receipt reads a read-only view's descriptor early only inside the view and while nothing writes through it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr, G.word }, .result = null });
    const view: G.Value = @fromBackingInt(0);
    const other: G.Value = @fromBackingInt(1);
    const index: G.Value = @fromBackingInt(2);
    // A `List` field 24 bytes into the viewed record: its items, then its count.
    const field = try g.emit(.ptr, .{ .ptr_add = .{ view, try g.emit(G.word, .{ .iconst = 24 }) } });
    const eight = try g.emit(G.word, .{ .iconst = 8 });
    const count_addr = try g.emit(.ptr, .{ .ptr_add = .{ field, eight } });
    const count = try g.emit(G.word, .{ .load = .{ .pointer = count_addr } });
    const items = try g.emit(.ptr, .{ .load = .{ .pointer = field } });
    const guard = try g.guard(.{ .index = .{ index, count } }, .{ .file = "test.kova", .line = 1, .col = 1 });
    const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, eight } } });
    const pointer_inst = g.insts.items.len;
    const pointer = try g.emit(.ptr, .{ .ptr_add = .{ items, offset } });
    const store_inst = g.insts.items.len;
    try g.effect(.{ .store = .{ .pointer = other, .value = index } });
    _ = try g.emit(G.word, .{ .load = .{ .pointer = pointer } });
    g.end(.{ .ret = null });
    try g.item_bounds.append(g.a, .{ .pointer = pointer, .guard = guard, .stride = 8, .backing = .{ .descriptor = .{ .base = field, .count = 8, .items = 0 } } });
    // Items read before the check, from storage nothing keeps unchanged.
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    try g.input_homes.append(g.a, .{ .address = view, .bytes = 40, .view = true });
    try body(&g, &.{}, &.{}, 0, 0, 0);
    try expectReadOnly(&g, true);
    // Both words inside the view's bytes; a slice copy's words only at its address.
    g.input_homes.items[0].bytes = 39;
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.input_homes.items[0] = .{ .address = view, .bytes = 40, .slice = true };
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.input_homes.items[0] = .{ .address = view, .bytes = 40 };
    try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    g.input_homes.items[0].view = true;
    // Handed on as a value is still read-only; a write through it, or a
    // pointer derived from it, is not.
    const store = &g.insts.items[store_inst].op.store;
    for ([_]G.Value{ view, field, count_addr }) |leak| {
        store.value = leak;
        try expectReadOnly(&g, true);
        try body(&g, &.{}, &.{}, 0, 0, 0);
    }
    store.value = index;
    for ([_]G.Value{ view, field, count_addr }) |through| {
        store.pointer = through;
        try expectReadOnly(&g, false);
        try std.testing.expectError(error.InvalidBounds, body(&g, &.{}, &.{}, 0, 0, 0));
    }
    store.pointer = other;
    // A derived pointer as an offset, not a base, is a use the rule doesn't admit.
    g.insts.items[pointer_inst].op.ptr_add[1] = field;
    try expectReadOnly(&g, false);
}

/// The passes' answer, from use counts, is the verifier's, from a scan.
fn expectReadOnly(g: *const G.Graph, expected: bool) !void {
    const Words = @import("descriptor_words.zig");
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(g.a, g, &fault);
    try std.testing.expectEqual(expected, (try Words.readOnlyInputs(g.a, &ix))[0]);
    try ix.analyse(g.a);
    try std.testing.expectEqual(expected, (try Words.readOnlyInputs(g.a, &ix))[0]);
}

/// A loop whose header carries a counter and a running sum, and a join that
/// passes the sum on; `mutate` breaks one edge rule before verifying.
fn edgeGraph(a: std.mem.Allocator, mutate: enum { none, arity, ty, branch_target, entry }) !G.Graph {
    var g = try G.Graph.init(a, .{ .params = &.{G.word}, .result = G.word });
    const count: G.Value = @fromBackingInt(0);
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    const head = try g.blockWith(&.{ G.word, G.word });
    const body_block = try g.block();
    const done = try g.blockWith(&.{G.word});
    try g.jumpWith(head, &.{ zero, zero });
    g.begin(head);
    const i = g.param(head, 0);
    const total = g.param(head, 1);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, count } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body_block, .no = if (mutate == .branch_target) done else try g.block() } });
    if (mutate != .branch_target) {
        g.begin(g.basic(head).term.?.branch.no);
        try g.jumpWith(done, &.{total});
    }
    g.begin(body_block);
    const one = try g.emit(G.word, .{ .iconst = 1 });
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .bit_xor, .operands = .{ i, one } } });
    // The backedge passes the header's own parameters, swapped.
    switch (mutate) {
        .arity => try g.jumpWith(head, &.{next}),
        .ty => try g.jumpWith(head, &.{ next, more }),
        else => try g.jumpWith(head, &.{ total, i }),
    }
    g.begin(done);
    g.end(.{ .ret = g.param(done, 0) });
    if (mutate == .entry) g.blocks.items[0].params = g.basic(done).params;
    return g;
}

test "a jump passes one argument of each parameter's type to a block reached only by jumps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try edgeGraph(a, .none);
    try body(&ok, &.{}, &.{}, 0, 0, 0);
    inline for (.{ .arity, .ty, .branch_target, .entry }) |mutate| {
        const bad = try edgeGraph(a, mutate);
        try std.testing.expectError(error.InvalidEdge, body(&bad, &.{}, &.{}, 0, 0, 0));
        context = .{};
    }
}

test "a switch takes a sorted unique integer key per parameterless case edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lane: G.Ty = .{ .int = .{ .bits = 8, .signed = true } };
    for ([_]enum { good, bool_value, duplicate, unsigned_order, wide, missing_default, no_cases, parameter }{
        .good, .bool_value, .duplicate, .unsigned_order, .wide, .missing_default, .no_cases, .parameter,
    }) |kind| {
        var g = try G.Graph.init(a, .{ .params = &.{if (kind == .bool_value) .bool_ else lane}, .result = null });
        const arm = try g.block();
        const other = try g.blockWith(if (kind == .parameter) &.{lane} else &.{});
        const keys: []const u64 = switch (kind) {
            .duplicate => &.{ 255, 255 },
            .unsigned_order => &.{ 0, 255 },
            .wide => &.{ 255, 256 },
            .no_cases => &.{},
            else => &.{ 255, 0 },
        };
        const targets = [_]G.Block{ arm, arm, other };
        g.end(.{ .switch_ = .{
            .value = @fromBackingInt(0),
            .keys = keys,
            .targets = if (kind == .missing_default) &.{ arm, other } else &targets,
        } });
        g.begin(arm);
        g.end(.{ .ret = null });
        g.begin(other);
        g.end(.{ .ret = null });
        if (kind == .good) try body(&g, &.{}, &.{}, 0, 0, 0) else {
            try std.testing.expectError(error.InvalidEdge, body(&g, &.{}, &.{}, 0, 0, 0));
            context = .{};
        }
    }
}

const proof_site: G.Site = .{ .file = "proof.kova", .line = 9, .col = 4 };

test "fatal check verifier rejects missing, wrong-edge, wrong-step and signed-test interval witnesses" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |signed| {
        const ty: G.Ty = .{ .int = .{ .signed = signed, .bits = 64 } };
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ ty, ty }, .result = ty });
        const i: G.Value = @fromBackingInt(0);
        const limit: G.Value = @fromBackingInt(1);
        const step = try g.emit(ty, .{ .iconst = 1 });
        const less = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, limit } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = less, .yes = yes, .no = no } });
        g.begin(no);
        g.end(.{ .ret = i });
        g.begin(yes);
        const pair: G.Pair = .{ i, step };
        const at = try g.guard(.{ .fits = .{ .op = .add, .operands = pair } }, proof_site);
        const next = try g.emit(ty, .{ .arithmetic = .{ .op = .add, .operands = pair, .checked_at = at } });
        g.end(.{ .ret = next });
        const ix = try indexed(.init("test", "integer"), &g, &.{}, &.{}, 0, 0, 0, 0);
        var edges: Bounds.Edges = .{ .len = 1 };
        edges.blocks[0] = yes;
        const witness: CheckWitness = .{ .interval = edges };
        const bad = error.InvalidCheckWitness; // checkEdit reports this as an ICE in all builds
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        if (signed) {
            try std.testing.expectError(bad, validateCheckEdit(&ix, at, proposed, witness, null));
            continue;
        }
        try validateCheckEdit(&ix, at, proposed, witness, null);
        try std.testing.expectError(bad, validateCheckEdit(&ix, at, .{ .jump = .{ .to = no } }, witness, null));
        try std.testing.expectError(bad, validateCheckEdit(&ix, at, proposed, null, null));
        edges.blocks[0] = no;
        try std.testing.expectError(bad, validateCheckEdit(&ix, at, proposed, .{ .interval = edges }, null));
        // The witness is still on the correct edge, but no longer proves
        // the actual step. i may be MAX-1 when i < limit.
        g.insts.items[ix.def(step).?.order - 1].op = .{ .iconst = 2 };
        try std.testing.expectError(bad, validateCheckEdit(&ix, at, proposed, witness, null));
    }
}

test "fatal check verifier proves x - 1 on the unequal side of x against zero, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `if x != 0 { x - 1 }`, as a list's last index is computed; the
    // near misses: the equal side, a test against one, a step of two, a
    // signed `x`.
    const Case = enum { ne_yes, eq_no, zero_first, eq_yes, against_one, step_two, signed };
    for (std.enums.values(Case)) |case| {
        const ty: G.Ty = .{ .int = .{ .signed = case == .signed, .bits = 64 } };
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ty}, .result = ty });
        const x: G.Value = @fromBackingInt(0);
        const against = try g.emit(ty, .{ .iconst = @intFromBool(case == .against_one) });
        const op: G.Comparison = if (case == .eq_no or case == .eq_yes) .eq else .ne;
        const operands: G.Pair = if (case == .zero_first) .{ against, x } else .{ x, against };
        const tested = try g.emit(.bool_, .{ .compare = .{ .op = op, .operands = operands } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = tested, .yes = yes, .no = no } });
        const unequal = if (op == .ne) yes else no;
        const equal = if (op == .ne) no else yes;
        const side = if (case == .eq_yes) equal else unequal;
        g.begin(if (side == yes) no else yes);
        g.end(.{ .ret = x });
        g.begin(side);
        const pair: G.Pair = .{ x, try g.emit(ty, .{ .iconst = if (case == .step_two) 2 else 1 }) };
        const at = try g.guard(.{ .fits = .{ .op = .sub, .operands = pair } }, proof_site);
        g.end(.{ .ret = try g.emit(ty, .{ .arithmetic = .{ .op = .sub, .operands = pair, .checked_at = at } }) });
        const ix = try indexed(.init("test", "nonzero"), &g, &.{}, &.{}, 0, 0, 0, 0);
        var edges: Bounds.Edges = .{ .len = 1 };
        edges.blocks[0] = side;
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .interval = edges }, null);
        switch (case) {
            .ne_yes, .eq_no, .zero_first => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
    }
}

test "fatal check verifier rejects a descriptor clobbered between the compared and checked reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |clobber| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const count = try g.emit(G.word, .{ .iconst = 3 });
        const zero = try g.emit(G.word, .{ .iconst = 0 });
        const p = try g.emit(.ptr, .{ .slot_addr = try g.slot(16, 8) });
        try g.effect(.{ .store = .{ .pointer = p, .value = count } });
        const earlier = try g.emit(G.word, .{ .load = .{ .pointer = p } });
        const less = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, earlier } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = less, .yes = yes, .no = no } });
        g.begin(no);
        g.end(.{ .ret = zero });
        g.begin(yes);
        if (clobber) try g.effect(.{ .store = .{ .pointer = p, .value = zero } });
        const later = try g.emit(G.word, .{ .load = .{ .pointer = p } });
        const at = try g.guard(.{ .index = .{ i, later } }, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "descriptor"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const witness: CheckWitness = .{ .taken_bounds = yes };
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        if (clobber) {
            try std.testing.expectError(error.InvalidCheckWitness, validateCheckEdit(&ix, at, proposed, witness, &observations));
        } else {
            try validateCheckEdit(&ix, at, proposed, witness, &observations);
        }
    }
}

test "fatal check verifier proves a count less a constant below the count, and rejects a near miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `xs[n - 1]`: a checked `n - 1`, or a wrapping one under `n != 0`;
    // the near misses: `n - 0`, a wrapping `n -% 1` with no test, or the
    // test's equal side, and `m - 1` against `n`.
    const Case = enum { checked, tested, minus_zero, wrapping, equal_side, other_count };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, G.word }, .result = G.word });
        const count: G.Value = @fromBackingInt(0);
        const other: G.Value = @fromBackingInt(1);
        const zero = try g.emit(G.word, .{ .iconst = 0 });
        const tested = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ count, zero } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = tested, .yes = yes, .no = no } });
        const side = if (case == .equal_side) no else yes;
        g.begin(if (side == yes) no else yes);
        g.end(.{ .ret = zero });
        g.begin(side);
        const pair: G.Pair = .{ if (case == .other_count) other else count, try g.emit(G.word, .{ .iconst = @intFromBool(case != .minus_zero) }) };
        const last = switch (case) {
            .checked, .minus_zero, .other_count => blk: {
                const fits = try g.guard(.{ .fits = .{ .op = .sub, .operands = pair } }, proof_site);
                break :blk try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = pair, .checked_at = fits } });
            },
            else => try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = pair } }),
        };
        const at = try g.guard(.{ .index = .{ last, count } }, proof_site);
        g.end(.{ .ret = last });
        var ix = try indexed(.init("test", "last"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const premise: ?G.Block = switch (case) {
            .checked, .minus_zero, .other_count, .wrapping => null,
            else => side,
        };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = premise }, &observations);
        switch (case) {
            .checked, .tested => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
        if (case == .tested) try std.testing.expectError(error.InvalidCheckWitness, validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = null }, &observations));
    }
}

test "a repeated index check reads the same descriptor word only with nothing between that can write it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `xs[i]` twice through a list's address `p`: the count is read before
    // each check. Between them: nothing, a store to another word of `p`
    // or to a closed slot; or (near misses) a store to the count, a word
    // store over its low or a narrow one over its high half, a store
    // through another pointer, a copy, a call, or a join.
    const Case = enum { nothing, other_word, closed_slot, count_word, low_overlap, high_overlap, unknown, copy, call, join };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, .ptr, .ptr }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const p: G.Value = @fromBackingInt(1);
        const q: G.Value = @fromBackingInt(2);
        const first = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at_first = try g.guard(.{ .index = .{ i, first } }, proof_site);
        switch (case) {
            .nothing => {},
            .other_word, .count_word => try g.effect(.{ .store = .{
                .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = if (case == .count_word) 8 else 16 }) } }),
                .value = i,
            } }),
            .closed_slot => try g.effect(.{ .store = .{ .pointer = try g.emit(.ptr, .{ .slot_addr = try g.slot(8, 8) }), .value = i } }),
            .low_overlap => try g.effect(.{ .store = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 4 }) } }), .value = i } }),
            .high_overlap => try g.effect(.{ .store = .{
                .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 12 }) } }),
                .value = try g.emit(.{ .int = .{ .signed = false, .bits = 32 } }, .{ .iconst = 0 }),
            } }),
            .unknown => try g.effect(.{ .store = .{ .pointer = q, .value = i } }),
            .copy => try g.effect(.{ .mem_copy = .{ .dest = q, .src = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 16 }) } }), .bytes = 8 } }),
            .call => try g.effect(.{ .call = .{ .callee = @fromBackingInt(0), .args = &.{}, .site = null } }),
            .join => {
                const yes = try g.block();
                const no = try g.block();
                const join = try g.block();
                g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, i } } }), .yes = yes, .no = no } });
                for ([_]G.Block{ yes, no }) |arm| {
                    g.begin(arm);
                    g.end(.{ .jump = .{ .to = join } });
                }
                g.begin(join);
            },
        }
        const later = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at = try g.guard(.{ .index = .{ i, later } }, proof_site);
        g.end(.{ .ret = i });
        const entries = [_]G.Shape{.{ .params = &.{}, .result = null }};
        var ix = try indexed(.init("test", "repeated"), &g, &entries, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = g.basic(at_first).term.?.check.success }, &observations);
        switch (case) {
            .nothing, .other_word, .closed_slot => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
        // The same word read twice proves nothing without the first check's taken side.
        for ([_]?G.Block{ null, g.basic(at_first).term.?.check.failure }) |wrong| {
            try std.testing.expectError(error.InvalidCheckWitness, validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = wrong }, &observations));
        }
    }
}

test "a list's count and items pointer stay across a store into one of its items, not into another list's or past the item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `xs[i].b += 1` then `xs[i]` again, `xs` a list at `p`: the store
    // lies in the list's buffer, which never holds the list's header. The
    // near misses: a store into another list `q`'s item, one past the
    // item's 16 bytes, and one through an address no receipt checked.
    const Case = enum { own_item, other_list, past_item, unchecked };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, .ptr, .ptr }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const p: G.Value = @fromBackingInt(1);
        const q: G.Value = @fromBackingInt(2);
        const list = if (case == .other_list) q else p;
        const count = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at_first = try g.guard(.{ .index = .{ i, count } }, proof_site);
        const stored_count = if (case == .other_list) other: {
            const c = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ q, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
            break :other .{ c, try g.guard(.{ .index = .{ i, c } }, proof_site) };
        } else .{ count, at_first };
        _ = stored_count[0];
        const items = try g.emit(.ptr, .{ .load = .{ .pointer = list } });
        const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, try g.emit(G.word, .{ .iconst = 16 }) } } });
        const item = try g.emit(.ptr, .{ .ptr_add = .{ items, offset } });
        if (case != .unchecked) try g.item_bounds.append(g.a, .{ .pointer = item, .guard = stored_count[1], .stride = 16, .backing = .{ .descriptor = .{ .base = list, .count = 8, .items = 0 } } });
        const field = try g.emit(.ptr, .{ .ptr_add = .{ item, try g.emit(G.word, .{ .iconst = if (case == .past_item) 12 else 8 }) } });
        try g.effect(.{ .store = .{ .pointer = field, .value = i } });
        const later = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at = try g.guard(.{ .index = .{ i, later } }, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "item-store"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = g.basic(at_first).term.?.check.success }, &observations);
        if (case == .own_item) try result else try std.testing.expectError(error.InvalidCheckWitness, result);
    }
}

test "an inner list's header in an outer list's item stays across its own item stores, not across a store over the outer item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `outer[j][i]` twice, `outer` a list of lists at `p`, the inner
    // list's header at its item address `oi`. Between the reads: a store
    // into the inner list's item, or into the outer item beside the inner
    // header's words; the near miss writes the inner count through the
    // outer item, which the outer receipt checked.
    const Case = enum { inner_item, beside, inner_count };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, G.word, .ptr }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const j: G.Value = @fromBackingInt(1);
        const p: G.Value = @fromBackingInt(2);
        const outer_count = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ p, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at_outer = try g.guard(.{ .index = .{ j, outer_count } }, proof_site);
        const outer_items = try g.emit(.ptr, .{ .load = .{ .pointer = p } });
        const oi = try g.emit(.ptr, .{ .ptr_add = .{ outer_items, try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ j, try g.emit(G.word, .{ .iconst = 32 }) } } }) } });
        try g.item_bounds.append(g.a, .{ .pointer = oi, .guard = at_outer, .stride = 32, .backing = .{ .descriptor = .{ .base = p, .count = 8, .items = 0 } } });
        const count = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ oi, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at_first = try g.guard(.{ .index = .{ i, count } }, proof_site);
        const items = try g.emit(.ptr, .{ .load = .{ .pointer = oi } });
        const item = try g.emit(.ptr, .{ .ptr_add = .{ items, try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, try g.emit(G.word, .{ .iconst = 8 }) } } }) } });
        try g.item_bounds.append(g.a, .{ .pointer = item, .guard = at_first, .stride = 8, .backing = .{ .descriptor = .{ .base = oi, .count = 8, .items = 0 } } });
        const pointer = switch (case) {
            .inner_item => item,
            .beside, .inner_count => try g.emit(.ptr, .{ .ptr_add = .{ oi, try g.emit(G.word, .{ .iconst = if (case == .beside) 16 else 8 }) } }),
        };
        try g.effect(.{ .store = .{ .pointer = pointer, .value = i } });
        const later = try g.emit(G.word, .{ .load = .{ .pointer = try g.emit(.ptr, .{ .ptr_add = .{ oi, try g.emit(G.word, .{ .iconst = 8 }) } }) } });
        const at = try g.guard(.{ .index = .{ i, later } }, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "nested-lists"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = g.basic(at_first).term.?.check.success }, &observations);
        if (case == .inner_count) try std.testing.expectError(error.InvalidCheckWitness, result) else try result;
    }
}

test "fatal check verifier rejects index witnesses from a sibling path, a weak or unrelated test, or a wrapping square" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = enum { checked_square, sibling, non_strict, not_equal, other_count, wrapping_square };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, G.word, G.word }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const count: G.Value = @fromBackingInt(1);
        const other: G.Value = @fromBackingInt(2);
        const square = switch (case) {
            .checked_square => blk: {
                const at = try g.guard(.{ .fits = .{ .op = .mul, .operands = .{ i, i } } }, proof_site);
                break :blk try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, i }, .checked_at = at } });
            },
            .wrapping_square => try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ i, i } } }),
            else => i,
        };
        const op: G.Comparison = switch (case) {
            .non_strict => .le,
            .not_equal => .ne,
            else => .lt,
        };
        const tested = try g.emit(.bool_, .{ .compare = .{ .op = op, .operands = .{ square, count } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = tested, .yes = yes, .no = no } });
        if (case == .sibling) {
            const join = try g.block();
            g.begin(no);
            g.end(.{ .jump = .{ .to = join } });
            g.begin(yes);
            g.end(.{ .jump = .{ .to = join } });
            g.begin(join);
        } else {
            g.begin(no);
            g.end(.{ .ret = i });
            g.begin(yes);
        }
        const at = try g.guard(.{ .index = .{ i, if (case == .other_count) other else count } }, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "forged"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = yes }, &observations);
        if (case == .checked_square) try result else try std.testing.expectError(error.InvalidCheckWitness, result);
    }
}

test "fatal check verifier rejects a descriptor word written through an unknown pointer between its reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |clobber| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, G.word, .ptr }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const count: G.Value = @fromBackingInt(1);
        const out: G.Value = @fromBackingInt(2);
        const zero = try g.emit(G.word, .{ .iconst = 0 });
        const home = try g.emit(.ptr, .{ .slot_addr = try g.slot(16, 8) });
        // The home escapes, so only the local no-clobber interval can relate its reads.
        try g.effect(.{ .store = .{ .pointer = out, .value = home } });
        const unknown = try g.emit(.ptr, .{ .load = .{ .pointer = out } });
        try g.effect(.{ .store = .{ .pointer = home, .value = count } });
        const earlier = try g.emit(G.word, .{ .load = .{ .pointer = home } });
        if (clobber) try g.effect(.{ .store = .{ .pointer = unknown, .value = zero } });
        const later = try g.emit(G.word, .{ .load = .{ .pointer = home } });
        const less = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ i, earlier } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = less, .yes = yes, .no = no } });
        g.begin(no);
        g.end(.{ .ret = zero });
        g.begin(yes);
        const at = try g.guard(.{ .index = .{ i, later } }, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "unknown-store"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = yes }, &observations);
        if (clobber) try std.testing.expectError(error.InvalidCheckWitness, result) else try result;
    }
}

test "a slice alone can use a loop test of a separately read count, not a different or weaker bound" {
    const Simplify = @import("opt/simplify.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = enum { same, other_input, short };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .ptr, .ptr }, .result = G.word });
        const xs: G.Value = @fromBackingInt(0);
        const ys: G.Value = @fromBackingInt(1);
        for ([_]G.Value{ xs, ys }) |v| try g.input_homes.append(g.a, .{ .address = v, .bytes = 16, .slice = true });
        const eight = try g.emit(G.word, .{ .iconst = 8 });
        const ptr = try g.emit(.ptr, .{ .ptr_add = .{ if (case == .other_input) ys else xs, eight } });
        const limit = try g.emit(G.word, .{ .load = .{ .pointer = ptr } });
        const head = try g.blockWith(&.{G.word});
        const yes = try g.block();
        const no = try g.block();
        try g.jumpWith(head, &.{try g.emit(G.word, .{ .iconst = 0 })});
        g.begin(head);
        const i = g.param(head, 0);
        const test_pair = G.Pair{ i, try g.emit(G.word, .{ .iconst = if (case == .short) 31 else 32 }) };
        const check = try g.guard(.{ .fits = .{ .op = .add, .operands = test_pair } }, proof_site);
        const sum = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = test_pair, .checked_at = check } });
        const cond = try g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ sum, limit } } });
        g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
        g.begin(no);
        g.end(.{ .ret = i });
        g.begin(yes);
        const pair = G.Pair{ i, try g.emit(G.word, .{ .iconst = 32 }) };
        const fits = try g.guard(.{ .fits = .{ .op = .add, .operands = pair } }, proof_site);
        const end = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = pair, .checked_at = fits } });
        const count_ptr = try g.emit(.ptr, .{ .ptr_add = .{ xs, eight } });
        const count = try g.emit(G.word, .{ .load = .{ .pointer = count_ptr } });
        const at = try g.guard(.{ .slice = .{ .count = count, .start = i, .end = end, .stop = end, .inclusive = false } }, proof_site);
        try g.jumpWith(head, &.{end});

        var ix = try indexed(.init("test", "slice"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const memory = try Memory.inspect(g.a, &ix);
        const next: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const result = validateCheckEdit(&ix, at, next, .{ .taken_bounds = yes }, &memory);
        if (case == .same) try result else try std.testing.expectError(error.InvalidCheckWitness, result);
        try std.testing.expectError(error.InvalidCheckWitness, validateCheckEdit(&ix, at, next, .{ .taken_bounds = no }, &memory));

        var counts: Simplify.Counts = .{};
        const out = try Simplify.run(g.a, &g, &ix, .{}, &counts) orelse g;
        try body(&out, &.{}, &.{}, 0, 0, 0);
        var slices: usize = 0;
        for (out.blocks.items) |b| if (b.term.? == .check and b.term.?.check.pred == .slice) {
            slices += 1;
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(case != .same)), slices);
    }
}

test "fatal check verifier proves a constant offset below a tested sum and rejects one at or past it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `i + 8 <= n`, then `xs[i + k]`; a slice `xs[i + s..<i + e]`; the step
    // `i + k` the test caps; an index below the sum `i + 8` itself.
    const Case = enum { index_inside, index_at_end, wrapping_sum, other_side, constant_inside, constant_past, slice_inside, slice_past, slice_reversed, step_inside, step_past, below_sum, below_wrapping_sum };
    for (std.enums.values(Case)) |case| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ G.word, G.word }, .result = G.word });
        const i: G.Value = @fromBackingInt(0);
        const count: G.Value = @fromBackingInt(1);
        const eight = try g.emit(G.word, .{ .iconst = 8 });
        const sum = if (case == .wrapping_sum or case == .below_wrapping_sum)
            try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, eight } } })
        else blk: {
            const at = try g.guard(.{ .fits = .{ .op = .add, .operands = .{ i, eight } } }, proof_site);
            break :blk try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ i, eight }, .checked_at = at } });
        };
        const tested = try g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ sum, count } } });
        const yes = try g.block();
        const no = try g.block();
        g.end(.{ .branch = .{ .cond = tested, .yes = yes, .no = no } });
        g.begin(no);
        g.end(.{ .ret = i });
        g.begin(yes);
        // A wrapping sum, or a checked one as a source `i + k` is.
        const offset = struct {
            fn of(h: *G.Graph, base: G.Value, k: u64) !G.Value {
                return h.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ base, try h.emit(G.word, .{ .iconst = k }) } } });
            }
            fn checked(h: *G.Graph, base: G.Value, k: u64) !G.Value {
                const operands: G.Pair = .{ base, try h.emit(G.word, .{ .iconst = k }) };
                const fits = try h.guard(.{ .fits = .{ .op = .add, .operands = operands } }, proof_site);
                return h.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = operands, .checked_at = fits } });
            }
        };
        const pred: G.Check = switch (case) {
            .index_inside, .wrapping_sum, .other_side => .{ .index = .{ try offset.of(&g, i, 7), count } },
            .index_at_end => .{ .index = .{ try offset.of(&g, i, 8), count } },
            // A sub-slice of 8 bytes: its count is `(i + 8) - i`.
            .constant_inside, .constant_past => .{ .index = .{
                try g.emit(G.word, .{ .iconst = if (case == .constant_inside) 7 else 8 }),
                try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ sum, i } } }),
            } },
            .slice_inside, .slice_past, .slice_reversed => slice: {
                const start = try offset.checked(&g, i, if (case == .slice_reversed) 6 else 2);
                const end = try offset.checked(&g, i, if (case == .slice_past) 9 else 5);
                break :slice .{ .slice = .{ .count = count, .start = start, .end = end, .stop = end, .inclusive = false } };
            },
            // `i + 8 <= n` caps `i` at 8 below the largest word.
            .step_inside, .step_past => .{ .fits = .{ .op = .add, .operands = .{ i, try g.emit(G.word, .{ .iconst = if (case == .step_inside) 8 else 9 }) } } },
            // `i + 7 < i + 8` only where `i + 8` doesn't wrap.
            .below_sum, .below_wrapping_sum => .{ .index = .{ try offset.of(&g, i, 7), sum } },
        };
        const at = try g.guard(pred, proof_site);
        g.end(.{ .ret = i });
        var ix = try indexed(.init("test", "offset"), &g, &.{}, &.{}, 0, 0, 0, 0);
        try ix.analyse(g.a);
        const observations = try Memory.inspect(g.a, &ix);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const side: ?G.Block = switch (case) {
            .other_side => no,
            .constant_inside, .constant_past, .below_sum, .below_wrapping_sum => null,
            else => yes,
        };
        const witness: CheckWitness = if (pred == .fits) .{ .interval = one: {
            var edges: Bounds.Edges = .{ .len = 1 };
            edges.blocks[0] = yes;
            break :one edges;
        } } else .{ .taken_bounds = side };
        const result = validateCheckEdit(&ix, at, proposed, witness, &observations);
        switch (case) {
            .index_inside, .constant_inside, .slice_inside, .step_inside, .below_sum => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
        // No premise at all proves only what the operands prove alone.
        if (case == .index_inside) try std.testing.expectError(error.InvalidCheckWitness, validateCheckEdit(&ix, at, proposed, .{ .taken_bounds = null }, &observations));
    }
}

test "fatal check verifier proves checks from a widened operand's range, and rejects a range that does not fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const int = struct {
        fn of(signed: bool, bits: u8) G.Ty {
            return .{ .int = .{ .signed = signed, .bits = bits } };
        }
    };
    // `counts[usize(byte)]` into 256 items, `i64(x) * i64(y)` of two i32s;
    // the near misses: a u16 index, 255 items, an index one past the byte,
    // a u64 read as an i64, a product of three, a checked narrowing.
    const Case = enum { byte_index, wide_index, short_count, byte_past, product, reinterpreted, three, narrowed };
    for (std.enums.values(Case)) |case| {
        const source = switch (case) {
            .byte_index, .short_count, .byte_past => int.of(false, 8),
            .wide_index => int.of(false, 16),
            .reinterpreted => int.of(false, 64),
            .narrowed => int.of(true, 64),
            .product, .three => int.of(true, 32),
        };
        const index = case == .byte_index or case == .wide_index or case == .short_count or case == .byte_past;
        const to = if (index) G.word else int.of(true, 64);
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ source, source }, .result = to });
        const x: G.Value = @fromBackingInt(0);
        const y: G.Value = @fromBackingInt(1);
        const widened = switch (case) {
            // `i64(i32(x))`: the check leaves an i32's range.
            .narrowed => wide: {
                const narrow = int.of(true, 32);
                const at = try g.guard(.{ .conversion = .{ .value = x, .to = narrow } }, proof_site);
                const n32 = try g.emit(narrow, .{ .numeric_convert = .{ .value = x, .checked_at = at } });
                break :wide .{ try g.emit(to, .{ .convert = n32 }), try g.emit(to, .{ .convert = n32 }) };
            },
            else => [2]G.Value{ try g.emit(to, .{ .convert = x }), try g.emit(to, .{ .convert = y }) },
        };
        const pred: G.Check = if (index) .{ .index = .{
            if (case == .byte_past) try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ widened[0], try g.emit(G.word, .{ .iconst = 1 }) } } }) else widened[0],
            try g.emit(G.word, .{ .iconst = if (case == .short_count) 255 else 256 }),
        } } else if (case == .three) three: {
            const pair: G.Pair = .{ widened[0], widened[1] };
            const at = try g.guard(.{ .fits = .{ .op = .mul, .operands = pair } }, proof_site);
            const square = try g.emit(to, .{ .arithmetic = .{ .op = .mul, .operands = pair, .checked_at = at } });
            break :three .{ .fits = .{ .op = .mul, .operands = .{ square, widened[1] } } };
        } else .{ .fits = .{ .op = .mul, .operands = widened } };
        const at = try g.guard(pred, proof_site);
        g.end(.{ .ret = widened[0] });
        const ix = try indexed(.init("test", "widened"), &g, &.{}, &.{}, 0, 0, 0, 0);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const witness: CheckWitness = if (index) .{ .taken_bounds = null } else .{ .interval = .{} };
        const result = validateCheckEdit(&ix, at, proposed, witness, null);
        switch (case) {
            .byte_index, .product, .narrowed => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
    }
}

test "fatal check verifier keeps checks a wrapping conversion, a loop-carried value or a mixed-sign range leaves open" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const int = struct {
        fn of(signed: bool, bits: u8) G.Ty {
            return .{ .int = .{ .signed = signed, .bits = bits } };
        }
    };
    const i64_ = int.of(true, 64);
    const Case = enum {
        /// `usize(x)` of an `i8` checked: at most 127, so below 128 items.
        checked_signed_index,
        /// The same into 127 items.
        checked_signed_short,
        /// `u64.wrap(x)` of an `i8`: -1 is `u64.MAX`, so no bound at all.
        wrapped_signed_index,
        /// `i16(x) * i16(x)` of an `i8`: at most 2^14.
        byte_square,
        /// That square times 2: 2^15 does not fit.
        byte_square_doubled,
        /// `i64(x) * i64(x)` of a `u32`: nearly 2^64.
        unsigned_square,
        /// `i64(x) * i64(x) + i64(y) * i64(y)` of `i32`s: 2^63 at the minimum.
        products_sum,
        /// `i64(x) - i64(y)` of `u64`s whose checks passed: within ±(2^63 - 1).
        checked_difference,
        /// `i64(x) + i64(y)` of the same: 2^64 - 2.
        checked_sum,
        /// A loop's `i64` total times a widened `i32`: the total is unbounded.
        carried_total,
        /// A loop's `i32` widened and squared: any `i32` fits.
        carried_narrow,
    };
    for (std.enums.values(Case)) |case| {
        const source = switch (case) {
            .checked_signed_index, .checked_signed_short, .wrapped_signed_index, .byte_square, .byte_square_doubled => int.of(true, 8),
            .unsigned_square => int.of(false, 32),
            .checked_difference, .checked_sum => int.of(false, 64),
            .products_sum, .carried_total, .carried_narrow => int.of(true, 32),
        };
        const index = case == .checked_signed_index or case == .checked_signed_short or case == .wrapped_signed_index;
        const to = if (index) G.word else if (case == .byte_square or case == .byte_square_doubled) int.of(true, 16) else i64_;
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ source, source }, .result = to });
        const x: G.Value = @fromBackingInt(0);
        const y: G.Value = @fromBackingInt(1);
        // The loop's head and its carried value, when there is one.
        const loop: ?struct { head: G.Block, value: G.Value } = switch (case) {
            .carried_total, .carried_narrow => loop: {
                const ty = if (case == .carried_total) i64_ else source;
                const first = if (case == .carried_total) try g.emit(ty, .{ .iconst = 1 }) else x;
                const head = try g.blockWith(&.{ty});
                g.end(.{ .jump = .{ .to = head, .args = try arena.allocator().dupe(G.Value, &.{first}) } });
                g.begin(head);
                break :loop .{ .head = head, .value = g.param(head, 0) };
            },
            else => null,
        };
        const carried = if (loop) |l| l.value else null;
        const widen = struct {
            fn checked(h: *G.Graph, v: G.Value, ty: G.Ty) !G.Value {
                const at = try h.guard(.{ .conversion = .{ .value = v, .to = ty } }, proof_site);
                return h.emit(ty, .{ .numeric_convert = .{ .value = v, .checked_at = at } });
            }
            fn product(h: *G.Graph, ty: G.Ty, pair: G.Pair) !G.Value {
                const at = try h.guard(.{ .fits = .{ .op = .mul, .operands = pair } }, proof_site);
                return h.emit(ty, .{ .arithmetic = .{ .op = .mul, .operands = pair, .checked_at = at } });
            }
        };
        const pred: G.Check = switch (case) {
            .checked_signed_index, .checked_signed_short => .{ .index = .{
                try widen.checked(&g, x, to),
                try g.emit(G.word, .{ .iconst = if (case == .checked_signed_index) 128 else 127 }),
            } },
            .wrapped_signed_index => .{ .index = .{ try g.emit(to, .{ .convert = x }), try g.emit(G.word, .{ .iconst = 256 }) } },
            .byte_square, .unsigned_square => square: {
                const w = try g.emit(to, .{ .convert = x });
                break :square .{ .fits = .{ .op = .mul, .operands = .{ w, w } } };
            },
            .byte_square_doubled => doubled: {
                const w = try g.emit(to, .{ .convert = x });
                break :doubled .{ .fits = .{ .op = .mul, .operands = .{ try widen.product(&g, to, .{ w, w }), try g.emit(to, .{ .iconst = 2 }) } } };
            },
            .products_sum => sum: {
                const wx = try g.emit(to, .{ .convert = x });
                const wy = try g.emit(to, .{ .convert = y });
                break :sum .{ .fits = .{ .op = .add, .operands = .{ try widen.product(&g, to, .{ wx, wx }), try widen.product(&g, to, .{ wy, wy }) } } };
            },
            .checked_difference, .checked_sum => .{ .fits = .{
                .op = if (case == .checked_sum) .add else .sub,
                .operands = .{ try widen.checked(&g, x, to), try widen.checked(&g, y, to) },
            } },
            .carried_total => .{ .fits = .{ .op = .mul, .operands = .{ carried.?, try g.emit(to, .{ .convert = x }) } } },
            .carried_narrow => narrow: {
                const w = try g.emit(to, .{ .convert = carried.? });
                break :narrow .{ .fits = .{ .op = .mul, .operands = .{ w, w } } };
            },
        };
        const at = try g.guard(pred, proof_site);
        if (loop) |l| {
            // Around again with a wrapped value the check never saw.
            const again = try g.block();
            const out = try g.block();
            g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ x, y } } }), .yes = again, .no = out } });
            g.begin(again);
            const next = try g.emit(g.ty(l.value), .{ .arithmetic = .{ .op = .mul, .operands = .{ l.value, l.value } } });
            g.end(.{ .jump = .{ .to = l.head, .args = try arena.allocator().dupe(G.Value, &.{next}) } });
            g.begin(out);
        }
        g.end(.{ .ret = switch (pred) {
            .index => |pair| pair[0],
            else => try g.emit(to, .{ .iconst = 0 }),
        } });
        const ix = try indexed(.init("test", "widened"), &g, &.{}, &.{}, 0, 0, 0, 0);
        const proposed: G.Term = .{ .jump = .{ .to = g.basic(at).term.?.check.success } };
        const witness: CheckWitness = if (index) .{ .taken_bounds = null } else .{ .interval = .{} };
        const result = validateCheckEdit(&ix, at, proposed, witness, null);
        switch (case) {
            .checked_signed_index, .byte_square, .checked_difference, .carried_narrow => try result,
            else => try std.testing.expectError(error.InvalidCheckWitness, result),
        }
    }
}
