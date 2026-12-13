//! Moves and ownership: state save and restore, moving values and parts, coercion, copy fixes,
//! moved-value errors.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const optionalHandle = @import("exports.zig").optionalHandle;
const c_callbacks = @import("c_callbacks.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const typed_locals = @import("typed_locals.zig");
const Checker = @import("../checker.zig").Checker;
const Binding = @import("../checker.zig").Checker.Binding;
const writable = @import("../checker.zig").Checker.writable;
const Flow = @import("flow.zig").Flow;
const item_step = @import("flow.zig").item_step;
const State = @import("flow.zig").State;
const Tests = @import("flow.zig").Tests;
const Unset = @import("flow.zig").Unset;
const joinStates = @import("flow.zig").joinStates;
const anon_read = @import("functions.zig").anon_read;
const classifyPlain = @import("helpers.zig").classifyPlain;
const isNameByte = @import("helpers.zig").isNameByte;
const meets = @import("helpers.zig").meets;
const startsWith = @import("helpers.zig").startsWith;
const stripParens = @import("helpers.zig").stripParens;
const ownMark = @import("helpers.zig").ownMark;
const pastOwn = @import("helpers.zig").pastOwn;
const valueName = @import("helpers.zig").valueName;
const unmetFixIn = @import("interfaces.zig").unmetFixIn;
const threadFix = @import("interfaces.zig").threadFix;
const plainWhy = @import("interfaces.zig").plainWhy;
const Signature = @import("tables.zig").Signature;
const modeWord = @import("tables.zig").modeWord;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;

/// What `Checker` holds about moves: `c.ownership`.
pub const CheckerState = struct {
    /// The moves whose later use has had its error, by the offset of the move and the
    /// local moved (see `moveKey`).
    reported_moves: std.ArrayList(u64) = .empty,
    /// The fields read through the name being checked, set by the outermost read of a
    /// field whose value is a local's, as `line.from.x`: a use of that part of the local.
    reading: ?[]const []const u8 = null,
    /// `own` written before a whole call, as `own draft.finish(io)`, while the call is
    /// checked: a call that takes the value it is made on with `own`
    /// reports the word's place (`own-call`) and sets `own_call_reported`.
    own_call: ?*const ast.Expr = null,
    own_call_reported: bool = false,
    /// The value a take is checking, past its `own` and parentheses: a fix that writes a
    /// place in its stead writes the word too (see `takenText`).
    taking: ?*const ast.Expr = null,
    /// Each `own x` a check has judged: accepted where a value is taken, or reported (see
    /// `judge`). One the body's check never judged is reported at its end (`ownsJudged`).
    /// An anonymous function's body adds to its outer body's.
    judged: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// Whether a value of the body had an error type: one with an error elsewhere, as in
    /// the function's header or a type it uses, leaves checks short with none in the body
    /// (`ownsJudged`). An anonymous function's body sets its outer body's.
    met_err: bool = false,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .reported_moves = .grown,
        .reading = .unchanged, // `fieldRead` restores it
        .own_call = .unchanged, // `checkOwnCall` restores it
        .own_call_reported = .unchanged, // `checkOwnCall` restores it
        .taking = .unchanged, // `checkOwnCall` restores it
        .judged = .grown,
        .met_err = .saved,
    };
};

/// Records that `g`, `own x`, has been judged where it stands: accepted as a take, or
/// reported. Every check that reads past the word, as `pastOwn` and `stripParens` do, judges
/// it or leaves it to `ownsJudged`.
pub fn judge(c: *Checker, g: *const ast.Expr) !void {
    try c.ownership.judged.put(c.arena, g, {});
}

/// Judges every `own` in `e`, whose check stops at an error of its own before reaching them.
pub fn judgeWithin(c: *Checker, e: *const ast.Expr) !void {
    const Within = struct {
        c: *Checker,
        pub fn expr(v: *@This(), x: *const ast.Expr) error{OutOfMemory}!void {
            if (x.kind == .give) try judge(v.c, x);
            try x.children(v);
        }
    };
    var v: Within = .{ .c = c };
    try ast.walk(e, &v);
}

/// Reports `g`, `own x`, where nothing takes a value: a condition, an operand, a subject, a
/// value read and dropped. The fix drops the word.
pub fn ownUntaken(c: *Checker, g: *const ast.Expr) !void {
    try judge(c, g);
    const x = c.source(g.kind.give);
    try c.reportEdit(g.start, "own-untaken", try c.print("nothing here takes `{s}`, so it is not given away: `own` stands where a value is taken: before an argument of an `own` parameter, a field or an item of a literal, the value of `let`, `var`, `=` or `hold`, a side of `??`, a task's argument, or the value a function that takes it is called on, `(own x).f()`", .{x}), .{ .start = g.start, .end = g.end, .text = x, .lead = "remove `own`: " });
}

/// Reports each `own` in `stmts`, a body whose check began with `errors` diagnostics, that
/// no check judged, so none is dropped silently: a path that reads past the word and
/// never judges it gets `own-untaken`, which is right wherever nothing is taken, and an
/// error a test shows where something is. A body with another error, or with a value of
/// an error type, whose error lies elsewhere, may have left parts unchecked, and is
/// skipped.
pub fn ownsJudged(c: *Checker, stmts: []const ast.Stmt, errors: usize) !void {
    if (c.ownership.met_err) return;
    for (c.diags.items.items[errors..]) |d| if (!d.warning and !std.mem.startsWith(u8, d.name, "own-")) return;
    const Unjudged = struct {
        c: *Checker,
        pub fn expr(v: *@This(), x: *const ast.Expr) error{OutOfMemory}!void {
            if (x.kind == .give and !v.c.ownership.judged.contains(x)) try ownUntaken(v.c, x);
            try x.children(v);
        }
    };
    var v: Unjudged = .{ .c = c };
    try ast.walk(stmts, &v);
}

/// Whether a take `into` a call is a channel end's `close()`.
fn closedInto(into: []const u8) bool {
    return std.mem.eql(u8, into, "into `std::Sender<T>.close`") or std.mem.eql(u8, into, "into `std::Receiver<T>.close`");
}

/// The name of the call that ends a value of type `ty` taken `into` it: a channel end's
/// `close`, or `ended`, a function of the mark `#used_up` on `ty`, as `finish`; null for
/// any other take. A fix there never offers a copy: the copy would be ended, and the
/// value itself left open.
fn enderName(c: *Checker, into: []const u8, ended: ?Ender, ty: Type) ?[]const u8 {
    if (closedInto(into)) return "close";
    if (ended) |e| if (c.usedUpOf(ty) != null) return e.name;
    return null;
}

/// Where a moved value went, for the error at a later use.
pub const Move = struct {
    /// The moved expression, a name, without parentheses.
    at: u32,
    end: u32,
    /// As in "into `b`".
    into: []const u8,
    /// The text a fix shows with `.clone()` after the name (see `Sink`).
    span: [2]u32,
    /// Of a value of a type marked `#used_up`, the function of its mark that ended it.
    ended: ?Ender = null,
    /// See `Sink.could_borrow`.
    could_borrow: bool = false,
    /// See `Sink.string_from`.
    string_from: bool = false,
    /// Made in an earlier pass of a loop, which a `break` above it left with the value moved
    /// (see `loops.laterBreaks`): the error at a use after the loop says so.
    earlier_pass: bool = false,
};

/// A function that ends a value of a type marked `#used_up`, as `finish`.
pub const Ender = struct {
    name: []const u8,
    /// It takes nothing besides the value, as `discard`.
    bare: bool,
};

/// Where a value in a moving position goes.
pub const Sink = struct {
    /// As in "into `b`" or "into `Line.from`".
    into: []const u8,
    /// The local a declaration binds, or an assignment replaces whole, by name: for a fix
    /// that names it (`paths.zig` `walkUp`).
    local: ?[]const u8 = null,
    /// The declaration, assignment, field of a literal or `return` that the value is in,
    /// for a fix to show with `.clone()` added.
    span: [2]u32,
    /// What the value goes into, for a view, which only a `let` can hold (see
    /// `Checker.viewMoved`): a `let`, or one declared without a value and assigned here; a
    /// `var`; the result of a `return`; the value of `??`, which moves the optional; a
    /// field of a struct literal, which a view makes a view (`Checker.literalView`); or
    /// anything else that owns its value.
    to: enum { let, @"var", ret, default, field, owner } = .owner,
    /// A `let` with its value on its line, or one declared without a value given its
    /// value here by `=`: a place given it without `own` is named, a read-only view of it,
    /// and nothing moves (see `namePlace`).
    names: bool = false,
    /// Of such a `let`, the one declared without a value, given its value in a branch
    /// (see `refuse`).
    once: bool = false,
    /// The `own` before such a `let`'s value, `let n = own p.name`: a place that can't be
    /// taken has dropping it, a read-only view of the place, as its first fix (see `refuse`).
    own_let: ?*const ast.Expr = null,
    /// Of a struct literal's field: the struct can be a view, so a view fits the field.
    view: bool = false,
    /// An argument of a function the program declares, which could borrow it instead: a
    /// fix for a value with no copy passes it there.
    could_borrow: bool = false,
    /// A `String.from` call whose argument this is. Its alternative borrows the bytes as
    /// text, not as a copy of the list.
    string_from: bool = false,
    /// A parameter that takes items with `own []T`, which alone takes those of another.
    items: bool = false,
    /// A place whose type had an error, which nothing moves into (see `Checker.moveValueOf`).
    none: bool = false,
    /// The value a call is made on, given to a function of its type's mark `#used_up`
    /// that ends it.
    ended: ?Ender = null,
    /// The value is marked as taken by a word the expression doesn't hold: a `spawn`'s
    /// argument (`Checker.isGiven`), or the value a call is made on, the `own` before the
    /// whole call (`own-call`).
    marked: bool = false,
    /// The value a call is made on, which `own` takes in parentheses: `(own draft).finish(io)`.
    receiver: bool = false,
    /// A `spawn`'s argument written `own x` for a parameter that takes it with `own`: the
    /// word marks the take, as at any call, and marks nothing before a new value.
    given_own: bool = false,
    /// Of an argument of a generic call whose parameter's type holds a type parameter no
    /// argument gave yet: that type and the type arguments so far, which the value's type
    /// completes (see `Checker.misfit`).
    generic: ?struct { params: []const Type, bound: []const ?Type, type: Type } = null,
    /// Given to `Checker.coalesce` for the sides of `??` alone: its value is read where it
    /// stands, as a read-only argument of a generic call.
    sides: bool = false,
};

/// A part of a local moved out of it: a field, a field of a field, or a field of the
/// variant a `match` found, through a binding.
pub const PartMove = struct {
    /// The path from the local: a field's name, or for a variant's field, the variant's
    /// and the field's, as `Neg.arg`.
    names: []const []const u8,
    move: Move,
    /// The part, for a message: as "`line.from`", or "`Expr.Neg.arg`, bound to `a`,".
    text: []const u8,
    /// The part's type, for the word of a copy.
    type: Type,
    /// Whether the part can be given a new value: a field of a struct can, a variant's
    /// field can't.
    assignable: bool,
    /// Moved out on every path, not only on some (see `channels.heldSender`).
    every: bool = true,
};

/// A change, at `at`, to a place that a view lies in, made while a local held the view
/// (see `Checker.endViews`). A read of the local after it is the error at the change.
pub const Change = struct {
    at: u32,
    /// The place changed, as written, and how: "assigned", "borrowed with `->`", "moved into
    /// `b`".
    place: []const u8,
    /// Changed through a writable name: the place it lies in that the view holds, as
    /// written, "`w.a`, a place in `p`".
    through: ?[]const u8 = null,
    how: []const u8,
    /// The local the place changed is a part of.
    root: ?u32 = null,
    /// What the view lies in that the change meets, as written.
    owner: []const u8,
    /// Not a change but a read, of what a writable `let` holds (see `heldRead`).
    read: bool = false,
    /// Of a read: the value it gives, as written, `m["j"]` of `m`, where it is plain data
    /// (`heldReadValue`).
    plain: ?[]const u8 = null,
    /// For a `let` declared without a value: the lines of the assignments, on the paths to
    /// the change, that gave it the views the change meets, in order, and the first of
    /// those assignments as a fix writes it with an owner instead.
    bound: []const u32 = &.{},
    owner_fix: ?[]const u8 = null,
    /// Made in the block the view is bound in, with the view not yet read: a `let` of the
    /// place changed can move down to the change and become `mem::replace` (`replaceFix`).
    replaceable: bool = false,
    /// See `Sink.string_from`.
    string_from: bool = false,
};

/// The state of every local at the point being checked.
pub fn save(c: *Checker) !State {
    const flows = try c.scratchAlloc().alloc(Flow, c.locals.items.len);
    for (flows, c.locals.items) |*f, l| f.* = l.flow;
    return .{ .dead = c.flow.dead, .flows = flows };
}

/// The state here on the path where `t` fails: a local that may hold a buffered
/// writer holds nothing where `t` shows its null or its error (see `holdsNone`).
pub fn saveWhereFails(c: *Checker, t: Tests) !State {
    const flows = try c.scratchAlloc().alloc(Flow, c.locals.items.len);
    for (flows, c.locals.items) |*f, l| f.* = l.flow;
    c.holdsNone(t, false, flows);
    return .{ .dead = c.flow.dead, .flows = flows };
}

pub fn restore(c: *Checker, s: State) void {
    c.flow.dead = s.dead;
    for (s.flows, c.locals.items[0..s.flows.len]) |f, *l| l.flow = f;
}

/// A whole-name read by an anonymous function. `edit_call` is the enclosing call
/// when there is just one read to replace and no other argument touches the field.
pub const CaptureRead = union(enum) { words, edit_call: *const ast.Expr };

/// Returns whether the diagnostic already explains that this use is a capture.
pub fn useCapture(c: *Checker, i: u32, at: u32, capture: CaptureRead) !bool {
    return usePartImpl(c, i, at, &.{}, false, capture);
}

/// Checks a use, at `at`, of the part of local `i` that the fields `names` reach: the
/// whole local when there are none. An assignment (`assign`) to the part needs only
/// what holds it.
pub fn usePart(c: *Checker, i: u32, at: u32, names: []const []const u8, assign: bool) !void {
    _ = try usePartImpl(c, i, at, names, assign, null);
}

fn usePartImpl(c: *Checker, i: u32, at: u32, names: []const []const u8, assign: bool, capture: ?CaptureRead) !bool {
    if (c.locals.items[i].first_use == null) c.locals.items[i].first_use = at;
    if (c.flow.dead) return false;
    const l = c.locals.items[i];
    if (l.once and !l.once_failed) if (l.flow.unset) |u| {
        try reportUnset(c, i, at, u);
        return false;
    };
    const f = l.flow;
    if (f.moved) |m| {
        try reportMoved(c, i, at, m, m.earlier_pass);
        return false;
    }
    for (f.parts) |p| if (meets(p.names, names, assign)) return reportPart(c, i, at, p, names, assign, p.move.earlier_pass, capture, f.parts);
    // A view read after what it lies in changed: the error is at the change. A writable
    // `let` is written where it lies too.
    if (!assign or writable(l)) for (f.changed) |ch| try c.reportHeld(i, at, ch, false);
    var d = f.pending orelse return false;
    // A part given a new value in this pass of a loop doesn't come from its head.
    for (f.fresh) |x| if (startsWith(names, x.names)) {
        d = @max(d, x.depth + 1);
    };
    if (d > c.loop.flows.items.len) return false;
    try c.loop.pending_uses.append(c.arena, .{ .local = i, .at = at, .depth = d, .names = names, .assign = assign, .capture = capture != null });
    return false;
}

/// The key in `reported_moves` of the move at `at` out of local `i`.
pub fn moveKey(i: u32, at: u32) u64 {
    return @as(u64, i) << 32 | at;
}

/// Reports a read, at `at`, of local `i`, a `let` declared without a value, on a path
/// where it has none, for reason `u`. Its later reads get no error of their own.
pub fn reportUnset(c: *Checker, i: u32, at: u32, u: Unset) !void {
    const l = &c.locals.items[i];
    l.once_failed = true;
    const x = l.name;
    const line = c.lineOf(u.at);
    const elsewhere = try c.print("assign it on a line of its own, on every path that reaches this line, as in `{s} = …` in each block of an `if`", .{x});
    const message, const fix = switch (u.why) {
        .declared => .{
            try c.print("`{s}` has no value here: it is declared on line {d} without one, and nothing assigns it before this line", .{ x, line }),
            try c.print("assign it on each path before this line, as in `{s} = …` in each block of an `if` or each arm of a `match`; or give it its value where it is declared: `let {s} = …`", .{ x, try c.typed(x, l.type, try c.tn(l.type)) }),
        },
        .no_else => .{
            try c.print("`{s}` has no value here: the `if` on line {d} has no `else`, so it is not assigned where {s}", .{ x, line, if (u.conds > 1) "every condition fails" else "its condition fails" }),
            try c.print("add an `else` to that `if` that assigns it, as in `{s} = …`, or that leaves", .{x}),
        },
        .block => .{
            try c.print("`{s}` has no value here: the block on line {d} doesn't assign it", .{ x, line }),
            try c.print("assign it in that block too, as in `{s} = …`, or end that block with `return` or another statement that leaves", .{x}),
        },
        .arm => .{
            try c.print("`{s}` has no value here: the arm `{s}` on line {d} doesn't assign it", .{ x, c.src.text[u.span[0]..u.span[1]], line }),
            try c.print("assign it in the `{s} =>` arm too, as `{s} = …`; or end that arm with `return` or another statement that leaves", .{ c.src.text[u.span[0]..u.span[1]], x }),
        },
        .right_side => .{
            try c.print("`{s}` has no value here: it is assigned only on the right of `{s}` on line {d}, which runs only when the left side is {s}", .{ x, c.src.text[u.at .. u.at + 2], line, switch (c.src.text[u.at]) {
                '&' => "true",
                '|' => "false",
                else => "null",
            } }),
            elsewhere,
        },
    };
    if (u.why == .declared) l.read_error = c.diags.items.items.len;
    l.unset_error = c.diags.items.items.len;
    try c.report(at, "unassigned", message, fix);
}

/// Drops from each `view-outlives` error the fix that declares the `let` inside the
/// block of the view's owner, when something uses the `let` after that block.
pub fn outlivesFixes(c: *Checker) void {
    for (c.locals.items) |l| if (l.views.outlives) |o| if (o.uses == null or o.uses.? != l.uses()) {
        c.diags.items.items[o.diag].fix = o.fix;
    };
}

/// Says so at each read reported by `reportUnset` of a `let` declared without a value
/// that nothing assigns anywhere.
pub fn neverAssigned(c: *Checker) !void {
    for (c.locals.items) |l| {
        const k = l.read_error orelse continue;
        if (l.writes > 0) continue;
        const d = &c.diags.items.items[k];
        // Read by an anonymous function, it says so after (see `anon_read`).
        const rest = if (std.mem.indexOf(u8, d.message, anon_read)) |at| d.message[at..] else "";
        d.message = try c.print("`{s}` has no value here: it is declared on line {d} without one, and nothing assigns it{s}", .{ l.name, l.line, rest });
        if (l.unset_borrowed and l.unset_error == k) continue;
        d.fix = try c.print("give it its value where it is declared: `let {s} = …`", .{try c.typed(l.name, l.type, try c.tn(l.type))});
    }
}

/// Joins `here`, the state at the end of one path from a branch that started at
/// `before`, to `after`, the paths so far. A `let` declared without a value that nothing
/// on this path assigned gets `why` as the reason it has none, when there is one.
pub fn arrive(c: *Checker, after: ?State, before: State, here: State, why: ?Unset) !State {
    var incoming = here;
    if (why) |w| if (!here.dead) {
        var changed: ?[]Flow = null;
        const n = @min(here.flows.len, before.flows.len);
        for (here.flows[0..n], before.flows[0..n], 0..) |f, b, i| {
            const u = b.unset orelse continue;
            const v = f.unset orelse continue;
            if (!v.eql(u)) continue;
            if (changed == null) changed = try c.scratchAlloc().dupe(Flow, here.flows);
            changed.?[i].unset = w;
        }
        if (changed) |flows| incoming.flows = flows;
    };
    return joinStates(c.arena, c.scratchAlloc(), after, incoming);
}

/// Ends a branch that started at `before`, whose paths `arrive` joined into `after`:
/// where no path assigned a `let` declared without a value, the reason from before
/// stands, as the branch had nothing to do with it.
pub fn settle(c: *Checker, before: State, after: State) !State {
    if (after.dead) return after;
    var changed: ?[]Flow = null;
    const n = @min(after.flows.len, before.flows.len);
    for (after.flows[0..n], before.flows[0..n], 0..) |f, b, i| {
        const u = b.unset orelse continue;
        if (f.set != b.set) continue;
        if (f.unset) |v| if (std.meta.eql(v, u)) continue;
        if (changed == null) changed = try c.scratchAlloc().dupe(Flow, after.flows);
        changed.?[i].unset = u;
    }
    return .{ .dead = false, .flows = changed orelse after.flows };
}

/// Joins the path that runs what may be skipped, the right side of `&&`, `||` or `??`,
/// which started at `before`, with the path that skips it, which
/// is `why` a `let` declared without a value that only the first assigns has none.
pub fn skippable(c: *Checker, before: State, why: Unset) !void {
    const ran = try arrive(c, null, before, try save(c), null);
    restore(c, try settle(c, before, try arrive(c, ran, before, before, why)));
}

/// Checks an expression whose value goes to `sink`: the value of a `let` or `var`, of
/// an assignment, of a field in a literal, of a `return`, or of a block of an `if` that
/// gives a value. A struct is moved there, and a scalar is copied. A local can be moved,
/// or a field of one, or a binding of a `match` on one, or a field of a new value that
/// nothing names; a parameter, or a part of one, can't (see `fieldMove`).
pub fn moveValue(c: *Checker, e: *const ast.Expr, want: ?Type, sink: Sink) error{OutOfMemory}!*C.Expr {
    return moveValueOf(c, e, want, sink, false);
}

/// `moveValue` for the value of a local, an assignment to one, or a `return`, which may
/// be a `T!E` whole.
pub fn moveResult(c: *Checker, e: *const ast.Expr, want: ?Type, sink: Sink) error{OutOfMemory}!*C.Expr {
    return moveValueOf(c, e, want, sink, true);
}

fn moveValueOf(c: *Checker, e: *const ast.Expr, want: ?Type, sink_: Sink, any: bool) error{OutOfMemory}!*C.Expr {
    // A place whose type had an error is the mistake: with its type fixed, the value may
    // not fit, so nothing moves into it, the right side of a `??` included.
    var sink = sink_;
    if (want == .err) sink.none = true;
    const inner = stripParens(e);
    if (ast.Choice.of(inner) != null) return c.rejectChoiceValue(inner);
    if (inner.kind == .binary and inner.kind.binary.op == .default) {
        // `own (a ?? b)`: the value of `??` is a new one; its sides are taken, and the
        // one error's fix marks them, `own a ?? own b`.
        const g = ownMark(e) orelse return c.coalesce(inner, want, sink);
        var marked = sink;
        marked.marked = true;
        const v = try c.coalesce(inner, want, marked);
        try ownDefault(c, g, inner, v.type);
        return v;
    }
    const x = pastOwn(e);
    // An error in the value itself, as `interface-place`, leaves its take unjudged.
    const errors = c.diags.items.items.len;
    const call = try checkOwnCall(c, e, x, want, any);
    if (call.reported) return call.value;
    const v = try c.wholeSlice(x, call.value, want);
    const r = try coerce(c, v, want);
    if (try misfit(c, v, want, sink)) return r;
    try moveOutSince(c, e, v, sink, errors);
    return r;
}

/// Checks `x`, the value of `e`, where `e` may be `own x`. `own draft.finish(io)`, a call
/// that takes the value it is made on, has had `own-call`, whose fix is
/// `(own draft).finish(io)`: `reported` then, and the value is that of the call.
pub fn checkOwnCall(c: *Checker, e: *const ast.Expr, x: *const ast.Expr, want: ?Type, any: bool) !struct { value: *C.Expr, reported: bool } {
    const outer = c.ownership.own_call;
    const outer_reported = c.ownership.own_call_reported;
    const outer_taking = c.ownership.taking;
    defer {
        c.ownership.own_call = outer;
        c.ownership.own_call_reported = outer_reported;
        c.ownership.taking = outer_taking;
    }
    c.ownership.own_call = null;
    c.ownership.own_call_reported = false;
    c.ownership.taking = if (ownMark(e) == null) stripParens(x) else null;
    if (ownMark(e)) |g| {
        const call = stripParens(x);
        if (call.kind == .method_call and !call.kind.method_call.arrow) c.ownership.own_call = g;
    }
    const v = if (any) try c.exprAny(x, want) else try c.expr(x, want);
    return .{ .value = v, .reported = c.ownership.own_call_reported };
}

/// `place`, of type `t`, as a fix writes it in place of `e`: with `own` before it where `e`
/// is the value of a take and `place` names one that moves, `own x` for `*x`.
pub fn takenText(c: *Checker, e: *const ast.Expr, place: *const ast.Expr, t: Type) ![]const u8 {
    const x = c.source(place);
    if (c.ownership.taking != e or t == .err or c.isPlain(t) or !c.moves(t)) return x;
    if ((try c.pathOf(place)).local == null) return x;
    return c.print("own {s}", .{x});
}

/// `e`, whose value of type `t` a fix gives where it is taken: `own x` where `e` is a place
/// whose value moves and has no `own` yet, else as written.
pub fn givenText(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    const x = try c.text(e);
    if (ownMark(e) != null or t == .err or c.isPlain(t) or !c.moves(t)) return x;
    if ((try c.pathOf(e)).local == null) return x;
    return c.print("own {s}", .{x});
}

/// Reports `own`, `g`, before `a ?? b`, `d`, of type `t`: a new value. The fix writes the
/// word before each side that is a place taken, `own a ?? own b`.
fn ownDefault(c: *Checker, g: *const ast.Expr, d: *const ast.Expr, t: Type) !void {
    try judge(c, g);
    const b = d.kind.binary;
    var sides: [2][]const u8 = undefined;
    for ([_]*const ast.Expr{ b.lhs, b.rhs }, &sides) |side, *text| {
        const x = pastOwn(side);
        const place = t != .err and !c.isPlain(t) and c.moves(t) and (try c.pathOf(x)).local != null;
        text.* = if (place) try c.print("own {s}", .{c.source(x)}) else c.source(side);
    }
    try c.reportEdit(g.start, "own-new", try c.print("`{s}` is a new value that no name holds, so nothing is given up: `own` stands before each side of `??` that is a place taken", .{c.source(g.kind.give)}), .{ .start = g.start, .end = g.end, .text = try c.print("{s} ?? {s}", .{ sides[0], sides[1] }) });
}

/// Reports `own x`, `g`, where nothing named ends: `x` is a new value, plain data, a view,
/// or what a `return` hands back. Its fix drops the word.
pub fn ownNothing(c: *Checker, g: *const ast.Expr, why: union(enum) { new, plain: Type, returned, view }) !void {
    try judge(c, g);
    const x = c.source(g.kind.give);
    const code, const message = switch (why) {
        .new => .{ "own-new", try c.print("`{s}` is a new value that no name holds, so nothing is given up: `own` stands before a name, a field or a binding whose value is taken", .{x}) },
        .plain => |t| .{ "own-plain", try c.print("`{s}` is plain data, {f}, which is copied, so nothing is given up: `own` stands before a place whose value is taken", .{ x, diag.an(try c.tn(t)) }) },
        .returned => .{ "own-return", r: {
            const said = @import("iterators.zig").said(c);
            break :r try c.print("a `{s}` hands `{s}` {s} with no word: {s}, so `own` would mark nothing", .{ said.word, x, said.back, said.why });
        } },
        .view => .{ "own-new", try c.print("`{s}` is a view, which is never given away, so nothing is given up here", .{x}) },
    };
    try c.reportEdit(g.start, code, message, .{ .start = g.start, .end = g.end, .text = x, .lead = "remove `own`: " });
}

/// Whether `v`, a value going to `sink`, is of another type than `want`, or, with no
/// `want`, than the parameter of `sink.generic`, or of a type that doesn't meet the
/// constraints of the type parameters it gives. Its error comes from the caller, as a
/// `type-mismatch` or an `unmet-constraint`: the type is the mistake, so the value isn't
/// moved too. An optional or a `T!E` of the type wanted fits here, as a test of it is what
/// is missing; and a list or an array fits a slice of its items, which borrows it (see
/// `asSlice`).
pub fn misfit(c: *Checker, v: *C.Expr, want: ?Type, sink: Sink) !bool {
    const w = want orelse if (sink.generic) |g| w: {
        const bound = try c.arena.dupe(?Type, g.bound);
        c.unify(g.params, bound, g.type, (try c.asSlice(v, g.type)).type);
        const t = try c.applied(g.params, bound, g.type) orelse return v.type != .err;
        if (try unmet(c, g.params, bound, g.type)) return true;
        break :w t;
    } else return false;
    // The constructor requires the list itself. Unlike a general call, it doesn't
    // let an optional or result through to the move checker for a later guard fix.
    if (sink.string_from) return v.type != .err and v.type != w;
    const r = try coerce(c, try c.asSlice(v, w), w);
    return w != .err and r.type != .err and r.type != w and
        !((r.type.isOptional() and r.type.item() == w) or (r.type.isUnion() and r.type.unionValue() == w));
}

/// Whether a type parameter that `t` mentions, of `params`, has a type argument in
/// `bound` that doesn't meet its constraints: a value of `t` isn't moved then. Decided
/// by `constraintsMet`, its error dropped: the call reports it once all its arguments are
/// checked.
pub fn unmet(c: *Checker, params: []const Type, bound: []const ?Type, t: Type) !bool {
    const errors = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(errors);
    for (params, bound) |p, b| if (b) |a| if (c.table.list.mentions(t, p)) {
        if (!try c.constraintsMet(0, "", &.{p}, &.{a}, .call)) return true;
    };
    return false;
}

/// Moves `v`, the value `e` was checked to, to `sink`, if its type moves.
/// The local's read in `v` becomes a `moved` one, which tells lowering the local
/// no longer owns the value.
pub fn moveOut(c: *Checker, e: *const ast.Expr, v: *C.Expr, sink: Sink) !void {
    return moveOutSince(c, e, v, sink, c.diags.items.items.len);
}

/// `moveOut`, the diagnostics having been `errors` long when the value's check began.
fn moveOutSince(c: *Checker, e: *const ast.Expr, v: *C.Expr, sink: Sink, errors: usize) !void {
    // An error in the value, or in the place it goes, which may lie in another body, covers
    // the word: nothing is judged to move.
    if (sink.none or v.type == .err) if (ownMark(e)) |g| try judge(c, g);
    if (sink.none) return;
    // A value of a type whose field erred may copy for free once the field is fixed: its take
    // is recorded, so the place reads as gone and an `own` parameter as used, but the take
    // has no error of its own, whose fix would be a guess. A view is never moved, whatever
    // its type turns out to be, so its error is no guess and stays.
    if (v.type != .err and classifyPlain(c.table.types(), v.type) == .unknown and c.viewIn(pastOwn(e), v.type) == null) {
        const before = c.diags.items.items.len;
        defer c.diags.items.shrinkRetainingCapacity(before);
        if (ownMark(e)) |g| try judge(c, g);
        return takeOut(c, e, v, sink);
    }
    if (!c.moves(v.type)) {
        if (ownMark(e)) |g| if (v.type != .err) try ownNothing(c, g, .{ .plain = v.type });
        return;
    }
    if (sink.names and sink.to == .let and ownMark(e) == null and try c.namePlace(e, v, sink)) return;
    var s = sink;
    if (sink.names and sink.to == .let) s.own_let = ownMark(e);
    try takeOut(c, e, v, s);
    try checkMark(c, e, v, s, errors);
}

/// The read of a local or of its part in `v`, past what a narrowed optional holds and the
/// value or error of a `T!E`: `.moved` or `.taken` once `takeOut` took it.
fn takenRead(v: *C.Expr) *C.Expr {
    var w = v;
    while (w.kind == .payload) w = w.kind.payload;
    if (w.kind == .error_of) {
        w = w.kind.error_of;
        while (w.kind == .payload) w = w.kind.payload;
    }
    return w;
}

/// Checks the word on `e`, whose value `v` went to `sink`, the diagnostics having been
/// `errors` long before: a place taken (a local, a field path of one, a binding) has
/// `own` before it, but the one a `return` hands back; `own` before anything else is an
/// error (design/memory.md, Names for places). A take that had an error of its own gets
/// no other.
pub fn checkMark(c: *Checker, e: *const ast.Expr, v: *C.Expr, sink: Sink, errors: usize) !void {
    const mark = ownMark(e);
    if (mark) |g| try judge(c, g);
    if (c.diags.items.items.len > errors) return;
    // An interface value is never moved out of its place (see `move`): it goes only where
    // an interface is taken, and anywhere else has an error of its own.
    if (c.table.list.iface(v.type) != null) return;
    const marked = mark != null or sink.marked or c.isGiven(e);
    const w = takenRead(v);
    const taken = w.kind == .moved or w.kind == .taken;
    if (sink.to == .ret) {
        if (mark) |g| try ownNothing(c, g, .returned);
        return;
    }
    if (taken) {
        if (!marked) try unmarkedTake(c, stripParens(e), v.type, sink);
        return;
    }
    if (sink.given_own and mark == null) return c.givenNew(e);
    const g = mark orelse return;
    try ownNothing(c, g, if (c.viewIn(pastOwn(e), v.type) != null) .view else .new);
}

/// Reports `x`, a place whose value of type `t` is taken to `sink` with no `own` before
/// it. The fix writes the word, `own x`, or `(own x).f()` on the value a call is made on,
/// and names a copy that keeps `x`, but where the call ends the value (`enderName`); where
/// the place is read after, the `moved` error there gives this one the copy
/// (`usedAfterTake`).
fn unmarkedTake(c: *Checker, x: *const ast.Expr, t: Type, sink: Sink) !void {
    // Recovery may have taken a value that turns out to copy once its field is fixed.
    if (classifyPlain(c.table.types(), t) == .unknown) return;
    const text = c.source(x);
    const keep = if (sink.string_from)
        try c.print("; to keep `{s}`, {s}", .{ text, try @import("operators.zig").stringOverAlternatives(c, text) })
    else if (enderName(c, sink.into, sink.ended, t) != null)
        ""
    else if (try copyOf(c, text, t)) |y|
        try c.print("; to keep `{s}`, give a copy: `{s}`", .{ text, y })
    else
        "";
    const written = if (sink.receiver) try c.print("(own {s})", .{text}) else try c.print("own {s}", .{text});
    try c.reportEdit(x.start, "own-missing", try c.print("`{s}` is given away {s} here, and can't be used after: a value is taken only where `own` stands before it", .{ text, sink.into }), .{ .start = x.start, .end = x.end, .text = written, .note = try c.print(", which gives up `{s}`; this does not copy it{s}", .{ text, keep }) });
}

/// Moves `v`, the value `e` was checked to, to `sink`: `moveOut` without the word.
fn takeOut(c: *Checker, e_: *const ast.Expr, v: *C.Expr, sink: Sink) !void {
    const e = pastOwn(e_);
    const inner = stripParens(e);
    // What a narrowed optional holds is moved with the optional, and the value or the
    // error of a `T!E` with the whole.
    var whole = v;
    defer if (whole.intent.take) markTakeThrough(v);
    while (whole.kind == .payload) whole = whole.kind.payload;
    if (whole.kind == .error_of) {
        whole = whole.kind.error_of;
        while (whole.kind == .payload) whole = whole.kind.payload;
        if (whole.kind == .local) {
            // Narrowed to the error, the result holds no success; else the take hands
            // the success on too, to drop where the error is null.
            if (v.kind != .payload) try takeResultWhole(c, whole.kind.local, inner);
            return move(c, whole.kind.local, inner, sink, whole);
        }
        return errorOfTemp(c, e_, inner, sink, whole);
    }
    // A view is never moved: only a `let` can hold one.
    if (c.viewIn(e, v.type)) |ws| {
        if (try lookupMove(c, inner, v, sink)) return;
        return c.viewMoved(e, v, ws, sink);
    }
    // An owning use constructs the folded literal; it cannot take the
    // read-only storage of the constant (including when taking its items).
    whole.constant_array = false;
    switch (inner.kind) {
        .name => if (whole.kind == .local) try move(c, whole.kind.local, inner, sink, whole),
        // `Op.Add` is written as a field is, and is a value of its own.
        .field => if (whole.kind == .field) try fieldMove(c, inner, whole, sink),
        .index => if (whole.kind == .list_index) try itemMove(c, inner, inner, v.type, sink, c.table.list.holder(whole.kind.list_index.object.type)),
        else => {},
    }
}

/// Checks `e`, `r.error` taken where local `i`, the result `r`, may hold a success:
/// `r` and `r.error` are one value (design/errors.md, Testing a result), so the take
/// needs `r` whole, and a part moved out of its success is the error. Its read checked
/// only the error, which no part ever moves out of.
fn takeResultWhole(c: *Checker, i: u32, e: *const ast.Expr) !void {
    if (c.flow.dead) return;
    const l = c.locals.items[i];
    // A result moved whole had its error at the read.
    if (l.flow.moved != null or l.flow.parts.len == 0) return;
    const p = l.flow.parts[0];
    const m = p.move;
    const reported = c.diags.items.items.len;
    defer causedBy(c, reported, m);
    for (c.ownership.reported_moves.items) |r| if (r == moveKey(i, m.at)) return;
    try c.ownership.reported_moves.append(c.arena, moveKey(i, m.at));
    const x = c.source(e);
    const moved = c.src.text[m.at..m.end];
    const message = try c.print("`{s}` and `{s}` are one value, so taking `{s}` takes `{s}` whole, and `{s}` had {s} moved out {s} on line {d}", .{ x, l.name, x, l.name, l.name, p.text, m.into, c.lineOf(m.at) });
    const narrowed = try c.print("take the error where it is known, inside `if {s} != null {{ … }}`, where `{s}` holds no success", .{ x, l.name });
    const keep = try keepCopyFix(c, try c.print("`{s}` whole", .{l.name}), try c.print("`{s}`", .{moved}), try c.print("`{s}`", .{l.name}), m, p.type);
    const fix = if (l.mutable and p.assignable)
        try c.print("{s}; or give `{s}` a new value after the move, as in `{s} = …`; or {s}", .{ narrowed, moved, moved, keep })
    else
        try c.print("{s}; or {s}", .{ narrowed, keep });
    try c.report(e.start, "moved", message, fix);
}

/// A projection of an explicitly taken wrapper hands on the selected arm.
/// Record that while checking the move, not while planning either value's drop.
fn markTakeThrough(value: *C.Expr) void {
    var v = value;
    while (true) {
        v.intent.take = true;
        v = switch (v.kind) {
            .payload, .error_of => |inner| inner,
            else => return,
        };
    }
}

/// Reports `e`, the error of a result that nothing names, as `fails(2).error`, taken to
/// `sink`: the result is dropped at the end of the statement, error and all, and an error
/// moves out only of a local (design/errors.md, Errors and absence). The fix binds the
/// result, `checked`, on the line before and takes the error of that local, `own got.error`,
/// where a `let` there runs the call once, as the statement did.
fn errorOfTemp(c: *Checker, written: *const ast.Expr, e: *const ast.Expr, sink: Sink, checked: *const C.Expr) !void {
    // `.error` is read only as a field is written (`members.zig`).
    const call = stripParens(e.kind.field.object);
    const x = c.source(e);
    const result = c.source(call);
    const name = try c.freshNamed("got");
    const value = try c.letText(call);
    const at = @import("habits/math.zig").lineBefore(c, call);
    const typed = try typed_locals.binding(c, "let", name, checked.type, value, checked, if (at) |a| a.start + @as(u32, @intCast(a.indent.len)) else call.start);
    var edit: Checker.Edit = .{ .start = e.start, .end = e.end, .text = "", .typed = true };
    // Words alone say no import: a type that needs one stays unwritten there.
    const bind = if (typed.imports.len == 0 or (at != null and typed.importInto(&edit))) typed.text else try c.print("let {s} = {s}", .{ name, value });
    // A `let` with its value on its line names the place, and a `return` hands it back;
    // anything else takes it, with `own` unless the line has the word already.
    const bare = ownMark(written) != null or sink.to == .ret or (sink.to == .let and sink.names);
    const taken = if (bare) try c.print("{s}.error", .{name}) else if (sink.receiver) try c.print("(own {s}.error)", .{name}) else try c.print("own {s}.error", .{name});
    const message = try c.print("`{s}` is the error of `{s}`, a result that nothing names, which is dropped with its error at the end of this statement, so the error can't be moved {s}", .{ x, result, sink.into });
    if (at) |a| {
        const pieces = try c.arena.alloc(diag.Piece, 1);
        pieces[0] = .{ .start = a.start, .end = a.start, .text = try c.print("{s}{s}\n", .{ a.indent, bind }) };
        edit.text = taken;
        edit.lead = "bind the result first and take the error of that: write ";
        edit.note = try c.print(", with `{s}` on the line before", .{bind});
        edit.also = pieces;
        return c.reportEdit(e.start, "error-temp", message, edit);
    }
    try typed_locals.reportRepair(c, e.start, "error-temp", message, .{ .text = try c.print("bind the result first, as in `{s}`, where it runs once each time this does, and write `{s}` here", .{ bind, taken }) });
}

/// Reports `e`, the value a lookup of a pair names, `m.at(h)`, or a part of it, `m.at(h).name`,
/// checked as `v`, taken with `own` by a `let` or moved to an owner: the container still holds
/// it, as a list holds its items (`itemMove`). The fixes: a copy, or taking it out, by the
/// container's `remove` where it has one of the lookup's parameters, or `mem::replace` through
/// the lookup's twin, which leaves another in its place. False for any other view.
fn lookupMove(c: *Checker, e: *const ast.Expr, v: *const C.Expr, sink: Sink) !bool {
    if (sink.to != .owner and !(sink.to == .let and sink.own_let != null)) return false;
    var root = e;
    while (root.kind == .field) root = stripParens(root.kind.field.object);
    var w = v;
    while (w.kind == .field) w = w.kind.field.object;
    if (root.kind != .method_call or w.kind != .call or w.kind.call.through != null) return false;
    const f = w.kind.call.func;
    const pair = c.table.sigAt(f).pair orelse return false;
    const twin = c.table.sigAt(if (c.table.sigAt(f).twin) f else pair).*;
    const call = root.kind.method_call;
    const holder = c.source(call.object);
    const x = c.source(e);
    // The place through the twin, `m->at(h).name`.
    const place = try c.print("{s}->{s}", .{ holder, c.src.text[call.name.start..e.end] });
    const replace = try c.print("`mem::replace(mut {s}, {s})`", .{ place, try c.leaveValue(v.type) orelse "…" });
    const remove: ?u32 = if (twin.attachedTo()) |s| c.table.findAttached(s, "remove") else null;
    const take = if (e == root and remove != null and c.table.sigAt(remove.?).arrow() and c.table.sigAt(remove.?).params.len == twin.params.len)
        try c.print("take it out of `{s}`: `{s}->remove{s}` gives it, and {s} leaves another in its place", .{ holder, holder, c.src.text[call.name.start + call.name.text.len .. root.end], replace })
    else
        try c.print("take it out with {s}, which leaves another in its place", .{replace});
    const message = try c.print("`{s}` is {s}a value in `{s}`, which still holds it, so it can't be moved {s}", .{ x, if (e == root) "" else "in ", holder, sink.into });
    try refuse(c, e, sink, v.type, "move-item", message, try either(c, try copyFix(c, e.start, e.end, sink, v.type), take));
    return true;
}

/// Reports `e`, of type `t`, moved to `sink` out of `item`, an item of a list, an array or a
/// slice, as `holder` says, or out of a field of one: the list still holds it. An item comes
/// out of a list by `pop`, or by `mem::replace`, which leaves another in its place. A
/// slice only views its items: no item comes out of one but a copy, or by `mem::replace`
/// through a `mut` one.
fn itemMove(c: *Checker, e: *const ast.Expr, item: *const ast.Expr, t: Type, sink: Sink, holder: Types.Holder) !void {
    const x = c.source(e);
    const list = c.source(stripParens(item.kind.index.object));
    const copy = try copyFix(c, e.start, e.end, sink, t);
    const replace = try c.print("`mem::replace(mut {s}, {s})`", .{ x, try c.leaveValue(t) orelse "…" });
    // The items of an `own []T` go on whole; one by one is deferred.
    if ((try c.pathOf(item)).local) |i| if (c.locals.items[i].own_param) if (c.table.list.sliceItem(c.locals.items[i].type)) |of| {
        const l = c.locals.items[i];
        const message = try c.print("`{s}` is {s} `{s}`, which `{s}` takes with `own`, and moving its items out one by one is not built yet", .{ x, if (e == item) "an item of" else "in an item of", l.name, try c.named(c.sig.?) });
        return c.report(e.start, "not-built", message, try either(c, copy, try c.print("move them all into a list, `var ys = List<{s}>.from({s})`, and take one out of that: `ys->pop()` gives the last item, and `mem::replace(mut ys[i], …)` leaves another in its place", .{ try c.tn(of), l.name })));
    };
    if (holder == .slice) {
        const message = try c.print("`{s}` is {s} `{s}`, a slice, which views items another value holds, so it can't be moved {s}", .{ x, if (e == item) "an item of" else "in an item of", list, sink.into });
        // Only a `mut` parameter holds a `mut` slice: a `var` can't hold a view.
        const mutable = if ((try c.pathOf(item)).local) |i| c.locals.items[i].param and c.locals.items[i].mutable else false;
        const keep = try copyOrBorrow(c, e, sink, t);
        const fix = if (mutable) try either(c, keep, try c.print("take it out with {s}, which leaves another in its place", .{replace})) else keep;
        return refuse(c, e, sink, t, "move-item", message, fix);
    }
    // A constant is the program's: nothing holds it to give an item up, and a `let` views the
    // item, so only a copy is left.
    if (c.constOf(item) != null) {
        const message = try c.print("`{s}` is {s} `{s}`, a constant, which is the program's and nothing takes, so it can't be moved {s}", .{ x, if (e == item) "an item of" else "in an item of", list, sink.into });
        return refuse(c, e, sink, t, "move-item", message, copy orelse "view it with a `let`");
    }
    // Of a value nothing names, as `make()[0]`, there is no place to borrow or take from,
    // and no view of it for a `let` (`view-temp`): the fixes don't drop `own`.
    if ((try c.pathOf(item)).local == null) {
        const what = holder.word();
        const y = try c.freshName();
        const message = try c.print("`{s}` is {s}an item of `{s}`, which the {s} still holds, so it can't be moved {s}", .{ x, if (e == item) "" else "in ", list, what, sink.into });
        return c.report(e.start, "move-item", message, try either(c, copy, try c.print("name the {s} first, as in `let {s} = {s}`, and take the item out of `{s}`", .{ what, y, try c.letText(stripParens(item.kind.index.object)), y })));
    }
    if (holder == .array) {
        const message = if (e == item)
            try c.print("`{s}` is an item of `{s}`, which the array still holds, so it can't be moved {s}", .{ x, list, sink.into })
        else
            try c.print("`{s}` is in an item of `{s}`, which the array still holds, so it can't be moved {s}", .{ x, list, sink.into });
        return refuse(c, e, sink, t, "move-item", message, try either(c, copy, try c.print("take it out with {s}, which leaves another in its place", .{replace})));
    }
    const message = if (e == item)
        try c.print("`{s}` is an item of `{s}`, which the list still holds, so it can't be moved {s}", .{ x, list, sink.into })
    else
        try c.print("`{s}` is in an item of `{s}`, which the list still holds, so it can't be moved {s}", .{ x, list, sink.into });
    const fix = if (e == item)
        try c.print("take it out of the list: `{s}->pop()` gives the last item, and {s} leaves another in its place", .{ list, replace })
    else
        try c.print("take it out with {s}, which leaves another in its place", .{replace});
    try refuse(c, e, sink, t, "move-item", message, try either(c, copy, fix));
}

/// Adjusts `v` to `want` when an implicit conversion fits. A narrowed optional can
/// still be used as the optional: where `want` wraps that optional, it is wrapped,
/// not what it holds.
pub fn coerce(c: *Checker, v: *C.Expr, want: ?Type) error{OutOfMemory}!*C.Expr {
    const w = want orelse return v;
    if (v.type == .err or v.type == w) return v;
    // A function's name stands where a function type takes with `own` what the function
    // borrows: its value calls it, then drops that (see `C.Module.thunks`).
    if (v.kind == .func) {
        const target = if (w.isOptional()) w.item() else w;
        if (target != v.type and standsFor(c, v.type, target)) return coerce(c, try c.new(target, v.kind), w);
    }
    // A value of a type that implements an interface, borrowed as it, or of one that
    // extends it.
    if (borrowedAs(c, v.type, w)) |how| return c.new(w, switch (how) {
        .dyn => .{ .dyn = .{ .operand = v, .borrowed = false } },
        .upcast => .{ .upcast = .{ .operand = v, .borrowed = false } },
    });
    // A value or an error where a `T!E` is expected gives one; and where a `?(T!E)` is,
    // that wrapped.
    if (w.isUnion()) {
        if (v.type.isUnion()) return v;
        const value = w.unionValue();
        const exact_error = v.type == w.unionError();
        // An exact error is not wrapped into success. A narrowed optional can still
        // supply the optional itself, but `r.error` under a test supplies the error.
        const success = if (!exact_error) v else if (v.kind == .payload and
            v.kind.payload.type.isOptional() and v.kind.payload.kind != .error_of)
            v.kind.payload
        else
            null;
        if (value != .void) if (success) |operand| {
            const x = try coerce(c, operand, value);
            if (x.type == value) return c.new(w, .{ .ok = x });
        };
        if (exact_error) return c.new(w, .{ .fail = v });
        return v;
    }
    if (w.isOptional() and w.item().isUnion() and !v.type.isUnion() and !v.type.isOptional()) {
        const x = try coerce(c, v, w.item());
        if (x.type == w.item()) return c.new(w, .{ .wrap = x });
        return v;
    }
    // Distinct function-pointer types meet only through C's type, at the exact C
    // signature. Two `export fn` types keep their parameter modes and nullability;
    // identity (including ordinary optional wrapping below) is all they share.
    {
        const fn_pointers = @import("fn_pointers.zig");
        const types = c.table.types();
        const target = if (w.isOptional() and w.depth() == 1) w.item() else w;
        if (c_callbacks.cFunction(types, target)) |wf| if (c_callbacks.cFunction(types, v.type)) |vf| {
            const from = if (v.type.isOptional()) v.type.item() else v.type;
            if (from != target and (w.isOptional() or !v.type.isOptional()) and
                !fn_pointers.distinctExports(types, v.type, w) and
                fn_pointers.one(wf, vf)) return c.new(w, .{ .as_void = v });
        };
    }
    // Any raw pointer where an `AnyPtr` is expected, a `?Ptr<T>` where a `?AnyPtr` is.
    if (c.table.list.pointee(if (w.isOptional() and w.depth() == 1) w.item() else w) == .void) {
        const from = if (v.type.isOptional() and v.type.depth() == 1 and w.isOptional()) v.type.item() else v.type;
        if (c.table.list.pointee(from)) |to| if (to != .void) return c.new(w, .{ .as_void = v });
    }
    if (!w.isOptional()) return v;
    var x = v;
    while (true) : (x = x.kind.payload) {
        if (x.type == w) return x;
        if (x.type == w.item()) return c.new(w, .{ .wrap = x });
        if (x.kind != .payload) return v;
    }
}

/// The function type of `sig`, with `type_args` for its type parameters; `.err` after
/// an error in its signature.
pub fn sigType(c: *Checker, sig: Signature, type_args: []const Type) !Type {
    const modes = try c.arena.alloc(C.Mode, sig.params.len);
    const args = try c.arena.alloc(Type, sig.params.len + @intFromBool(sig.ret != null));
    for (sig.params, modes, args[0..sig.params.len]) |p, *m, *a| {
        m.* = if (p.mut) .mut else if (p.own) .own else .borrow;
        a.* = try c.table.list.subst(p.type, sig.type_params, type_args);
        if (a.* == .err) return .err;
    }
    if (sig.ret) |r| {
        args[sig.params.len] = try c.table.list.subst(r, sig.type_params, type_args);
        if (args[sig.params.len] == .err) return .err;
    }
    return c.table.list.function(.{ .modes = modes, .ret = sig.ret != null }, args);
}

/// The header of a function of the function type `t`, for a fix: `fn f(a: u32, b: mut
/// u32) bool`.
pub fn fnExample(c: *Checker, t: Type) ![]const u8 {
    const f = c.table.list.funcOf(t).?;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.arena, "fn f(");
    for (f.params, f.modes, 0..) |p, m, k| try out.print(c.arena, "{s}{c}: {s}{s}", .{ if (k > 0) ", " else "", @as(u8, 'a') + @as(u8, @intCast(@min(k, 25))), modeWord(m), try c.tn(p) });
    try out.append(c.arena, ')');
    if (f.ret) |r| try out.print(c.arena, " {s}", .{try c.tn(r)});
    return out.items;
}

/// Whether a function of type `from` can stand where function type `to` is taken: the
/// two take and return the same types, and each parameter in the same mode, but one
/// `to` takes with `own` may be borrowed, read-only or with `mut`. False when either is no
/// function type.
pub fn standsFor(c: *Checker, from: Type, to: Type) bool {
    const f = c.table.list.funcOf(from) orelse return false;
    const t = c.table.list.funcOf(to) orelse return false;
    if (f.modes.len != t.modes.len or (f.ret == null) != (t.ret == null)) return false;
    if (f.ret != null and f.ret.? != t.ret.?) return false;
    for (f.params, t.params, f.modes, t.modes) |a, b, m, n| {
        if (a != b or !(m == n or (m != .own and n == .own))) return false;
    }
    return true;
}

/// How a value of type `t` is borrowed where interface `want` is taken: through the table
/// of a type that implements it, or a constraint that grants it, or as an interface
/// that extends it. An interface value is borrowed as `std::Format` through the table of
/// its own interface's, whose `format` calls through the table it holds. Null when it
/// can't be, or `want` is no interface.
pub fn borrowedAs(c: *Checker, t: Type, want: Type) ?enum { dyn, upcast } {
    if (t == want or c.table.list.iface(want) == null) return null;
    const to = want.namedIndex().?;
    if (c.table.list.iface(t)) |from| {
        if (from.reaches(t.namedIndex().?, to)) return .upcast;
        // As `std::AnyThread`, a value of an interface that extends it, through the table
        // of its own interface's, as for `std::Format`: it has only `format`.
        const w = c.table.list.iface(want).?;
        return if (w.every or (w.threads and c.table.typeAt(t.namedIndex().?).std_ifaces.contains(.any_thread))) .dyn else null;
    }
    return if (c.table.list.satisfies(t, to)) .dyn else null;
}

/// The fix for a value of type `t` given where interface `iface` is taken, which `t`
/// doesn't implement; null when `iface` is no interface.
pub fn implementFix(c: *Checker, t: Type, iface: Type) !?[]const u8 {
    const i = iface.namedIndex() orelse return null;
    if (c.table.typeAt(i).iface == null) return null;
    return try unmetFix(c, t, i);
}

pub fn unmetFix(c: *Checker, t: Type, i: u32) ![]const u8 {
    // `std::AnyThread` as a parameter's type: the fix of a value a `spawn` line refuses.
    if (c.table.typeAt(i).iface.?.threads) if (c.table.list.threadBound(t)) |b| return threadFix(c.diags, c.table.list, b, c.src);
    return unmetFixIn(c.diags, c.table.list, t, i, c.src);
}

/// `t`, the type of local `e`, as a view of it holds it here: what it holds once for each
/// test that narrows it.
fn heldType(c: *Checker, e: *const ast.Expr, t: Type) !Type {
    var out = t;
    for (0..@import("flow.zig").narrowings(c, try c.pathOf(e))) |_| out = @import("helpers.zig").narrowed(out) orelse break;
    return out;
}

/// Moves local `i`, written `e`, to `sink`. `read` is its read in the checked tree,
/// which becomes the move.
pub fn move(c: *Checker, i: u32, e: *const ast.Expr, sink: Sink, read: *C.Expr) !void {
    const l = &c.locals.items[i];
    if (l.binding) |b| {
        const errors = c.diags.items.items.len;
        try refuse(c, e, sink, try heldType(c, e, read.type), "move-field", try c.print("`{s}` is a writable view of `{s}`, the place itself, so it can't be moved {s}: something must stay behind", .{ l.name, b.subject, sink.into }), try replaceOrCopy(c, e, sink, l.type));
        return c.callNoteSince(i, errors);
    }
    read.kind = .{ .moved = i };
    read.intent.take = true;
    l.moves += 1;
    // An interface value goes only where an interface is taken, as a parameter's type:
    // a local, a result or a type argument that would take it has had its error, and a
    // copy of it can't be made.
    if (c.table.list.iface(l.type) != null) return;
    if (l.anon.capture) {
        try c.report(e.start, "capture-move", try c.print("`{s}` is a local of the body this anonymous function is written in, which it borrows read-only for the call, so it can't be moved {s}", .{ l.name, sink.into }), try copyOrBorrow(c, e, sink, l.type));
        return;
    }
    if (l.loop.each) |x| if (x.mut) {
        const fix = try replaceOrCopy(c, e, sink, l.type);
        try refuse(c, e, sink, try heldType(c, e, read.type), "move-item", try c.print("`{s}` is an item of `{s}`, which the loop changes where it lies, so it can't be moved {s}: something must stay behind", .{ l.name, l.loop.item.?, sink.into }), fix);
        return;
    };
    if (l.tasks.locked != null) {
        const fix = try replaceOrCopy(c, e, sink, l.type);
        try refuse(c, e, sink, try heldType(c, e, read.type), "move-locked", try c.print("`{s}` is the data the mutex keeps, borrowed by this `lock`'s block alone, so it can't be moved {s}: something must stay behind", .{ l.name, sink.into }), fix);
        return;
    }
    if (l.mut_param) {
        const fix = try replaceOrCopy(c, e, sink, l.type);
        try refuse(c, e, sink, try heldType(c, e, read.type), "move-parameter", try c.print("`{s}` is a `mut` parameter, whose value the caller still owns and sees after the call, so it can't be moved {s}: something must stay behind", .{ l.name, sink.into }), try c.viewFirst(try c.inFix(i, sink), fix, c.isPlain(l.type)));
        return;
    }
    if (l.own_param and !sink.items) if (c.table.list.sliceItem(l.type)) |item| {
        try c.report(e.start, "own-items", try c.print("`{s}` holds the items `{s}` takes with `own`, which go on whole only where `own []T` takes them, so they can't be moved {s}", .{ l.name, try c.named(c.sig.?), sink.into }), try c.print("read them where they lie, as `{s}[i]` or `for x in {s}`; to keep them, move them into a list: `List<{s}>.from({s})`", .{ l.name, l.name, try c.tn(item), l.name }));
        return;
    };
    if (l.param) {
        const owner_fix = try ownOrCopy(c, i, e, sink, l.type);
        // A struct literal's field holds a view of it as a slice, which makes the literal a
        // view (`Checker.literalView`): first in a function whose result is a view into it.
        const in_it = if (c.sig) |sig| sig.view != null and sig.view.? == i else false;
        const fix = if (sink.view and (l.type == .string or c.table.list.isSlice(l.type))) fix: {
            const slice = try around(c, sink.span, e.start, e.end, try c.print("{s}[0..]", .{l.name}));
            if (in_it) break :fix try c.print("for a view of it, a slice of all of it: `{s}`; or {s}", .{ slice, owner_fix });
            break :fix try c.print("{s}; or, for a view of it, a slice of all of it: `{s}`", .{ owner_fix, slice });
        } else owner_fix;
        try refuse(c, e, sink, try heldType(c, e, read.type), "move-parameter", try c.print("`{s}` is a parameter, which borrows {f} the caller still owns, so it can't be moved {s}", .{ l.name, diag.an(try c.tn(l.type)), sink.into }), try c.viewFirst(try c.inFix(i, sink), fix, c.isPlain(l.type)));
        return;
    }
    try @import("views.zig").endViewsWith(c, .{ .local = i, .text = l.name }, e.start, try c.print("moved {s}", .{sink.into}), sink.string_from);
    if (c.flow.dead) return;
    l.flow.gone = true;
    // A value moved already has had its error at this use.
    if (l.flow.moved != null) return;
    l.flow.moved = .{ .at = e.start, .end = e.end, .into = sink.into, .span = sink.span, .ended = sink.ended, .could_borrow = sink.could_borrow, .string_from = sink.string_from };
}

/// The first fix for moving `e`, a value of type `t`, out of a `mut` parameter, in the
/// statement or value that spans `span`, before the copy: move it out with
/// `mem::replace`, which leaves another in its place, as in "move it out and leave `""`
/// in its place: `give(mem::replace(mut s, ""))`". Null for plain data, whose copy is
/// free.
fn replaceFix(c: *Checker, e: *const ast.Expr, span: [2]u32, t: Type) !?[]const u8 {
    if (c.isPlain(t)) return null;
    // A `?mut V` is a place of a `V` that may be absent: nothing replaces it untested.
    if (stripParens(e).kind == .name) if (c.findLocal(stripParens(e).kind.name)) |i| if (c.locals.items[i].binding) |b| if (b.maybe) return null;
    const src = c.src.text;
    const left = try c.leaveValue(t);
    const call = try c.print("mem::replace(mut {s}, {s})", .{ src[e.start..e.end], left orelse "…" });
    var whole = try around(c, span, e.start, e.end, call);
    if (std.mem.indexOfScalar(u8, whole, '\n') != null) whole = call;
    const mem = c.file.modules.find("std::mem").?;
    const import_it = if (c.file.imported(mem)) "" else ", with `import std::mem`";
    if (left) |v| return try c.print("move it out and leave `{s}` in its place: `{s}`{s}", .{ v, whole, import_it });
    return try c.print("move it out and leave another value in its place: `{s}`{s}", .{ whole, import_it });
}

/// The fixes for moving `e`, of type `t`, to `sink`, out of a place where something
/// must stay behind: `replaceFix`, then the copy, where `t` has one.
fn replaceOrCopy(c: *Checker, e: *const ast.Expr, sink: Sink, t: Type) ![]const u8 {
    // Plain items copied through a slice leave the place as it is: that fix first.
    if (try sliceCopy(c, e.start, e.end, sink, t)) |copy| return either(c, copy, try replaceFix(c, e, sink.span, t));
    return either(c, try replaceFix(c, e, sink.span, t), try copyFix(c, e.start, e.end, sink, t));
}

/// The fixes for moving `e`, of type `t`, to `sink` out of parameter `i`, which only
/// borrows it: `own` on the parameter, then the copy; the copy first where it is a
/// slice's (see `sliceCopy`), which changes nothing else.
fn ownOrCopy(c: *Checker, i: u32, e: *const ast.Expr, sink: Sink, t: Type) ![]const u8 {
    const own = try ownFix(c, i) orelse return copyOrBorrow(c, e, sink, t);
    if (try sliceCopy(c, e.start, e.end, sink, t)) |copy| return either(c, copy, own);
    return either(c, own, try copyFix(c, e.start, e.end, sink, t));
}

/// For parameter `i`, a borrow whose value the body moves, the fix that takes it with
/// `own`, so its caller gives the value away: "take it with `own`, `s: own String`,
/// …". Null when `own` can't be written on its type, as on plain data.
fn ownFix(c: *Checker, i: u32) !?[]const u8 {
    const l = c.locals.items[i];
    // The items of a slice, taken with `own`, go on only where `own []T` takes them.
    if (!c.moves(l.type) or c.isPlain(l.type) or c.table.list.isSlice(l.type)) return null;
    const sig = c.sig orelse return null;
    // An iterator's parameters are read-only (`iterator-param`).
    if (sig.iterator) return null;
    const t = try c.tn(l.type);
    // C gives up only a handle to an `export fn`.
    if (sig.exported) {
        if (optionalHandle(c.table.types(), l.type) == null) return null;
        return try c.print("take it with `own`, `{s}: own {s}`, so C gives the handle up", .{ l.name, t });
    }
    // An interface gives the function its signature: the change is made there too, and
    // `std`'s can't be changed.
    if (sig.fixed_by) |by| {
        if (std.mem.startsWith(u8, by, "std::")) return null;
        if (i == 0 and sig.on_value) return try c.print("declare `{s}` on an `own` value in `{s}` too, which gives `{s}` its signature: `own Self` there, `{s}: own {s}` here", .{ sig.short, by, try c.named(sig), l.name, t });
        return try c.print("take it with `own` in `{s}`'s `{s}` too, which gives `{s}` its signature: `{s}: own {s}` in both", .{ by, sig.short, try c.named(sig), l.name, t });
    }
    if (i == 0 and sig.on_value) return try c.print("declare `{s}` on an `own` value, `fn ({s}: own {s}).{s}({s})`, so its callers give `{s}` away, as `(own {s}).{s}({s})`", .{ sig.short, l.name, t, sig.short, if (sig.params.len > 1) "…" else "", l.name, l.name, sig.short, if (sig.params.len > 1) "…" else "" });
    return try c.print("take it with `own`, `{s}: own {s}`, so its callers give it away, with `own` before it", .{ l.name, t });
}

/// The first type, from `t` down along `steps`, that implements `std::Cleanup` and holds
/// the part the next step reads: its `cleanup` takes the whole value, so no part of it moves
/// out (design/memory.md, Copies and moves). Null when there is none.
fn dropsAround(c: *Checker, t: Type, steps: []const C.Part) ?Type {
    var at = t;
    for (steps) |p| {
        if (at == .err) return null;
        const b = (if (at.isUnion()) at.unionValue() else at).base();
        const s = b.namedIndex() orelse return null;
        const info = c.table.typeAt(s).*;
        if (info.drops) return b;
        if (p.variant) |v| {
            const vs = info.variants orelse return null;
            at = vs[v].fields[p.field].type;
        } else {
            if (p.field >= info.fields.len) return null;
            at = info.fields[p.field].type;
        }
    }
    return null;
}

/// Why no part moves out of a value of type `t`, as "a `Pair`, which implements
/// `std::Cleanup`: …", or "a value that holds a `Pair`, …" where `d`, the type that implements it,
/// is held in a value of `t`.
fn dropsWhole(c: *Checker, t: Type, d: Type) ![]const u8 {
    const held = if (t != .err and (if (t.isUnion()) t.unionValue() else t).base() == d) "" else "a value that holds ";
    return c.print("{s}{f}, which implements `std::Cleanup`: its `cleanup` is given the whole value, so no part of it moves out", .{ held, diag.an(try c.tn(d)) });
}

/// Adds part `steps` of local `i` to those the body moves out, for drop lowering.
fn recordPart(c: *Checker, i: u32, steps: []const C.Part) !void {
    const l = &c.locals.items[i];
    for (l.parts) |p| if (C.Part.eqlPath(p, steps)) return;
    l.parts = try std.mem.concat(c.arena, []const C.Part, &.{ l.parts, &.{steps} });
}

/// Marks part `p` of local `i` moved here.
fn markPart(c: *Checker, i: u32, p: PartMove) !void {
    const l = &c.locals.items[i];
    l.flow.parts = try std.mem.concat(c.arena, PartMove, &.{ l.flow.parts, &.{p} });
}

/// Moves `v`, the field `e` reads, to `sink`: out of a local the function owns, or out of
/// a new value that nothing names, such as a call's result, through fields of structs
/// only. Any other is reported, with the fix.
/// How a value read through fields and payloads is reached: from `root`, by the fields
/// `steps`, innermost first. `through` is the first optional, `T!E` or error those go
/// through, read from the value at `above` fields from it, or null when they go through none
/// that is changed as a whole. What a local's own optional or `T!E` holds, once a test has
/// narrowed it, is not: it gives a field up as the local itself does, and
/// `steps` are from that value. An optional field, as `r.o` in `r.o.name`, and an error are.
pub const Reach = struct {
    root: *C.Expr,
    steps: []C.Part,
    through: ?*C.Expr = null,
    above: usize = 0,
    /// The type of the value `through` reads from, as `?Pair` for `r.o`, and whether it
    /// reads an error.
    whole: Type = .err,
    error_of: bool = false,
    /// Whether that value, as `r.o`, is in turn held by one changed as a whole, so that
    /// naming it with `let` would move it out of that one.
    nested: bool = false,
};

pub fn reach(arena: std.mem.Allocator, v: *C.Expr) !Reach {
    var steps: std.ArrayList(C.Part) = .empty;
    var r: Reach = .{ .root = v, .steps = &.{} };
    // Whether a payload below the first has been met, past the fields read from it.
    var deeper = false;
    while (true) switch (r.root.kind) {
        .field => |f| {
            if (deeper) r.nested = true;
            try steps.append(arena, .{ .field = f.index, .variant = if (f.arm) |arm| arm.index else null });
            r.root = f.object;
        },
        .payload, .error_of => |inner| {
            if (r.through == null) {
                r.through = r.root;
                r.above = steps.items.len;
                r.whole = inner.type;
            } else if (steps.items.len != r.above) {
                deeper = true;
                if (r.root.kind == .error_of) r.nested = true;
            }
            if (r.root.kind == .error_of and steps.items.len == r.above) r.error_of = true;
            r.root = inner;
        },
        else => break,
    };
    r.steps = steps.items;
    if (r.through != null and !r.error_of and steps.items.len == r.above and r.root.kind == .local) r.through = null;
    return r;
}

fn fieldMove(c: *Checker, e: *const ast.Expr, v: *C.Expr, sink: Sink) !void {
    const t = v.type;
    const field = c.source(e);
    const r = try reach(c.arena, v);
    const x = r.root;
    const through = r.through;
    const above = r.above;
    var names: std.ArrayList([]const u8) = .empty;
    var root = e;
    while (root.kind == .field) {
        try names.append(c.arena, root.kind.field.name.text);
        root = stripParens(root.kind.field.object);
    }
    std.mem.reverse([]const u8, names.items);
    std.mem.reverse(C.Part, r.steps);
    if (x.kind == .list_index and root.kind == .index) return itemMove(c, e, root, t, sink, c.table.list.holder(x.kind.list_index.object.type));
    if (x.kind != .local) {
        // A new value that nothing names gives the field up, and the rest of it is
        // dropped at the end of the statement, as any temporary is. `??` always moves
        // the optional, so its value is a new one too. Any other value may be a view.
        // A call marked `in` gives a view, even after `try` checks its error.
        const object = c.source(root);
        const name = if (x.type.base().namedIndex()) |s| valueName("_", c.table.typeAt(s).name) else "x";
        var path: std.ArrayList(u8) = .empty;
        try path.appendSlice(c.arena, name);
        for (names.items) |n| try path.print(c.arena, ".{s}", .{n});
        const producer = if (x.kind == .@"try") x.kind.@"try".operand else x;
        const new = through == null and switch (producer.kind) {
            .call => |call| call.through != null or c.table.sigAt(call.func).view == null,
            .struct_lit, .clone, .default => true,
            else => false,
        };
        if (new) {
            if (dropsAround(c, x.type, r.steps)) |d| {
                const mem = c.file.modules.find("std::mem").?;
                const named = try c.print("name the value first, as in `var {s} = {s}`, then move `{s}` out with `mem::replace(mut {s}, {s})`, which leaves another in its place{s}", .{ name, object, path.items, path.items, try c.leaveValue(t) orelse "…", if (c.file.imported(mem)) "" else ", with `import std::mem`" });
                return c.report(e.start, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, {s}", .{ field, diag.an(try c.tn(t)), object, try dropsWhole(c, x.type, d) }), try either(c, named, try copyFix(c, e.start, e.end, sink, t)));
            }
            v.kind = .{ .taken_from = .{ .object = x, .path = r.steps } };
            v.intent.take = true;
            return;
        }
        const named = try c.print("name the value first, as in `let {s} = {s}`, then move `{s}`", .{ name, object, path.items });
        return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, and a field moves only out of a local the function owns or a new value, such as a call's result", .{ field, diag.an(try c.tn(t)), object }), try either(c, named, try copyFix(c, e.start, e.end, sink, t)));
    }
    const i = x.kind.local;
    const l = c.locals.items[i];
    const name = l.name;
    if (l.binding) |b| return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, a writable view of `{s}`: something must stay behind", .{ field, diag.an(try c.tn(t)), name, b.subject }), try replaceOrCopy(c, e, sink, t));
    if (l.anon.capture) return c.report(e.start, "capture-move", try c.print("this moves `{s}`, {f}, out of `{s}`, a local of the body this anonymous function is written in, which it borrows read-only for the call", .{ field, diag.an(try c.tn(t)), name }), try copyOrBorrow(c, e, sink, t));
    if (l.loop.each) |it| if (it.mut) return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, an item of `{s}` that the loop changes where it lies: something must stay behind", .{ field, diag.an(try c.tn(t)), name, l.loop.item.? }), try replaceOrCopy(c, e, sink, t));
    if (l.tasks.locked != null) return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, the data the mutex keeps, borrowed by this `lock`'s block alone: something must stay behind", .{ field, diag.an(try c.tn(t)), name }), try replaceOrCopy(c, e, sink, t));
    if (l.mut_param) return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of the `mut` parameter `{s}`, whose value the caller still owns: something must stay behind", .{ field, diag.an(try c.tn(t)), name }), try c.viewFirst(try c.inFix(i, sink), try replaceOrCopy(c, e, sink, t), c.isPlain(t)));
    if (l.param) {
        const fix = try ownOrCopy(c, i, e, sink, t);
        return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of the parameter `{s}`, which only borrows its value", .{ field, diag.an(try c.tn(t)), name }), try c.viewFirst(try c.inFix(i, sink), fix, c.isPlain(t)));
    }
    if (through != null) {
        // The optional the field is in, as written.
        var held = e;
        for (0..above) |_| held = stripParens(held.kind.field.object);
        const message = if (r.error_of)
            try c.print("this moves `{s}`, {f}, out of what `{s}` holds, and an error is changed as a whole", .{ field, diag.an(try c.tn(t)), c.source(held) })
        else if (r.whole.isUnion())
            try c.print("this moves `{s}`, {f}, out of what `{s}` holds, {f}, which is changed as a whole", .{ field, diag.an(try c.tn(t)), c.source(held), diag.an(try c.tn(r.whole)) })
        else
            try c.print("this moves `{s}`, {f}, out of what the optional `{s}` holds, and an optional is changed as a whole", .{ field, diag.an(try c.tn(t)), c.source(held) });
        // Named with `let`, the value is no longer the optional or the `T!E`, and
        // gives the field up; held by another, it would be moved out of that one, and
        // the narrowing doesn't follow it into a `let` of the outer one.
        if (r.nested) return refuse(c, e, sink, t, "move-field", message, try copyOrBorrow(c, e, sink, t));
        const y = try c.freshNamed(if (through.?.type.base().namedIndex()) |s| valueName("_", c.table.typeAt(s).name) else "y");
        var moved: std.ArrayList(u8) = .empty;
        try moved.appendSlice(c.arena, y);
        for (names.items[names.items.len - above ..]) |n| try moved.print(c.arena, ".{s}", .{n});
        const named = try c.print("name the value first, as in `let {s} = own {s}`, then take `own {s}`", .{ y, c.source(held), moved.items });
        return refuse(c, e, sink, t, "move-field", message, try either(c, named, try copyFix(c, e.start, e.end, sink, t)));
    }
    if (dropsAround(c, x.type, r.steps)) |d| return refuse(c, e, sink, t, "move-field", try c.print("this moves `{s}`, {f}, out of `{s}`, {s}", .{ field, diag.an(try c.tn(t)), name, try dropsWhole(c, x.type, d) }), try replaceOrCopy(c, e, sink, t));
    try @import("views.zig").endViewsWith(c, .{ .local = i, .fields = names.items, .text = field }, e.start, try c.print("moved {s}", .{sink.into}), sink.string_from);
    const projection = for (r.steps) |step| {
        if (step.variant == null) continue;
        const saved = try c.arena.create(C.Expr);
        saved.* = v.*;
        break saved;
    } else null;
    v.kind = .{ .taken = .{ .local = i, .path = r.steps, .projection = projection } };
    v.intent.take = true;
    c.locals.items[i].moves += 1;
    try recordPart(c, i, r.steps);
    // A part moved already, or a value, has had its error at this use.
    if (c.flow.dead or l.flow.moved != null) return;
    for (l.flow.parts) |p| if (meets(p.names, names.items, false)) return;
    try markPart(c, i, .{
        .names = names.items,
        .move = .{ .at = e.start, .end = e.end, .into = sink.into, .span = sink.span, .could_borrow = sink.could_borrow, .string_from = sink.string_from },
        .text = try c.print("`{s}`", .{field}),
        .type = t,
        .assignable = true,
    });
}

/// The text of `span` with `.clone()` after the moved value at `start..end`, of type
/// `ty`, unless that is plain data, which is copied without a word; or the value alone
/// with it when the span is on more than one line. Null when `ty` has no copy (see
/// `copyOf`).
pub fn withCopy(c: *Checker, start: u32, end: u32, span: [2]u32, ty: Type) !?[]const u8 {
    const t = c.src.text;
    const copied = try copyOf(c, t[start..end], ty) orelse return null;
    const word = copied[end - start ..];
    // The value of a `try` is named on a line before, and the name copied: `.clone()`
    // after the call would be the copy of a `T!E`. So is that of a call that gives a
    // `T!E` with no `try`, which has a value once its error is tested. Each caller
    // writes the fix between two backticks, which the two lines here close and open
    // again.
    const tried = std.mem.startsWith(u8, t[start..end], "try ");
    const fails = ty.isUnion() and end > start and t[end - 1] == ')';
    if (word.len > 0 and (tried or fails)) {
        const y = try c.freshName();
        const rest = try around(c, span, start, end, try c.print("{s}{s}", .{ y, word }));
        return try c.print("let {s} = {s}`, {s} `{s}", .{ y, t[start..end], if (tried) "then" else "then, once its error is tested,", if (std.mem.indexOfScalar(u8, rest, '\n') == null) rest else try c.print("{s}{s}", .{ y, word }) });
    }
    const whole = try around(c, span, start, end, copied);
    if (std.mem.indexOfScalar(u8, whole, '\n') == null) return whole;
    return try c.print("{s}{s}", .{ t[start..end], word });
}

/// The text of `span` with `middle` in place of `start..end`, a place a fix gives no
/// longer: the `own` before it goes, and the parentheses of `(own x).f()` with it.
pub fn around(c: *Checker, span: [2]u32, start: u32, end: u32, middle: []const u8) ![]const u8 {
    const t = c.src.text;
    var a = start;
    var b = end;
    if (a >= span[0] + 4 and std.mem.eql(u8, t[a - 4 .. a], "own ") and (a == span[0] + 4 or !isNameByte(t[a - 5]))) {
        a -= 4;
        // `(own x).f()`, not a call's `f(own x)`.
        const opened = a > span[0] and t[a - 1] == '(' and (a - 1 == span[0] or !(isNameByte(t[a - 2]) or t[a - 2] == '>'));
        if (opened and b + 1 < span[1] and t[b] == ')' and t[b + 1] == '.') {
            a -= 1;
            b += 1;
        }
    }
    return c.print("{s}{s}{s}", .{ t[span[0]..a], middle, t[b..span[1]] });
}

/// The fix that moves a copy of the value at `start..end`, of type `ty`, to `sink`:
/// "move a copy: `keep(s.clone())`" (see `withCopy`), or a slice's (see `sliceCopy`). Null when `ty` has no `clone`,
/// as a file or a value that holds one, or where `sink` ends the value (`enderName`):
/// each fix that offers a copy comes from here, so none offers one that is `no-clone`,
/// or one that a `close` would end, leaving the value itself open.
fn copyFix(c: *Checker, start: u32, end: u32, sink: Sink, ty: Type) !?[]const u8 {
    if (enderName(c, sink.into, sink.ended, ty) != null) return null;
    if (sink.string_from) return try @import("operators.zig").stringOverAlternatives(c, c.src.text[start..end]);
    if (try sliceCopy(c, start, end, sink, ty)) |copy| return copy;
    return try c.print("move a copy: `{s}`", .{try withCopy(c, start, end, sink.span, ty) orelse return null});
}

/// For a list of plain data at `start..end` given to `sink`, an `own []T`, the copy
/// with no `.clone()`: a slice of it, whose items `own []T` copies, as in "borrow it as
/// a slice, …: `let pixels: []u8 = img.pixels`, then `out->append(pixels)`". Null for
/// another value or sink.
fn sliceCopy(c: *Checker, start: u32, end: u32, sink: Sink, ty: Type) !?[]const u8 {
    if (!sink.items) return null;
    const l = c.table.list.listOf(ty) orelse return null;
    if (!c.isPlain(l.item)) return null;
    const t = c.src.text;
    const x = t[start..end];
    // Named for the field it borrows, as `pixels`, else for what it holds.
    const last = x[if (std.mem.lastIndexOfScalar(u8, x, '.')) |dot| dot + 1 else 0..];
    const named = last.len > 0 and last.len < x.len and for (last) |ch| {
        if (!isNameByte(ch)) break false;
    } else true;
    const y = try c.freshNamed(if (named) last else "items");
    const rest = try around(c, sink.span, start, end, y);
    return try c.print("borrow it as a slice, whose plain items `own []T` copies: `let {s}: []{s} = {s}`, then `{s}`", .{ y, try c.tn(l.item), x, if (std.mem.indexOfScalar(u8, rest, '\n') == null) rest else y });
}

/// Why a value of type `t` has no copy, as a fix says it: "an `fs::FileReader` has no
/// copy", or "an `Answer` holds an `fs::FileReader`, which has no copy". Null when it has
/// one (see `uncloned`).
pub fn noCopy(c: *Checker, t: Type) !?[]const u8 {
    if (t == .err) return null;
    const u = c.uncloned(t) orelse return null;
    if (u == t.base()) return try c.print("{f} has no copy", .{diag.an(try c.tn(u))});
    return try c.print("{f} holds {f}, which has no copy", .{ diag.an(try c.tn(t)), diag.an(try c.tn(u)) });
}

/// `first`, then `second` after "; or ", leaving out a null one: two fixes the writer
/// picks from, as a copy that `copyFix` may not give. Each caller has one that isn't null.
fn either(c: *Checker, first: ?[]const u8, second: ?[]const u8) ![]const u8 {
    const a = first orelse return second.?;
    const b = second orelse return a;
    return c.print("{s}; or {s}", .{ a, b });
}

/// Reports `e`, which can't be moved to `sink`, as `code` and `message`, with `fix`; where
/// `own` stands on a `let`'s value, the edit that drops it comes first: the `let` then
/// names the place, a read-only view of it, and moves nothing. Not where the rest of the
/// block gives the name away, which no view can be, or changes the place, which a view
/// of it would forbid (see `viewBreaks`).
fn refuse(c: *Checker, e: *const ast.Expr, sink: Sink, ty: Type, code: []const u8, message: []const u8, fix: []const u8) !void {
    const g = sink.own_let orelse return c.report(e.start, code, message, fix);
    // A `let` declared without a value is given away anywhere after its declaration,
    // past the branch that assigns it.
    const after = if (!sink.once) c.statement.after else if (c.findLocal(sink.local.?)) |i| c.locals.items[i].after else return c.report(e.start, code, message, fix);
    if (viewBreaks(c, sink.local.?, g.kind.give, after)) return c.report(e.start, code, message, fix);
    const t = c.src.text;
    const line = try c.print("{s}{s}{s}", .{ t[sink.span[0]..g.start], c.source(g.kind.give), t[g.end..sink.span[1]] });
    var edit: Checker.Edit = .{ .start = sink.span[0], .end = sink.span[1], .text = line, .lead = "remove `own`: ", .note = try c.print(", a read-only view of it; or {s}", .{fix}) };
    // An untyped `let` shows the type of the place it now names, `ty`.
    if (!sink.once) if (c.statement.current) |s| if (s == .local) {
        const l = s.local;
        const view = c.source(g.kind.give);
        if (!l.pull and l.type_name == null and l.start == sink.span[0] and l.value.?.end == sink.span[1]) if (try typed_locals.bindingType(c, ty, view, null, l.name.start)) |typed| {
            var value: Checker.Edit = .{ .start = g.start, .end = g.end, .text = view };
            value.lead = edit.lead;
            value.note = edit.note;
            edit = try typed.forLocal(c, l, value);
        };
    };
    try c.reportEdit(e.start, code, message, edit);
}

/// Whether `name`, the `let` being checked, made a view of `place` would break in `after`,
/// the statements after it in its block: given away under `own` (`keep(own n)`,
/// `Pair{ a: own n }`) or returned whole by a function that returns an owner; or read
/// after a change of the place's root (`msg->append("!")`, `msg = …`, `f(mut msg)`,
/// `for x in mut msgs`), which a view of it forbids while the view is in use. Read from the
/// text: a later `let` of the same name counts too; a change by a call counts from the
/// call's start, as the call holds what it reads while it changes the place
/// (`msg->append(s)`, an anonymous function that reads `s`); one by an assignment from
/// after its value; one in a loop from the loop's start, as the next pass reads after it.
/// A second view made of it isn't followed.
fn viewBreaks(c: *Checker, name: []const u8, place: *const ast.Expr, after: []const ast.Stmt) bool {
    const Uses = struct {
        name: []const u8,
        root: ?[]const u8,
        owner: bool,
        given: bool = false,
        /// The start of the last read of `name`.
        read: u32 = 0,
        /// Where the first change of the place starts to count.
        changed: u32 = std.math.maxInt(u32),
        /// The start of the outermost loop being walked.
        loop_start: ?u32 = null,
        /// The start of the innermost call being walked.
        call: ?u32 = null,

        fn named(u: *const @This(), x: *const ast.Expr) bool {
            const y = stripParens(x);
            return y.kind == .name and std.mem.eql(u8, y.kind.name, u.name);
        }

        fn changes(u: *@This(), x: *const ast.Expr, at: u32) void {
            const root = u.root orelse return;
            const y = @import("views.zig").partRoot(x.wholeWrite() orelse x);
            if (y.kind == .name and std.mem.eql(u8, y.kind.name, root)) u.changed = @min(u.changed, u.loop_start orelse at);
        }

        pub fn assign(u: *@This(), a: ast.Assign) void {
            u.changes(a.target, a.value.end);
            u.expr(a.target);
            u.expr(a.value);
        }

        pub fn loop(u: *@This(), f: ast.For) void {
            const outer = u.loop_start == null;
            if (outer) u.loop_start = f.start;
            if (f.header == .each) if (f.header.each.mut != null) u.changes(f.header.each.items, f.start);
            ast.walk(f.header, u);
            ast.walk(f.body, u);
            if (outer) u.loop_start = null;
        }

        pub fn expr(u: *@This(), x: *const ast.Expr) void {
            switch (x.kind) {
                .name => |n| if (std.mem.eql(u8, n, u.name)) {
                    u.read = @max(u.read, x.start);
                },
                .give => |given| if (u.named(given)) {
                    u.given = true;
                },
                .borrow_mut => |inner| u.changes(inner, u.call orelse x.start),
                .method_call => |call| if (call.arrow) u.changes(call.object, x.start),
                else => {},
            }
            switch (x.kind) {
                .call, .method_call, .path_call => {
                    const outer = u.call;
                    u.call = x.start;
                    x.children(u);
                    u.call = outer;
                },
                else => x.children(u),
            }
        }

        pub fn ret(u: *@This(), r: ast.Return) void {
            const v = r.value orelse return;
            if (u.owner and u.named(v)) u.given = true;
            u.expr(v);
        }
    };
    const root = @import("views.zig").partRoot(place);
    var u: Uses = .{ .name = name, .root = if (root.kind == .name) root.kind.name else null, .owner = if (c.sig) |s| s.view == null else true };
    ast.walk(after, &u);
    return u.given or u.read >= u.changed;
}

/// The fix for moving `e`, of type `ty`, to `sink`, out of a place that only borrows it,
/// where no other fix is left: `copyFix`; where the sink ends the value, "call `close`
/// on `tx` where it is owned instead"; or where `ty` has no copy, "pass `f` where it is
/// used instead: an `fs::FileReader` has no copy".
fn copyOrBorrow(c: *Checker, e: *const ast.Expr, sink: Sink, ty: Type) ![]const u8 {
    if (try copyFix(c, e.start, e.end, sink, ty)) |copy| return copy;
    const x = c.source(e);
    if (enderName(c, sink.into, sink.ended, ty)) |name| return c.print("call `{s}` on `{s}` where it is owned instead: on a copy, `{s}` would leave `{s}` open", .{ name, x, name, x });
    return c.print("pass `{s}` where it is used instead: {s}", .{ c.source(e), (try noCopy(c, ty)).? });
}

/// The fix for a use, after move `m` of `moved`, of type `ty`, of `moved` or of `used`,
/// which held it: "to keep `s`, move a copy: `keep(s.clone())`", with `keep` what the
/// copy keeps; where the move ends the value, as `close`, "`close` ends `tx`: call it
/// after its last use"; or where `ty` has no copy, "an `fs::FileReader` has no copy:
/// pass `f` on line 4 instead, or move it after its last use", a borrow where the move
/// is into a function the program declares. Each is written in backticks. The take's own
/// error, a missing `own`, gets a fix that keeps the value too (`usedAfterTake`).
pub fn keepCopyFix(c: *Checker, keep: []const u8, moved: []const u8, used: ?[]const u8, m: Move, ty: Type) ![]const u8 {
    try usedAfterTake(c, m, ty);
    if (try copyFix(c, m.at, m.end, .{ .into = m.into, .span = m.span, .ended = m.ended, .string_from = m.string_from }, ty)) |copy| return c.print("to keep {s}, {s}", .{ keep, copy });
    const last = if (used) |u| try c.print("the last use of {s}", .{u}) else "its last use";
    if (enderName(c, m.into, m.ended, ty)) |name| return c.print("`{s}` ends {s}: call it after {s}", .{ name, moved, last });
    if (!m.could_borrow) return c.print("{s}: move {s} after {s}", .{ (try noCopy(c, ty)).?, moved, last });
    return c.print("{s}: pass {s} on line {d} instead, or move it after {s}", .{ (try noCopy(c, ty)).?, moved, c.lineOf(m.at), last });
}

/// Gives the `own-missing` error at move `m`, of a value of type `ty`, the fix for a place
/// read after it is taken, as an error at that read found: its edit, `own x`, would leave
/// that error. Where the take is a call that ends the value, as `close` or `finish`, words
/// that make it after the last use, as a copy ended would leave the value open; of bytes
/// given to `String.from`, the ways to borrow or copy them; else a copy, `x.clone()`,
/// written in its place; or, where the value has no copy, words that give it away at its
/// last use. Called again for the same move, it gives the same fix.
fn usedAfterTake(c: *Checker, m: Move, ty: Type) !void {
    const d = for (c.diags.items.items) |*d| {
        if (std.mem.eql(u8, d.name, "own-missing") and std.mem.eql(u8, d.file, c.src.name) and d.edit.len > 0 and d.edit[0].start == m.at and d.edit[0].end == m.end) break d;
    } else return;
    const x = c.src.text[m.at..m.end];
    // `own x`, or `(own x)` on the value a call is made on.
    const written = d.edit[0].text;
    const fix: Checker.Fix = if (enderName(c, m.into, m.ended, ty)) |name|
        .{ .text = try c.print("`{s}` is used after this, and `{s}` ends it: end it after its last use, with `{s}` there", .{ x, name, written }) }
    else if (m.string_from)
        .{ .text = try @import("operators.zig").stringOverAlternatives(c, x) }
    else if (try copyOf(c, x, ty)) |copy|
        try c.fixOf(.{ .start = m.at, .end = m.end, .text = copy, .note = try c.print(", a copy, as `{s}` is used after this; `own {s}` would give it up", .{ x, x }) })
    else
        .{ .text = try c.print("{s}, and `{s}` is used after this: give it away at its last use or after it, with `{s}` there", .{ (try noCopy(c, ty)) orelse return, x, written }) };
    d.fix = fix.text;
    d.edit = fix.edit;
}

/// The type of a copy of a value of type `t`, as a fix names it: of a slice, the list
/// its `.clone()` gives.
pub fn copyType(c: *Checker, t: Type) ![]const u8 {
    if (c.table.list.sliceItem(t)) |item| return c.print("List<{s}>", .{try c.tn(item)});
    return c.tn(t);
}

/// A copy of `x`, of type `t`, as written: `x` itself for plain data, which is copied
/// without a word, and `x.clone()` for any other value, or one whose type isn't known
/// here, null; null for a value with no copy, a resource or one that holds one, as a
/// file (see `noCopy`). Every fix that copies writes its copy here, so none offers a
/// `.clone()` that is `no-clone`.
pub fn copyOf(c: *Checker, x_: []const u8, t: ?Type) !?[]const u8 {
    // A copy is a new value, which gives nothing up: `own x` copied is `x.clone()`.
    const x = if (std.mem.startsWith(u8, x_, "own ")) x_[4..] else x_;
    if (t) |u| {
        if (!c.moves(u)) return x;
        if (try noCopy(c, u) != null) return null;
    }
    // `.clone()` after `a ?? b` would copy `b` alone.
    if (topLevelDefault(x)) return try c.print("({s}).clone()", .{x});
    return try c.print("{s}.clone()", .{x});
}

/// Whether `x`, an expression as written, is `a ?? b` outside any brackets or string: a
/// `??T` in a type's arguments is inside `<…>`.
fn topLevelDefault(x: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var k: usize = 0;
    while (k < x.len) : (k += 1) switch (x[k]) {
        '\\' => k += @intFromBool(quoted),
        '"' => quoted = !quoted,
        '(', '[', '{', '<' => depth += @intFromBool(!quoted),
        ')', ']', '}', '>' => depth -|= @intFromBool(!quoted),
        '?' => if (!quoted and depth == 0 and k + 1 < x.len and x[k + 1] == '?') return true,
        else => {},
    };
    return false;
}

/// `start`, as `line = `, then a copy of `e`, a value of type `t`, as a fix writes it
/// between two backticks: `line = s.trim().clone()`. The value of a `try` is named on
/// a line before, and the name copied, as `.clone()` after the call would be the copy
/// of a `T!E`: the two lines close the backticks and open them again. Null when `t` has
/// no copy.
pub fn copyInto(c: *Checker, start: []const u8, e: *const ast.Expr, t: Type) !?[]const u8 {
    const x = c.source(stripParens(e));
    if (stripParens(e).kind != .@"try" or !c.moves(t)) return try c.print("{s}{s}", .{ start, try copyOf(c, x, t) orelse return null });
    const y = try c.freshName();
    return try c.print("let {s} = {s}`, then `{s}{s}", .{ y, x, start, try copyOf(c, y, t) orelse return null });
}

/// A `moved` error explains why a type isn't plain when the writer declares its
/// fields: a field added in one module can turn a copy in another into a move
/// (design/memory.md, Costs accepted). An array is as its items are.
fn explainMove(types: Infos, t: Type) bool {
    const s = t.base().namedIndex() orelse return false;
    const info = infoAt(types, s);
    if (info.array != null and info.generic != s) return explainMove(types, info.args[0]);
    return !(info.param or info.iface != null or info.src.in_std);
}

/// Reports a use, at `at`, of local `i`, which move `m` left with no value, in this
/// pass of a loop or in an earlier one. Each move is reported once.
pub fn reportMoved(c: *Checker, i: u32, at: u32, m: Move, earlier_pass: bool) !void {
    const reported = c.diags.items.items.len;
    defer causedBy(c, reported, m);
    for (c.ownership.reported_moves.items) |r| if (r == moveKey(i, m.at)) return;
    try c.ownership.reported_moves.append(c.arena, moveKey(i, m.at));
    const l = c.locals.items[i];
    try usedAfterTake(c, m, l.type);
    if (closedInto(m.into)) return c.reportClosed(at, l.name, m, earlier_pass);
    if (m.ended) |by| if (c.usedUpOf(l.type)) |u| return c.reportEnded(at, l, m, u, by, earlier_pass);
    // Recovery tracks a move even if the type only moves because a field erred.
    // Don't tell the writer to repair a move that may turn out to be a copy.
    const types = c.table.types();
    const plain = classifyPlain(types, l.type);
    if (plain == .unknown) return;
    const line = c.src.lineCol(m.at).line;
    const where = if (c.src.lineCol(at).line == line) "on this line" else try c.print("on line {d}", .{line});
    const said = if (!earlier_pass)
        try c.print("`{s}` was moved {s} {s}, so it can't be used here", .{ l.name, m.into, where })
    else if (at == m.at)
        try c.print("`{s}` was moved {s} here in an earlier pass of the loop, so it can't be moved again", .{ l.name, m.into })
    else
        try c.print("`{s}` was moved {s} {s} in an earlier pass of the loop, so it can't be used here", .{ l.name, m.into, where });
    const message = if (plain != .plain and explainMove(types, l.type))
        try c.print("{s}: {f} isn't plain data, as {s}", .{ said, diag.an(try c.tn(l.type)), try plainWhy(c.diags, types, l.type, plain, c.src) })
    else
        said;
    // A value with no copy, as a request that borrows its connection: what is read of it
    // after the move is copied before, when that has a copy; in a loop it moves once.
    if (c.uncloned(l.type)) |u| {
        const holds = try c.print("`{s}` {s} {f}, which has no copy", .{ l.name, if (u == l.type.base()) "is" else "holds", diag.an(try c.tn(u)) });
        if (earlier_pass) {
            const once = try c.print("{s}, so it moves in one pass only: leave the loop after the move, by `break` or `return`, or move it after the loop", .{holds});
            return c.report(at, "moved", message, if (l.mutable) try c.print("{s}; or give `{s}` a new value after the move, before the next pass", .{ once, l.name }) else once);
        }
        const path = try fieldPathAt(c, at, l.type);
        const fix = if (path != null and c.uncloned(path.?.type) == null) blk: {
            const y = try c.freshNamed(path.?.last);
            break :blk try c.print("copy what is read of it before line {d}, where it moves, as {s}: `let {s} = {s}` above that line, then read `{s}` here", .{ line, holds, y, (try copyOf(c, path.?.text, path.?.type)).?, y });
        } else try c.print("use it before line {d}, where it moves: {s}", .{ line, holds });
        return c.report(at, "moved", message, fix);
    }
    const name = try c.print("`{s}`", .{l.name});
    const keep = try keepCopyFix(c, name, name, null, m, l.type);
    const fix = if (earlier_pass and l.mutable) try c.print("{s}; or give `{s}` a new value after the move, before the next pass", .{ keep, l.name }) else keep;
    try c.report(at, "moved", message, fix);
}

/// Names move `m` the cause (`diag.Diagnostic.cause`) of each diagnostic reported since the
/// list held `from`: an error of a use after it is the move's.
pub fn causedBy(c: *Checker, from: usize, m: Move) void {
    const all = c.diags.items.items;
    if (from < all.len) for (all[from..]) |*d| {
        if (d.cause == null) d.cause = m.at;
    };
}

/// The fields read, as written at `at`, of a value of type `t` there, as `req.path` of
/// `req.path.bytes()`, with the type of the last and its name; null where no field
/// follows the name.
fn fieldPathAt(c: *Checker, at: u32, t: Type) !?struct { text: []const u8, last: []const u8, type: Type } {
    const src = c.src.text;
    var end: usize = at;
    while (end < src.len and isNameByte(src[end])) end += 1;
    var ty = t;
    var last: []const u8 = "";
    while (end < src.len and src[end] == '.') {
        var k = end + 1;
        while (k < src.len and isNameByte(src[k])) k += 1;
        // A call is no field.
        if (k == end + 1 or (k < src.len and src[k] == '(')) break;
        const s = ty.namedIndex() orelse break;
        const info = c.table.typeAt(s).*;
        const f = info.field(src[end + 1 .. k]) orelse break;
        ty = info.fields[f].type;
        last = src[end + 1 .. k];
        end = k;
    }
    if (last.len == 0) return null;
    return .{ .text = src[at..end], .last = last, .type = ty };
}

/// Reports a use, at `at`, of the part of local `i` that `names` reach (see `usePart`),
/// which meets part `p`, moved out in this pass of a loop or in an earlier one. Each
/// move is reported once, except where separate capture sites need separate repairs.
/// Returns whether the diagnostic explains that this use is a capture.
pub fn reportPart(c: *Checker, i: u32, at: u32, p: PartMove, names: []const []const u8, assign: bool, earlier_pass: bool, capture: ?CaptureRead, parts: []const PartMove) !bool {
    const m = p.move;
    const reported = c.diags.items.items.len;
    defer causedBy(c, reported, m);
    const l = c.locals.items[i];
    // As in `reportMoved`: a part that moves only because a field erred may be a copy.
    if (classifyPlain(c.table.types(), p.type) == .unknown) return false;
    const extraction = if (capture) |read| try capturePartFix(c, l, at, read, parts) else null;
    // Fixing a capture of an intact field does not undo the move. Report other
    // uses independently, so applying that fix does not uncover a hidden error.
    if (extraction == null or earlier_pass or c.loop.flows.items.len != 0) {
        for (c.ownership.reported_moves.items) |r| if (r == moveKey(i, m.at)) return false;
        try c.ownership.reported_moves.append(c.arena, moveKey(i, m.at));
    }
    if (extraction) |fix| {
        const pass = if (earlier_pass) " in an earlier pass of the loop" else "";
        const message = try c.print("this anonymous function captures all of `{s}`, but {s} was moved {s} on line {d}{s}", .{ l.name, p.text, m.into, c.lineOf(m.at), pass });
        try c.reportFix(at, "moved", message, fix);
        return true;
    }
    if (closedInto(m.into)) {
        try usedAfterTake(c, m, p.type);
        try c.reportClosed(at, c.src.text[m.at..m.end], m, earlier_pass);
        return false;
    }
    var used: std.ArrayList(u8) = .empty;
    try used.appendSlice(c.arena, l.name);
    for (names) |n| if (std.mem.eql(u8, n, item_step)) try used.appendSlice(c.arena, "[…]") else try used.print(c.arena, ".{s}", .{n});
    const line = c.src.lineCol(m.at).line;
    const where = if (c.src.lineCol(at).line == line) "on this line" else try c.print("on line {d}", .{line});
    const pass = if (earlier_pass) " in an earlier pass of the loop" else "";
    const verb = if (assign) "assigned" else "used";
    // The part itself, or what is inside it, is used; or what holds it.
    const inside = startsWith(names, p.names);
    const message = if (earlier_pass and at == m.at)
        try c.print("{s} was moved {s} here in an earlier pass of the loop, so it can't be moved again", .{ p.text, m.into })
    else if (inside)
        try c.print("{s} was moved {s} {s}{s}, so {s} can't be {s} here", .{ p.text, m.into, where, pass, if (names.len == p.names.len) "it" else try c.print("`{s}`", .{used.items}), verb })
    else
        try c.print("`{s}` had {s} moved out {s} {s}{s}, so it can't be {s} here", .{ used.items, p.text, m.into, where, pass, verb });
    const moved = try c.print("`{s}`", .{c.src.text[m.at..m.end]});
    const whole = try c.print("`{s}`", .{used.items});
    const keep = if (inside)
        try keepCopyFix(c, moved, moved, null, m, p.type)
    else
        try keepCopyFix(c, try c.print("{s} whole", .{whole}), moved, whole, m, p.type);
    const after = if (earlier_pass) ", before the next pass" else "";
    const fix = if (!l.mutable)
        keep
    else if (p.assignable)
        try c.print("{s}; or give `{s}` a new value after the move{s}, as in `{s} = …`", .{ keep, c.src.text[m.at..m.end], after, c.src.text[m.at..m.end] })
    else
        try c.print("{s}; or give `{s}` a new value after the move{s}", .{ keep, l.name, after });
    try c.report(at, "moved", message, fix);
    return false;
}

/// If the capture's first read is of an intact field, name the field rather than
/// suggesting a copy of the part that moved. Do not offer that field if *any* move
/// overlaps it, including a move of a subfield that the new name would capture whole.
fn capturePartFix(c: *Checker, l: Checker.LocalDecl, at: u32, read: CaptureRead, parts: []const PartMove) !?Checker.Fix {
    const path = (try fieldPathAt(c, at, l.type)) orelse return null;
    const dot = std.mem.indexOfScalar(u8, path.text, '.') orelse unreachable;
    if (!std.mem.eql(u8, path.text[0..dot], l.name)) return null;
    const fields = path.text[dot + 1 ..];
    for (parts) |p| {
        var names = std.mem.splitScalar(u8, fields, '.');
        for (p.names) |moved| {
            const field = names.next() orelse return null;
            if (!std.mem.eql(u8, field, moved)) break;
        } else return null;
    }
    const name = try c.freshNamed(path.last);
    const bind = try c.print("let {s}: {s} = {s}", .{ name, try c.tn(path.type), path.text });
    // For a direct field with a simple type, a binding doesn't depend on a narrowing
    // in the callback or move the field. Leave the general extraction to the writer.
    if (read == .edit_call and std.mem.eql(u8, fields, path.last) and
        (path.type == .string or path.type == .bool or path.type.isNumber()))
    {
        if (@import("habits/math.zig").lineBefore(c, read.edit_call)) |line| {
            return try c.fixOf(.{
                .start = at,
                .end = at + @as(u32, @intCast(path.text.len)),
                .text = name,
                .lead = "capture the field instead: replace this field path with ",
                .note = try c.print(" and put `{s}` before the call", .{bind}),
                .also = &.{.{ .start = line.start, .end = line.start, .text = try c.print("{s}{s}\n", .{ line.indent, bind }) }},
            });
        }
    }
    return .{ .text = try c.print("bind each intact field the anonymous function reads before the call, as in `{s}`; inside the function, use `{s}` for every read of `{s}`", .{ bind, name, path.text }) };
}
