//! Loops: `for`, ranges, items, walks of a loop to a fixed point, `break` and `continue`.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const habits = @import("habits.zig");
const literal_uses = @import("literal_uses.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const LocalDecl = @import("../checker.zig").Checker.LocalDecl;
const LoopFlow = @import("../checker.zig").Checker.LoopFlow;
const PendingUse = @import("../checker.zig").Checker.PendingUse;
const Snapshot = @import("../checker.zig").Checker.Snapshot;
const writable = @import("../checker.zig").Checker.writable;
const Branches = @import("flow.zig").Branches;
const Flow = @import("flow.zig").Flow;
const PartMove = @import("moves.zig").PartMove;
const startsWith = @import("helpers.zig").startsWith;
const Note = @import("flow.zig").Note;
const Pass = @import("flow.zig").Pass;
const Path = @import("flow.zig").Path;
const Plan = @import("flow.zig").Plan;
const State = @import("flow.zig").State;
const Tests = @import("flow.zig").Tests;
const item_step = @import("flow.zig").item_step;
const joinStates = @import("flow.zig").joinStates;
const lastNarrowing = @import("flow.zig").lastNarrowing;
const liveCount = @import("flow.zig").liveCount;
const passEnd = @import("flow.zig").passEnd;
const hasFloat = @import("helpers.zig").hasFloat;
const hasMinus = @import("helpers.zig").hasMinus;
const meets = @import("helpers.zig").meets;
const needsContext = @import("helpers.zig").needsContext;
const stripParens = @import("helpers.zig").stripParens;
const numeric = @import("numeric.zig");
const ItemRole = @import("tables.zig").ItemRole;
const isPositionName = @import("../parser/names.zig").isPositionName;
const indexSecond = @import("../parser/names.zig").indexSecond;
const Fresh = @import("views.zig").Fresh;
const Within = @import("views.zig").Within;

test {
    _ = @import("iterator_captures.zig");
}

/// A call after `in` of a loop, which may be an iterator or `chunks` (see `CheckerState.form`).
pub const Form = struct {
    call: *const ast.Expr,
    item: []const u8,
    mut: bool,
    n: ?*C.Expr = null,
    reversed: bool = false,
    at: u32,
};

/// What `Checker` holds about the loops being checked: `c.loop`.
pub const CheckerState = struct {
    /// The number of loops whose body is being checked.
    depth: u32 = 0,
    /// The lists the loops being checked are over, and what each holds, innermost last,
    /// which later literal parts and their bodies can't change: a change would move the items the loop reads in
    /// place (see `endViews`).
    frozen: std.ArrayList(Frozen) = .empty,
    /// Whether a loop's header is being checked, where `break` and `continue` can't be.
    in_header: bool = false,
    /// The call in the header of the loop being checked, which may be an iterator or a loop form:
    /// `xs.chunks(n)`, once `methodCall` finds `xs` a list, a slice or an array, sets `n`,
    /// its checked length of a run (see `chunksForm`).
    form: ?Form = null,
    range_end: ?ast.For.Range = null,
    /// The loops whose header or body is being checked, innermost last.
    flows: std.ArrayList(LoopFlow) = .empty,
    /// The uses of a local whose value comes from the head of a loop, unchanged.
    pending_uses: std.ArrayList(PendingUse) = .empty,
    /// The item of the loop over an iterator at `at`, an owner each pass gives anew: no value
    /// of it comes from the loop's head, so a pass may move it (see `iterate`).
    fresh: ?struct { at: u32, local: u32 } = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .depth = .unchanged, // `loopBody` restores it
        .frozen = .unchanged, // `each` restores it
        .in_header = .unchanged, // `forStmt` and `loopBody` restore it
        .form = .unchanged, // `each` restores it
        .range_end = .unchanged, // `rangeEnd` restores it
        .flows = .saved,
        .pending_uses = .saved,
        .fresh = .unchanged, // `iterate` restores it
    };
};

/// What a `Checker.LocalDecl` holds about a name a loop binds: `l.loop`.
pub const LocalState = struct {
    /// Set for the counter of a range loop, which can't be assigned.
    counter: ?Counter = null,
    /// Set for a name a loop binds, as `x` and `i` of `for i, x in xs`, which can't be
    /// assigned: the list as written. `role`
    /// says what it names, and `other` is the header's other name, if it has two.
    item: ?[]const u8 = null,
    role: ItemRole = .item,
    other: ?[]const u8 = null,
    /// The item of a read-only loop directly over an array literal.
    literal_item: bool = false,
    /// For the item of `for x in mut xs`, and a run of `for part in xs.chunks(n)`, with
    /// `mut` or without (see `EachItem`).
    each: ?EachItem = null,
    /// Declared in the header of a loop: a range's counter.
    in_header: bool = false,
};

/// A list a loop is over, `path`, as written `list`, by the offset of its `for`; or for
/// `held`, a place the list lies in, which the loop holds too.
/// For `mutex`, the mutex a `lock` holds, written `list`; `index` for a name in its
/// index.
const Frozen = struct {
    path: Path,
    list: []const u8,
    at: u32,
    over: Over,
    held: bool = false,
    read_only_list: bool = false,
    exclusive: bool = false,
    capture: ?u32 = null,
    index: bool = false,
    part: ?struct { expr: *const ast.Expr, type: Type } = null,
};

/// What a loop is over, for a message: only a list's items are reached by index. Or a
/// `lock`'s mutex, which its block can't change or move either. A loop over an iterator
/// holds its receiver and arguments, `iterated`; a loop directly over a literal holds its parts.
pub const Over = enum { list, mutex, iterated, literal };

pub const LiteralLoop = struct {
    at: u32,
    array: *const ast.Expr,
    /// Set to the `untyped-literal` error of an array of literals alone, by its index in the
    /// list, for a use of the loop's name to give its fix the type (see `literal_uses`).
    untyped: ?*?usize = null,

    /// A literal's part holds each place it lies in as soon as it's evaluated. Later
    /// parts and the body can't change those places, even if the body never reads the item.
    pub fn hold(loop: LiteralLoop, c: *Checker, part: *const ast.Expr, t: Type) !void {
        for (try c.withinOf(part)) |w| if (w == .place) {
            try c.loop.frozen.append(c.arena, .{
                .path = w.place,
                .list = c.source(loop.array),
                .at = loop.at,
                .over = .literal,
                .part = .{ .expr = part, .type = t },
            });
        };
    }
};

/// The range a counter counts over, as written, for the fix of an assignment to it.
const Counter = struct { start: []const u8, end: []const u8, inclusive: bool, reversed: bool };

/// The item or run a loop gives, by the loop's index in `loop.flows`, over the list
/// at `list`. With `mut`, it is a place in the list, written through as a `mut`
/// parameter is (`mut_param` is set too), and never moved out; a run is a slice,
/// which C holds by value, an item its address. A task spawned in that loop borrows it
/// with `mut`, once a pass (see `spawnStmt`).
/// `at`: where the list is written in the header, the change a `for x in mut xs` makes to it.
const EachItem = struct {
    mut: bool,
    run: bool,
    list: Path,
    loop: usize,
    at: u32,
    /// A list gives a different item each pass; an iterator may yield the same place again.
    distinct: bool = true,
};

/// The value of an integer literal, written alone or as a conversion such as `u8(5)`.
pub fn literalValue(e: *const ast.Expr) ?i128 {
    var inner = stripParens(e);
    if (inner.kind == .call) {
        const call = inner.kind.call;
        if (Type.fromName(call.callee.text) == null or call.args.len != 1) return null;
        inner = stripParens(call.args[0]);
    }
    if (inner.kind == .char) return inner.kind.char;
    if (inner.kind != .int) return null;
    const lit = inner.kind.int;
    return if (lit.negative) -@as(i128, lit.magnitude) else lit.magnitude;
}

/// Starts the check of a loop, before the part of its header that runs before each
/// pass. Each local declared before it now has a value that comes from the loop's head.
/// `exits` is its narrowing (see `forStmt`).
fn loopStart(c: *Checker, at: u32, exits: *Branches, is_range: bool, plan: *Plan) !void {
    const depth: u32 = @intCast(c.loop.flows.items.len + 1);
    var ended: std.ArrayList(u32) = .empty;
    var none: std.ArrayList(u32) = .empty;
    // An iterator's item that each pass owns anew is the pass's, as a local of its body is.
    const fresh: ?u32 = if (c.loop.fresh) |x| (if (x.at == at) x.local else null) else null;
    for (c.locals.items, 0..) |*l, i| {
        if (fresh != null and fresh.? == i) continue;
        // A view of plain data is a pattern's binding (a `let` of one copies it), read in the
        // next pass as a view of a value that moves is (`loopEnd`). A `taskgroup`'s borrows
        // only grow until its `}`: those of a later pass reach a `break` above its `spawn`.
        if (!l.hidden and !l.param and l.flow.pending == null and (c.moves(l.type) or l.views.holds.len > 0 or l.tasks.group != null)) l.flow.pending = depth;
        if (!l.unfinished.writer or l.hidden or !l.flow.gone or c.flow.dead) continue;
        // A value moved or never given can't be tested in a later pass.
        const tested = l.unfinished.wraps > 0 and l.flow.moved == null and l.flow.unset == null;
        try (if (tested) &none else &ended).append(c.arena, @intCast(i));
    }
    try c.loop.flows.append(c.arena, .{ .depth = depth, .at = at, .changes = c.spawn.change_log.items.len, .locals = fresh orelse c.locals.items.len, .uses = c.loop.pending_uses.items.len, .exits = exits, .is_range = is_range, .passes = &plan.passes, .ended = ended.items, .none = none.items, .held = &plan.held });
}

/// Ends the check of a loop, after its body. `exit` is the state where its condition
/// or range ends it, null for a loop that only a `break` ends. Reports a value that a
/// pass leaves moved, at its first use in the body, which the next pass would reach,
/// a change a pass makes to what a view lies in, when the body reads the view, and a
/// change anywhere in it to what a task spawned in it borrows (see `loopBorrows`).
fn loopEnd(c: *Checker, exit: ?State) !void {
    const loop = c.loop.flows.pop().?;
    try c.loopBorrows(loop);
    const back = try joinStates(c.arena, c.scratchAlloc(), loop.continues, try c.save());
    if (loop.receive_drain) |d| try @import("concurrency.zig").drainEnd(c, d, back);
    // A buffered writer with no value at the loop's start, which a pass gives one and
    // leaves unfinished: the next pass would give it another.
    if (!back.dead) for (loop.ended) |i| {
        const f = back.flows[i];
        if (f.gone) continue;
        var live: u32 = std.math.maxInt(u32);
        for (loop.passes.items) |p| live = @min(live, liveCount(p.notes, .{ .local = i, .text = "" }));
        try c.reportUnfinished(i, f.given orelse loop.at, .next_pass, f, live);
    };
    if (!back.dead) for (loop.none) |i| {
        if (!back.flows[i].gone) try loop.held.append(c.arena, i);
    };
    if (!back.dead) for (back.flows[0..@min(back.flows.len, loop.locals)], 0..) |f, i| {
        // A view read in the loop, before what it lies in changed in the pass.
        for (f.changed) |ch| for (c.loop.pending_uses.items[loop.uses..]) |u| {
            if (u.local != i or u.depth > loop.depth or (u.assign and !writable(c.locals.items[i]))) continue;
            try c.reportHeld(@intCast(i), u.at, ch, true);
            break;
        };
        const m = f.moved orelse {
            for (f.parts) |p| for (c.loop.pending_uses.items[loop.uses..]) |u| {
                if (u.local != i or u.depth > loop.depth or !meets(p.names, u.names, u.assign)) continue;
                _ = try c.reportPart(@intCast(i), u.at, p, u.names, u.assign, true, if (u.capture) .words else null, f.parts);
                break;
            };
            continue;
        };
        for (c.loop.pending_uses.items[loop.uses..]) |u| {
            if (u.local != i or u.depth > loop.depth) continue;
            try c.reportMoved(@intCast(i), u.at, m, true);
            break;
        }
    };
    var after = if (loop.breaks) |b| try laterBreaks(c, loop, b, back) else null;
    if (exit) |x| after = try joinStates(c.arena, c.scratchAlloc(), try joinStates(c.arena, c.scratchAlloc(), after, x), back);
    c.restore(after orelse .{ .dead = true, .flows = &.{} });
    // The loop's head is behind: only the loops around it still are.
    for (c.locals.items) |*l| {
        if (l.flow.pending) |d| if (d >= loop.depth) {
            l.flow.pending = null;
        };
        // A part given a new value in the loop was given it in this pass of the loops
        // around it.
        for (l.flow.fresh) |x| if (x.depth >= loop.depth) {
            const fresh = try c.arena.dupe(Fresh, l.flow.fresh);
            for (fresh) |*y| y.depth = @min(y.depth, loop.depth - 1);
            l.flow.fresh = fresh;
            break;
        };
    }
    var kept = loop.uses;
    for (c.loop.pending_uses.items[loop.uses..]) |u| {
        if (u.depth >= loop.depth) continue;
        c.loop.pending_uses.items[kept] = u;
        kept += 1;
    }
    c.loop.pending_uses.shrinkRetainingCapacity(kept);
}

/// The state after `loop` on its `break`s, joined as `breaks`, as every pass reaches them.
/// A `break` met with a local unchanged since the loop's head (`Flow.pending`) is met in
/// each later pass too, with the local as the pass before left it: `back`. So a change to
/// what a view lies in, or a move, below the `break` reaches the code after the loop, as
/// it reaches a use above it in the loop (`pending_uses`), and so does a `spawn`'s borrow,
/// on the `taskgroup`'s local; a `for let`'s null test is such a `break`. A part given a new value in the pass before the `break` doesn't come from the
/// head (see `usePart`).
fn laterBreaks(c: *Checker, loop: LoopFlow, breaks: State, back: State) !State {
    if (back.dead) return breaks;
    const flows = try c.scratchAlloc().dupe(Flow, breaks.flows);
    const n = @min(flows.len, back.flows.len, loop.locals);
    for (flows[0..n], back.flows[0..n]) |*f, b| {
        const d = f.pending orelse continue;
        if (d > loop.depth) continue;
        // A move of the pass before is made in an earlier pass, for the error after the loop;
        // the join keeps a move the `break` has of its own.
        var from = b;
        if (from.moved) |*m| m.earlier_pass = true;
        var parts: std.ArrayList(PartMove) = .empty;
        for (b.parts) |p| {
            for (f.fresh) |x| {
                if (x.depth >= loop.depth and startsWith(p.names, x.names)) break;
            } else {
                var q = p;
                q.move.earlier_pass = true;
                try parts.append(c.arena, q);
            }
        }
        from.parts = parts.items;
        f.* = try Flow.join(c.arena, f.*, from);
    }
    return .{ .dead = false, .flows = flows };
}

/// The type of `x` in `for let x = value`, `l`, whose value `lv` is of type `t`: `t`, a
/// `?T`, which the null test after it narrows. Any other is reported (`pull-value`) and
/// gives `.err`, so the test and the body add nothing to the one error.
pub fn pullValue(c: *Checker, l: ast.Local, lv: *const ast.Expr, t: Type) !Type {
    if (t == .err or (t.isOptional() and !t.isUnion())) return t;
    const x = l.name.text;
    const v = try c.text(lv);
    const loop = "`for let` loops until its value is null";
    if (t.isUnion() and t.unionValue().isOptional()) {
        const out = try c.print("write the loop out, `for {{` with `let {s} = {s}` first in its body, then its error tested, `if {s}.error != null {{ … }}`, then `if {s} == null {{ break }}`", .{ x, v, x, x });
        const message = try c.print("`{s}` is {f}, whose error is tested before its null, and {s}", .{ v, diag.an(try c.tn(t)), loop });
        if (@import("statements.zig").tryApplies(c, t)) {
            try c.reportEdit(lv.start, "pull-value", message, .{ .start = lv.start, .end = lv.end, .text = try c.print("try {s}", .{v}), .lead = "pass its error up: write ", .note = try c.print("; or, to handle it here, {s}", .{out}) });
        } else try c.report(lv.start, "pull-value", message, out);
        return .err;
    }
    const message = try c.print("`{s}` is {f}, which is never null, and {s}", .{ v, diag.an(try c.tn(t)), loop });
    // `for let`: the `for` before the `let`, where it is written so (not `while let`).
    const head = std.mem.trimEnd(u8, c.src.text[0..l.start], " ");
    if (t == .bool and std.mem.endsWith(u8, head, "for")) {
        try c.reportEdit(lv.start, "pull-value", message, .{ .start = @intCast(head.len - "for".len), .end = lv.end, .text = try c.print("for {s}", .{v}), .lead = "to loop while it holds, write " });
    } else try c.report(lv.start, "pull-value", message, try c.print("to loop while a condition holds, write `for cond {{`; to work a value out each pass, `for {{` with `let {s} = {s}` in its body, and `break` where the loop ends", .{ x, v }));
    return .err;
}

/// Reports the endless loop `f` written out where `for let` says it (`pull-loop`): its
/// body starts with `let x = value`, of a `?T`, then `if x == null { break }`, nothing else
/// in the `if`, no `else`. `scope` is where the loop's locals start. A `var`, a typed
/// `let`, a statement before it and a null test that does more are left alone. Where
/// nothing but the null test reads `x`, the fix is the loop with a condition, as
/// `unused-item`'s of the `for let` would be, unless a `try` keeps the name.
fn pullLoop(c: *Checker, f: ast.For, scope: usize) !void {
    const s = f.body.stmts;
    if (f.pull() != null or s.len < 2 or s[0] != .local or s[1] != .expr) return;
    const l = s[0].local;
    const value = l.value orelse return;
    if (l.mutable or l.type_name != null or s[1].expr.kind != .@"if") return;
    const guard = s[1].expr.kind.@"if";
    if (guard.branches.len != 1 or guard.else_block != null) return;
    const b = guard.branches[0];
    if (b.block.stmts.len != 1 or b.block.stmts[0] != .@"break") return;
    const cond = stripParens(b.cond);
    if (cond.kind != .binary or cond.kind.binary.op != .eq) return;
    const x = cond.kind.binary.lhs;
    if (x.kind != .name or !std.mem.eql(u8, x.kind.name, l.name.text) or cond.kind.binary.rhs.kind != .null) return;
    // Only where the value may be null: any other is the null test's error, or the `let`'s.
    const d = for (c.locals.items[scope..]) |d| {
        const bound = d.bound orelse continue;
        if (bound.decl.start == l.start) break d;
    } else return;
    if (!d.type.isOptional() or d.type.isUnion()) return;
    const tested = d.reads <= 1 and d.moves == 0 and d.writes == 0;
    const head = if (tested)
        try c.print("for {s} != null {{", .{if (value.kind == .binary) try c.print("({s})", .{c.source(value)}) else c.source(value)})
    else
        try c.print("for let {s} = {s} {{", .{ l.name.text, c.source(value) });
    const message = if (tested)
        try c.print("this loop works a value out at the start of each pass, ends where it is null and reads `{s}` only in the null test: that is the loop with a condition, which says it in the loop's head", .{l.name.text})
    else
        try c.print("this loop binds `{s}` at the start of each pass and ends where it is null: that is `for let`, which says it in the loop's head", .{l.name.text});
    const end = s[1].expr.end;
    // A comment in the lines the head replaces would go with them.
    const src = c.src.text;
    const commented = std.mem.indexOf(u8, src[f.start..value.start], "//") != null or std.mem.indexOf(u8, src[value.end..end], "//") != null;
    const edit: Checker.Edit = .{ .start = f.start, .end = end, .text = head, .note = ", in place of the `for {`, the `let` and the null test" };
    if (commented) return c.report(f.start, "pull-loop", message, (try c.fixOf(edit)).text);
    try c.reportEdit(f.start, "pull-loop", message, edit);
}

/// Checks a `break` (`is_break`) or a `continue`.
pub fn leave(c: *Checker, at: u32, is_break: bool) !?C.Stmt {
    const word = if (is_break) "break" else "continue";
    if (c.loop.in_header) {
        // A header is read outside the body it controls, so the loop such a word would
        // leave is unclear.
        try c.report(at, "loop-header", try c.print("`{s}` can't be in the header of a `for`", .{word}), "work the value out on a line before the loop, with `let`");
        return null;
    }
    if (c.loop.depth == 0 and c.anon) {
        try c.report(at, "outside-loop", try c.print("`{s}` here would leave a loop around the anonymous function, which is a function of its own: a loop's `{s}` is in the loop's body", .{ word, word }), "to leave the anonymous function here, write `return`; to leave the loop, test what the call gives after it");
        return null;
    }
    if (c.loop.depth == 0) {
        try c.report(at, "outside-loop", if (is_break)
            "`break` leaves a loop, and this is not inside one"
        else
            "`continue` starts the next pass of a loop, and this is not inside one", try c.print("to leave the {s} here, write `return`", .{if (c.sig == null) "test" else "function"}));
        return null;
    }
    if (!c.flow.dead) {
        const loop = &c.loop.flows.items[c.loop.flows.items.len - 1];
        try c.unfinished(loop.locals, at, if (is_break) .@"break" else .@"continue");
        const here = try c.save();
        if (is_break) {
            loop.breaks = try joinStates(c.arena, c.scratchAlloc(), loop.breaks, here);
            try c.exitLoop(loop.exits, .{ .@"break" = at });
        } else {
            loop.continues = try joinStates(c.arena, c.scratchAlloc(), loop.continues, here);
            try loop.passes.append(c.arena, .{ .notes = try c.notesHere(), .via = .{ .@"continue" = at } });
            if (loop.is_range) try c.exitLoop(loop.exits, .{ .last = at });
        }
    }
    c.flow.dead = true;
    return if (is_break) .{ .@"break" = c.loc(at) } else .{ .@"continue" = c.loc(at) };
}

/// The loop at `at`, read as an empty one after the error of its header, whose fix declares
/// its counter from a literal: the declaration of the type of the bound the counter is
/// compared with, as a range's counter has (see `ast.Counter`). A literal that doesn't fit
/// it has the error it has in a range.
fn counterType(c: *Checker, at: u32) !void {
    for (c.file.counters) |*r| if (r.loop == at) {
        if (c.literalLike(r.bound)) return;
        const t = (try c.expr(r.bound, null)).type;
        if (!t.isInt()) return;
        const colon = std.mem.indexOfScalar(u8, r.init, ':') orelse return;
        r.written = try c.print("{s}: {s} = {s}", .{ r.init[0..colon], try c.tn(t), c.source(r.start) });
        r.fits = @import("operators.zig").literalsHold(r.start, t);
        if (!r.fits) _ = try c.expr(r.start, t);
    };
}

/// Checks a `for`. A counter is visible in the loop only, and the body is a block of its
/// own inside that. No `break` or `continue` can be in the header.
///
/// After the loop, a value is narrowed by the rule of an `if` (see `branches`): when it
/// is narrowed on every path out of the loop to the code after. Those are each `break`,
/// and where the condition fails; for a range loop, the state before it, as it may run
/// no passes, and the end of its last pass, which a `continue` reaches too.
pub fn forStmt(c: *Checker, f: ast.For) !?C.Stmt {
    if (f.header == .cond and f.header.cond.kind == .bad) try counterType(c, f.start);
    const scope = c.locals.items.len;
    defer c.closeScope(scope);
    const outer = c.block_start;
    c.block_start = scope;
    defer c.block_start = outer;
    const was_header = c.loop.in_header;
    c.loop.in_header = true;
    defer c.loop.in_header = was_header;
    var br = try c.branches(.{ .at = f.start, .kind = .loop });
    var checked: C.Stmt = switch (f.header) {
        .endless => blk: {
            const r = try repeat(c, f, &br, null);
            try pullLoop(c, f, scope);
            break :blk .{ .loop = .{ .body = r.body } };
        },
        .cond => |cond| blk: {
            const inner = stripParens(cond);
            if (inner.kind == .bool and inner.kind.bool) {
                try c.report(cond.start, "endless-loop", "a loop that runs until a `break` has no condition, so `for true` is written `for`", "write `for {`");
            }
            const r = try repeat(c, f, &br, null);
            break :blk .{ .loop = .{ .cond = r.cond.?, .body = r.body } };
        },
        .range => |r| blk: {
            const checked = try range(c, f, r, &br);
            if (!r.reversed) try @import("habits/strings.zig").padLoop(c, f, r, checked);
            break :blk .{ .range = checked };
        },
        .each => |x| try each(c, f, x, &br) orelse .{ .block = .{ .stmts = &.{} } },
    };
    switch (checked) {
        inline .loop, .range, .each => |*l| l.body_end = c.loc(f.body.end),
        .iterate => |*l| l.body_end = try c.loc(f.body.end).save(c.arena),
        else => {},
    }
    // A counter is not visible after the loop, so nothing is narrowed for it.
    c.closeScope(scope);
    try c.branchesEnd(&br, false);
    return checked;
}

/// Recheck the condition and body until facts at the head hold both on entry and on
/// every path back (fallthrough and `continue`). Only the last walk counts.
const Repeated = struct {
    cond: ?*C.Expr = null,
    body: []C.Stmt,
    /// The snapshot before the first pass, after the header was checked.
    before: []const LocalDecl = &.{},
};

fn repeat(c: *Checker, f: ast.For, br: *Branches, prefix: ?*PrefixPass) !Repeated {
    const before = try snapshot(c, br);
    const span: [2]u32 = .{ f.start, f.body.end };
    var plan: Plan = .{};
    var walks: usize = 0;
    while (true) : (walks += 1) {
        for (plan.lost.items) |x| c.flow.notes.items[x.index].ended = x.end;
        for (plan.held.items) |i| c.locals.items[i].flow.gone = false;
        plan.passes = .empty;
        const held = plan.held.items.len;
        if (prefix) |pass| pass.confirmed = false;
        var out = try walkLoop(c, f, br, &plan, prefix);
        out.before = before.saved.locals;
        var settled = plan.held.items.len == held;
        const known = plan.lost.items.len;
        try lostAtStart(c, before.saved.notes, &plan.lost, plan.passes.items, span);
        if (plan.lost.items.len > known) settled = false;
        // Each walk but the last ends at least one more narrowing, or finds one more
        // local that holds a writer as a pass ends, so this bound is never met; it
        // keeps a mistake here from hanging the compiler.
        if (settled or walks > before.saved.notes.len + plan.held.items.len + 2) return out;
        try rollback(c, before, br);
    }
}

/// The state a walk of a loop can change, to undo it (`rollback`); `br`, the loop's
/// narrowing, null outside a loop, as for a trial check of a fix's `let`
/// (`typed_locals.typeFixes`).
pub fn snapshot(c: *Checker, br: ?*const Branches) !Snapshot {
    return snapshotIn(c, br, c.scratchAlloc());
}

pub fn snapshotIn(c: *Checker, br: ?*const Branches, scratch: std.mem.Allocator) !Snapshot {
    return .{
        .grown = c.grownCounts(),
        .saved = .{
            .locals = try scratch.dupe(LocalDecl, c.locals.items),
            .notes = try scratch.dupe(Note, c.flow.notes.items),
            .pending_uses = try scratch.dupe(PendingUse, c.loop.pending_uses.items),
            .flows = try scratch.dupe(LoopFlow, c.loop.flows.items),
            .c_call = c.c_call,
            .foreign_call = c.foreign_call,
            .held_read = c.views.held_read,
            .met_err = c.ownership.met_err,
            .diags = c.diags.items.items.len,
            .warnings = c.warnings.items.items.len,
            .paths = if (br) |b| b.paths.items.len else 0,
            .narrowed = if (br) |b| b.narrowed.items.len else 0,
            .dead = c.flow.dead,
            .unreachable_code = c.unreachable_code,
            .outline_count = c.outline_count,
            .lacks = c.capabilities.lacks,
        },
    };
}

/// Undoes everything since `s` was taken. The lists only grew, or were changed in
/// place, since.
pub fn rollback(c: *Checker, before: Snapshot, br: ?*Branches) !void {
    c.rewindGrown(before.grown);
    const s = before.saved;
    c.locals.clearRetainingCapacity();
    try c.locals.appendSlice(c.scratchAlloc(), s.locals);
    c.flow.notes.clearRetainingCapacity();
    try c.flow.notes.appendSlice(c.arena, s.notes);
    c.loop.pending_uses.clearRetainingCapacity();
    try c.loop.pending_uses.appendSlice(c.arena, s.pending_uses);
    c.loop.flows.clearRetainingCapacity();
    try c.loop.flows.appendSlice(c.arena, s.flows);
    c.c_call = s.c_call;
    c.foreign_call = s.foreign_call;
    c.views.held_read = s.held_read;
    c.ownership.met_err = s.met_err;
    c.diags.items.shrinkRetainingCapacity(s.diags);
    c.warnings.items.shrinkRetainingCapacity(s.warnings);
    if (br) |b| {
        b.paths.shrinkRetainingCapacity(s.paths);
        b.narrowed.shrinkRetainingCapacity(s.narrowed);
    }
    c.flow.dead = s.dead;
    c.unreachable_code = s.unreachable_code;
    c.outline_count = s.outline_count;
    c.capabilities.lacks = s.lacks;
}

/// Adds to `lost` each note in `before`, the notes before the loop that spans `span`,
/// that holds at the start of a pass as `lost` has it but not on one of the paths
/// `back` to the next pass, with the assignment that ended it there. A narrowing holds
/// on a path where the value is narrowed as often there, by the same note or by another,
/// as by an assignment of a value that isn't null.
fn lostAtStart(c: *Checker, before: []const Note, lost: *std.ArrayList(Plan.Lost), back: []const Pass, span: [2]u32) !void {
    const start = try c.arena.dupe(Note, before);
    for (lost.items) |x| start[x.index].ended = x.end;
    for (start, 0..) |n, i| {
        if (n.ended != null or n.path.local == null) continue;
        if (n.kind != .narrowed and n.kind != .null_here and n.kind != .variant) continue;
        const have = liveCount(start, n.path);
        for (back) |p| {
            const end = p.notes[i].ended orelse continue;
            if (n.kind == .narrowed and liveCount(p.notes, n.path) >= have) continue;
            try lost.append(c.arena, .{ .index = i, .end = passEnd(end, p.via, span) });
            break;
        }
    }
}

fn walkLoop(c: *Checker, f: ast.For, br: *Branches, plan: *Plan, prefix: ?*PrefixPass) !Repeated {
    try loopStart(c, f.start, br, f.header == .range or f.header == .each, plan);
    c.loop.flows.items[c.loop.flows.items.len - 1].receive_drain = @import("concurrency.zig").ReceiveDrain.of(f);
    switch (f.header) {
        .endless => {
            const body = try loopBody(c, f.body, .{}, null, null);
            try loopEnd(c, null);
            return .{ .body = body };
        },
        .cond => |cond| {
            const v = try c.condition(cond, .{ .loop = f });
            try c.whereFails(br, cond, v.tests);
            const exit = try c.saveWhereFails(v.tests);
            const body = try loopBody(c, f.body, v.tests, null, null);
            try loopEnd(c, exit);
            return .{ .cond = v.value, .body = body };
        },
        .range, .each => {
            const exit = try c.save();
            const body = try loopBody(c, f.body, .{}, br, prefix);
            try loopEnd(c, exit);
            return .{ .body = body };
        },
    }
}

/// Checks the body of a loop whose condition shows `tests`. The condition runs before
/// every pass, so the body starts with what it shows, as the block of an `if` does,
/// whatever the body assigns. For a range loop, `last` is its narrowing, which the end
/// of the body is a path out of. The end of the body is a path to the next pass.
fn loopBody(c: *Checker, b: ast.Block, tests: Tests, last: ?*Branches, prefix: ?*PrefixPass) ![]C.Stmt {
    const was_header = c.loop.in_header;
    c.loop.in_header = false;
    c.loop.depth += 1;
    const notes = c.flow.notes.items.len;
    defer {
        c.loop.in_header = was_header;
        c.loop.depth -= 1;
        c.flow.notes.shrinkRetainingCapacity(notes);
    }
    try c.enter(tests, true);
    c.holdsNone(tests, true, null);
    const scope = c.locals.items.len;
    const outer = c.block_start;
    c.block_start = scope;
    defer c.block_start = outer;
    var out: std.ArrayList(C.Stmt) = .empty;
    _ = try c.statementsWithPrefix(b.stmts, &out, prefix);
    try c.unfinished(scope, b.end, .end);
    if (!c.flow.dead) {
        const loop = c.loop.flows.items[c.loop.flows.items.len - 1];
        try loop.passes.append(c.arena, .{ .notes = try c.notesHere(), .via = .{ .end = b.end } });
    }
    if (last) |br| try c.exitLoop(br, .{ .last = null });
    c.closeScope(scope);
    return out.items;
}

/// Checks a range loop. The counter has the type of the bounds, which is one integer
/// type. A literal bound takes it from the other bound, and two literals count in `usize`.
fn rangeEnd(c: *Checker, r: ast.For.Range, want: ?Type) !*C.Expr {
    const saved = c.loop.range_end;
    defer c.loop.range_end = saved;
    c.loop.range_end = if (r.reversed) null else r;
    return c.expr(r.end, want);
}

fn range(c: *Checker, f: ast.For, r: ast.For.Range, br: *Branches) !C.Range {
    const op = if (r.inclusive) "..=" else "..<";
    var start: *C.Expr = c.err_expr;
    var end: *C.Expr = c.err_expr;
    const float_bound: ?*const ast.Expr = if (hasFloat(r.start) and needsContext(r.start)) r.start else if (hasFloat(r.end) and needsContext(r.end)) r.end else null;
    if (float_bound) |b| {
        try floatRange(c, b, try c.print("the float `{s}`", .{try c.text(b)}));
    } else if (needsContext(r.start) and needsContext(r.end)) {
        if (hasMinus(r.start) or hasMinus(r.end)) {
            try c.report(r.start.start, "literal-range", "a range of two literals counts in `usize`, which has no negative values", try c.print("give one bound a signed type, as in `i32({s}){s}{s}`", .{ try c.text(r.start), op, try c.boundText(r.end) }));
        } else {
            start = try c.expr(r.start, .usize);
            end = try rangeEnd(c, r, .usize);
        }
    } else if (needsContext(r.start)) {
        // As in `binary`: the start runs first, but is checked once the end gives its type.
        const at = try c.notesHere();
        try c.endAssigned(r.start);
        end = try rangeEnd(c, r, null);
        start = try c.exprAt(at, at.len, r.start, if (counts(c, end.type)) end.type else .err);
    } else if (needsContext(r.end)) {
        start = try c.expr(r.start, null);
        end = try rangeEnd(c, r, if (counts(c, start.type)) start.type else .err);
    } else {
        start = try c.expr(r.start, null);
        end = try rangeEnd(c, r, null);
    }

    // One error per range: the end is judged only if the start is right.
    var ty: Type = .err;
    if (try boundOk(c, r.start, start) and try boundOk(c, r.end, end) and start.type != .err and end.type != .err) {
        const lt = start.type;
        const rt = end.type;
        if (lt != rt) {
            // Into a type parameter, which converts what any number holds, else the wider.
            const to, const side = if (c.isParam(lt)) .{ lt, r.end } else if (c.isParam(rt) or rt.holdsAll(lt)) .{ rt, r.start } else .{ lt, r.end };
            try c.report(r.op_start, "type-mismatch", try c.print("the bounds of a range have one type, but they are `{s}` and `{s}`", .{ try c.tn(lt), try c.tn(rt) }), try c.print("convert one side, as in `{s}({s})`", .{ try c.tn(to), try c.text(side) }));
        } else {
            ty = lt;
        }
    }

    // A range of two literals that is empty is a mistake the compiler can see.
    if (ty != .err) if (literalValue(r.start)) |a| if (literalValue(r.end)) |b| {
        if (if (r.inclusive) a > b else a >= b) {
            const name = if (std.mem.eql(u8, r.counter.text, "_")) "i" else r.counter.text;
            const sa = try c.text(r.start);
            const sb = try c.text(r.end);
            const fix = if (a > b)
                try c.print("put the lower bound first; to count down, write `for {s} in ({s}{s}{s}).reversed() {{`", .{ name, try c.boundText(r.end), op, try c.boundText(r.start) })
            else
                "write the bounds it counts between, or remove the loop";
            try c.report(r.start.start, "empty-range", try c.print("`{s}{s}{s}` is empty, so this loop never runs", .{ sa, op, sb }), fix);
        }
    };

    var counter: ?u32 = null;
    if (!std.mem.eql(u8, r.counter.text, "_")) {
        const i = try c.declare(r.counter, ty, false, .local);
        c.locals.items[i].loop.counter = .{ .start = try c.boundText(r.start), .end = try c.boundText(r.end), .inclusive = r.inclusive, .reversed = r.reversed };
        c.locals.items[i].loop.in_header = true;
        counter = i;
    }
    // The loop may run no passes, and so assign nothing.
    try c.exitLoop(br, .zero);
    var prefix: ?PrefixPass = null;
    if (c.table.export_facts and c.src.in_std and ty == .usize and !r.reversed and !r.inclusive and
        start.kind == .int and start.kind.int == 0)
    {
        if (counter) |index| if (runLength(c, end)) |run| {
            prefix = .{ .index = index, .run = run };
        };
    }
    const checked = (try repeat(c, f, br, if (prefix) |*pass| pass else null)).body;
    return .{
        .counter = counter,
        .type = ty,
        .start = start,
        .end = end,
        .inclusive = r.inclusive,
        .reversed = r.reversed,
        .body = checked,
        .prefix_run = if (prefix != null and prefix.?.confirmed) prefix.?.run else null,
    };
}

/// The header supplies the run and counter. A pass starts with exactly one
/// explicit take of that item, delivered directly to an owning formal.
pub const PrefixPass = struct {
    index: u32,
    run: u32,
    confirmed: bool = false,

    pub fn enter(pass: *PrefixPass, c: *const Checker, s: C.Stmt) void {
        if (s != .call) return;
        const call = s.call;
        if (call.through != null or call.func >= c.table.sigCount()) return;
        const formals = c.table.sigAt(call.func).params;
        if (call.args.len != formals.len) return;
        var found = false;
        for (call.args, formals) |arg, formal| {
            const take = arg.run_item orelse continue;
            if (found or !formal.own or take.index != pass.index or take.run != pass.run) return;
            found = true;
        }
        pass.confirmed = found;
    }
};

/// The only length operations admitted by the prefix proof are the owning
/// slice's count projection and its declared std length method.
fn runLength(c: *const Checker, end: *const C.Expr) ?u32 {
    const source = switch (end.kind) {
        .field => |field| field.object,
        .call => |length| blk: {
            if (length.through != null or length.func >= c.table.sigCount() or length.args.len != 1) return null;
            const callee = c.table.sigAt(length.func).*;
            if (!callee.src.in_std or !std.mem.eql(u8, callee.src.name, "std/slice.kova") or !std.mem.eql(u8, callee.short, "len")) return null;
            break :blk length.args[0];
        },
        else => return null,
    };
    if (source.kind != .local) return null;
    const run = source.kind.local;
    const decl = c.locals.items[run];
    if (!decl.own_param or !c.table.list.isSlice(decl.type)) return null;
    if (end.kind == .field and end.kind.field.index != c.table.list.listOf(decl.type).?.count) return null;
    return run;
}

/// Normalize foreign loop spellings before checking the receiver, so the same loop
/// checks (including the writable borrow and chaining rules) apply after the edit.
fn reverseHabit(c: *Checker, e: *const ast.Expr, report: bool) !?*ast.Expr {
    const source: *ast.Expr = switch (e.kind) {
        .call => |call| blk: {
            if (call.args.len != 1 or !std.mem.eql(u8, call.callee.text, "reversed") or c.findLocal("reversed") != null or c.findFn("reversed") != null) return null;
            break :blk call.args[0];
        },
        .method_call => |call| blk: {
            const obj = call.object.stripParens();
            if (call.args.len == 1 and std.mem.eql(u8, call.name.text, "Backward") and obj.kind == .name and std.mem.eql(u8, obj.kind.name, "slices") and c.findLocal("slices") == null)
                break :blk call.args[0];
            if (call.args.len != 0 or !std.mem.eql(u8, call.name.text, "rev") or obj.kind != .method_call) return null;
            const inner = obj.kind.method_call;
            if (inner.args.len != 0 or inner.arrow or !std.mem.eql(u8, inner.name.text, "iter")) return null;
            const xs = inner.object.stripParens();
            if (xs.kind != .name) return null;
            const local = c.findLocal(xs.kind.name) orelse return null;
            if (c.table.list.itemsOf(c.locals.items[local].type) == null) return null;
            break :blk inner.object;
        },
        else => return null,
    };
    if (report) try c.reportEdit(e.start, "reverse-loop", "walk a run backwards with `.reversed()`", .{ .start = e.start, .end = e.end, .text = try c.print("{s}.reversed()", .{c.source(source)}) });
    const replacement = try c.arena.create(ast.Expr);
    replacement.* = .{ .start = e.start, .end = e.end, .kind = .{ .method_call = .{ .object = source, .name = .{ .start = e.start, .text = "reversed" }, .args = &.{} } } };
    return replacement;
}

/// Checks a loop over the items of a list, `for item in items`, with `for i, item in
/// items` its index too: `items` is evaluated once, and the body reads each item in place,
/// as a view, or a copy of a primitive.
/// The body can't change the list, which the loop reads (see `frozen`). Null after an
/// error; the body is still checked.
fn each(c: *Checker, f: ast.For, written: ast.For.Each, br: *Branches) !?C.Stmt {
    var x = written;
    if (c.twins.mutable_loops.contains(f.start)) x.mut = x.mut orelse x.items.start;
    // `xs.chunks(n)`, once `methodCall` finds `xs` a list, a slice or an array, loops
    // over runs of `xs`; for `mut`, `xs` is read as a place.
    const written_header = stripParens(x.items);
    // Go's `for _, x := range slices.Backward(xs)`: its own error writes the `.reversed()`.
    const habit_reversed = try reverseHabit(c, written_header, x.go_range == null);
    if (habit_reversed) |replacement| x.items = replacement;
    const header = stripParens(x.items);
    const outer_form = c.loop.form;
    const form_call = header.kind == .method_call;
    c.loop.form = switch (header.kind) {
        .method_call, .call, .path_call => .{ .call = header, .item = x.item.text, .mut = x.mut != null, .at = f.start },
        else => null,
    };
    // `for x in mut grid->row(3)`: a place a call hands out, made where the loop starts.
    const stands = x.mut != null and form_call and !std.mem.eql(u8, header.kind.method_call.name.text, "chunks");
    if (stands and !try c.standBorrowed(header)) {
        c.loop.form = outer_form;
        return null;
    }
    const frozen = c.loop.frozen.items.len;
    defer c.loop.frozen.shrinkRetainingCapacity(frozen);
    const direct_literal = x.mut == null and header.kind == .array_lit;
    var untyped: ?usize = null;
    const first = if (direct_literal)
        try @import("members.zig").loopArrayLiteral(c, header, .{ .at = f.start, .array = header, .untyped = &untyped })
    else if (x.mut != null and !form_call)
        try c.placeExpr(x.items)
    else
        // Go's `for i := range 10` counts to a literal, which a range's `usize` types.
        try c.expr(x.items, if (x.go_range != null and header.kind == .int) .usize else null);
    const form = c.loop.form;
    c.loop.form = outer_form;
    if (first.kind == .call and first.kind.call.through == null and c.table.sigAt(first.kind.call.func).iterator) {
        const sig = c.table.sigAt(first.kind.call.func).*;
        // Go's range over a function gives its values, as a loop over an iterator does.
        if (x.go_range != null) try goRange(c, f, x, c.source(header), null, false);
        // A read-only iterator with no twin can't supply a writable yield path. Keep its
        // item read-only so the yield has the error, not a `mut` nobody wrote on the loop.
        return iterate(c, f, if (sig.twin) x else written, first, br);
    }
    const chunk: ?*C.Expr = if (form) |fm| fm.n else null;
    // The list the items lie in, as written, and the place that holds it: a slice of a
    // place lies in it.
    const reversed = if (form) |fm| fm.reversed else false;
    const list_e = if (chunk != null or reversed) header.kind.method_call.object else x.items;
    const literal = x.mut == null and stripParens(list_e).kind == .array_lit;
    var place_e = stripParens(list_e);
    while (place_e.kind == .slice) place_e = stripParens(place_e.kind.slice.object);
    const lp = try c.pathOf(place_e);
    // An array is looped over as the slice of all its items.
    const list = try c.arraySlice(first);
    const text_ = c.source(header);
    const found = if (list.type != .err) c.table.list.listOf(list.type) else null;
    const invalid = list.type != .err and found == null;
    const map_loop = invalid and c.table.list.mapOf(list.type) != null;
    // Go's `for i := range xs`: one name over a list, a string or a map is its index or
    // its key.
    const go = x.go_range != null;
    if (go and x.position == null and (found != null or map_loop or list.type == .string)) {
        x.position = x.item;
        x.item = .{ .text = "_", .start = x.item.start };
    }
    if (invalid and !map_loop) {
        const before = c.diags.items.items.len;
        try notIterable(c, f, x, list.type);
        if (go) try goReported(c, before, f, x);
    }
    const map_backing = if (map_loop and x.mut == null) try c.withinOf(x.items) else &.{};
    // `for x in mut xs` borrows the list with `mut` for the loop, which changes its items.
    var borrowed = false;
    if (x.mut) |at| {
        if (found == null) {
            // `notIterable` has reported it.
        } else if (try @import("c_structs.zig").offAlignOf(c, first)) |off| {
            // Its items' addresses are off their alignment too.
            const v = try c.freshNamed(if (std.mem.lastIndexOfScalar(u8, text_, '.')) |k| text_[k + 1 ..] else text_);
            try c.report(at, "off-alignment", try c.print("`{s}` is an array C put off its alignment: {s}, and its items are aligned to {d}, so a loop can't change them where they lie", .{ text_, try @import("c_structs.zig").lies(c, off), off.need }), try c.print("copy it into a `var`, change that, and assign it back: `var {s} = {s}`, `for {s} in mut {s} {{ … }}`, then `{s} = {s}`", .{ v, text_, x.item.text, v, text_, v }));
        } else if (found != null and try c.borrowable(place_e, .{ .arrow = false, .each = x.item.text, .callee = try c.print("for {s} in mut {s}", .{ x.item.text, text_ }), .param = "the list", .short = "", .want = .err }, first)) {
            c.locals.items[lp.local.?].writes += 1;
            try c.changedPlace(lp, list_e.start, "changed by the loop's `mut`");
            borrowed = true;
        }
    }
    if (go and found != null) {
        const over = if (habit_reversed != null) try c.print("{s}.reversed()", .{c.source(list_e)}) else text_;
        try goRange(c, f, x, over, if (reversed) c.source(list_e) else null, true);
    }
    // A run has no position of its own (provisional: the stricter side).
    if (chunk != null and !go) if (x.position) |n| {
        try c.report(n.start, "loop-position", try c.print("a loop over `{s}` gives its runs alone, each a slice, with no index", .{text_}), try c.print("write `for {s} in {s}{s} {{`; to count the runs, add to a counter in the body", .{ x.item.text, if (x.mut != null) "mut " else "", text_ }));
    };
    if (reversed and !go) if (x.position) |n| {
        const run_text = c.source(list_e);
        try c.report(n.start, "loop-position", "a reversed loop gives items alone, not an index or a pass count", try c.print("for the index, write `for {s} in (0..<{s}.len()).reversed() {{`; for a pass count, increment a counter in the body", .{ n.text, run_text }));
    };
    const misnamed = (reversed and x.position != null) or (found != null and chunk == null and !reversed and !go and try loopNames(c, f, x, text_, .list));
    const item_type: Type = if (found) |l| (if (chunk != null) try c.table.list.slice(l.item) else l.item) else .err;
    const p = try c.pathOf(list_e);
    const lies = try itemsWithin(c, list_e, p);
    const other: ?[]const u8 = if (x.position) |n| n.text else null;
    // If there's no list item type or the names are in the wrong order, declare error-typed
    // locals instead of loop bindings so their uses don't get secondary errors.
    if (misnamed or found == null) for ([_]?ast.Name{ x.position, x.item }) |m| if (m) |n| if (!std.mem.eql(u8, n.text, "_")) {
        const i = try c.declare(n, .err, true, .local);
        if (untyped) |d| if (n.start == x.item.start) try literal_uses.bind(c, i, .{ .diag = d, .literal = header });
    };
    const item = if (misnamed or found == null) null else try loopName(c, x.item, item_type, text_, .item, if (chunk != null) null else other, lies);
    if (item) |k| c.locals.items[k].loop.literal_item = literal;
    const mut_item = x.mut != null;
    if (item) |k| if (chunk != null or mut_item) {
        const l = &c.locals.items[k];
        l.loop.each = .{ .mut = mut_item, .run = chunk != null, .list = lp, .loop = c.loop.flows.items.len, .at = list_e.start };
        // The item of a `for x in mut xs` is a place in the list, changed as a `mut` parameter
        // is: no view, but a change through it ends the views of the list's items.
        if (mut_item) {
            l.mutable = true;
            l.mut_param = true;
            l.views.within = &.{};
            var item_path = lp;
            item_path.fields = try std.mem.concat(c.arena, []const u8, &.{ lp.fields, &.{item_step} });
            l.views.holds = try c.withPlace(lies, item_path);
            l.views.origin = .{ .path = if (chunk == null) item_path else lp, .exact = chunk == null };
            l.views.owner_fix = "";
        }
    };
    var index: ?u32 = null;
    if (x.position) |n| if (chunk == null and !misnamed and found != null) {
        index = try loopName(c, n, .usize, text_, .index, x.item.text, lies);
    };
    // The list, and what it holds when it is a view or a writable `let`: the
    // owner of the view, or the place named. A `let` declared without a value holds
    // only what the paths here gave it.
    if (p.local != null and found != null) try c.loop.frozen.append(c.arena, .{ .path = p, .list = text_, .at = f.start, .over = .list, .read_only_list = !mut_item });
    const held = if (p.local) |i| (if (c.locals.items[i].once) c.viewsHere(i) else c.locals.items[i].views.holds) else lies;
    if (!literal and found != null) for (held) |w| if (w == .place) try c.loop.frozen.append(c.arena, .{ .path = w.place, .list = text_, .at = f.start, .over = .list, .held = true, .read_only_list = !mut_item });
    // The list may be empty, and the loop then assigns nothing.
    try c.exitLoop(br, .zero);
    const changes = c.spawn.change_log.items.len;
    const body = (try repeat(c, f, br, null)).body;
    if (map_loop) {
        const before = c.diags.items.items.len;
        try mapLoop(c, f, x, list.type, x.mut == null and mapChanged(c, changes, p, map_backing));
        if (go) try goReported(c, before, f, x);
    }
    const l = found orelse return null;
    if (x.mut != null and !borrowed) return null;
    // A place a call hands out, `for x in mut grid->row(3).cells`: the call is made where the
    // loop starts.
    const checked_list = try c.madeAt(lp.local, list);
    return .{ .each = .{ .item = item, .list = checked_list, .items = l.items, .count = l.count, .body = body, .index = index, .chunk = chunk, .reversed = reversed, .loc = c.loc(if (chunk != null) header.kind.method_call.name.start else list_e.start) } };
}

/// Checks a loop over an iterator, `for x in c.name(args)`, whose header `first`, the call, is
/// checked: the receiver and arguments are worked out once and held to the loop's end
/// (see `frozen`). A writable twin holds its receiver exclusively and binds `x` to the
/// yielded place for the pass. Otherwise `x` is a view of what `in` names, or with no `in`
/// an owner dropped at the pass's end unless moved. `for i, x in …` counts from 0.
/// Null after an error; the body is still checked.
fn iterate(c: *Checker, f: ast.For, x: ast.For.Each, first: *C.Expr, br: *Branches) !?C.Stmt {
    const header = stripParens(x.items);
    const call = first.kind.call;
    const sig = c.table.sigAt(call.func).*;
    const text_ = c.source(header);
    const mut_item = sig.twin;
    var ok = true;
    if (mut_item != (x.mut != null)) {
        ok = false;
        const pos = if (x.position) |n| try c.print("{s}, ", .{n.text}) else "";
        const lead = try c.print("for {s}{s} in ", .{ pos, x.item.text });
        if (mut_item) {
            try c.reportEdit(header.start, "loop-mut", try c.print("`{s}` yields writable places, so the loop must borrow its receiver with `mut` to its end", .{text_}), .{
                .start = f.start,
                .end = x.items.end,
                .text = try c.print("{s}mut {s}", .{ lead, text_ }),
            });
        } else {
            const twin = if (sig.pair) |k| c.table.sigAt(k).* else null;
            if (twin) |t| {
                const m = header.kind.method_call;
                const changed = try c.print("{s}->{s}", .{ c.source(m.object), c.src.text[m.name.start..header.end] });
                try c.reportEdit(x.mut.?, "loop-mut", try c.print("`{s}` reads its items: its writable twin `{s}` yields the places the loop can change", .{ text_, try c.named(t) }), .{
                    .start = f.start,
                    .end = x.items.end,
                    .text = try c.print("{s}mut {s}", .{ lead, changed }),
                });
            } else {
                try c.reportEdit(x.mut.?, "loop-mut", try c.print("the items of `{s}` are given by an iterator, which reads what it walks, so `mut` has nothing to change", .{text_}), .{
                    .start = f.start,
                    .end = x.items.end,
                    .text = try c.print("{s}{s}", .{ lead, text_ }),
                    .note = if (first.type == .string) "; to change the text, build a new string in the loop's body" else "",
                });
            }
        }
    }
    // `for i, x in c.name()` counts the passes from 0, and `for i, _ in …` the passes alone.
    const misnamed = ok and try loopNames(c, f, x, text_, .counted);
    if (misnamed) {
        ok = false;
        for ([_]?ast.Name{ x.position, x.item }) |m| if (m) |n| if (!std.mem.eql(u8, n.text, "_")) {
            _ = try c.declare(n, .err, true, .local);
        };
    }
    // The locals the body reaches, as they are before the loop: C's body is a function of
    // its own, given their addresses.
    const first_local: u32 = @intCast(c.locals.items.len);
    // The receiver and the arguments, as written, by parameter.
    // `c.name(args)`, `name(args)`, `module::name(args)` or `T.name(args)`.
    const object: ?*const ast.Expr, const args = switch (header.kind) {
        .method_call => |m| .{ if (sig.on_value and !sig.misdeclared) m.object else null, m.args },
        inline .call, .path_call => |m| .{ null, m.args },
        else => unreachable,
    };
    const written = try c.arena.alloc(*const ast.Expr, args.len + @intFromBool(object != null));
    if (object) |o| written[0] = o;
    @memcpy(written[written.len - args.len ..], args);
    const lies: []const Within = if (sig.view) |k| try c.withinOf(written[k]) else &.{};
    var item: ?u32 = null;
    if (!misnamed and !std.mem.eql(u8, x.item.text, "_")) {
        const i = try c.declare(x.item, first.type, false, .local);
        const l = &c.locals.items[i];
        l.loop.in_header = true;
        l.loop.item = text_;
        l.loop.role = .yielded;
        l.loop.other = if (x.position) |n| n.text else null;
        if (mut_item) {
            const receiver = object.?;
            const path = try c.pathOf(receiver);
            const m = header.kind.method_call;
            // `unchanged-mut` names the equivalent read-only walk in its fix.
            l.loop.item = try c.print("{s}.{s}", .{ c.source(m.object), c.src.text[m.name.start..header.end] });
            l.loop.each = .{ .mut = true, .run = false, .list = path, .loop = c.loop.flows.items.len, .at = receiver.start, .distinct = false };
            l.mutable = true;
            l.mut_param = true;
            l.views.holds = try c.withPlace(lies, path);
        } else if (sig.view != null and c.viewType(first.type)) {
            l.views.within = lies;
            l.views.holds = lies;
            l.views.owner_fix = if (try c.copyOf(x.item.text, first.type)) |copy| try c.print("let {s}_owned = {s}", .{ x.item.text, copy }) else "";
        }
        item = i;
    }
    // The count, a `usize` the loop keeps, not the iterator.
    const index = if (misnamed) null else if (x.position) |n| try loopName(c, n, .usize, text_, .index, x.item.text, &.{}) else null;
    // The receiver and the arguments, including view backing and the places an
    // anonymous function argument reads on resume, can't change while the loop runs.
    const frozen = c.loop.frozen.items.len;
    defer c.loop.frozen.shrinkRetainingCapacity(frozen);
    for (written, call.args, 0..) |r, arg, k| {
        if (arg.kind == .anon) {
            for (try @import("functions.zig").anonHeld(c, c.anons.items[arg.kind.anon])) |h| {
                try c.loop.frozen.append(c.arena, .{ .path = h.path, .list = text_, .at = f.start, .over = .iterated, .capture = h.capture });
            }
            continue;
        }
        const p = try c.pathOf(r);
        const exclusive = mut_item and k == 0;
        if (p.local != null) try c.loop.frozen.append(c.arena, .{ .path = p, .list = text_, .at = f.start, .over = .iterated, .exclusive = exclusive });
        const held = if (exclusive) try c.withPlace(try c.withinOf(r), p) else try c.withinOf(r);
        for (held) |w| if (w == .place and (exclusive or !w.place.holds(p))) try c.loop.frozen.append(c.arena, .{ .path = w.place, .list = text_, .at = f.start, .over = .iterated, .held = true, .exclusive = exclusive });
    }
    // The iterator may give no item, and the loop then assigns nothing.
    try c.exitLoop(br, .zero);
    const outer_fresh = c.loop.fresh;
    defer c.loop.fresh = outer_fresh;
    if (item) |i| if (sig.view == null) {
        c.loop.fresh = .{ .at = f.start, .local = i };
    };
    const occurrence = c.outline_count;
    c.outline_count = 0;
    defer c.outline_count = occurrence + 1;
    const pass = try repeat(c, f, br, null);
    if (!ok) return null;
    const captures = try @import("iterator_captures.zig").collect(c, pass.before[0..first_local], pass.body);
    var checked_call = call;
    if (c.table.export_facts) checked_call.facts_result = first.type;
    return .{ .iterate = .{ .occurrence = occurrence, .call = checked_call, .item = item, .index = index, .first = first_local, .captures = captures, .body = pass.body, .item_loc = c.loc(x.item.start) } };
}

/// What the items of `items`, the list a loop is over, at the path `p`, lie in: what
/// the list lies in when it is a view, a writable `let` or another loop's item,
/// or a part of one; else the list itself, which holds all of them; or for a value
/// that nothing names, that value (see `withinOf`).
fn itemsWithin(c: *Checker, items: *const ast.Expr, p: Path) ![]const Within {
    const i = p.local orelse return c.withinOf(items);
    const l = c.locals.items[i];
    if (l.views.within.len > 0) {
        const ws = c.viewsHere(i);
        if (ws.len > 0) return ws;
    }
    if (l.views.lies.len > 0) return l.views.lies;
    return c.arena.dupe(Within, &.{.{ .place = .{ .local = i, .fields = try std.mem.concat(c.arena, []const u8, &.{ p.fields, &.{item_step} }), .text = p.text } }});
}

/// Declares `name`, bound by a loop over `list`, written `text_`, as `role`; `other` is
/// the header's other name. Null for `_`. A value or an item that moves, and a key, are
/// views of what the items lie in, `lies`, which they can't leave.
fn loopName(c: *Checker, name: ast.Name, t: Type, text_: []const u8, role: ItemRole, other: ?[]const u8, lies: []const Within) !?u32 {
    if (std.mem.eql(u8, name.text, "_")) return null;
    const i = try c.declare(name, t, false, .local);
    c.locals.items[i].loop.in_header = true;
    c.locals.items[i].loop.item = text_;
    c.locals.items[i].loop.role = role;
    c.locals.items[i].loop.other = other;
    if (c.viewType(t)) {
        c.locals.items[i].views.within = lies;
        c.locals.items[i].views.holds = lies;
        c.locals.items[i].views.owner_fix = if (try c.copyOf(name.text, t)) |copy| try c.print("let {s}_owned = {s}", .{ name.text, copy }) else "";
    }
    return i;
}

/// Unlike a named array, a literal is not a place `for … in mut` can change.
/// To change a copy, name it in the body; to change the array, give it its own items first.
pub fn literalItemChangeFix(c: *Checker, l: Checker.LocalDecl, whole_write: bool) ![]const u8 {
    const copy = if (c.table.list.sliceItem(l.type) == null) try c.copyOf(l.name, l.type) else null;
    if (copy) |text_| {
        const local = try c.freshNamed(try c.print("{s}_copy", .{l.name}));
        return c.print("in the loop, write `var {s} = {s}` and use `{s}` instead of `{s}`{s}", .{ local, text_, local, l.name, if (whole_write) ", without `.*` on the assignment" else "" });
    }
    return c.print("put the items in a `var` array of its own, then iterate over that array with `mut`", .{});
}

const LoopNames = enum { list, counted };

/// Reports the names of `for i, x in xs` in the wrong order: the position comes first. A
/// second name of this loop's position, `i`, is taken for one, as in Zig's and Odin's
/// `|x, i|`. `for i, _ in xs` is a range loop, except when counting iterator passes, and
/// `for _, x in xs` is a loop with one name.
fn loopNames(c: *Checker, f: ast.For, x: ast.For.Each, text_: []const u8, form: LoopNames) !bool {
    const at = f.start;
    const name = x.item.text;
    const mut = if (x.mut != null) "mut " else "";
    const first = x.position orelse return false;
    if (form == .counted and std.mem.eql(u8, name, "_")) return false;
    // `for mut x, i in xs`: `loop-mut`'s fix swaps the names as it moves the `mut`.
    if (x.mut != null and x.mut.? < first.start and indexSecond(first.text, name)) return true;
    if (isPositionName(name)) {
        const message = try c.print("`{s}` names the item here, and reads as the index: in a loop the index comes first, and its item second", .{name});
        // A first `_` asks for the positions or count alone. A first name of the position too would
        // get this error the other way once swapped, so the item is renamed.
        if (std.mem.eql(u8, first.text, "_")) {
            const fix = if (form == .list) try c.print("for {s} in 0..<{s}.len()", .{ name, text_ }) else try c.print("for {s}, _ in {s}", .{ name, text_ });
            const note = switch (form) {
                .list => ", for the indices alone",
                .counted => ", for the count alone",
            };
            const edit: Checker.Edit = .{ .start = at, .end = x.items.end, .text = fix, .note = note };
            try c.reportEdit(x.item.start, "loop-order", message, edit);
        } else if (isPositionName(first.text)) {
            try c.report(x.item.start, "loop-order", message, try c.print("give the item a name that doesn't read as an index, as in `for {s}, {s} in {s}`: `{s}` reads as one too", .{ first.text, try c.freshNamed("x"), text_, first.text }));
        } else {
            try c.reportEdit(x.item.start, "loop-order", message, .{ .start = at, .end = x.items.end, .text = try c.print("for {s}, {s} in {s}{s}", .{ name, first.text, mut, text_ }) });
        }
        return true;
    }
    if (std.mem.eql(u8, first.text, "_")) {
        try c.report(first.start, "loop-position", "`_` binds no index, so the first name adds nothing", try c.print("write `for {s} in {s}{s}`", .{ name, mut, text_ }));
        return false;
    }
    if (std.mem.eql(u8, name, "_")) {
        try c.reportEdit(first.start, "index-loop", try c.print("`for {s}, _ in {s}` reads no item, only the index, which a range counts", .{ first.text, text_ }), .{ .start = at, .end = x.items.end, .text = try c.print("for {s} in 0..<{s}.len()", .{ first.text, text_ }) });
    }
    return false;
}

/// `.entries()` holds the receiver and its backing places until the loop ends (see `iterate`).
/// Use changes recorded while checking the original body, not a trial of the edit.
fn mapChanged(c: *const Checker, start: usize, receiver: Path, backing: []const Within) bool {
    for (c.spawn.change_log.items[start..]) |ch| {
        if (ch.how == null) continue;
        if (receiver.holds(ch.path) or ch.path.holds(receiver)) return true;
        for (backing) |w| if (w == .place and (w.place.holds(ch.path) or ch.path.holds(w.place))) return true;
    }
    return false;
}

/// The message of Go's `for i, x := range xs` (`x.go_range`), with `then`, why the loop
/// Kova writes is what it is, after it.
fn goRangeMessage(c: *Checker, x: ast.For.Each, then: []const u8) ![]const u8 {
    const bare = x.item.start == x.go_range.?;
    return c.print("there is no {s} in a `for`: {s}", .{ if (bare) "`range`" else "`:= range`", then });
}

/// Reports Go's `for i, x := range xs` (`x.go_range`), its names as Go means them, over
/// `over`, the items of a list as written, or an iterator (`list` false): one name over a
/// list is its index. A reversed walk of a list, `run.reversed()` or Go's
/// `slices.Backward(run)`, gives its items alone, so the index and the item are words.
fn goRange(c: *Checker, f: ast.For, x: ast.For.Each, over: []const u8, run: ?[]const u8, list: bool) !void {
    const position = if (x.position) |n| bindsName(n) else null;
    const item = bindsName(x.item);
    const message = try goRangeMessage(c, x, "a loop names what it binds before `in`, the index first, then the item");
    if (list) if (position) |i| {
        if (item != null and run != null) return c.report(x.go_range.?, "range-loop", message, try c.print("write `for {s} in (0..<{s}.len()).reversed()`, and `{s}[{s}]` for `{s}`", .{ i, run.?, run.?, i, item.? }));
        if (item == null) return c.reportEdit(x.go_range.?, "range-loop", message, .{ .start = f.start, .end = x.items.end, .text = if (run) |r|
            try c.print("for {s} in (0..<{s}.len()).reversed()", .{ i, r })
        else
            try c.print("for {s} in 0..<{s}.len()", .{ i, over }) });
    };
    const names = if (position) |i| try c.print("{s}, {s}", .{ i, item orelse "_" }) else item orelse "_";
    try c.reportEdit(x.go_range.?, "range-loop", message, .{ .start = f.start, .end = x.items.end, .text = try c.print("for {s} in {s}", .{ names, over }) });
}

/// The name a loop binds, null for `_`.
fn bindsName(n: ast.Name) ?[]const u8 {
    return if (std.mem.eql(u8, n.text, "_")) null else n.text;
}

/// Gives the errors from `before` on, those of Go's `for i, x := range xs` (`x.go_range`)
/// over what is no list, the name and the words of Go's loop. An edit that leaves the
/// `:= range` as written is dropped: its words say what to write.
fn goReported(c: *Checker, before: usize, f: ast.For, x: ast.For.Each) !void {
    for (c.diags.items.items[before..]) |*d| {
        d.name = "range-loop";
        d.message = try goRangeMessage(c, x, d.message);
        const whole = for (d.edit) |piece| {
            if (piece.file == null and piece.start <= f.start and piece.end > x.go_range.?) break true;
        } else false;
        if (!whole) d.edit = &.{};
    }
}

fn notIterableMessage(c: *Checker, text_: []const u8, t: Type) ![]const u8 {
    return c.print("`{s}` is {f}, and a `for` loops over the items of an array, a `List` or a slice, counts over a range, or names an iterator after `in`", .{ text_, diag.an(try c.tn(t)) });
}

/// Reports the loop `f`, `for x in items`, where `items` is of type `t`, which is no list.
fn notIterable(c: *Checker, f: ast.For, x: ast.For.Each, t: Type) !void {
    const text_ = c.source(stripParens(x.items));
    if (t.isOptional()) return c.optionalUse(x.items, t, "its items can't be looped over", .{ try c.print("write `for {s} in ", .{x.item.text}), "`" }, false);
    // Go's `for i, r := range s`: `i` the index, as one name over a string is.
    if (t == .string and x.go_range != null) {
        const message = try c.print("a loop over `{s}`, a `String`, says whether it walks its bytes or its code points, and Go's walks its code points", .{text_});
        return habits.utf8.goRangeFix(c, x.items.start, message, f.start, x.items.end, text_, if (x.position) |n| bindsName(n) else null, bindsName(x.item));
    }
    if (t == .string) return c.report(x.items.start, "not-iterable", try c.print("a loop over `{s}`, a `String`, doesn't say whether it is over its bytes or its code points", .{text_}), try habits.utf8.stringLoopFix(c, text_));
    const message = try notIterableMessage(c, text_, t);
    if (c.table.list.setOf(t) != null) {
        if (x.mut != null) return c.report(x.items.start, "not-iterable", message, try c.print("an item of a set can't change in place, as the set finds it by its hash: loop with `for {s} in {s}.items() {{`, add each item, changed, to a new set, and after the loop replace the old one", .{ x.item.text, text_ }));
        const note = if (x.position != null) ", whose first name counts the passes" else "";
        // Go's `for x := range s` writes the whole header.
        if (x.go_range != null) return c.reportEdit(x.items.start, "not-iterable", message, .{ .start = f.start, .end = x.items.end, .text = try c.print("for {s}{s}{s} in {s}.items()", .{ if (x.position) |n| n.text else "", if (x.position != null) ", " else "", x.item.text, text_ }), .lead = "loop over its items, read in place: write ", .note = note });
        return c.reportEdit(x.items.start, "not-iterable", message, .{ .start = x.items.start, .end = x.items.end, .text = try c.print("{s}.items()", .{text_}), .lead = "loop over its items, read in place: write ", .note = note });
    }
    const receiver = if (t.namedIndex()) |k| c.channelKind(k) == .receiver else false;
    if (receiver) {
        // A loop that binds nothing tests what it receives for null.
        const head = if (std.mem.eql(u8, x.item.text, "_"))
            try c.print("for {s}.receive({s}) != null", .{ text_, c.waitCapability() })
        else
            try c.print("for let {s} = {s}.receive({s})", .{ x.item.text, text_, c.waitCapability() });
        return c.reportEdit(x.items.start, "not-iterable", message, .{ .start = f.start, .end = x.items.end, .text = head, .lead = "receive until null: write " });
    }
    // Go's `for i := range n` counts.
    if (x.go_range != null and t.isInt()) return c.reportEdit(x.items.start, "not-iterable", message, .{ .start = f.start, .end = x.items.end, .text = try c.print("for {s} in 0..<{s}", .{ x.item.text, try c.boundText(x.items) }), .lead = "count with a range: write " });
    // A type of the module: the loop is over the list or the map it holds, or its own
    // position, stepped in a `for let`.
    const ours: ?u32 = if (t.namedIndex()) |s| (if (c.table.typeAt(s).src.in_std) null else s) else null;
    const held: ?[]const u8 = if (ours) |s| for (c.table.typeAt(s).fields) |fl| {
        if (c.table.list.listOf(fl.type) != null) break try c.print("for {s} in {s}.{s}", .{ x.item.text, text_, fl.name });
        if (c.table.list.setOf(fl.type) != null) break try c.print("for {s} in {s}.{s}.items()", .{ x.item.text, text_, fl.name });
        if (c.table.list.mapOf(fl.type) != null) break try c.print("for e in {s}.{s}.entries()", .{ text_, fl.name });
    } else null else null;
    // Its iterators, each named after `in`.
    var walks: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    if (ours) |s| for (0..c.table.sigScanEnd()) |candidate| {
        const sig = c.table.sigAt(candidate).*;
        if (!sig.iterator or !sig.on_value or sig.misdeclared or sig.owner != s) continue;
        // Three at most, then the rest by a word.
        if (count == 3) {
            try walks.appendSlice(c.arena, ", or another of its iterators");
            break;
        }
        try walks.print(c.arena, "{s}`for {s} in {s}.{s}({s}) {{`", .{ if (count == 0) "" else ", or ", x.item.text, text_, sig.short, if (sig.params.len > 1) "…" else "" });
        count += 1;
    };
    const fix = if (count > 0)
        try c.print("loop over one of its iterators, named after `in`: {s}", .{walks.items})
    else if (c.table.list.handleMapOf(t) != null)
        try c.print("loop over its entries, `for e in {s}.entries() {{`, each its handle and its value, `e.handle` and `e.value`, read in place", .{text_})
    else if (t.isInt())
        try c.print("count with a range, as in `for {s} in 0..<{s} {{`", .{ x.item.text, try c.boundText(x.items) })
    else if (t.isVector())
        try c.print("work on all the lanes at once, as `{s}.sum()`; or store them in an array, `{s}.store(mut lanes)` with `var lanes: [{d}]{s} = …`, and loop over that", .{ text_, text_, t.laneCount(), @tagName(t.lane()) })
    else if (t.isMask())
        try c.print("read it with `{s}.any()`, `{s}.all()`, `{s}.count()` or `{s}.first()`", .{ text_, text_, text_, text_ })
    else if (held) |loop|
        try c.print("loop over what it holds, as in `{s} {{`", .{loop})
    else if (ours) |s|
        try stepFix(c, s, t, x.item.text, text_)
    else
        try c.print("loop over a `List`, or count with a range, as in `for {s} in 0..<n {{`", .{x.item.text});
    try c.report(x.items.start, "not-iterable", message, fix);
}

/// Reports `f`, `for k, v in m`, `for _, v in m`, `for k, _ in m` or `for e in m` over a
/// `Map`: a map names its walk, `for e in m.entries()`, each `e.key` and `e.value`.
/// The edit substitutes these fields for read-only key and value bindings, or keeps a
/// single name read as an entry. Changes to the map or bindings need advice, not an edit.
fn mapLoop(c: *Checker, f: ast.For, x: ast.For.Each, t: Type, receiver_changed: bool) !void {
    const text_ = c.source(stripParens(x.items));
    const message = try notIterableMessage(c, text_, t);
    const header: Checker.Edit = .{ .start = f.start, .end = x.items.end, .text = "" };
    const lead = "loop over its entries, each `e.key` and `e.value`, read in place: write ";
    const words = try c.print("loop over its entries, `for e in {s}.entries() {{`, each `e.key` and `e.value`, read in place", .{text_});
    if (x.mut != null) return c.report(x.items.start, "not-iterable", message, try c.print("{s}; a value is changed through its key, `{s}->at(e.key)`, after the loop, since a map can't change while a loop reads it", .{ words, text_ }));
    if (receiver_changed) return c.report(x.items.start, "not-iterable", message, try c.print("{s}; the map is borrowed until the loop ends, so keep what the changes need in a separate list and make the changes after the loop", .{words}));
    const key: ?[]const u8 = if (x.position) |n| (if (std.mem.eql(u8, n.text, "_")) null else n.text) else null;
    const value: ?[]const u8 = if (std.mem.eql(u8, x.item.text, "_")) null else x.item.text;
    var uses: EntryUses = .{ .names = .{ key, value }, .arena = c.arena, .single = x.position == null };
    try ast.walk(f.body, &uses);
    if (uses.changed) return c.report(x.items.start, "not-iterable", message, try c.print("entries are read-only: for a local change, walk `for e in {s}.entries() {{` and copy `e.key` or `e.value` into a `var` (use `.clone()` if needed); to update values in a writable map, use `for v in mut {s}->values() {{`, assigning the whole value with `v.* = …`; to replace a key, remove the old key and insert the new one after the loop", .{ text_, text_ }));
    if (uses.single) {
        // One name: read as an entry, it is one; `_` counts the entries.
        if (value == null or uses.reads_entry) {
            var edit = header;
            edit.text = try c.print("for {s} in {s}.entries()", .{ x.item.text, text_ });
            edit.lead = "loop over its entries, read in place: write ";
            return c.reportEdit(x.items.start, "not-iterable", message, edit);
        }
        return c.report(x.items.start, "not-iterable", message, try c.print("{s}; then `e.key` for `{s}` where it means the key, `e.value` where it means the value", .{ words, value.? }));
    }
    // A second name that reads as the key, as `for v, k in m`, may be the writer's order or
    // a swap: which part each names isn't sure.
    if (value) |v| if (std.mem.eql(u8, v, "k") or std.mem.eql(u8, v, "key")) {
        return c.report(x.items.start, "not-iterable", message, try c.print("{s}; `{s}` reads as the key, and a loop's first name was its key: `e.key` for the one meant as the key, `e.value` for the other", .{ words, v }));
    };
    if (uses.anon) return c.report(x.items.start, "not-iterable", message, try c.print("{s}; then {s}{s}{s} in the body, but not in the anonymous function that names it again", .{
        words,
        if (key) |k| try c.print("`e.key` for `{s}`", .{k}) else "",
        if (key != null and value != null) " and " else "",
        if (value) |v| try c.print("`e.value` for `{s}`", .{v}) else "",
    }));
    // An entry the body never reads is `_`.
    const e = if (uses.found.items.len == 0) "_" else try entryName(c);
    var edit = header;
    edit.text = try c.print("for {s} in {s}.entries()", .{ e, text_ });
    edit.lead = lead;
    var pieces: std.ArrayList(diag.Piece) = .empty;
    for (uses.found.items) |u| try pieces.append(c.arena, .{ .start = u.start, .end = u.end, .text = try c.print("{s}.{s}", .{ e, if (key != null and std.mem.eql(u8, c.source(u), key.?)) "key" else "value" }) });
    edit.also = pieces.items;
    if (pieces.items.len > 0) edit.note = try c.print(", then {s}{s}{s} in the body", .{
        if (key) |k| try c.print("`{s}.key` for `{s}`", .{ e, k }) else "",
        if (key != null and value != null) " and " else "",
        if (value) |v| try c.print("`{s}.value` for `{s}`", .{ e, v }) else "",
    });
    try c.reportEdit(x.items.start, "not-iterable", message, edit);
}

/// Uses of a map loop's bindings. A read can use an entry field directly;
/// a write might mean updating a local copy or the map itself.
const EntryUses = struct {
    names: [2]?[]const u8,
    arena: Allocator,
    single: bool,
    found: std.ArrayList(*const ast.Expr) = .empty,
    changed: bool = false,
    reads_entry: bool = false,
    anon: bool = false,

    fn binds(w: *const EntryUses, name: []const u8) bool {
        for (w.names) |m| if (m) |bound| if (std.mem.eql(u8, name, bound)) return true;
        return false;
    }

    fn changes(w: *EntryUses, place: *const ast.Expr) void {
        const root = @import("views.zig").partRoot(place.wholeWrite() orelse place);
        if (root.kind == .name and w.binds(root.kind.name)) w.changed = true;
    }

    pub fn assign(w: *EntryUses, a: ast.Assign) error{OutOfMemory}!void {
        w.changes(a.target);
        try ast.walk(a.target, w);
        try ast.walk(a.value, w);
    }

    pub fn expr(w: *EntryUses, e: *const ast.Expr) error{OutOfMemory}!void {
        if (w.changed) return;
        switch (e.kind) {
            .name => |n| if (!w.single and w.binds(n)) try w.found.append(w.arena, e),
            .field => |f| if (w.single) {
                const object = stripParens(f.object);
                if (object.kind == .name and w.binds(object.kind.name) and (std.mem.eql(u8, f.name.text, "key") or std.mem.eql(u8, f.name.text, "value"))) w.reads_entry = true;
            },
            .borrow_mut => |inner| w.changes(inner),
            .method_call => |call| if (call.arrow) w.changes(call.object),
            .anon => |a| for (a.params) |p| if (w.binds(p.name.text)) {
                w.anon = true;
                return;
            },
            else => {},
        }
        try e.children(w);
    }
};

/// A name for the entry of a loop over a map: `e`, or the first of `entry`, `e2`, … free
/// here (`Checker.nameFree`).
fn entryName(c: *Checker) ![]const u8 {
    var k: u32 = 0;
    while (true) : (k += 1) {
        const name = switch (k) {
            0 => "e",
            1 => "entry",
            else => try c.print("e{d}", .{k}),
        };
        if (c.nameFree(name, &.{})) return name;
    }
}

/// The fix of `for item in c`, `c` of the module's type `t`, numbered `s`, which holds no
/// list or map: a position stepped by a function of `s` in a `for let`, the one `s` has if
/// it has one, `fn (t: T).f(at: mut P) ?V in t`, started where a function of `s` gives a
/// `P`; or, for a position itself, its `fn (at: mut T)->f() ?V`.
fn stepFix(c: *Checker, s: u32, t: Type, item: []const u8, text_: []const u8) ![]const u8 {
    const type_name = try c.tn(t);
    const types = c.table.types();
    const decl = infoAt(types, s).decl(s);
    for (0..c.table.sigScanEnd()) |candidate| {
        const sig = c.table.sigAt(candidate).*;
        const of = sig.attachedTo() orelse continue;
        if (infoAt(types, of).decl(of) != decl or !sig.on_value) continue;
        const ret = sig.ret orelse continue;
        if (!ret.isOptional() or ret.isUnion()) continue;
        // A position of its own, as Rust's iterator of plain data: `->next()` steps it.
        // A local that may change is stepped where it is: `s->pop()` drains `s`.
        const place = if (c.findLocal(text_)) |k| c.locals.items[k].mutable or c.locals.items[k].mut_param else false;
        if (sig.params.len == 1 and sig.params[0].mut and place) return c.print("step it with `{s}` in a `for let`: `for let {s} = {s}->{s}() {{`", .{ sig.short, item, text_, sig.short });
        if (sig.params.len == 1 and sig.params[0].mut) return c.print("step it with `{s}` in a `for let`: `var at = {s}`, then `for let {s} = at->{s}() {{`", .{ sig.short, text_, item, sig.short });
        if (sig.params.len != 2 or !sig.params[1].mut) continue;
        const pos = sig.params[1].type;
        const start = for (0..c.table.sigScanEnd()) |other_id| {
            const first = c.table.sigAt(other_id).*;
            const by = first.attachedTo() orelse continue;
            if (infoAt(types, by).decl(by) == decl and first.on_value and first.params.len == 1 and first.ret != null and first.ret.? == pos) break try c.print("{s}.{s}()", .{ text_, first.short });
        } else "…";
        return c.print("walk it with a position, stepped by `{s}` in a `for let`: `var at = {s}`, then `for let {s} = {s}.{s}(mut at) {{`", .{ sig.short, start, item, text_, sig.short });
    }
    return c.print("walk it with a position of plain data, as an index or a handle, and a function of `{s}` that steps it, as `fn (t: {s}).next(at: mut Pos) ?V in t`, null at the end; then `var at = …` and `for let {s} = {s}.next(mut at) {{`", .{ type_name, type_name, item, text_ });
}

/// Whether a range counts in `t`: an integer type, or a type parameter under
/// `std::Integer`, whose every instance counts as its type does.
pub fn counts(c: *Checker, t: Type) bool {
    return numeric.isInt(c.table.types(), t);
}

/// Reports a bound of a range that is not an integer.
fn boundOk(c: *Checker, e: *const ast.Expr, bound: *const C.Expr) !bool {
    if (bound.type == .err or counts(c, bound.type)) return true;
    if (bound.type.isFloat()) {
        try floatRange(c, e, try c.print("{f}", .{diag.an(try c.tn(bound.type))}));
        return false;
    }
    if (bound.type.isOptional()) {
        try c.optionalUse(e, bound.type, "it can't be a bound of a range", .{ "write `for i in 0..<", " {`" }, false);
        return false;
    }
    // A type parameter's value, under no constraint that admits integers alone.
    if (c.isParam(bound.type)) {
        const p = try c.tn(bound.type);
        const s = numeric.setOf(c.table.types(), bound.type);
        const under = if (s.count() > 0) try c.print(" under `{s}`", .{try numeric.spelled(c, s)}) else ", a type parameter";
        if (s.contains(.float)) {
            try c.report(e.start, "range-type", try c.print("a range counts integers, so a bound can't be {f}{s}", .{ diag.an(p), under }), try c.print("count with an integer and convert it in the body, as in `for i in 0..<10 {{` and `let x = {s}(i) / 10.0`; a range counts in a `{s}` under `std::Integer`", .{ p, p }));
            return false;
        }
        const to = try numeric.integerOf(c, s);
        const instead = if (s.count() > 0) try c.print(" in place of `{s}`", .{try numeric.spelled(c, s)}) else "";
        try c.report(e.start, "range-type", try c.print("a range counts integers, so a bound can't be {f}{s}{s}", .{ diag.an(p), under, if (s.count() > 0) ", which admits floats" else "" }), try c.print("constrain `{s}` by `{s}`{s}, as in `{s}: {s}`: a range then counts in `{s}`", .{ p, to, instead, p, to, p }));
        return false;
    }
    try c.report(e.start, "range-type", try c.print("a range counts integers, so a bound can't be {f}", .{diag.an(try c.tn(bound.type))}), "give both bounds one integer type, as in `0..<n`");
    return false;
}

/// Reports `e`, a bound of a range that is a float, `what`.
fn floatRange(c: *Checker, e: *const ast.Expr, what: []const u8) !void {
    try c.report(e.start, "range-type", try c.print("a range counts integers, so a bound can't be {s}", .{what}), "count with an integer and convert it in the body, as in `for i in 0..<10 {` and `let x = f64(i) / 10`");
}
