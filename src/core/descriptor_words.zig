//! Descriptor word identity: exact reaching stores, private input copies,
//! a short no-clobber interval at a local snapshot, and repeated reads of a
//! word through one pointer with nothing between that can write it.
const std = @import("std");
const G = @import("graph.zig");
const Ix = @import("index.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

pub const Memory = struct {
    ix: *const Ix.Index,
    stores: []StoreSet,
    /// Per input value, the read-only input home at its address, else `unset`.
    inputs: []u32,
    reaching: []u32,
    private_write: []bool,
    /// Per load, the first read of the same word that it repeats
    /// (`repeatedReads`), else `unset`.
    earlier: []u32,

    const StoreSet = struct { valid: bool = false, writer: [4]u32 = @splat(none) };
    pub const HomeWord = struct { home: u32, offset: u32 };
    pub const Origin = union(enum) { lane: G.Value, input: HomeWord };

    pub fn inspect(a: A, ix: *const Ix.Index) A.Error!Memory {
        const g = ix.g;
        const p: Memory = .{
            .ix = ix,
            .inputs = try a.alloc(u32, g.shape.inputs()),
            .stores = try a.alloc(StoreSet, g.slots.items.len),
            .reaching = try a.alloc(u32, g.insts.items.len),
            .private_write = try a.alloc(bool, g.insts.items.len),
            .earlier = try a.alloc(u32, g.insts.items.len),
        };
        for (g.slots.items, ix.slot_use, p.stores) |slot, use, *set| {
            // Descriptors, and the cells of their homes' addresses and of views of them.
            set.* = .{ .valid = use == .closed and !slot.bounded and !slot.exposed and slot.size % 8 == 0 and slot.size != 0 and slot.size <= 32 };
        }
        @memset(p.inputs, none);
        if (g.input_homes.items.len != 0) {
            for (g.input_homes.items, try readOnlyInputs(a, ix), 0..) |home, read_only, h| {
                if (read_only and n(home.address) < p.inputs.len) p.inputs[n(home.address)] = @intCast(h);
            }
        }
        @memset(p.reaching, none);
        @memset(p.private_write, false);
        @memset(p.earlier, none);
        p.collect();
        try p.repeatedReads(a);
        return p;
    }

    /// A negative answer needs no memory analysis. Without a load or a
    /// continuation argument, origin leaves a value unchanged.
    pub const Screen = struct {
        ix: *const Ix.Index,

        pub fn same(p: Screen, x: G.Value, y: G.Value) bool {
            if (x == y) return true;
            if (!std.meta.eql(p.ix.g.ty(x), p.ix.g.ty(y))) return false;
            if (p.canFollow(x) or p.canFollow(y)) return true;
            const c = p.ix.constant(x) orelse return false;
            return p.ix.constant(y) == c;
        }

        fn canFollow(p: Screen, v: G.Value) bool {
            if (p.ix.op(v)) |op| return op.* == .load and p.ix.g.ty(v).bytes() == 8;
            return singleIncoming(p.ix, v) != null;
        }
    };

    pub fn same(p: Memory, x: G.Value, y: G.Value) bool {
        if (x == y) return true;
        if (!std.meta.eql(p.ix.g.ty(x), p.ix.g.ty(y))) return false;
        return switch (p.origin(x)) {
            .lane => |v| if (v == y) true else switch (p.origin(y)) {
                .lane => |w| v == w or w == x or if (p.ix.constant(v)) |c| p.ix.constant(w) == c else false,
                else => false,
            },
            .input => |loc| switch (p.origin(y)) {
                .input => |other| std.meta.eql(loc, other),
                else => false,
            },
        };
    }

    /// The value a word holds, followed through its exact reaching store:
    /// a count stored as a literal reads as that literal.
    pub fn lane(p: Memory, v: G.Value) G.Value {
        return switch (p.origin(v)) {
            .lane => |w| w,
            .input => v,
        };
    }

    pub fn origin(p: Memory, v: G.Value) Origin {
        var value = v;
        for (0..8) |_| {
            const i = instIndex(p.ix, value) orelse {
                value = singleIncoming(p.ix, value) orelse break;
                continue;
            };
            const op = p.ix.g.insts.items[i].op;
            if (op != .load or p.ix.g.ty(value).bytes() != 8) break;
            if (p.reaching[i] != none) {
                const store = p.ix.g.insts.items[p.reaching[i]].op.store;
                const root = p.ix.slot_root[n(store.pointer)];
                if (!p.stores[root].valid) break;
                value = store.value;
                continue;
            }
            if (p.stableWord(op.load.pointer, 8)) |word| return .{ .input = word };
            if (p.earlier[i] != none) {
                value = p.ix.g.insts.items[p.earlier[i]].result.?;
                continue;
            }
            value = p.localStore(value, i, op.load.pointer) orelse break;
        }
        return .{ .lane = value };
    }

    /// The read-only input home word that `pointer` addresses, `bytes` wide
    /// and within the home: its address, a constant `ptr_add` from it, or
    /// such an address kept in a closed cell (a view's binding, before
    /// promotion), at most a few steps away.
    pub fn stableWord(p: Memory, pointer: G.Value, bytes: u32) ?HomeWord {
        const ix = p.ix;
        var at = pointer;
        var offset: u64 = 0;
        for (0..8) |_| {
            if (n(at) < p.inputs.len and p.inputs[n(at)] != none) {
                const h = p.inputs[n(at)];
                const home = ix.g.input_homes.items[h];
                // A slice copy's words are its address and its count word, nothing between.
                if (home.slice and offset != 0 and offset != 8) return null;
                return if (offset + bytes <= home.bytes) .{ .home = h, .offset = @intCast(offset) } else null;
            }
            const i = instIndex(ix, at) orelse {
                at = singleIncoming(ix, at) orelse return null;
                continue;
            };
            switch (ix.g.insts.items[i].op) {
                .ptr_add => |add| {
                    offset += ix.constant(add[1]) orelse return null;
                    at = add[0];
                },
                .load => {
                    if (p.reaching[i] == none) return null;
                    const store = ix.g.insts.items[p.reaching[i]].op.store;
                    if (!p.stores[ix.slot_root[n(store.pointer)]].valid) return null;
                    at = store.value;
                },
                else => return null,
            }
        }
        return null;
    }

    /// An open descriptor can still feed a private copy: from the last
    /// exact store to its load, require no intervening writes or calls at
    /// all. This fact is about the value loaded, not stability of its home.
    fn localStore(p: Memory, v: G.Value, i: u32, ptr: G.Value) ?G.Value {
        const ix = p.ix;
        const root = ix.slot_root[n(ptr)];
        if (root == none) return null;
        const offset = ix.slotOffset(ptr) orelse return null;
        const size = ix.g.slots.items[root].size;
        if (offset > size or 8 > size - offset) return null;
        const at = ix.def(v).?;
        const block = ix.g.basic(at.block);
        var j = i;
        const stop = @max(block.start, i -| 8);
        while (j > stop) {
            j -= 1;
            const op = ix.g.insts.items[j].op;
            switch (G.effects(op)) {
                .pure, .read => continue,
                .marker, .call => return null,
                .write => {
                    if (op != .store or ix.g.ty(op.store.value).bytes() != 8) return null;
                    const dest = op.store.pointer;
                    if (ix.slot_root[n(dest)] == root and ix.slotOffset(dest) == offset) return op.store.value;
                    return null;
                },
            }
        }
        return null;
    }

    fn collect(p: Memory) void {
        const ix = p.ix;
        const g = ix.g;
        for (g.insts.items, 0..) |row, i| switch (row.op) {
            .store => |s| if (p.storeWord(s.pointer, g.ty(s.value).bytes())) |w| {
                if (w.* == none) w.* = @intCast(i) else p.invalidate(s.pointer);
            },
            .mem_copy => |c| {
                p.invalidate(c.dest);
                p.invalidate(c.src);
            },
            .mem_fill => |f| p.invalidate(f.dest),
            else => {},
        };
        for (g.insts.items, 0..) |row, i| if (row.op == .load) {
            const ptr = row.op.load.pointer;
            const writer = (p.storeWord(ptr, g.ty(row.result.?).bytes()) orelse continue).*;
            if (writer == none) {
                p.invalidate(ptr);
                continue;
            }
            const at = ix.def(row.result.?).?;
            // An address may have been defined well before its store. Use the
            // store's block, not the block that computed its address.
            p.reaching[i] = writer;
            if (!p.storeDominates(writer, at, @intCast(i))) p.invalidate(ptr);
        };
        for (p.stores) |set| if (set.valid) {
            for (set.writer) |w| if (w != none) {
                p.private_write[w] = true;
            };
        };
    }

    /// A word read through a pointer no slot roots, `offset` bytes past
    /// `root` (a value that is not a constant `ptr_add`).
    const Word = struct { root: G.Value, offset: u64, first: u32 };
    const max_words = 8;

    /// A load of a receipt's count or items word repeats an earlier one of
    /// the same word, the same root at the same offset, when that load runs
    /// first on its single-predecessor chain (each block from the earlier
    /// load's to the later's has one predecessor, the block before) and
    /// nothing between can write the word: only pure operations, reads,
    /// stores into a closed slot or to other bytes from the same root, and
    /// stores into an item of the list or slice whose count or items pointer
    /// the word is (`itemStore`). A call, a lifetime marker, a copy, a fill
    /// or any other store ends every run. Discovery and the verifier read
    /// the same table, a function of the graph alone.
    fn repeatedReads(p: Memory, a: A) A.Error!void {
        const ix = p.ix;
        const g = ix.g;
        // The descriptor words that receipts and checks read through a
        // pointer more than once, by different loads: only those reads are
        // worth relating.
        var reads: std.ArrayList(Read) = .empty;
        for (g.item_bounds.items) |item| if (item.backing == .descriptor) {
            const term = g.basic(item.guard).term.?;
            if (term == .check and term.check.pred == .index) try p.read(a, &reads, term.check.pred.index[1]);
            const address = ix.op(item.pointer) orelse continue;
            if (address.* == .ptr_add) try p.read(a, &reads, address.ptr_add[0]);
        };
        for (ix.rpo) |b| {
            const term = g.basic(b).term.?;
            if (term != .check) continue;
            try p.read(a, &reads, switch (term.check.pred) {
                .index => |pair| pair[1],
                .slice => |s| s.count,
                else => continue,
            });
        }
        var tracked: std.ArrayList(Place) = .empty;
        for (reads.items) |r| if (r.again) try tracked.append(a, r.word);
        if (tracked.items.len == 0) return;
        // A store into an item keeps a word only with both its receipt's
        // words in the current runs (`itemStore`): follow a repeated word's
        // partner too.
        for (g.item_bounds.items) |item| if (item.backing == .descriptor) {
            const desc = item.backing.descriptor;
            const base = wordAt(ix, desc.base) orelse continue;
            const pair = [2]Place{ .{ .root = base.root, .offset = base.offset +% desc.count }, .{ .root = base.root, .offset = base.offset +% desc.items } };
            const have = [2]bool{ contains(tracked.items, pair[0]), contains(tracked.items, pair[1]) };
            if (have[0] == have[1] or tracked.items.len == max_tracked) continue;
            try tracked.append(a, pair[@intFromBool(have[0])]);
        };
        // Per value, the descriptor receipt naming it as an item's address.
        const receipt = try a.alloc(u32, g.types.items.len);
        @memset(receipt, none);
        for (g.item_bounds.items, 0..) |item, k| if (item.backing == .descriptor) {
            receipt[n(item.pointer)] = @intCast(k);
        };
        const ends = try a.alloc([]const Word, g.blocks.items.len);
        @memset(ends, &.{});
        var words: std.ArrayList(Word) = try .initCapacity(a, max_words);
        for (ix.rpo) |b| {
            words.clearRetainingCapacity();
            const preds = ix.preds(b);
            if (preds.len == 1) words.appendSliceAssumeCapacity(ends[n(preds[0])]);
            const basic = g.basic(b);
            for (g.insts.items[basic.start..][0..basic.count], basic.start..) |row, i| switch (row.op) {
                .load => |l| {
                    if (g.ty(row.result.?).bytes() != 8) continue;
                    const at = wordAt(ix, l.pointer) orelse continue;
                    for (tracked.items) |t| {
                        if (std.meta.eql(t, at)) break;
                    } else continue;
                    for (words.items) |w| {
                        if (w.root == at.root and w.offset == at.offset) {
                            p.earlier[i] = w.first;
                            break;
                        }
                    } else {
                        if (words.items.len == max_words) _ = words.orderedRemove(0);
                        words.appendAssumeCapacity(.{ .root = at.root, .offset = at.offset, .first = @intCast(i) });
                    }
                },
                .store => |st| if (words.items.len != 0) p.storeOver(&words, st.pointer, g.ty(st.value).bytes(), receipt),
                else => switch (G.effects(row.op)) {
                    .pure, .read => {},
                    .write, .marker, .call => words.clearRetainingCapacity(),
                },
            };
            if (words.items.len != 0) ends[n(b)] = try a.dupe(Word, words.items);
        }
    }

    /// Drop the words a store of `bytes` at `pointer` may write.
    fn storeOver(p: Memory, words: *std.ArrayList(Word), pointer: G.Value, bytes: u32, receipt: []const u32) void {
        const ix = p.ix;
        // A closed slot's address stays in its own projections: no root
        // of a word can reach it.
        const slot = ix.slot_root[n(pointer)];
        if (slot != none and ix.slot_use[slot] != .escaping) return;
        const to = wordAt(ix, pointer);
        const item = if (receipt.len != 0) p.itemStore(words.items, pointer, bytes, receipt) else null;
        var keep: usize = 0;
        for (words.items) |w| {
            const kept = if (item) |own| own.count == w.first or own.items == w.first else false;
            const apart = kept or if (to) |t| t.root == w.root and @max(t.offset, w.offset) < 1 << 62 and
                (t.offset + bytes <= w.offset or w.offset + 8 <= t.offset) else false;
            if (!apart) continue;
            words.items[keep] = w;
            keep += 1;
        }
        words.shrinkRetainingCapacity(keep);
    }

    /// A store of `bytes` at `pointer` inside one item of a list or slice
    /// (a constant offset into the address a descriptor receipt checked,
    /// within its stride), whose count and items pointer the receipt read
    /// as words of the current runs: the first reads of those runs, which
    /// the store leaves. The item lies in the backing those words name now,
    /// which never holds the descriptor itself: a list's buffer belongs to
    /// the list, so holding the list's own header would make the list own
    /// itself, and a slice is never a field or an item.
    fn itemStore(p: Memory, words: []const Word, pointer: G.Value, bytes: u32, receipt: []const u32) ?struct { count: u32, items: u32 } {
        const ix = p.ix;
        const g = ix.g;
        var at = pointer;
        var offset: u64 = 0;
        const k = for (0..8) |_| {
            if (receipt[n(at)] != none) break receipt[n(at)];
            const op = ix.op(at) orelse return null;
            if (op.* != .ptr_add) return null;
            offset +%= ix.constant(op.ptr_add[1]) orelse return null;
            at = op.ptr_add[0];
        } else return null;
        const item = g.item_bounds.items[k];
        if (offset >= item.stride or bytes > item.stride - offset) return null;
        const term = g.basic(item.guard).term.?;
        if (term != .check or term.check.pred != .index) return null;
        const address = ix.op(item.pointer) orelse return null;
        if (address.* != .ptr_add) return null;
        const desc = item.backing.descriptor;
        const base = wordAt(ix, desc.base) orelse return null;
        const count = p.runOf(words, base.root, base.offset +% desc.count, term.check.pred.index[1]) orelse return null;
        const items = p.runOf(words, base.root, base.offset +% desc.items, address.ptr_add[0]) orelse return null;
        return .{ .count = count, .items = items };
    }

    /// The run of the word at `root` and `offset` whose read `v` is.
    fn runOf(p: Memory, words: []const Word, root: G.Value, offset: u64, v: G.Value) ?u32 {
        const i = instIndex(p.ix, v) orelse return null;
        const first = if (p.earlier[i] != none) p.earlier[i] else i;
        for (words) |w| {
            if (w.root == root and w.offset == offset and w.first == first) return first;
        }
        return null;
    }

    const Place = struct { root: G.Value, offset: u64 };

    /// A word a receipt or check reads, by load `first`, and whether
    /// another load reads it too.
    const Read = struct { word: Place, first: G.Value, again: bool = false };
    /// Words a body relates at most: each load is compared with them all.
    const max_tracked = 64;

    fn contains(words: []const Place, word: Place) bool {
        for (words) |w| {
            if (std.meta.eql(w, word)) return true;
        }
        return false;
    }

    fn read(p: Memory, a: A, reads: *std.ArrayList(Read), v: G.Value) A.Error!void {
        const op = p.ix.op(v) orelse return;
        if (op.* != .load or p.ix.g.ty(v).bytes() != 8) return;
        const word = wordAt(p.ix, op.load.pointer) orelse return;
        for (reads.items) |*r| if (std.meta.eql(r.word, word)) {
            if (r.first != v) r.again = true;
            return;
        };
        if (reads.items.len < max_tracked) try reads.append(a, .{ .word = word, .first = v });
    }

    fn wordAt(ix: *const Ix.Index, pointer: G.Value) ?Place {
        if (ix.slot_root[n(pointer)] != none) return null;
        var at = pointer;
        var offset: u64 = 0;
        for (0..8) |_| {
            const op = ix.op(at) orelse break;
            if (op.* != .ptr_add) break;
            offset +%= ix.constant(op.ptr_add[1]) orelse break;
            at = op.ptr_add[0];
        } else return null;
        return .{ .root = at, .offset = offset };
    }

    fn storeDominates(p: Memory, writer: u32, at: Ix.Def, load: u32) bool {
        const ix = p.ix;
        const b = ix.g.basic(at.block);
        if (writer >= b.start and writer - b.start < b.count) return writer < load;
        var parent = at.block;
        for (0..48) |_| {
            if (parent == .entry) break;
            parent = ix.idom[n(parent)];
            const block = ix.g.basic(parent);
            if (writer >= block.start and writer - block.start < block.count) return true;
        }
        return false;
    }

    fn storeWord(p: Memory, ptr: G.Value, bytes: u8) ?*u32 {
        const id = p.ix.slot_root[n(ptr)];
        if (id == none or !p.stores[id].valid) return null;
        const offset = p.ix.slotOffset(ptr) orelse std.math.maxInt(u64);
        if (bytes == 8 and offset % 8 == 0 and offset < p.ix.g.slots.items[id].size) return &p.stores[id].writer[offset / 8];
        p.stores[id].valid = false;
        return null;
    }

    fn invalidate(p: Memory, ptr: G.Value) void {
        const id = p.ix.slot_root[n(ptr)];
        if (id != none) p.stores[id].valid = false;
    }
};

/// Per input home, whether each of its words holds one value for the whole
/// call and stays readable from entry to exit (the private ABI keeps an
/// incoming home live, and a view's storage outlives the call). Two kinds:
/// - a by-value slice transport copy that the body only reads. Its address
///   is used only as the pointer of a load within its extent, as a receipt's
///   descriptor base, or projected by 8 to its count word, which is used only
///   as a load's pointer. Nothing else can name the caller's private copy, so
///   no write or call changes it during the call.
/// - a read-only view or place formal (`viewUses`): the language keeps what it
///   views unchanged while the call lasts, and the body writes nothing
///   through it.
/// Needs no use counts, so the verifier can ask too.
pub fn readOnlyInputs(a: A, ix: *const Ix.Index) A.Error![]bool {
    const g = ix.g;
    const ok = try a.alloc(bool, g.input_homes.items.len);
    var slices = false;
    var views = false;
    for (g.input_homes.items, ok) |home, *yes| {
        yes.* = (home.slice and home.bytes >= 16) or home.view;
        slices = slices or (yes.* and home.slice);
        views = views or (yes.* and home.view);
    }
    if (views) try if (ix.analysed) countedViewUses(a, ix, ok) else viewUses(a, ix, ok);
    if (!slices) return ok;
    if (ix.analysed) return countedUses(a, ix, ok);
    // The home each value addresses, and the offset: the address itself or its count word.
    const scan: InputScan = .{ .ok = ok, .home = try a.alloc(u32, g.types.items.len), .offset = try a.alloc(u8, g.types.items.len) };
    @memset(scan.home, none);
    for (g.input_homes.items, ok, 0..) |home, yes, h| if (yes and home.slice) {
        scan.home[n(home.address)] = @intCast(h);
        scan.offset[n(home.address)] = 0;
    };
    for (g.insts.items) |row| if (row.op == .ptr_add) {
        const add = row.op.ptr_add;
        const h = scan.home[n(add[0])];
        if (h != none and scan.offset[n(add[0])] == 0 and ix.constant(add[1]) == 8) {
            scan.home[n(row.result.?)] = h;
            scan.offset[n(row.result.?)] = 8;
        }
    };
    for (g.insts.items) |row| switch (row.op) {
        .load => |l| {
            const h = scan.home[n(l.pointer)];
            if (h != none and g.ty(row.result.?).bytes() > g.input_homes.items[h].bytes - scan.offset[n(l.pointer)]) ok[h] = false;
        },
        .ptr_add => |add| if (scan.home[n(row.result.?)] == none or add[0] != g.input_homes.items[scan.home[n(row.result.?)]].address) {
            _ = G.mapOp(row.op, scan, null) catch unreachable;
        },
        else => _ = G.mapOp(row.op, scan, null) catch unreachable,
    };
    for (g.blocks.items) |b| if (b.term) |term| {
        _ = G.mapTerm(term, scan, null) catch unreachable;
    };
    for (g.item_bounds.items) |item| {
        _ = scan.value(item.pointer);
        if (item.backing == .descriptor) {
            const base = item.backing.descriptor.base;
            if (scan.home[n(base)] != none and scan.offset[n(base)] != 0) _ = scan.value(base);
        }
    }
    return ok;
}

/// A view home stays as the caller's storage was at the call when the body
/// writes nothing through its address or a pointer `ptr_add` derives from
/// it: each is used only as a load's pointer, the base of another derived
/// pointer, a stored value or a copy's source (read, or handed on), a
/// private call's argument (the callee's formal is read-only too: the
/// checker passes a read-only view nowhere else), a returned value, or a
/// receipt's descriptor base. Any other use, a block argument included,
/// leaves the home unstable.
fn viewUses(a: A, ix: *const Ix.Index, ok: []bool) A.Error!void {
    const g = ix.g;
    const scan: InputScan = .{ .ok = ok, .home = try a.alloc(u32, g.types.items.len), .offset = &.{} };
    @memset(scan.home, none);
    for (g.input_homes.items, ok, 0..) |home, yes, h| if (yes and home.view) {
        scan.home[n(home.address)] = @intCast(h);
    };
    // Reverse postorder defines a pointer before any use but a block argument's.
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| switch (row.op) {
            .load => {},
            .ptr_add => |add| {
                scan.home[n(row.result.?)] = scan.home[n(add[0])];
                _ = scan.value(add[1]);
            },
            .store => |st| _ = scan.value(st.pointer),
            .mem_copy => |c| _ = scan.value(c.dest),
            .call => {},
            .call_indirect => |c| _ = scan.value(c.code),
            else => _ = G.mapOp(row.op, scan, null) catch unreachable,
        };
        const term = basic.term orelse continue;
        if (term != .ret) _ = G.mapTerm(term, scan, null) catch unreachable;
    }
    for (g.item_bounds.items) |item| _ = scan.value(item.pointer);
}

/// `viewUses` with use counts: the admitted uses of a view home's address
/// and of the pointers derived from it are all their uses.
fn countedViewUses(a: A, ix: *const Ix.Index, ok: []bool) A.Error!void {
    const g = ix.g;
    const home = try a.alloc(u32, g.types.items.len);
    @memset(home, none);
    const counts = try a.alloc([2]u64, ok.len); // admitted uses, all uses
    @memset(counts, @splat(0));
    for (g.input_homes.items, ok, counts, 0..) |input, yes, *c, h| if (yes and input.view) {
        home[n(input.address)] = @intCast(h);
        c[1] = ix.uses[n(input.address)];
    };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count]) |row| switch (row.op) {
            .ptr_add => |add| if (home[n(add[0])] != none) {
                const h = home[n(add[0])];
                home[n(row.result.?)] = h;
                counts[h][0] += 1;
                counts[h][1] += ix.uses[n(row.result.?)];
            },
            .load => |l| admit(home, counts, l.pointer),
            .store => |st| admit(home, counts, st.value),
            .mem_copy => |c| admit(home, counts, c.src),
            inline .call, .call_indirect => |c| for (c.args) |arg| admit(home, counts, arg),
            else => {},
        };
        const term = basic.term orelse continue;
        if (term == .ret) if (term.ret) |v| admit(home, counts, v);
    }
    for (g.item_bounds.items) |item| if (item.backing == .descriptor) admit(home, counts, item.backing.descriptor.base);
    for (g.input_homes.items, ok, counts) |input, *yes, c| {
        if (yes.* and input.view) yes.* = c[0] == c[1];
    }
}

fn admit(home: []const u32, counts: [][2]u64, v: G.Value) void {
    if (home[n(v)] != none) counts[home[n(v)]][0] += 1;
}

/// With use counts: every use of a home's address is a load within its
/// extent, its count word's projection or a receipt's base, and every use
/// of that projection a load.
fn countedUses(a: A, ix: *const Ix.Index, ok: []bool) A.Error![]bool {
    const g = ix.g;
    const homes = g.input_homes.items;
    // Homes are inputs: the slice copy each input value addresses.
    const slice_of = try a.alloc(u32, g.shape.inputs());
    @memset(slice_of, none);
    for (homes, ok, 0..) |home, yes, h| if (yes and home.slice and n(home.address) < slice_of.len) {
        slice_of[n(home.address)] = @intCast(h);
    };
    const counts = try a.alloc([3]u32, homes.len); // admitted uses, projected loads, projection uses
    @memset(counts, @splat(0));
    for (g.insts.items) |row| switch (row.op) {
        .load => |l| {
            var pointer = l.pointer;
            var offset: u32 = 0;
            if (ix.op(pointer)) |op| {
                if (op.* != .ptr_add or ix.constant(op.ptr_add[1]) != 8) continue;
                pointer = op.ptr_add[0];
                offset = 8;
            }
            const h = sliceOf(slice_of, pointer) orelse continue;
            if (g.ty(row.result.?).bytes() > homes[h].bytes - offset) ok[h] = false;
            counts[h][@intFromBool(offset != 0)] += 1;
        },
        .ptr_add => |add| if (sliceOf(slice_of, add[0])) |h| {
            if (ix.constant(add[1]) != 8) ok[h] = false;
            counts[h][0] += 1;
            counts[h][2] += ix.uses[n(row.result.?)];
        },
        else => {},
    };
    for (g.item_bounds.items) |item| if (item.backing == .descriptor) {
        if (sliceOf(slice_of, item.backing.descriptor.base)) |h| counts[h][0] += 1;
    };
    for (homes, ok, counts) |home, *yes, c| {
        if (yes.* and home.slice) yes.* = c[0] == ix.uses[n(home.address)] and c[1] == c[2];
    }
    return ok;
}

fn sliceOf(slice_of: []const u32, v: G.Value) ?u32 {
    return if (n(v) < slice_of.len and slice_of[n(v)] != none) slice_of[n(v)] else null;
}

/// Any use but the ones `readOnlyInputs` admits exposes the home.
const InputScan = struct {
    ok: []bool,
    home: []u32,
    offset: []u8,

    pub fn value(s: InputScan, v: G.Value) G.Value {
        const h = s.home[n(v)];
        if (h != none) s.ok[h] = false;
        return v;
    }

    pub fn block(_: InputScan, b: G.Block) G.Block {
        return b;
    }
};

// Inlining leaves single-predecessor continuation parameters. Rebuilding
// will erase them; follow their one argument before comparing observations.
fn singleIncoming(ix: *const Ix.Index, value: G.Value) ?G.Value {
    const def = ix.def(value) orelse return null;
    if (def.order != 0 or def.block == .entry) return null;
    const preds = ix.preds(def.block);
    if (preds.len != 1) return null;
    const term = ix.g.basic(preds[0]).term.?;
    if (term != .jump) return null;
    return term.jump.args[n(value) - ix.g.basic(def.block).params.start];
}

fn instIndex(ix: *const Ix.Index, v: G.Value) ?u32 {
    const d = ix.def(v) orelse return null;
    if (d.order == 0) return null;
    return ix.g.basic(d.block).start + d.order - 1;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
