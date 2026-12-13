//! Splice a batch selected against the frozen caller. Visit loop blocks first,
//! then non-loop blocks, in block order. A claimed call's suffix goes to the
//! back of its queue. A copied call is reconsidered only if substituting
//! an actual for a formal revealed code at this site.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const R = @import("rebuild.zig");
const Verify = @import("../verify.zig");
const V = @import("variant.zig");
const Values = @import("../values.zig");
const A = std.mem.Allocator;

pub const Target = G.Code;
pub const Operators = std.AutoHashMapUnmanaged(G.Entry, *const V.Variant);

pub const Counts = struct {
    calls: usize = 0,
    spliced: usize = 0,
    placement: usize = 0,
    growth: usize = 0,
    blocks_added: usize = 0,
    insts_added: usize = 0,
    slot_bytes: usize = 0,
};

const Call = struct {
    target: Target,
    args: []const G.Value,
    site: ?G.Site,
    shape: ?G.Shape = null,

    fn at(op: G.Op, ix: *const Ix.Index) ?Call {
        return switch (op) {
            .call => |c| .{ .target = .{ .entry = c.callee }, .args = c.args, .site = c.site },
            .call_indirect => |c| if (!c.shape.foreign) .{
                .target = G.Code.of((ix.op(c.code) orelse return null).*) orelse return null,
                .args = c.args,
                .site = c.site,
                .shape = c.shape,
            } else null,
            else => null,
        };
    }
};

const Cut = struct {
    block: G.Block,
    inst: u32,
    variant: *const V.Variant,
    call: Call,
    entry: G.Block = undefined,
    suffix: G.Block = undefined,
    hot: bool = false,
    late: ?*LateEdits = null,

    fn less(ix: *const Ix.Index, a: Cut, b: Cut) bool {
        if (a.block != b.block) return ix.rank[n(a.block)] < ix.rank[n(b.block)];
        return a.inst < b.inst;
    }
};

const Redirect = struct { inst: u32, callee: G.Entry };
const LateEdits = struct { children: []Cut, redirects: []const Redirect };

const Budget = struct {
    insts: usize = 4096,
    blocks: usize = 512,
    slots: usize = 4096,

    fn claim(b: *Budget, v: *const V.Variant, site: ?G.Site, counts: *Counts) bool {
        const blocks = v.g.blocks.items.len + 1; // the suffix too
        const insts = v.g.insts.items.len + v.activation_homes.len + v.end_homes.len +
            @intFromBool(v.site_block != null and explicit(site));
        if (blocks > b.blocks or insts > b.insts or v.slot_bytes > b.slots) return false;
        b.blocks -= blocks;
        b.insts -= insts;
        b.slots -= v.slot_bytes;
        counts.blocks_added += blocks;
        counts.insts_added += insts;
        counts.slot_bytes += v.slot_bytes;
        return true;
    }
};

/// Development uses only direct calls to prebuilt small operator leaves.
pub fn hasOperatorCandidate(g: *const G.Graph, variants: *const Operators) bool {
    if (variants.count() == 0 or g.trace == .none or g.shape.foreign or g.sanitize != .none) return false;
    // A later call (including a cleanup or iterator continuation) can panic
    // under a new frame without giving this frame a new line. Conservatively
    // keep the calls in such bodies rather than write trace sites on hot edges.
    var found = false;
    for (g.insts.items) |inst| {
        if (observesPriorSite(inst.op)) return false;
        if (!found and inst.op == .call) found = variants.contains(inst.op.call.callee);
    }
    return found;
}

/// Reuse the splice but skip loop placement and callback specialisation.
pub fn operators(a: A, strings: A, ix: *const Ix.Index, variants: *const Operators, counts: *Counts) !?G.Graph {
    const g = ix.g;
    var budget: Budget = .{};
    var cuts: std.ArrayList(Cut) = .empty;
    const inputs: Inputs = .{ .ix = ix };
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            if (inst.op != .call) continue;
            const v = variants.get(inst.op.call.callee) orelse continue;
            const call = Call.at(inst.op, ix).?;
            counts.calls += 1;
            if (!fitsArguments(v, call.args, &inputs)) continue;
            if (!budget.claim(v, call.site, counts)) {
                counts.growth += 1;
                continue;
            }
            try cuts.append(a, .{ .block = b, .inst = @intCast(pos), .variant = v, .call = call });
            counts.spliced += 1;
        }
    }
    if (cuts.items.len == 0) return null;
    return try emit(a, strings, ix, cuts.items);
}

fn observesPriorSite(op: G.Op) bool {
    return switch (op) {
        inline .call, .call_indirect, .foreign_call => |c| if (c.site) |site| !site.recordsFrame() else true,
        // Runtime entries that can call back into compiled code. A leaf
        // runtime panic uses its own site for the current trace frame.
        .runtime_call => |c| switch (c.callee) {
            .blocking_call, .task_enqueue, .group_wait, .group_publish, .group_close => true,
            else => false,
        },
        else => false,
    };
}

/// With `recursive`, a body that calls itself directly also splices a large
/// callee at a call that passes a snapshot's address: its recursion is its
/// hot loop, and path leaves can then read the lanes the callee reads.
pub fn run(a: A, strings: A, g: *const G.Graph, ix: *const Ix.Index, resolver: anytype, recursive: bool, counts: *Counts) !?G.Graph {
    if (g.trace != .none or g.shape.foreign or g.sanitize != .none) return null;
    for (g.insts.items) |inst| {
        if (Call.at(inst.op, ix) != null) break;
    } else return null;
    const original: Inputs = .{ .ix = ix };
    const loops = try loopBlocks(a, ix);
    const wrapper = V.small(g);
    var self: Recursion = .{ .on = recursive };
    var budget: Budget = .{};
    var cuts: std.ArrayList(Cut) = .empty;
    const Start = struct { block: G.Block, inst: u32 };
    var rest: std.ArrayList(Start) = .empty;
    for ([_]bool{ true, false }) |in_loop| {
        if (in_loop and loops.len == 0) continue;
        rest.clearRetainingCapacity();
        var next: usize = 0;
        var waiting: usize = 0;
        while (true) {
            const start: Start = if (next < g.blocks.items.len) start: {
                const b: G.Block = @fromBackingInt(@intCast(next));
                next += 1;
                if (!ix.reachable(b) or (loops.len != 0 and loops[n(b)]) != in_loop) continue;
                break :start .{ .block = b, .inst = g.basic(b).start };
            } else if (waiting < rest.items.len) start: {
                waiting += 1;
                break :start rest.items[waiting - 1];
            } else break;
            const b = start.block;
            const basic = g.basic(b);
            const end = basic.start + basic.count;
            for (g.insts.items[start.inst..end], start.inst..) |inst, at| {
                const call = Call.at(inst.op, ix) orelse continue;
                const large = in_loop or (wrapper and b == .entry) or try self.admits(a, ix, resolver, call);
                const v = (try admit(call, large, &original, resolver, &budget, counts)) orelse continue;
                try cuts.append(a, .{ .block = b, .inst = @intCast(at), .variant = v, .call = call, .hot = in_loop });
                counts.spliced += 1;
                if (at + 1 < end) try rest.append(a, .{ .block = b, .inst = @intCast(at + 1) });
                break;
            }
        }
    }
    if (cuts.items.len == 0) return null;
    std.mem.sortUnstable(Cut, cuts.items, ix, Cut.less);
    if (comptime @hasDecl(@TypeOf(resolver.*), "specialising")) {
        if (resolver.specialising()) for (cuts.items) |*cut| try reconsider(a, cut, &original, resolver, &budget, counts, 0);
    }
    return try emit(a, strings, ix, cuts.items);
}

const Recursion = struct {
    on: bool,
    /// Snapshot slots, once the body is known to call itself.
    snapshots: ?[]const G.Slot = null,

    fn admits(r: *Recursion, a: A, ix: *const Ix.Index, resolver: anytype, call: Call) !bool {
        if (!r.on) return false;
        if (r.snapshots == null) {
            r.on = false;
            if (!@hasField(@TypeOf(resolver.*), "target") or resolver.target != .entry) return false;
            var slots: std.ArrayList(G.Slot) = .empty;
            for (ix.g.insts.items) |inst| switch (inst.op) {
                .call => |c| r.on = r.on or c.callee == resolver.target.entry,
                .mem_copy => |c| if (c.snapshot) {
                    const dest = ix.op(c.dest) orelse continue;
                    if (dest.* == .slot_addr) try slots.append(a, dest.slot_addr);
                },
                else => {},
            };
            if (!r.on) return false;
            r.snapshots = slots.items;
        }
        for (call.args) |arg| {
            const op = ix.op(arg) orelse continue;
            if (op.* == .slot_addr and std.mem.indexOfScalar(G.Slot, r.snapshots.?, op.slot_addr) != null) return true;
        }
        return false;
    }
};

fn admit(call: Call, large: bool, inputs: *const Inputs, resolver: anytype, budget: *Budget, counts: *Counts) !?*const V.Variant {
    counts.calls += 1;
    const callee = (try resolver.resolve(call.target)) orelse return null;
    // A variant on the splice path must not be grafted into itself.
    var parent: ?*const Inputs = inputs;
    while (parent) |p| : (parent = p.outer) if (p.variant == callee) return null;
    if (!large and !callee.small) {
        counts.placement += 1;
        return null;
    }
    if (call.shape) |shape| if (!sameShape(shape, callee.g.shape)) return null;
    if (!fitsArguments(callee, call.args, inputs)) return null;
    if (!budget.claim(callee, call.site, counts)) {
        counts.growth += 1;
        return null;
    }
    return callee;
}

fn sameShape(a: G.Shape, b: G.Shape) bool {
    if (a.params.len != b.params.len or a.foreign or b.foreign or !std.meta.eql(a.result, b.result)) return false;
    for (a.params, b.params) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// A value in a copied graph still names its original definition, except
/// for a formal replaced by an actual in the enclosing graph.
const Inputs = struct {
    ix: *const Ix.Index,
    variant: ?*const V.Variant = null,
    outer: ?*const Inputs = null,
    args: []const G.Value = &.{},

    fn origin(s: *const Inputs, v: G.Value) struct { ix: *const Ix.Index, value: G.Value } {
        var input = s;
        var value = v;
        while (n(value) < input.args.len) {
            value = input.args[n(value)];
            input = input.outer.?;
        }
        return .{ .ix = input.ix, .value = value };
    }

    fn code(s: *const Inputs, v: G.Value) ?G.Code {
        const src = s.origin(v);
        return G.Code.of((src.ix.op(src.value) orelse return null).*);
    }
};

fn fitsArguments(v: *const V.Variant, args: []const G.Value, inputs: *const Inputs) bool {
    // A receipt on an incoming array is checked by its guard and operands.
    // Spliced onto a caller's slot, it must also match that slot's stored
    // layout: the slot may hold a record, a wider array or no record at all.
    for (v.arrays) |check| {
        const src = inputs.origin(args[check.formal]);
        const op = (src.ix.op(src.value) orelse continue).*;
        if (op == .slot_addr and !Verify.slotHoldsArray(src.ix.g, op.slot_addr, check.count, check.stride)) return false;
    }
    return true;
}

/// Plan newly enabled edits inside the splice, not a second walk of the
/// expanded caller. All cuts draw from the caller's existing growth budget.
fn reconsider(a: A, cut: *Cut, outer: *const Inputs, resolver: anytype, budget: *Budget, counts: *Counts, depth: usize) anyerror!void {
    if (depth == 32) return;
    for (cut.call.args) |arg| {
        if (outer.code(arg) != null) break;
    } else return;
    const v = cut.variant;
    const g = &v.g;
    var fault: Ix.Fault = .{};
    const ix = try Ix.build(a, g, &fault);
    const inputs: Inputs = .{ .ix = &ix, .variant = v, .outer = outer, .args = cut.call.args };
    const loops = if (cut.hot) &.{} else try loopBlocks(a, &ix);
    const wrapper = V.small(g);
    var children: std.ArrayList(Cut) = .empty;
    var redirects: std.ArrayList(Redirect) = .empty;
    for (ix.rpo) |b| {
        const basic = g.basic(b);
        const hot = cut.hot or (loops.len != 0 and loops[n(b)]);
        for (g.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            const call: Call = switch (inst.op) {
                .call_indirect => |c| call: {
                    if (c.shape.foreign or n(c.code) >= inputs.args.len) continue;
                    const code = inputs.code(c.code) orelse continue;
                    break :call .{ .target = code, .args = c.args, .site = composed(cut.call.site, c.site), .shape = c.shape };
                },
                .call => |c| call: {
                    for (resolver.codeParams(c.callee)) |lane| {
                        const arg = c.args[n(lane)];
                        if (n(arg) >= inputs.args.len) continue;
                        const code = inputs.code(arg) orelse continue;
                        const id = (try resolver.specialise(.{ .callee = c.callee, .lane = lane, .code = code })) orelse continue;
                        try redirects.append(a, .{ .inst = @intCast(pos), .callee = id });
                        break :call .{ .target = .{ .entry = id }, .args = c.args, .site = composed(cut.call.site, c.site) };
                    }
                    continue;
                },
                else => continue,
            };
            const callee = (try admit(call, hot or (wrapper and b == .entry), &inputs, resolver, budget, counts)) orelse continue;
            try children.append(a, .{ .block = b, .inst = @intCast(pos), .variant = callee, .call = call, .hot = hot });
            counts.spliced += 1;
        }
    }
    if (children.items.len == 0 and redirects.items.len == 0) return;
    const late = try a.create(LateEdits);
    late.* = .{ .children = children.items, .redirects = redirects.items };
    cut.late = late;
    for (late.children) |*child| try reconsider(a, child, &inputs, resolver, budget, counts, depth + 1);
}

fn loopBlocks(a: A, ix: *const Ix.Index) A.Error![]const bool {
    const g = ix.g;
    var loops: []bool = &.{};
    var seen: []G.Block = &.{};
    var work: std.ArrayList(G.Block) = .empty;
    var left = 8 * (ix.rpo.len + ix.pred_list.len);
    for (ix.rpo) |tail| {
        var buf: [2]G.Block = undefined;
        for (Ix.successors(g.basic(tail).term.?, &buf)) |head| {
            if (!ix.dominates(head, tail)) continue;
            if (loops.len == 0) {
                loops = try a.alloc(bool, g.blocks.items.len);
                @memset(loops, false);
                seen = try a.alloc(G.Block, g.blocks.items.len);
                @memset(seen, .entry); // the entry can't have a back edge
            }
            seen[n(head)] = head;
            loops[n(head)] = true;
            if (seen[n(tail)] == head) continue;
            seen[n(tail)] = head;
            try work.append(a, tail);
            while (work.pop()) |b| {
                loops[n(b)] = true;
                const preds = ix.preds(b);
                if (preds.len + 1 > left) return &.{}; // trade hot placement for bounded work
                left -= preds.len + 1;
                for (preds) |p| {
                    if (seen[n(p)] == head or !ix.dominates(head, p)) continue;
                    seen[n(p)] = head;
                    try work.append(a, p);
                }
            }
        }
    }
    return loops;
}

fn emit(a: A, strings: A, ix: *const Ix.Index, cuts: []Cut) A.Error!G.Graph {
    const old = ix.g;
    var w = try R.Writer.init(a, old, ix.rpo.len, null);
    const heads = w.m.blocks;
    const tails = try a.alloc(G.Block, heads.len);
    var pending: []Cut = cuts;
    for (ix.rpo) |b| {
        try w.addBlock(b, &.{});
        var tail = heads[n(b)];
        while (pending.len != 0 and pending[0].block == b) : (pending = pending[1..]) {
            const cut = &pending[0];
            const result = old.insts.items[cut.inst].result;
            try layoutCut(&w.g, cut, if (result) |r| old.ty(r) else null);
            tail = cut.suffix;
        }
        tails[n(b)] = tail;
    }
    pending = cuts;
    for (ix.rpo) |b| {
        if (b != .entry) w.g.begin(heads[n(b)]);
        const basic = old.basic(b);
        var i = basic.start;
        while (pending.len != 0 and pending[0].block == b) : (pending = pending[1..]) {
            const cut = pending[0];
            w.m.blocks = tails; // checked_at names the block still ending in the check
            for (old.insts.items[i..cut.inst]) |*inst| try w.write(inst.result, &inst.op);
            try splice(&w.g, &w.m, strings, cut);
            if (old.insts.items[cut.inst].result) |r| w.bind(r, w.g.param(cut.suffix, 0));
            i = cut.inst + 1;
        }
        w.m.blocks = tails;
        for (old.insts.items[i .. basic.start + basic.count]) |*inst| try w.write(inst.result, &inst.op);
        w.m.blocks = heads; // incoming edges go to the original block's head
        try w.end(basic.term.?, .{ &.{}, &.{} });
    }
    w.m.blocks = tails;
    return w.finish();
}

fn layoutCut(g: *G.Graph, cut: *Cut, result: ?G.Ty) A.Error!void {
    const callee = &cut.variant.g;
    cut.entry = @fromBackingInt(@intCast(g.blocks.items.len));
    for (cut.variant.order) |cb| {
        const p = callee.basic(cb).params;
        _ = try g.blockWith(callee.types.items[p.start..][0..p.len]);
    }
    cut.suffix = if (result) |ty| try g.blockWith(&.{ty}) else try g.block();
}

fn splice(g: *G.Graph, parent: *R.Map, strings: A, cut: Cut) A.Error!void {
    const v = cut.variant;
    const callee = &v.g;
    const site = cut.call.site;
    const m = try R.Map.init(g.a, callee);
    var map = m;
    for (cut.call.args, 0..) |arg, i| map.values[i] = parent.value(arg);
    // The call's site text is made at the head of the block dominating its
    // uses, so a callee that passes it only on a rare path (a runtime call
    // that grows) doesn't make it on the common one.
    var site_text: ?[]const u8 = null;
    if (v.site_block != null) if (explicit(site)) {
        const loc = site.?;
        // Later rebuilds borrow text from body scratch, not this pass's arena.
        site_text = if (loc.line == 0) loc.file else try std.fmt.allocPrint(strings, "{s}:{d}:{d}", .{ loc.file, loc.line, loc.col });
    } else {
        map.values[callee.shape.params.len] = @fromBackingInt(@intCast(g.shape.params.len));
    };
    for (v.order, 0..) |b, i| {
        const into: G.Block = @fromBackingInt(n(cut.entry) + @as(u32, @intCast(i)));
        map.blocks[n(b)] = into;
        const p = callee.basic(b).params;
        for (0..p.len) |k| map.values[p.start + k] = g.param(into, k);
    }
    const heads = map.blocks;
    var children: []Cut = if (cut.late) |late| late.children else &.{};
    var redirects = if (cut.late) |late| late.redirects else &.{};
    const tails = if (children.len == 0) heads else try g.a.dupe(G.Block, heads);
    for (children) |*child| {
        const result = callee.insts.items[child.inst].result;
        try layoutCut(g, child, if (result) |r| callee.ty(r) else null);
        tails[n(child.block)] = child.suffix;
    }
    const slots: u32 = @intCast(g.slots.items.len);
    try g.slots.appendSlice(g.a, callee.slots.items);
    // The original call bounded these private addresses by its activation.
    for (v.activation_homes) |s| {
        const id: G.Slot = @fromBackingInt(slots + n(s));
        g.slots.items[n(id)].bounded = true;
        try g.effect(.{ .lifetime = .{ .slot = id, .live = true } });
    }
    g.end(.{ .jump = .{ .to = cut.entry } });
    for (v.order) |b| {
        g.begin(heads[n(b)]);
        if (site_text) |text| if (b == v.site_block.?) {
            map.values[callee.shape.params.len] = try g.emit(.ptr, .{ .data_addr = text });
        };
        const basic = callee.basic(b);
        map.blocks = tails;
        for (callee.insts.items[basic.start..][0..basic.count], basic.start..) |inst, pos| {
            var op = inst.op;
            if (redirects.len != 0 and redirects[0].inst == pos) {
                op.call.callee = redirects[0].callee;
                redirects = redirects[1..];
            }
            if (children.len != 0 and children[0].inst == pos) {
                const child = children[0];
                children = children[1..];
                try splice(g, &map, strings, child);
                if (inst.result) |r| map.values[n(r)] = g.param(child.suffix, 0);
                continue;
            }
            op = try G.mapOp(op, &map, g.a);
            switch (op) {
                .ptr_add => |*add| if (v.early_items.len != 0) if (earlyItems(v, inst.result.?)) |desc| {
                    add[0] = try g.emit(.ptr, .{ .load = .{ .pointer = try Values.itemAddress(g, map.value(desc.base), desc.items) } });
                },
                .slot_addr => |*s| s.* = @fromBackingInt(n(s.*) + slots),
                .lifetime => |*l| l.slot = @fromBackingInt(n(l.slot) + slots),
                inline .call, .call_indirect, .foreign_call => |*c| if (!explicit(c.site) and explicit(site)) {
                    c.site = site;
                },
                else => {},
            }
            if (inst.result) |r| map.values[n(r)] = try g.emit(callee.ty(r), op) else try g.effect(op);
        }
        map.blocks = heads;
        var term = try G.mapTerm(basic.term.?, &map, g.a);
        switch (term) {
            .ret => |r| {
                if (r) |value| try g.jumpWith(cut.suffix, &.{value}) else g.end(.{ .jump = .{ .to = cut.suffix } });
            },
            else => {
                if (term == .panic) {
                    if (term.panic.site.inherited and explicit(site)) term.panic.site = site.?;
                    if (callee.trace == .linked) {
                        const frame = try strings.create(G.Panic.InlineMessage);
                        frame.* = .{
                            .message = term.panic.reason.message,
                            .name = callee.trace.linked.?,
                            .caller = site.?, // Development admission requires a recorded call site.
                        };
                        term.panic.reason = .{ .inline_message = frame };
                    }
                }
                g.end(term);
            },
        }
    }
    map.blocks = tails;
    for (callee.item_bounds.items) |item| try g.item_bounds.append(g.a, G.mapItem(item, &map));
    g.begin(cut.suffix);
    // After every normal return, even if a path skipped an explicit end.
    for (v.end_homes) |s| {
        try g.effect(.{ .lifetime = .{ .slot = @fromBackingInt(slots + n(s)), .live = false } });
    }
}

/// A receipt on the callee's read-only input may read its items word
/// before its check succeeds, as before a loop. The argument
/// home that input maps to is no input of the caller, so the splice reads
/// the word again at the item address, on the check's success, as lowering
/// does: nothing between the callee's reads writes its input.
fn earlyItems(v: *const V.Variant, pointer: G.Value) ?@FieldType(@FieldType(G.ItemBounds, "backing"), "descriptor") {
    if (std.mem.indexOfScalar(G.Value, v.early_items, pointer) == null) return null;
    for (v.g.item_bounds.items) |item| {
        if (item.pointer == pointer) return item.backing.descriptor;
    }
    unreachable;
}

fn composed(parent: ?G.Site, site: ?G.Site) ?G.Site {
    return if (explicit(site) or !explicit(parent)) site else parent;
}

fn explicit(site: ?G.Site) bool {
    return if (site) |s| s.passed() else false;
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}
