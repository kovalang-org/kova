//! Turn closed frame cells into SSA: discover disjoint cells, place live
//! parameters at iterated dominance frontiers, and rename along the
//! dominator tree. A failed analysis budget leaves the graph untouched.
const std = @import("std");
const G = @import("../graph.zig");
const F = @import("../../checked.zig").facts;
const Ix = @import("../index.zig");
const Policy = @import("../code_policy.zig");
const Rebuild = @import("../rebuild.zig");
const V = @import("../values.zig");
const Memory = @import("../descriptor_words.zig").Memory;
const Lanes = @import("lanes.zig");
const A = std.mem.Allocator;
const spend = Ix.spend;
const none = Ix.unset;
const Error = A.Error || error{WorkLimit};
const max_work = 256 * 1024;
/// The most cells a copy into a slot defines by loads.
const max_copy_cells = 4;

pub const Counts = struct {
    cells: u32 = 0,
    params: u32 = 0,
    mixed_slots: u32 = 0,
    pressure_cells: u32 = 0,
    bounded: u32 = 0,
    /// Receipts moved from a copied descriptor to its input home.
    receipts: u32 = 0,
};

pub fn run(a: A, g: *const G.Graph, ix: *Ix.Index, slice_values: bool, counts: *Counts) A.Error!?G.Graph {
    if (g.slots.items.len == 0) return null;
    var left: usize = max_work;
    var local: Counts = .{};
    const out = plan(a, g, ix, slice_values, &local, &left) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkLimit => {
            counts.bounded += 1;
            return null;
        },
    };
    inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(counts, f) += @field(local, f);
    return out;
}

const Slot = struct {
    first: u32 = none,
    last: u32 = none,
    cells: G.Range = .{ .start = 0, .len = 0 },
    blocked: bool = false,
    /// It has a `widened` access.
    widened: bool = false,
};
const Span = struct {
    offset: u32,
    len: u32,

    fn overlaps(x: Span, y: Span) bool {
        return x.offset < y.offset + y.len and y.offset < x.offset + x.len;
    }
    fn covers(x: Span, y: Span) bool {
        return x.offset <= y.offset and y.offset + y.len <= x.offset + x.len;
    }
};
const Access = struct {
    block: G.Block,
    slot: u32,
    span: Span,
    ty: ?G.Ty = null,
    next: u32 = none,
    /// `input`: a receipt's descriptor word, read from its read-only input
    /// home instead (`Repoint`). `widened`: a store of a narrow value `ty`
    /// zero-extended over the padding after it (`V.writeWidenedLane`),
    /// which defines its narrow cell and zeroes the rest; or, where a cell
    /// spans the whole store, an ordinary store of that cell.
    /// `copy_in`: a copy into the slot from the address given, which
    /// defines each cell it covers by a load of the source at the copy.
    /// `marker`: a lifetime marker, after which no cell holds a value.
    kind: union(enum) { load, store, literal: u64, fill: u8, bulk, copy_in: G.Value, marker, input: Word, widened: G.Value },

    fn narrow(x: Access) Span {
        return .{ .offset = x.span.offset, .len = x.ty.?.bytes() };
    }

    fn defines(x: Access, cell: Cell) bool {
        return x.span.covers(cell.span);
    }

    fn bits(x: Access, cell: Cell) u64 {
        return switch (x.kind) {
            .literal => |raw| raw >> @as(u6, @intCast((cell.span.offset - x.span.offset) * 8)),
            .fill => |byte| @as(u64, byte) * 0x0101_0101_0101_0101,
            else => unreachable,
        } & mask(cell.ty);
    }
};
const AccessKind = @FieldType(Access, "kind");
const Word = struct { home: G.Value, delta: u32, offset: u32 };
const Cell = struct {
    slot: u32,
    span: Span,
    ty: G.Ty,
    kept: bool = false,
    zero: bool = false,
    value: ?G.Value = null,
};
const Params = struct {
    ids: [G.max_params]u32 = undefined,
    len: u8 = 0,

    fn slice(p: *const Params) []const u32 {
        return p.ids[0..p.len];
    }
    fn append(p: *Params, id: u32) void {
        p.ids[p.len] = id;
        p.len += 1;
    }
};
const Planner = struct {
    a: A,
    g: *const G.Graph,
    ix: *const Ix.Index,
    left: *usize,
    slots: []Slot,
    by_inst: []u32,
    accesses: std.ArrayList(Access) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    repoint: Repoint = .{},
    item_lanes: []?G.ItemBounds.Lanes = &.{},

    fn record(p: *Planner, block: G.Block, i: usize, pointer: G.Value, bytes: u32, ty: ?G.Ty, kind: @FieldType(Access, "kind"), pinned: bool) A.Error!void {
        const id = p.ix.slot_root[n(pointer)];
        if (id == none or p.ix.slot_use[id] == .escaping) return;
        const slot = &p.slots[id];
        const size = p.g.slots.items[id].size;
        const offset = p.ix.slotOffset(pointer) orelse {
            slot.blocked = true;
            return;
        };
        if (bytes == 0 or offset > size or bytes > size - offset or pinned) {
            slot.blocked = true;
            return;
        }
        const k: u32 = @intCast(p.accesses.items.len);
        try p.accesses.append(p.a, .{ .block = block, .slot = id, .span = .{ .offset = @intCast(offset), .len = bytes }, .ty = ty, .kind = kind });
        if (slot.last == none) slot.first = k else p.accesses.items[slot.last].next = k;
        slot.last = k;
        slot.widened = slot.widened or kind == .widened;
        p.by_inst[i] = k;
    }

    fn mark(p: *Planner, block: G.Block, i: usize, id: u32) A.Error!void {
        if (p.ix.slot_use[id] == .escaping) return;
        const slot = &p.slots[id];
        const k: u32 = @intCast(p.accesses.items.len);
        try p.accesses.append(p.a, .{ .block = block, .slot = id, .span = .{ .offset = 0, .len = p.g.slots.items[id].size }, .kind = .marker });
        if (slot.last == none) slot.first = k else p.accesses.items[slot.last].next = k;
        slot.last = k;
        p.by_inst[i] = k;
    }

    /// `slot_root` already proves the base; if this bounded walk cannot
    /// determine its offset, keep *all* the accesses to that slot in memory.
    fn literal(p: *const Planner, value: G.Value) ?u64 {
        return switch ((p.ix.op(value) orelse return null).*) {
            .iconst, .fconst => |x| x,
            .pnull => 0,
            else => null,
        };
    }

    /// Only an addressed receipt on the whole typed snapshot can become a
    /// lane receipt. Its verified loads will be renamed like any other use.
    /// Keep this release-only scan out of the shared promotion code.
    noinline fn sliceReceipts(p: *Planner) A.Error!void {
        const types = p.g.layout_types orelse return;
        for (p.g.item_bounds.items, 0..) |item, k| {
            if (item.backing != .descriptor) continue;
            const d = item.backing.descriptor;
            const op = p.ix.op(d.base) orelse continue;
            if (op.* != .slot_addr or p.ix.slot_use[n(op.slot_addr)] != .closed) continue;
            const slot = p.g.slots.items[n(op.slot_addr)];
            if (slot.source or slot.exposed or slot.bounded or slot.size != 2 * G.word.bytes() or
                d.items != 0 or d.count != G.word.bytes() or F.layout(types, slot.stored) != .slice) continue;
            const count, const items = countAndItems(p.ix, item) orelse continue;
            // Keep reading directly from an immutable input when Repoint can
            // do so; in particular do not extend lifetimes across calls.
            if (p.repoint.word(count) != null) continue;
            if (p.item_lanes.len == 0) {
                p.item_lanes = try p.a.alloc(?G.ItemBounds.Lanes, p.g.item_bounds.items.len);
                @memset(p.item_lanes, null);
            }
            p.item_lanes[k] = .{ .items = items, .count = count };
        }
    }

    fn collect(p: *Planner, slice_values: bool) A.Error!void {
        p.repoint = try .plan(p.a, p.ix);
        if (slice_values) try p.sliceReceipts();
        const pinned = try Ix.shapeUsesAfter(p.ix, p.a, .{ .item_lanes = p.item_lanes });
        for (p.ix.rpo) |b| {
            const block = p.g.basic(b);
            for (p.g.insts.items[block.start..][0..block.count], block.start..) |inst, i| switch (inst.op) {
                .load => |l| {
                    const r = inst.result.?;
                    const ty = p.g.ty(r);
                    const kind: AccessKind = if (p.repoint.word(r)) |w| .{ .input = w } else .load;
                    try p.record(b, i, l.pointer, ty.bytes(), ty, kind, pinned[n(r)] and kind != .input);
                },
                .store => |s| {
                    const ty = p.g.ty(s.value);
                    if (p.literal(s.value)) |raw| {
                        try p.record(b, i, s.pointer, ty.bytes(), ty, .{ .literal = raw }, false);
                        continue;
                    }
                    // A store widened over padding is unsigned and at least 2 bytes.
                    const w = if (ty == .int and !ty.int.signed and ty.int.bits > 8) V.widened(p.ix, s.value) else null;
                    if (w) |x| {
                        const value = x.source orelse x.bits;
                        try p.record(b, i, s.pointer, ty.bytes(), p.g.ty(value), .{ .widened = value }, false);
                    } else try p.record(b, i, s.pointer, ty.bytes(), ty, .store, false);
                },
                .mem_copy => |c| {
                    try p.record(b, i, c.src, c.bytes, null, .bulk, false);
                    const kind: AccessKind = for (p.g.input_homes.items) |home| {
                        // A binding's entry copy of a view stays a copy: lane reads at
                        // that point cost loc's scanner, whose `Rules` is one, 0.5% more instructions.
                        if (home.address == c.src and home.copied) break .bulk;
                    } else .{ .copy_in = c.src };
                    try p.record(b, i, c.dest, c.bytes, null, kind, false);
                },
                .mem_fill => |f| try p.record(b, i, f.dest, f.bytes, null, if (p.literal(f.byte)) |byte| .{ .fill = @truncate(byte) } else .bulk, false),
                .lifetime => |l| try p.mark(b, i, n(l.slot)),
                else => {},
            };
        }
    }

    /// The cell an access of `span` and `ty` reads or writes, made if no
    /// other overlaps it; false where one overlaps it otherwise.
    fn fitCell(p: *Planner, slot: *Slot, id: usize, span: Span, ty: G.Ty) Error!bool {
        const cells = p.slotCells(slot);
        try spend(p.left, cells.len);
        for (cells) |*c| {
            if (!span.overlaps(c.span)) continue;
            if (std.meta.eql(span, c.span)) if (cellType(c.ty, ty, p.g.trace != .none)) |t| {
                c.ty = t;
                return true;
            };
            return false;
        }
        try p.cells.append(p.a, .{ .slot = @intCast(id), .span = span, .ty = ty });
        slot.cells.len += 1;
        return true;
    }

    fn slotCells(p: *const Planner, slot: *const Slot) []Cell {
        return p.cells.items[slot.cells.start..][0..slot.cells.len];
    }

    fn discover(p: *Planner, counts: *Counts) Error!bool {
        var changed = false;
        for (p.slots, 0..) |*slot, id| {
            if (slot.blocked or slot.first == none) continue;
            slot.cells.start = @intCast(p.cells.items.len);
            var mixed = !try p.exactCells(slot, id);
            if (mixed) {
                p.cells.shrinkRetainingCapacity(slot.cells.start);
                slot.cells.len = 0;
                mixed = !try p.mergedCells(slot, id);
            }
            if (!mixed) mixed = !try p.otherWrites(slot);
            if (mixed) counts.mixed_slots += 1;
            if (mixed or slot.blocked) {
                slot.blocked = true;
                p.cells.shrinkRetainingCapacity(slot.cells.start);
                slot.cells.len = 0;
            } else changed = true;
        }
        return changed;
    }

    /// Cells from the loads and nonliteral stores, each access exactly one
    /// cell, then widened stores, by their narrow values where no cell
    /// spans the whole store. False where accesses overlap otherwise.
    fn exactCells(p: *Planner, slot: *Slot, id: usize) Error!bool {
        var k = slot.first;
        while (k != none) : (k = p.accesses.items[k].next) {
            const x = p.accesses.items[k];
            if (x.kind != .load and x.kind != .store) continue;
            if (!try p.fitCell(slot, id, x.span, x.ty.?)) return false;
        }
        k = slot.first;
        while (slot.widened and k != none) : (k = p.accesses.items[k].next) {
            const x = &p.accesses.items[k];
            if (x.kind != .widened) continue;
            const whole = for (p.slotCells(slot)) |cell| {
                if (std.meta.eql(cell.span, x.span)) break true;
            } else false;
            if (whole) x.* = .{ .block = x.block, .slot = x.slot, .span = x.span, .ty = unsigned(x.span.len), .next = x.next, .kind = .store };
            if (!try p.fitCell(slot, id, if (whole) x.span else x.narrow(), x.ty.?)) return false;
        }
        return true;
    }

    /// Where loads and stores overlap at other widths (a sum's arms, a
    /// record read as words): one cell per run of overlapping accesses, an
    /// unsigned integer of the run's width, whose parts the accesses read
    /// and write. False for a run no integer holds.
    fn mergedCells(p: *Planner, slot: *Slot, id: usize) Error!bool {
        var spans: std.ArrayList(Span) = .empty;
        var k = slot.first;
        while (k != none) : (k = p.accesses.items[k].next) {
            const x = &p.accesses.items[k];
            // The whole lane a widened store writes.
            if (x.kind == .widened) x.* = .{ .block = x.block, .slot = x.slot, .span = x.span, .ty = unsigned(x.span.len), .next = x.next, .kind = .store };
            if (x.kind == .load or x.kind == .store) try spans.append(p.a, x.span);
        }
        try spend(p.left, spans.items.len);
        std.mem.sortUnstable(Span, spans.items, {}, struct {
            fn lt(_: void, x: Span, y: Span) bool {
                return x.offset < y.offset;
            }
        }.lt);
        var group: ?Span = null;
        for (spans.items) |x| {
            if (group) |*r| if (x.offset < r.offset + r.len) {
                r.len = @max(r.len, x.offset + x.len - r.offset);
                continue;
            };
            if (group) |r| if (!try p.mergedCell(slot, id, r)) return false;
            group = x;
        }
        if (group) |r| if (!try p.mergedCell(slot, id, r)) return false;
        return true;
    }

    fn mergedCell(p: *Planner, slot: *Slot, id: usize, group: Span) Error!bool {
        var ty: ?G.Ty = null;
        var same = true;
        var k = slot.first;
        while (k != none) : (k = p.accesses.items[k].next) {
            try spend(p.left, 1);
            const x = p.accesses.items[k];
            if ((x.kind != .load and x.kind != .store) or !group.covers(x.span)) continue;
            if (!std.meta.eql(x.span, group)) {
                same = false;
                break;
            }
            ty = if (ty) |t| cellType(t, x.ty.?, p.g.trace != .none) orelse {
                same = false;
                break;
            } else x.ty.?;
        }
        if (!same) {
            if (group.len != 1 and group.len != 2 and group.len != 4 and group.len != 8) return false;
            ty = unsigned(group.len);
        }
        try p.cells.append(p.a, .{ .slot = @intCast(id), .span = group, .ty = ty.? });
        slot.cells.len += 1;
        return true;
    }

    /// Whether the slot's other writes fit its cells: a literal or fill
    /// defines each cell it covers (a literal inside an integer cell writes
    /// its part); a copy in defines the cells it covers; a widened store
    /// defines its narrow cell and zeroes the rest.
    fn otherWrites(p: *Planner, slot: *Slot) Error!bool {
        var k = slot.first;
        while (k != none) : (k = p.accesses.items[k].next) {
            const x = p.accesses.items[k];
            switch (x.kind) {
                .load, .store, .input, .marker => continue,
                .bulk => {
                    slot.blocked = true;
                    return true;
                },
                else => {},
            }
            const cells = p.slotCells(slot);
            // The emitter scans these same cell ranges again.
            try spend(p.left, cells.len * 2);
            if (x.kind == .copy_in) {
                // A copy in of many cells keeps its copy: loaded at the copy,
                // their values would all live from there to their reads, and
                // the allocator spills such values whole (loc's `Rules`,
                // copied once and passed on per line: +7% instructions).
                var read: u32 = 0;
                for (cells) |cell| read += @intFromBool(x.span.overlaps(cell.span));
                if (read > max_copy_cells) {
                    slot.blocked = true;
                    return true;
                }
            }
            for (cells) |cell| {
                if (!x.span.overlaps(cell.span)) continue;
                switch (x.kind) {
                    .widened => {
                        // The bytes past its narrow value hold zero, which any
                        // cell they cover can hold.
                        const narrow = x.narrow();
                        if (!std.meta.eql(narrow, cell.span) and (narrow.overlaps(cell.span) or !x.defines(cell))) return false;
                    },
                    .copy_in => if (!x.defines(cell)) return false,
                    .literal => if (!x.defines(cell)) {
                        if (cell.ty != .int or !cell.span.covers(x.span)) return false;
                    } else if (!representable(cell.ty, x.bits(cell))) return false,
                    .fill => if (!x.defines(cell) or !representable(cell.ty, x.bits(cell))) return false,
                    else => unreachable,
                }
            }
        }
        return true;
    }

    /// The cell a load or store reads or writes a part of.
    fn cellFor(p: *const Planner, x: Access) *Cell {
        for (p.slotCells(&p.slots[x.slot])) |*cell| if (cell.span.covers(x.span)) return cell;
        unreachable;
    }
};

/// A receipt pins the loads of its descriptor's count and items, which keeps
/// a copied descriptor in memory. When a closed slot's receipts all read the
/// words of a read-only input home (a snapshot of a slice parameter, of a
/// `String` or `List` a read-only view formal holds, or a spliced callee's
/// argument home), those loads read the home itself and the receipts name
/// it: the verifier accepts a stable home's words anywhere. A receipt whose
/// words sit `delta` bytes into the home names that address, made once at
/// the entry.
const Repoint = struct {
    /// Per value: the input word a receipt's load reads instead.
    words: []?Word = &.{},
    bases: std.ArrayList(Base) = .empty,
    /// The addresses `delta` bytes into a home, once emitted.
    starts: std.ArrayList(Start) = .empty,

    const Base = struct { slot: G.Value, home: G.Value, delta: u32 };
    const Start = struct { home: G.Value, delta: u32, value: G.Value = undefined };

    fn word(r: Repoint, v: G.Value) ?Word {
        return if (r.words.len == 0) null else r.words[n(v)];
    }

    fn plan(a: A, ix: *const Ix.Index) A.Error!Repoint {
        const g = ix.g;
        for (g.input_homes.items) |home| {
            if (home.slice or home.view) break;
        } else return .{};
        for (g.item_bounds.items) |item| {
            if (closedBase(ix, item) != null) break;
        } else return .{};
        const memory = try Memory.inspect(a, ix);
        var r: Repoint = .{ .words = try a.alloc(?Word, g.types.items.len) };
        @memset(r.words, null);
        const veto = try a.alloc(bool, g.slots.items.len);
        @memset(veto, false);
        for (g.item_bounds.items) |item| {
            const root = closedBase(ix, item) orelse continue;
            const count, const items, const home, const delta = inputWords(ix, memory, item, root) orelse {
                veto[root] = true;
                continue;
            };
            const desc = item.backing.descriptor;
            // One base value names one address.
            for (r.bases.items) |base| if (base.slot == desc.base and (base.home != home or base.delta != delta)) {
                veto[root] = true;
            };
            r.words[n(count)] = .{ .home = home, .delta = delta, .offset = desc.count };
            r.words[n(items)] = .{ .home = home, .delta = delta, .offset = desc.items };
            try r.bases.append(a, .{ .slot = desc.base, .home = home, .delta = delta });
        }
        // All of a slot's receipts move to the home, or none does.
        for (g.item_bounds.items) |item| {
            const root = closedBase(ix, item) orelse continue;
            if (!veto[root]) continue;
            const pair = countAndItems(ix, item) orelse continue;
            for (pair) |v| r.words[n(v)] = null;
        }
        var keep: usize = 0;
        for (r.bases.items) |base| if (!veto[ix.slot_root[n(base.slot)]]) {
            r.bases.items[keep] = base;
            keep += 1;
            if (base.delta == 0) continue;
            for (r.starts.items) |known| {
                if (known.home == base.home and known.delta == base.delta) break;
            } else try r.starts.append(a, .{ .home = base.home, .delta = base.delta });
        };
        r.bases.shrinkRetainingCapacity(keep);
        return r;
    }

    /// The address `delta` bytes into `home`, in the output.
    fn start(r: Repoint, w: *Rebuild.Writer, home: G.Value, delta: u32) G.Value {
        if (delta == 0) return w.m.value(home);
        for (r.starts.items) |s| {
            if (s.home == home and s.delta == delta) return s.value;
        }
        unreachable;
    }

    fn closedBase(ix: *const Ix.Index, item: G.ItemBounds) ?u32 {
        if (item.backing != .descriptor) return null;
        const root = ix.slot_root[n(item.backing.descriptor.base)];
        return if (root != none and ix.slot_use[root] == .closed) root else null;
    }

    /// The count and items loads, both in `root`, and the home whose words
    /// they hold, `delta` bytes past the receipt's offsets.
    fn inputWords(ix: *const Ix.Index, memory: Memory, item: G.ItemBounds, root: u32) ?struct { G.Value, G.Value, G.Value, u32 } {
        const pair = countAndItems(ix, item) orelse return null;
        const desc = item.backing.descriptor;
        var home: ?u32 = null;
        var delta: ?u32 = null;
        for (pair, [2]u32{ desc.count, desc.items }) |v, offset| {
            const op = ix.op(v) orelse return null;
            if (op.* != .load or ix.slot_root[n(op.load.pointer)] != root) return null;
            const at = switch (memory.origin(v)) {
                .input => |w| w,
                .lane => return null,
            };
            if (at.offset < offset or (delta != null and delta.? != at.offset - offset)) return null;
            if (home != null and home.? != at.home) return null;
            home = at.home;
            delta = at.offset - offset;
        }
        // A slice copy's address has no other use (`readOnlyInputs`).
        if (ix.g.input_homes.items[home.?].slice and delta.? != 0) return null;
        return .{ pair[0], pair[1], ix.g.input_homes.items[home.?].address, delta.? };
    }
};

fn countAndItems(ix: *const Ix.Index, item: G.ItemBounds) ?[2]G.Value {
    const term = ix.g.basic(item.guard).term.?;
    if (term != .check or term.check.pred != .index) return null;
    const add = ix.op(item.pointer) orelse return null;
    if (add.* != .ptr_add) return null;
    return .{ term.check.pred.index[1], add.ptr_add[0] };
}

/// Byte copies use unsigned lanes. A float and its exact bits can share
/// one cell, with a float value at joins regardless of access order; so can
/// a pointer and a word, as a pointer (a string's pointer, written as one,
/// copied as a word).
fn cellType(x: G.Ty, y: G.Ty, traced: bool) ?G.Ty {
    if (std.meta.eql(x, y) or (x.isFloat() and std.meta.eql(x.floatBits(), y))) return x;
    if (y.isFloat() and std.meta.eql(y.floatBits(), x)) return y;
    if ((x == .ptr and std.meta.eql(y, G.word)) or (y == .ptr and std.meta.eql(x, G.word))) return .ptr;
    // Development splices expose copies of signed record fields as unsigned
    // loads and stores. Equal-width integer views differ only in interpretation.
    if (traced and x == .int and y == .int and x.int.bits == y.int.bits) return if (x.int.signed) y else x;
    return null;
}

fn plan(a: A, g: *const G.Graph, ix: *Ix.Index, slice_values: bool, counts: *Counts, left: *usize) Error!?G.Graph {
    try spend(left, g.insts.items.len + g.blocks.items.len + g.slots.items.len);
    try ix.analyse(a);
    for (ix.slot_use) |use| {
        if (use != .escaping) break;
    } else return null;
    var p: Planner = .{ .a = a, .g = g, .ix = ix, .left = left, .slots = try a.alloc(Slot, g.slots.items.len), .by_inst = try a.alloc(u32, g.insts.items.len) };
    @memset(p.slots, .{});
    @memset(p.by_inst, none);
    try p.collect(slice_values);
    if (!try p.discover(counts)) return null;

    const params = try a.alloc(Params, g.blocks.items.len);
    @memset(params, .{});
    try place(&p, params, counts);
    const keep = try a.alloc(bool, p.slots.len);
    var edited = false;
    for (p.slots, keep, ix.slot_use) |*slot, *yes, kind| {
        yes.* = kind == .escaping or slot.blocked;
        if (yes.* or slot.first == none) continue;
        const cells = p.slotCells(slot);
        for (cells) |cell| {
            if (cell.kept) yes.* = true else {
                edited = true;
                counts.cells += 1;
            }
        }
        // Write-only literal stores need no SSA definitions.
        if (cells.len == 0) edited = true;
    }
    if (!edited) return null;
    for (p.repoint.bases.items) |base| {
        if (!p.slots[ix.slot_root[n(base.slot)]].blocked) counts.receipts += 1;
    }
    return try emit(&p, params, keep);
}

const Mark = packed struct(u8) { live: bool = false, def: bool = false, param: bool = false, pad: u5 = 0 };
const Work = std.ArrayList(G.Block);

fn frontiers(p: *const Planner) Error![]Work {
    const out = try p.a.alloc(Work, p.g.blocks.items.len);
    @memset(out, .empty);
    for (p.ix.rpo) |b| {
        const preds = p.ix.preds(b);
        if (preds.len < 2) continue;
        for (preds) |pred| {
            if (!p.ix.reachable(pred)) continue;
            var x = pred;
            while (x != p.ix.idom[n(b)]) : (x = p.ix.idom[n(x)]) {
                try spend(p.left, 1);
                const df = &out[n(x)];
                if (df.getLastOrNull() == b) break;
                try df.append(p.a, b);
            }
        }
    }
    return out;
}

fn place(p: *Planner, params: []Params, counts: *Counts) Error!void {
    if (p.cells.items.len == 0) return;
    const marks = try p.a.alloc(Mark, params.len);
    @memset(marks, .{});
    var touched: Work = .empty;
    var live: Work = .empty;
    var defs: Work = .empty;
    var joins: Work = .empty;
    var df: ?[]Work = null;
    for (try priorities(p)) |rank| {
        const cell = &p.cells.items[rank.cell];
        defer {
            for (touched.items) |b| marks[n(b)] = .{};
            touched.clearRetainingCapacity();
            live.clearRetainingCapacity();
            defs.clearRetainingCapacity();
            joins.clearRetainingCapacity();
        }
        var k = p.slots[cell.slot].first;
        while (k != none) : (k = p.accesses.items[k].next) {
            try spend(p.left, 1);
            const x = p.accesses.items[k];
            if (x.kind == .input or !x.span.overlaps(cell.span)) continue;
            const m = try touch(p.a, marks, &touched, x.block);
            // A load reads the cell; a write of a part of it reads the rest.
            const def = x.kind != .load and x.defines(cell.*);
            if (!def and !m.def and !m.live) {
                m.live = true;
                try live.append(p.a, x.block);
            }
            if (x.kind != .load and !m.def) {
                m.def = true;
                try defs.append(p.a, x.block);
            }
        }
        if (live.items.len == 0) continue;
        while (live.pop()) |b| {
            const preds = p.ix.preds(b);
            try spend(p.left, preds.len);
            for (preds) |pred| {
                if (!p.ix.reachable(pred)) continue;
                const m = try touch(p.a, marks, &touched, pred);
                if (m.live or m.def) continue;
                m.live = true;
                try live.append(p.a, pred);
            }
        }
        cell.zero = marks[0].live;
        if (cell.zero and !marks[0].def) try defs.append(p.a, .entry);
        if (df == null) df = try frontiers(p);
        const placed = fits: {
            while (defs.pop()) |from| {
                const frontier = df.?[n(from)].items;
                try spend(p.left, frontier.len);
                for (frontier) |b| {
                    const m = &marks[n(b)];
                    if (!m.live or m.param) continue;
                    if (params[n(b)].len + p.g.basic(b).params.len == G.max_params) break :fits false;
                    m.param = true;
                    try joins.append(p.a, b);
                    if (!m.def) try defs.append(p.a, b);
                }
            }
            break :fits true;
        };
        if (placed) {
            for (joins.items) |b| params[n(b)].append(rank.cell);
            counts.params += @intCast(joins.items.len);
        } else {
            cell.kept = true;
            counts.pressure_cells += 1;
        }
    }
}

fn touch(a: A, marks: []Mark, touched: *Work, b: G.Block) A.Error!*Mark {
    const m = &marks[n(b)];
    if (@as(u8, @bitCast(m.*)) == 0) try touched.append(a, b);
    return m;
}

const Rank = struct {
    cell: u32,
    weight: u64 = 0,

    fn heavier(_: void, x: Rank, y: Rank) bool {
        return x.weight > y.weight or (x.weight == y.weight and x.cell < y.cell);
    }
};

fn priorities(p: *const Planner) Error![]Rank {
    const order = try p.a.alloc(Rank, p.cells.items.len);
    for (order, 0..) |*r, i| r.* = .{ .cell = @intCast(i) };
    // Without possible pressure, neither loop analysis nor sorting can help.
    if (order.len <= G.max_params) {
        for (p.ix.rpo) |b| {
            if (order.len + p.g.basic(b).params.len > G.max_params) break;
        } else return order;
    }
    const depth = try Ix.loopDepth(p.ix, p.a, p.left);
    for (order, p.cells.items) |*r, cell| {
        var k = p.slots[cell.slot].first;
        while (k != none) : (k = p.accesses.items[k].next) {
            try spend(p.left, 1);
            const x = p.accesses.items[k];
            if (x.span.overlaps(cell.span)) r.weight +|= Policy.weight(depth[n(x.block)]);
        }
    }
    std.mem.sortUnstable(Rank, order, {}, Rank.heavier);
    return order;
}

const Undo = struct { cell: *Cell, value: ?G.Value };
const UndoList = std.ArrayList(Undo);

fn define(a: A, undo: *UndoList, cell: *Cell, value: G.Value) A.Error!void {
    try undo.append(a, .{ .cell = cell, .value = cell.value });
    cell.value = value;
}

fn emit(p: *Planner, params: []const Params, keep: []const bool) A.Error!G.Graph {
    const a = p.a;
    var w = try Rebuild.Writer.init(a, p.g, p.ix.rpo.len, keep);
    for (p.ix.rpo) |b| {
        var tys: [G.max_params]G.Ty = undefined;
        const ids = params[n(b)].slice();
        for (ids, tys[0..ids.len]) |id, *ty| ty.* = p.cells.items[id].ty;
        try w.addBlock(b, tys[0..ids.len]);
    }
    for (p.cells.items) |*cell| if (cell.zero and !cell.kept) {
        cell.value = try w.g.emit(cell.ty, literalOp(cell.ty, 0));
    };
    for (p.repoint.starts.items) |*s| s.value = try V.itemAddress(&w.g, w.m.value(s.home), s.delta);

    // The index's nested intervals give dominator preorder. Block IDs are
    // allocated in RPO, but emitting in tree order permits sparse undo:
    // each store or parameter changes only its own cell's reaching value.
    const preorder = try a.alloc(G.Block, p.ix.rpo.len);
    for (p.ix.rpo) |b| preorder[p.ix.dom[n(b)].enter - 1] = b;
    const Frame = struct { block: G.Block, start: usize };
    var stack: std.ArrayList(Frame) = .empty;
    var undo: UndoList = .empty;
    for (preorder) |b| {
        while (stack.items.len != 0 and !p.ix.dominates(stack.items[stack.items.len - 1].block, b)) {
            const frame = stack.pop().?;
            while (undo.items.len > frame.start) {
                const saved = undo.pop().?;
                saved.cell.value = saved.value;
            }
        }
        try stack.append(a, .{ .block = b, .start = undo.items.len });
        const into = w.m.block(b);
        if (b != .entry) w.g.begin(into);
        const basic = p.g.basic(b);
        for (params[n(b)].slice(), basic.params.len..) |id, j| try define(a, &undo, &p.cells.items[id], w.g.param(into, j));
        for (p.g.insts.items[basic.start..][0..basic.count], basic.start..) |*inst, i| {
            if (inst.result) |r| {
                const root = p.ix.slot_root[n(r)];
                if (root != none and !keep[root]) continue;
            }
            const k = p.by_inst[i];
            if (k != none and !try rewrite(p, &w, &undo, inst.*, p.accesses.items[k])) continue;
            try w.write(inst.result, &inst.op);
        }
        const term = basic.term.?;
        var short: [2]G.Block = undefined;
        const targets = term.successors(&short);
        var small: [2][]const G.Value = undefined;
        var local: [2][G.max_params]G.Value = undefined;
        const args = if (targets.len <= small.len) small[0..targets.len] else many: {
            for (targets) |to| if (params[n(to)].slice().len != 0) break :many try a.alloc([]const G.Value, targets.len);
            try w.end(term, &.{});
            continue;
        };
        var last: usize = 0;
        for (targets, args, 0..) |to, *arg, j| {
            const ids = params[n(to)].slice();
            if (ids.len == 0) {
                arg.* = &.{};
                continue;
            }
            const values = if (j < local.len) local[j][0..ids.len] else try a.alloc(G.Value, ids.len);
            for (ids, values) |id, *v| v.* = p.cells.items[id].value.?;
            arg.* = values;
            last = j + 1;
        }
        try w.end(term, args[0..last]);
    }
    // A receipt whose words now come from the input home names it as their base.
    for (p.repoint.bases.items) |base| {
        if (!p.slots[p.ix.slot_root[n(base.slot)]].blocked) w.bind(base.slot, p.repoint.start(&w, base.home, base.delta));
    }
    w.item_lanes = p.item_lanes;
    return w.finish();
}

/// Update the renamed cells; return whether memory still needs the operation.
fn rewrite(p: *const Planner, w: *Rebuild.Writer, undo: *UndoList, inst: G.Inst, x: Access) A.Error!bool {
    const slot = &p.slots[x.slot];
    if (slot.blocked) return true;
    switch (x.kind) {
        .load, .store => {
            const cell = p.cellFor(x);
            if (cell.kept) return true;
            const whole = std.meta.eql(x.span, cell.span) and cellType(cell.ty, x.ty.?, true) != null;
            const shift = x.span.offset - cell.span.offset;
            if (x.kind == .load) {
                w.bind(inst.result.?, if (whole) try view(&w.g, x.ty.?, cell.value.?) else try Lanes.extract(&w.g, cell.value.?, cell.ty, shift, x.ty.?));
            } else {
                const value = w.m.value(inst.op.store.value);
                const v = if (whole)
                    try view(&w.g, cell.ty, value)
                else if (std.meta.eql(x.span, cell.span))
                    try Lanes.reinterpret(&w.g, value, cell.ty)
                else
                    try Lanes.insert(&w.g, cell.value.?, cell.ty, value, shift);
                try define(p.a, undo, cell, v);
            }
            return false;
        },
        .marker => {
            var keep = false;
            for (p.slotCells(slot)) |*cell| {
                if (cell.kept) keep = true else try define(p.a, undo, cell, try w.g.emit(cell.ty, literalOp(cell.ty, 0)));
            }
            return keep;
        },
        .copy_in => |from| {
            // Read the cells' bytes at the copy; later writes may change the source.
            const src = w.m.value(from);
            var keep = false;
            for (p.slotCells(slot)) |*cell| {
                if (!x.span.overlaps(cell.span)) continue;
                if (cell.kept) {
                    keep = true;
                    continue;
                }
                const ptr = try V.itemAddress(&w.g, src, cell.span.offset - x.span.offset);
                try define(p.a, undo, cell, try V.read(&w.g, cell.ty, ptr));
            }
            return keep;
        },
        .widened => |value| {
            var keep = false;
            for (p.slotCells(slot)) |*cell| {
                if (!x.defines(cell.*)) continue;
                if (cell.kept) {
                    keep = true;
                    continue;
                }
                const v = if (cell.span.offset == x.span.offset)
                    try view(&w.g, cell.ty, w.m.value(value))
                else
                    try w.g.emit(cell.ty, literalOp(cell.ty, 0));
                try define(p.a, undo, cell, v);
            }
            return keep;
        },
        .literal, .fill => {
            var keep = false;
            for (p.slotCells(slot)) |*cell| {
                if (!x.span.overlaps(cell.span)) continue;
                if (cell.kept) {
                    keep = true;
                    continue;
                }
                if (!x.defines(cell.*)) {
                    // A literal inside an integer cell writes its part.
                    try define(p.a, undo, cell, try Lanes.insert(&w.g, cell.value.?, cell.ty, w.m.value(inst.op.store.value), x.span.offset - cell.span.offset));
                    continue;
                }
                const v = if (x.ty != null and std.meta.eql(x.ty.?, cell.ty) and x.span.len == cell.span.len)
                    w.m.value(inst.op.store.value)
                else
                    try w.g.emit(cell.ty, literalOp(cell.ty, x.bits(cell.*)));
                try define(p.a, undo, cell, v);
            }
            return keep;
        },
        .input => |word| {
            const ptr = try V.itemAddress(&w.g, p.repoint.start(w, word.home, word.delta), word.offset);
            w.bind(inst.result.?, try V.read(&w.g, x.ty.?, ptr));
            return false;
        },
        .bulk => unreachable,
    }
}

fn view(g: *G.Graph, ty: G.Ty, value: G.Value) A.Error!G.Value {
    const from = g.ty(value);
    if (std.meta.eql(ty, from)) return value;
    return g.emit(ty, if (ty == .int and from == .int) .{ .convert = value } else .{ .bitcast = value });
}

fn unsigned(bytes: u32) G.Ty {
    return .{ .int = .{ .bits = @intCast(bytes * 8), .signed = false } };
}

fn mask(ty: G.Ty) u64 {
    return @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - ty.bytes() * 8));
}

fn representable(ty: G.Ty, bits: u64) bool {
    return switch (ty) {
        .ptr => bits == 0,
        .bool_ => bits <= 1,
        else => true,
    };
}

fn literalOp(ty: G.Ty, bits: u64) G.Op {
    return switch (ty) {
        .ptr => .pnull,
        .f32, .f64 => .{ .fconst = bits },
        .bool_ => .{ .iconst = bits },
        .int => |int| .{ .iconst = if (int.signed and bits >> @as(u6, @intCast(int.bits - 1)) != 0) bits | ~mask(ty) else bits },
    };
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

const testing = std.testing;
const Verify = @import("../verify.zig");

fn promoted(g: *const G.Graph, counts: *Counts) !?G.Graph {
    try Verify.body(g, &.{}, &.{}, 0, 0, 0);
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(g.a, g, &fault);
    const out = try run(g.a, g, &ix, true, counts);
    if (out) |edited| try Verify.body(&edited, &.{}, &.{}, 0, 0, 0);
    return out;
}

fn addr(g: *G.Graph, bytes: u32) !G.Value {
    return g.emit(.ptr, .{ .slot_addr = try g.slot(bytes, 8) });
}

fn store(g: *G.Graph, pointer: G.Value, value: G.Value) !void {
    try g.effect(.{ .store = .{ .pointer = pointer, .value = value } });
}

fn load(g: *G.Graph, pointer: G.Value, ty: G.Ty) !G.Value {
    return g.emit(ty, .{ .load = .{ .pointer = pointer } });
}

test "pruned promotion splits a branch to a live join and supplies the typed entry zero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, G.word }, .result = G.word });
    const cell = try addr(&g, 8);
    const killed = try addr(&g, 8);
    const arm = try g.block();
    const join = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = arm, .no = join } });
    g.begin(arm);
    try store(&g, cell, @fromBackingInt(1));
    try store(&g, killed, @fromBackingInt(1));
    g.end(.{ .jump = .{ .to = join } });
    g.begin(join);
    try store(&g, killed, @fromBackingInt(1));
    _ = try load(&g, killed, G.word);
    g.end(.{ .ret = try load(&g, cell, G.word) });
    var counts: Counts = .{};
    const out = (try promoted(&g, &counts)).?;
    try testing.expectEqual(@as(u32, 2), counts.cells);
    try testing.expectEqual(@as(u32, 1), counts.params);
    try testing.expectEqual(@as(usize, 0), out.slots.items.len);
    const edge = out.basic(out.basic(.entry).term.?.branch.no).term.?.jump;
    try testing.expectEqual(out.insts.items[0].result.?, edge.args[0]);
    try testing.expectEqual(@as(u64, 0), out.insts.items[0].op.iconst);
    try testing.expectEqual(out.param(edge.to, 0), out.basic(edge.to).term.?.ret.?);
}

test "a checked slice uses the reaching stores only while its descriptor is private" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const types: V.Types = .init(&.{.{ .name = "words", .fields = &.{}, .variants = null, .slice = .u64 }});
    const ty: F.ValueTypeId = .{ .source = .ofNamed(0) };
    for ([_]bool{ false, true }) |aliased| {
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, .ptr, G.word, .ptr, G.word, G.word, .ptr }, .result = G.word });
        g.layout_types = types;
        const home = try V.reserveTyped(&g, V.layout(types, ty).?, ty);
        const bytes = G.word.bytes();
        const len = try V.itemAddress(&g, home, bytes);
        try store(&g, home, @fromBackingInt(1));
        try store(&g, len, @fromBackingInt(2));
        const update = try g.block();
        const checked = try g.block();
        g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = update, .no = checked } });
        g.begin(update);
        const dest = if (aliased) dest: {
            const sink: G.Value = @fromBackingInt(6);
            try store(&g, sink, home);
            break :dest try load(&g, sink, .ptr);
        } else home;
        try store(&g, dest, @fromBackingInt(3));
        try store(&g, try V.itemAddress(&g, dest, bytes), @fromBackingInt(4));
        g.end(.{ .jump = .{ .to = checked } });
        g.begin(checked);
        const index: G.Value = @fromBackingInt(5);
        const count = try load(&g, len, G.word);
        const guard = try g.guard(.{ .index = .{ index, count } }, .{ .file = "test.kova", .line = 1, .col = 1 });
        const items = try load(&g, home, .ptr);
        const stride = try g.emit(G.word, .{ .iconst = bytes });
        const offset = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, stride } } });
        const pointer = try g.emit(.ptr, .{ .ptr_add = .{ items, offset } });
        g.end(.{ .ret = try load(&g, pointer, G.word) });
        try g.item_bounds.append(g.a, .{ .pointer = pointer, .guard = guard, .stride = bytes, .backing = .{ .descriptor = .{ .base = home, .count = bytes, .items = 0 } } });

        var counts: Counts = .{};
        const out = try promoted(&g, &counts);
        if (aliased) {
            try testing.expect(out == null);
        } else {
            try testing.expectEqual(@as(usize, 0), out.?.slots.items.len);
            const receipt = out.?.item_bounds.items[0];
            try testing.expect(receipt.backing == .lanes);
            const lanes = receipt.backing.lanes;
            try testing.expectEqual(out.?.param(receipt.guard, 0), lanes.items);
            try testing.expectEqual(out.?.param(receipt.guard, 1), lanes.count);
            const branch = out.?.basic(.entry).term.?.branch;
            try testing.expectEqualSlices(G.Value, &.{ @fromBackingInt(1), @fromBackingInt(2) }, out.?.basic(branch.no).term.?.jump.args);
            try testing.expectEqualSlices(G.Value, &.{ @fromBackingInt(3), @fromBackingInt(4) }, out.?.basic(branch.yes).term.?.jump.args);
        }
    }
}

test "loop header keeps the lightest of nine live cells in memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{.bool_}, .result = G.word });
    var cells: [G.max_params + 1]G.Value = undefined;
    const one = try g.emit(G.word, .{ .iconst = 1 });
    for (&cells) |*cell| {
        cell.* = try addr(&g, 8);
        try store(&g, cell.*, one);
    }
    const head = try g.block();
    const body = try g.block();
    const exit = try g.block();
    g.end(.{ .jump = .{ .to = head } });
    g.begin(head);
    var counters: [cells.len]G.Value = undefined;
    for (cells, &counters) |cell, *value| value.* = try load(&g, cell, G.word);
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = body, .no = exit } });
    g.begin(body);
    for (cells, counters) |cell, value| try store(&g, cell, try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ value, one } } }));
    // Extra use makes the last cell hotter; the tie among the others is stable.
    _ = try load(&g, cells[cells.len - 1], G.word);
    g.end(.{ .jump = .{ .to = head } });
    g.begin(exit);
    g.end(.{ .ret = counters[counters.len - 1] });
    var counts: Counts = .{};
    const out = (try promoted(&g, &counts)).?;
    try testing.expectEqual(@as(u32, G.max_params), counts.params);
    try testing.expectEqual(@as(u32, 1), counts.pressure_cells);
    try testing.expectEqual(@as(usize, 1), out.slots.items.len);
    for (out.blocks.items) |block| if (block.term.? == .ret) {
        const header = out.basic(.entry).term.?.jump.to;
        try testing.expectEqual(out.param(header, 0), block.term.?.ret.?);
    };
}

test "a branch back edge into a loop header gets a jump block; two edges from one block need no parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{.bool_}, .result = G.word });
    const cell = try addr(&g, 8);
    try store(&g, cell, try g.emit(G.word, .{ .iconst = 0 }));
    const head = try g.block();
    const exit = try g.block();
    const join = try g.block();
    g.end(.{ .jump = .{ .to = head } });
    g.begin(head);
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ try load(&g, cell, G.word), try g.emit(G.word, .{ .iconst = 1 }) } } });
    try store(&g, cell, next);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ next, try g.emit(G.word, .{ .iconst = 10 }) } } });
    g.end(.{ .branch = .{ .cond = more, .yes = head, .no = exit } });
    g.begin(exit);
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = join, .no = join } });
    g.begin(join);
    g.end(.{ .ret = try load(&g, cell, G.word) });
    var counts: Counts = .{};
    const out = (try promoted(&g, &counts)).?;
    try testing.expectEqual(@as(u32, 1), counts.params);
    try testing.expectEqual(@as(usize, 0), out.slots.items.len);
    const loop = out.basic(.entry).term.?.jump.to;
    try testing.expectEqual(@as(u32, 1), out.basic(loop).params.len);
    const latch = out.basic(loop).term.?.branch;
    const back = out.basic(latch.yes).term.?.jump;
    try testing.expectEqual(loop, back.to);
    try testing.expectEqual(@as(usize, 0), out.basic(latch.yes).count);
    const twice = out.basic(latch.no).term.?.branch;
    try testing.expectEqual(twice.yes, twice.no);
    try testing.expectEqual(@as(u32, 0), out.basic(twice.yes).params.len);
    // The join returns the value the loop computed, not a parameter of its own.
    try testing.expectEqual(back.args[0], out.basic(twice.yes).term.?.ret.?);
}

test "exact float copy lanes meet at a typed join without a round trip through bits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]G.Ty{ .f32, .f64 }) |ty| try expectFloatCopyJoin(arena.allocator(), ty);
}

fn expectFloatCopyJoin(a: A, ty: G.Ty) !void {
    var g = try G.Graph.init(a, .{ .params = &.{ .bool_, ty, ty }, .result = ty });
    const source = try addr(&g, ty.bytes());
    const snapshot = try addr(&g, ty.bytes());
    try store(&g, source, @fromBackingInt(1));
    try store(&g, snapshot, try load(&g, source, ty.floatBits()));
    const arm = try g.block();
    const join = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = arm, .no = join } });
    g.begin(arm);
    try store(&g, snapshot, @fromBackingInt(2));
    g.end(.{ .jump = .{ .to = join } });
    g.begin(join);
    g.end(.{ .ret = try load(&g, snapshot, ty) });

    var counts: Counts = .{};
    const out = (try promoted(&g, &counts)).?;
    try testing.expectEqual(@as(u32, 2), counts.cells);
    try testing.expectEqual(@as(u32, 1), counts.params);
    try testing.expectEqual(@as(usize, 0), out.slots.items.len);
    const edge = out.basic(out.basic(.entry).term.?.branch.no).term.?.jump;
    try testing.expectEqual(ty, out.ty(out.param(edge.to, 0)));

    const Simplify = @import("simplify.zig");
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(g.a, &out, &fault);
    var simplified: Simplify.Counts = .{};
    const folded = (try Simplify.run(g.a, &out, &ix, .{}, &simplified)).?;
    try Verify.body(&folded, &.{}, &.{}, 0, 0, 0);
    for (folded.insts.items) |inst| try testing.expect(inst.op != .bitcast);
}

test "a pointer written as a pointer and copied as a word stays a pointer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{.ptr}, .result = .ptr });
    const source = try addr(&g, 8);
    const snapshot = try addr(&g, 8);
    try store(&g, source, @fromBackingInt(0));
    try store(&g, snapshot, try load(&g, source, G.word));
    g.end(.{ .ret = try load(&g, snapshot, .ptr) });

    var counts: Counts = .{};
    const out = (try promoted(&g, &counts)).?;
    try testing.expectEqual(@as(usize, 0), out.slots.items.len);
    const Simplify = @import("simplify.zig");
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(g.a, &out, &fault);
    var simplified: Simplify.Counts = .{};
    const folded = (try Simplify.run(g.a, &out, &ix, .{}, &simplified)) orelse out;
    try Verify.body(&folded, &.{}, &.{}, 0, 0, 0);
    try testing.expectEqual(@as(G.Value, @fromBackingInt(0)), folded.basic(.entry).term.?.ret.?);
}

test "float lanes join a word they lie in, but not a shifted lane or a copy out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]enum { shifted, wider, bulk }{ .shifted, .wider, .bulk }) |kind| {
        const bits = if (kind == .shifted) G.Ty.floatBits(.f32) else G.word;
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .f32, .f64, bits, .ptr }, .result = bits });
        const slot = try addr(&g, 16);
        const high = try V.itemAddress(&g, slot, 8);
        switch (kind) {
            .shifted => {
                try store(&g, slot, @fromBackingInt(0));
                try store(&g, try V.itemAddress(&g, slot, 2), @fromBackingInt(2));
            },
            .wider => {
                // The word spans two f32 fields.
                try store(&g, slot, @fromBackingInt(0));
                try store(&g, try V.itemAddress(&g, slot, 4), @fromBackingInt(0));
            },
            .bulk => {
                try store(&g, slot, @fromBackingInt(1));
                try store(&g, high, @fromBackingInt(1));
                try g.effect(.{ .mem_copy = .{ .dest = @fromBackingInt(3), .src = slot, .bytes = 16 } });
            },
        }
        g.end(.{ .ret = try load(&g, slot, bits) });
        var counts: Counts = .{};
        const out = try promoted(&g, &counts);
        if (kind == .wider) {
            // One word cell, its halves written as parts.
            try testing.expectEqual(@as(u32, 1), counts.cells);
            try testing.expectEqual(@as(usize, 0), out.?.slots.items.len);
        } else {
            try testing.expect(out == null);
            try testing.expectEqual(@as(u32, @intFromBool(kind == .shifted)), counts.mixed_slots);
        }
    }
}

test "a wide store supplies the narrower reads of its bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |literal| {
        const i8_: G.Ty = .{ .int = .{ .bits = 8, .signed = true } };
        var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = i8_ });
        const cell = try addr(&g, 8);
        const initial = if (literal) try g.emit(G.word, .{ .iconst = 0xfe01 }) else @as(G.Value, @fromBackingInt(0));
        try store(&g, cell, initial);
        const one = try g.emit(G.word, .{ .iconst = 1 });
        const field = try g.emit(.ptr, .{ .ptr_add = .{ cell, one } });
        _ = try load(&g, cell, .bool_);
        g.end(.{ .ret = try load(&g, field, i8_) });
        var counts: Counts = .{};
        const out = try promoted(&g, &counts);
        if (literal) {
            try testing.expectEqual(@as(u32, 2), counts.cells);
            var fault: Ix.Fault = .{};
            const ix = try Ix.build(g.a, &out.?, &fault);
            try testing.expectEqual(@as(u64, @bitCast(@as(i64, -2))), ix.constant(out.?.basic(.entry).term.?.ret.?).?);
        } else {
            // One word cell; the reads are its parts.
            try testing.expectEqual(@as(u32, 1), counts.cells);
            try testing.expectEqual(@as(usize, 0), out.?.slots.items.len);
        }
    }
}

test "a projection beyond the offset walk keeps the entire slot in memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{G.word}, .result = G.word });
    const cell = try addr(&g, 8);
    try store(&g, cell, @fromBackingInt(0));
    const zero = try g.emit(G.word, .{ .iconst = 0 });
    var indirect = cell;
    for (0..20) |_| indirect = try g.emit(.ptr, .{ .ptr_add = .{ indirect, zero } });
    try store(&g, indirect, zero);
    g.end(.{ .ret = try load(&g, cell, G.word) });
    var counts: Counts = .{};
    try testing.expect(try promoted(&g, &counts) == null);
}

test "promotion folds a cleanup flag at a join that simplify alone cannot fold" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var g = try G.Graph.init(arena.allocator(), .{ .params = &.{ .bool_, .ptr }, .result = null });
    const flag = try addr(&g, 1);
    const set = try g.emit(.bool_, .{ .iconst = 1 });
    try store(&g, flag, set);
    const arm = try g.block();
    const dispatch = try g.block();
    const drop = try g.block();
    const done = try g.block();
    g.end(.{ .branch = .{ .cond = @fromBackingInt(0), .yes = arm, .no = dispatch } });
    g.begin(arm);
    try store(&g, @fromBackingInt(1), set);
    g.end(.{ .jump = .{ .to = dispatch } });
    g.begin(dispatch);
    g.end(.{ .branch = .{ .cond = try load(&g, flag, .bool_), .yes = drop, .no = done } });
    g.begin(drop);
    const pointer = try g.emit(.ptr, .pnull);
    try g.effect(.{ .runtime_call = .{ .callee = .free, .args = try g.a.dupe(G.Value, &.{pointer}) } });
    g.end(.{ .jump = .{ .to = done } });
    g.begin(done);
    g.end(.{ .ret = null });

    const Simplify = @import("simplify.zig");
    var fault: Ix.Fault = .{};
    var ix = try Ix.build(g.a, &g, &fault);
    var before: Simplify.Counts = .{};
    const initial = try Simplify.run(g.a, &g, &ix, .{}, &before);
    try testing.expectEqual(@as(u32, 0), before.resolved);
    var counts: Counts = .{};
    const out = (try promoted(if (initial) |*edited| edited else &g, &counts)).?;
    ix = try Ix.build(g.a, &out, &fault);
    var after: Simplify.Counts = .{};
    const folded = (try Simplify.run(g.a, &out, &ix, .{}, &after)).?;
    try Verify.body(&folded, &.{}, &.{}, 0, 0, 0);
    try testing.expectEqual(@as(u32, 1), after.resolved);
    var calls: usize = 0;
    for (folded.insts.items) |inst| calls += @intFromBool(inst.op == .runtime_call);
    try testing.expectEqual(@as(usize, 1), calls);
}
