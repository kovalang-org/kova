//! Form scalar selects from small private arms. A triangle's empty edge is
//! still a jump block in core: branches cannot pass arguments.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Rebuild = @import("rebuild.zig");
const A = std.mem.Allocator;

const max_arm_ops = 8; // combined, including inner selects
const Choice = struct { to: ?G.Block, ty: G.Ty, cost: u32 };
const Edit = struct {
    // An absorbed inner arm can still have a choice to emit inline.
    absorbed: bool = false,
    action: union(enum) {
        keep,
        choice: Choice,
        jump: G.Block,
        gate: Gate,
    } = .keep,
};
const Gate = struct {
    cond: G.Value,
    on_true: bool,
    step: u1,
    masked: G.Value = undefined, // output lane, bound at the check
};

/// Screen for a leaf diamond or reduction before building an index
/// discarded by the previous pass's rebuild.
pub fn hasCandidate(g: *const G.Graph, reductions: bool) bool {
    for (g.blocks.items, 0..) |b, id| {
        const term = b.term orelse continue;
        if (term != .branch) continue;
        const br = term.branch;
        if (br.yes == br.no or n(br.yes) == id or n(br.no) == id) continue;
        if (reductions and reductionEdges(g, br) != null) return true;
        const yes = leaf(g, br.yes) orelse continue;
        const no = leaf(g, br.no) orelse continue;
        if (matches(yes, no, br) and speculable(g, br.yes) and speculable(g, br.no)) return true;
    }
    return false;
}

fn matches(yes: Choice, no: Choice, br: @FieldType(G.Term, "branch")) bool {
    return yes.to == no.to and yes.to != br.yes and yes.to != br.no and std.meta.eql(yes.ty, no.ty) and yes.cost + no.cost <= max_arm_ops;
}

/// Work bottom-up so a converted inner diamond can be part of a small
/// outer arm. Count its hoisted operations against the outer budget too.
pub fn run(a: A, ix: *const Ix.Index, reductions: bool, branch_bools: bool, selects: *u32) A.Error!?G.Graph {
    const g = ix.g;
    var edits: []Edit = &.{};
    var it = std.mem.reverseIterator(ix.rpo);
    while (it.next()) |head| {
        const term = g.basic(head).term.?;
        if (term != .branch) continue;
        const br = term.branch;
        if (br.yes == br.no) continue;
        if (reductions) if (reductionEdges(g, br)) |edges| {
            var chain: [max_arm_ops]Update = undefined;
            if (reduction(ix, head, edges, &chain)) |updates| {
                try ensureEdits(a, g, &edits);
                edits[n(head)].action = .{ .jump = edges.taken };
                edits[n(edges.skipped)].absorbed = true;
                for (updates) |u| edits[n(u.guard)].action = .{ .gate = .{
                    .cond = br.cond,
                    .on_true = edges.taken == br.yes,
                    .step = u.step,
                } };
                selects.* += 1;
                continue;
            }
        };
        const yes = arm(ix, edits, head, br.yes) orelse continue;
        const no = arm(ix, edits, head, br.no) orelse continue;
        if (!matches(yes, no, br) or masksPayload(ix, br, yes.ty)) continue;
        if (branch_bools and yes.ty == .bool_ and keepBoolBranch(ix, br, yes.to)) continue;
        const cost = yes.cost + no.cost;
        try ensureEdits(a, g, &edits);
        edits[n(head)].action = .{ .choice = .{ .to = yes.to, .ty = yes.ty, .cost = cost + 1 } };
        edits[n(br.yes)].absorbed = true;
        edits[n(br.no)].absorbed = true;
        selects.* += 1;
    }
    if (edits.len == 0) return null;

    // Shortcutting private arms leaves the input RPO valid, minus those arms.
    var w = try Rebuild.Writer.init(a, g, ix.rpo.len, null);
    for (ix.rpo) |b| if (!edits[n(b)].absorbed) try w.addBlock(b, &.{});
    for (ix.rpo) |b| {
        const edit = &edits[n(b)];
        if (edit.absorbed) continue;
        if (b != .entry) w.g.begin(w.m.block(b));
        try writeInsts(&w, edits, b);
        switch (edit.action) {
            .keep => try w.end(g.basic(b).term.?, .{ &.{}, &.{} }),
            .choice => |choice| {
                const v = try writeSelect(&w, edits, b, choice.ty);
                if (choice.to) |to| try w.g.jumpWith(w.m.block(to), &.{v}) else w.g.end(.{ .ret = v });
            },
            .jump => |to| w.g.end(.{ .jump = .{ .to = w.m.block(to) } }),
            .gate => |*gate| try writeGate(&w, ix, b, gate),
        }
    }
    return try w.finish();
}

fn ensureEdits(a: A, g: *const G.Graph, edits: *[]Edit) A.Error!void {
    if (edits.len != 0) return;
    edits.* = try a.alloc(Edit, g.blocks.items.len);
    @memset(edits.*, .{});
}

fn arm(ix: *const Ix.Index, edits: []const Edit, head: G.Block, b: G.Block) ?Choice {
    if (!private(ix, b, head)) return null;
    const g = ix.g;
    const basic = g.basic(b);
    // With one branch predecessor and no parameters, every operand either
    // dominates the header or is defined earlier in this arm.
    if (basic.count > max_arm_ops) return null;
    const inner = if (edits.len != 0 and edits[n(b)].action == .choice) edits[n(b)].action.choice else null;
    var choice = inner orelse leaf(g, b) orelse return null;
    if (!speculable(g, b)) return null;
    if (inner != null) choice.cost += basic.count;
    return choice;
}

fn leaf(g: *const G.Graph, b: G.Block) ?Choice {
    const basic = g.basic(b);
    if (basic.count > max_arm_ops) return null;
    const term = basic.term.?;
    const value = armValue(term) orelse return null;
    const ty = g.ty(value);
    if (ty == .ptr) return null;
    return .{ .to = if (term == .jump) term.jump.to else null, .ty = ty, .cost = basic.count };
}

/// A branch-only join needs no materialized value. Also keep a short-circuit
/// arm in a boolean helper: when the helper is inlined, its result can become
/// a caller's branch condition. Two computed choices (as in a comparator)
/// still form a select for a value or return.
fn keepBoolBranch(ix: *const Ix.Index, br: @FieldType(G.Term, "branch"), join: ?G.Block) bool {
    if (join) |to| {
        const basic = ix.g.basic(to);
        const term = basic.term.?;
        if (basic.count == 0 and term == .branch and term.branch.cond == ix.g.param(to, 0)) return true;
    }
    for ([_]G.Block{ br.yes, br.no }) |arm_block| {
        const v = armValue(ix.g.basic(arm_block).term.?) orelse continue;
        if (v == br.cond or ix.constant(v) != null) return true;
    }
    return false;
}

/// Keep branches for an already-computed integer payload versus zero (the
/// usual shape of a tag test or optional default). A predicted branch lets
/// consumers start without waiting for both the condition and payload.
fn masksPayload(ix: *const Ix.Index, br: @FieldType(G.Term, "branch"), ty: G.Ty) bool {
    if (ty != .int) return false;
    const yes = armValue(ix.g.basic(br.yes).term.?) orelse return false;
    const no = armValue(ix.g.basic(br.no).term.?) orelse return false;
    return (ix.constant(yes) == 0 and ix.constant(no) == null and ix.def(no).?.block != br.no) or
        (ix.constant(no) == 0 and ix.constant(yes) == null and ix.def(yes).?.block != br.yes);
}

fn speculable(g: *const G.Graph, b: G.Block) bool {
    for (insts(g, b)) |i| {
        // Pure at the original point is not enough: checked arithmetic and
        // conversions stay put even when their checks are outside the arm.
        // Moving float bits is fine, but FP computations can raise exceptions
        // (for example, an unordered compare on a signaling NaN).
        switch (i.op) {
            .iconst, .fconst, .convert, .bitcast => {},
            .compare => |x| if (g.ty(x.operands[0]).isFloat()) return false,
            .arithmetic => |x| if (g.ty(i.result.?).isFloat() or x.op == .div or x.op == .rem or x.checked_at != null or x.overflow_at != null) return false,
            .numeric_convert => |x| if (x.checked_at != null or g.ty(x.value).isFloat() or g.ty(i.result.?).isFloat()) return false,
            .select => if (g.ty(i.result.?) == .ptr) return false,
            else => return false,
        }
    }
    return true;
}

fn armValue(term: G.Term) ?G.Value {
    return switch (term) {
        .ret => |v| v,
        .jump => |j| if (j.args.len == 1) j.args[0] else null,
        else => null,
    };
}

fn writeInsts(w: *Rebuild.Writer, edits: []const Edit, b: G.Block) A.Error!void {
    for (insts(w.old, b)) |*i| {
        if (i.op == .arithmetic) {
            const x = i.op.arithmetic;
            if (x.checked_at) |at| if (edits[n(at)].action == .gate) {
                const gate = edits[n(at)].action.gate;
                const result = try w.g.emit(w.old.ty(i.result.?), .{ .arithmetic = .{
                    .op = .add,
                    .operands = maskedPair(w, x.operands, gate),
                    .checked_at = w.m.block(at),
                } });
                w.bind(i.result.?, result);
                continue;
            };
        }
        try w.write(i.result, &i.op);
    }
}

fn writeArm(w: *Rebuild.Writer, edits: []const Edit, b: G.Block) A.Error!G.Value {
    try writeInsts(w, edits, b);
    if (edits[n(b)].action == .choice) return writeSelect(w, edits, b, edits[n(b)].action.choice.ty);
    return w.m.value(armValue(w.old.basic(b).term.?).?);
}

fn writeSelect(w: *Rebuild.Writer, edits: []const Edit, b: G.Block, ty: G.Ty) A.Error!G.Value {
    const br = w.old.basic(b).term.?.branch;
    const yes = try writeArm(w, edits, br.yes);
    const no = try writeArm(w, edits, br.no);
    return w.g.emit(ty, .{ .select = .{ .cond = w.m.value(br.cond), .yes = yes, .no = no } });
}

const Update = struct { guard: G.Block, result: G.Value, step: u1 };
const ReductionEdges = struct { taken: G.Block, skipped: G.Block };

fn reductionEdges(g: *const G.Graph, br: @FieldType(G.Term, "branch")) ?ReductionEdges {
    for ([_]G.Block{ br.yes, br.no }, [_]G.Block{ br.no, br.yes }) |taken, skipped| {
        const bypass = g.basic(skipped);
        if (bypass.count == 0 and bypass.term.? == .jump and bypass.term.?.jump.args.len != 0 and
            addCheck(g.basic(taken).term.?) != null) return .{ .taken = taken, .skipped = skipped };
    }
    return null;
}

fn addCheck(term: G.Term) ?@FieldType(G.Term, "check") {
    if (term != .check or !term.check.fatal or term.check.pred != .fits or term.check.pred.fits.op != .add) return null;
    return term.check;
}

fn private(ix: *const Ix.Index, b: G.Block, from: G.Block) bool {
    const preds = ix.preds(b);
    return b != from and preds.len == 1 and preds[0] == from;
}

fn insts(g: *const G.Graph, b: G.Block) []const G.Inst {
    const basic = g.basic(b);
    return g.insts.items[basic.start..][0..basic.count];
}

/// The taken path only updates independent loop-carried values. Masking an
/// addend preserves each check: on the bypass the add is x + 0, otherwise it
/// has the original operands and fails at the original site in the same order.
fn reduction(ix: *const Ix.Index, head: G.Block, edges: ReductionEdges, chain: *[max_arm_ops]Update) ?[]const Update {
    const g = ix.g;
    if (!private(ix, edges.skipped, head)) return null;
    const bypass = g.basic(edges.skipped).term.?.jump;
    var b = edges.taken;
    var prev = head;
    var added: usize = 0;
    var budget: u32 = max_arm_ops;
    while (private(ix, b, prev)) {
        const rows = insts(g, b);
        if (rows.len > budget) return null;
        budget -= @intCast(rows.len);
        var rest = rows;
        if (added != 0) {
            if (rows.len == 0 or rows[0].op != .arithmetic) return null;
            const x = rows[0].op.arithmetic;
            if (x.op != .add or x.checked_at != prev) return null;
            chain[added - 1] = .{ .guard = prev, .result = rows[0].result.?, .step = undefined };
            rest = rows[1..];
        }
        for (rest) |i| if (i.op != .iconst) return null;
        const term = g.basic(b).term.?;
        const check = addCheck(term) orelse {
            if (term != .jump or term.jump.to != bypass.to) return null;
            const args = term.jump.args;
            var updated: std.bit_set.IntegerBitSet(G.max_params) = .empty;
            for (chain[0..added]) |*u| {
                const lane = std.mem.indexOfScalar(G.Value, args, u.result) orelse return null;
                const acc = bypass.args[lane];
                if (!loopParam(ix, head, acc)) return null;
                const pair = g.basic(u.guard).term.?.check.pred.fits.operands;
                u.step = if (pair[0] == acc) 1 else if (pair[1] == acc) 0 else return null;
                const step = pair[u.step];
                if (!ix.dominates(ix.def(step).?.block, head) and ix.constant(step) == null) return null;
                updated.set(lane);
            }
            for (args, bypass.args, 0..) |arg, old, lane| if (!updated.isSet(lane) and arg != old) return null;
            return chain[0..added];
        };
        if (added >= bypass.args.len) return null;
        added += 1;
        prev = b;
        b = check.success;
    }
    return null;
}

fn loopParam(ix: *const Ix.Index, head: G.Block, acc: G.Value) bool {
    const d = ix.def(acc).?;
    if (d.order != 0 or d.block == .entry or !ix.dominates(d.block, head)) return false;
    for (ix.preds(d.block)) |pred| if (ix.dominates(d.block, pred)) return true;
    return false;
}

fn writeGate(w: *Rebuild.Writer, ix: *const Ix.Index, b: G.Block, gate: *Gate) A.Error!void {
    var check = w.old.basic(b).term.?.check;
    const pair = check.pred.fits.operands;
    const step = pair[gate.step];
    const ty = w.old.ty(step);
    const cond = w.m.value(gate.cond);
    gate.masked = if (gate.on_true and ix.constant(step) == 1)
        try w.g.emit(ty, .{ .numeric_convert = .{ .value = cond } })
    else masked: {
        const val = w.m.value(step);
        const zero = try w.g.emit(ty, .{ .iconst = 0 });
        break :masked try w.g.emit(ty, .{ .select = .{
            .cond = cond,
            .yes = if (gate.on_true) val else zero,
            .no = if (gate.on_true) zero else val,
        } });
    };
    check.pred.fits.operands = maskedPair(w, pair, gate.*);
    check.success = w.m.block(check.success);
    check.failure = w.m.block(check.failure);
    w.g.end(.{ .check = check });
}

fn maskedPair(w: *Rebuild.Writer, operands: G.Pair, gate: Gate) G.Pair {
    var pair: G.Pair = undefined;
    pair[gate.step] = gate.masked;
    pair[1 - gate.step] = w.m.value(operands[1 - gate.step]);
    return pair;
}

fn n(b: G.Block) u32 {
    return @backingInt(b);
}

test {
    _ = @import("select_test.zig");
}
