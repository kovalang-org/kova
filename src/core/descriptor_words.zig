//! Descriptor word identity: exact reaching stores, private input copies,
//! and a short no-clobber interval at a local snapshot.
const std = @import("std");
const G = @import("graph.zig");
const Ix = @import("index.zig");
const A = std.mem.Allocator;
const none = Ix.unset;

pub const Memory = struct {
    ix: *const Ix.Index,
    stores: []StoreSet,
    inputs: []bool,
    reaching: []u32,
    private_write: []bool,

    const StoreSet = struct { valid: bool = false, writer: [4]u32 = @splat(none) };
    const HomeWord = struct { home: u32, offset: u32 };
    pub const Origin = union(enum) { lane: G.Value, input: HomeWord };

    pub fn inspect(a: A, ix: *const Ix.Index) A.Error!Memory {
        const g = ix.g;
        const p: Memory = .{
            .ix = ix,
            .inputs = try a.alloc(bool, g.input_homes.items.len),
            .stores = try a.alloc(StoreSet, g.slots.items.len),
            .reaching = try a.alloc(u32, g.insts.items.len),
            .private_write = try a.alloc(bool, g.insts.items.len),
        };
        for (g.input_homes.items, p.inputs) |home, *read_only| {
            read_only.* = home.slice and home.bytes >= 16 and p.onlyReads(home);
        }
        for (g.slots.items, ix.slot_use, p.stores) |slot, use, *set| {
            set.* = .{ .valid = use == .closed and !slot.bounded and !slot.exposed and (slot.size == 16 or slot.size == 32) };
        }
        @memset(p.reaching, none);
        @memset(p.private_write, false);
        p.collect();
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
            for (p.ix.g.input_homes.items, p.inputs, 0..) |home, read_only, h| {
                if (!read_only) continue;
                const offset = inputOffset(p.ix, op.load.pointer, home.address) orelse continue;
                if (offset == 0 or offset == 8) return .{ .input = .{ .home = @intCast(h), .offset = offset } };
            }
            value = p.localStore(value, i, op.load.pointer) orelse break;
        }
        return .{ .lane = value };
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

    fn onlyReads(p: Memory, home: G.InputHome) bool {
        const ix = p.ix;
        var direct: u64 = 0;
        var projected: u64 = 0;
        var uses_projected: u64 = 0;
        for (ix.g.insts.items) |row| switch (row.op) {
            .load => |l| if (inputOffset(ix, l.pointer, home.address)) |offset| {
                if (ix.g.ty(row.result.?).bytes() > home.bytes - offset) return false;
                if (offset == 0) direct += 1 else projected += 1;
            },
            .ptr_add => |add| if (add[0] == home.address) {
                if (ix.constant(add[1]) != 8) return false;
                uses_projected += ix.uses[n(row.result.?)];
                direct += 1;
            },
            else => {},
        };
        for (ix.g.item_bounds.items) |item| {
            if (item.backing == .descriptor and item.backing.descriptor.base == home.address) direct += 1;
        }
        return direct == ix.uses[n(home.address)] and projected == uses_projected;
    }
};

fn inputOffset(ix: *const Ix.Index, ptr: G.Value, base: G.Value) ?u32 {
    if (ptr == base) return 0;
    const op = ix.op(ptr) orelse return null;
    return if (op.* == .ptr_add and op.ptr_add[0] == base and ix.constant(op.ptr_add[1]) == 8) 8 else null;
}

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
