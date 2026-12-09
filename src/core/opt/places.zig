//! Find checked items that can use a taken-edge proof on their input graph.
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Bounds = @import("../bounds.zig");
const Verify = @import("../verify.zig");
const A = @import("std").mem.Allocator;

pub const Plan = struct {
    memory: ?*const Verify.Memory = null,
    dropped: []bool = &.{}, // guard blocks
    edges: []G.Block = &.{}, // only initialized for dropped guards
    addresses: []?Address = &.{},

    pub const Address = struct { base: Verify.Memory.Origin, index: G.Value, stride: u32, receipt: *const G.ItemBounds };

    pub fn init(a: A, ix: *const Ix.Index, enabled: bool) A.Error!Plan {
        const g = ix.g;
        if (!enabled or g.item_bounds.items.len == 0 or g.insts.items.len > 4096) return .{};
        var p: Plan = .{};
        for (g.item_bounds.items) |*item| {
            const pair = g.basic(item.guard).term.?.check.pred.index;
            const facts = Bounds.Facts.at(ix, item.guard);
            if (p.memory == null) {
                const screen: Verify.Memory.Screen = .{ .ix = ix };
                _ = facts.indexEdge(pair, screen) orelse continue;
                const memory = try a.create(Verify.Memory);
                memory.* = try Verify.Memory.inspect(a, ix);
                p.memory = memory;
            }
            const memory = p.memory.?;
            const side = facts.indexEdge(pair, memory.*) orelse continue;
            if (p.dropped.len == 0) {
                p.dropped = try a.alloc(bool, g.blocks.items.len);
                p.edges = try a.alloc(G.Block, g.blocks.items.len);
                p.addresses = try a.alloc(?Address, g.types.items.len);
                @memset(p.dropped, false);
                @memset(p.addresses, null);
            }
            const elem = ix.op(item.pointer).?.ptr_add;
            p.dropped[n(item.guard)] = true;
            p.edges[n(item.guard)] = side;
            p.addresses[n(item.pointer)] = .{ .base = memory.origin(elem[0]), .index = pair[0], .stride = item.stride, .receipt = item };
        }
        return if (p.dropped.len == 0) .{} else p;
    }

    pub fn edge(p: Plan, b: G.Block) ?G.Block {
        return if (p.dropped.len != 0 and p.dropped[n(b)]) p.edges[n(b)] else null;
    }
};

fn n(id: anytype) u32 {
    return @backingInt(id);
}
