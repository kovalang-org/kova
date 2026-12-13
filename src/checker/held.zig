//! Holds: `hold try fs::Lock.open(path, io) { … }`, a value held only for its drop, with no
//! name, through a block. The block is checked as one whose
//! first local, which no name reaches, is the value (`holdStmt`), dropped on every way out
//! of it as any local is, so the back end needs nothing of its own. Its value is a type held
//! only for its drop (`heldOnly`), or one that holds one (`holdsHeldOnly`); a local is held
//! only on the line after the test of its error, an `if` or a `match`. Where a fix lets a
//! writer choose what runs where the value can't be held, as where another holds an
//! `fs::Lock` opened through `io.within(0s)`, a try, it binds, tests and holds it
//! (`testedHold`). Such a value is never dropped where it is
//! made: on its line, under `let _ =`, or in a local never held, returned or given on
//! (`heldEnd`); each fix holds it. `let _ =` of any other value whose drop runs a `cleanup`
//! drops it at once, Rust's `let _ = lock()` (`discardedCleanup`).

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const ast = @import("../ast.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const TypeInfo = @import("types.zig").TypeInfo;
const slice_decl = @import("types.zig").slice_decl;
const stripParens = @import("helpers.zig").stripParens;
const pastOwn = @import("helpers.zig").pastOwn;
const mayTry = @import("statements.zig").mayTry;
const Sink = @import("moves.zig").Sink;

/// What a `Checker.LocalDecl` holds about the local of a `hold`: `l.held`.
pub const LocalState = struct {
    /// Of the local of a `hold`, the value as written, as `try fs::Lock.open(p, io)`.
    hold: ?[]const u8 = null,
    /// Of the local of a `hold`: its block is being checked (see `spawnInHold`).
    open: bool = false,
};

/// `hold value { … }`: `value` moves into a local of the block that no name reaches, dropped
/// at the `}` and on every other way out, as a `lock` unlocks; under `try`, its error is
/// passed up first. The block is checked as a block of its own whose first statement
/// declares that local. An empty block lets go at once (`hold-empty`). Null after an error
/// in the value, the block checked all the same.
pub fn holdStmt(c: *Checker, h: ast.Hold) !?C.Stmt {
    const value = try holdValue(c, h);
    if (h.body.stmts.len == 0) try c.report(h.start, "hold-empty", "this `hold` has an empty block, so it lets go of its value as soon as it holds it", try emptyFix(c, h, if (value) |v| v.type else .err));
    const scope = c.locals.items.len;
    const outer = c.block_start;
    c.block_start = scope;
    defer c.block_start = outer;
    const notes = c.flow.notes.items.len;
    const i: u32 = @intCast(c.locals.items.len);
    try c.appendLocal(.{
        .name = try c.print("{d}hold", .{i}),
        .type = if (value) |v| v.type else .err,
        .start = h.start,
        .line = c.lineOf(h.start),
        .mutable = false,
        .param = false,
        .hidden = true,
        .reads = 1,
        .in_unreachable_code = c.unreachable_code,
        .block_start = scope,
        .held = .{ .hold = c.source(h.value), .open = true },
    });
    var out: std.ArrayList(C.Stmt) = .empty;
    try out.append(c.arena, .{ .local = .{ .local = i, .value = value } });
    _ = try c.statements(h.body.stmts, &out);
    try c.unfinished(scope, h.body.end, .end);
    c.closeScope(scope);
    c.locals.items[i].held.open = false;
    c.flow.notes.shrinkRetainingCapacity(notes);
    if (value == null) return null;
    return .{ .block = .{ .stmts = out.items, .end = c.loc(h.body.end) } };
}

/// The fix of `h`, a `hold` with an empty block of a value of type `t`: the lines that need
/// it inside, those after it where there are any, which run only once it is held. A try of
/// an `fs::Lock`, an open through `io.within(0s)`, is how a program learns whether another
/// holds it: the lines that run then are chosen by a test of the open's error; in a test
/// file, its check that the lock is free (`lockProbe`).
fn emptyFix(c: *Checker, h: ast.Hold, t: Type) ![]const u8 {
    const inside = if (c.statement.after.len > 0)
        "move the lines after it that need the value into its block: they run only once it is held, and it lets go at its `}`"
    else
        "write the lines that need the value inside its block, which it lets go of at its `}`";
    var x = stripParens(h.value);
    if (x.kind == .@"try") x = stripParens(x.kind.@"try");
    // A local's open is the call of its `let`.
    const local = if (x.kind == .name) c.findLocal(x.kind.name) else null;
    const open = if (local) |i| c.locals.items[i].call orelse return inside else c.source(x);
    if (!busyTry(c, open, t)) return inside;
    if (local != null) return c.print("{s}; the lines that run where another holds the lock go in the block of the test of its error, `if {s}.error != null {{ … }}`, which is `std::IoError.TimedOut` then", .{ inside, x.kind.name });
    if (try lockProbe(c, open, t)) |p| return c.print("{s}; {s}", .{ inside, p });
    return c.print("{s}; to choose what runs where another holds the lock, and the open fails with `std::IoError.TimedOut`, {s}", .{ inside, try testedHoldSaying(c, open, "") });
}

/// The value of `h`, checked and moved into the `hold`: null after an error.
fn holdValue(c: *Checker, h: ast.Hold) !?*C.Expr {
    const x = stripParens(h.value);
    if (x.kind == .name) if (c.findLocal(x.kind.name)) |i| return heldLocal(c, h, i);
    // `hold try name {` of a local that may hold an error: tested, and held with `own`.
    if (x.kind == .@"try") {
        const inner = stripParens(x.kind.@"try");
        if (inner.kind == .name) if (c.findLocal(inner.kind.name)) |i| {
            const l = c.locals.items[i];
            if (!l.param and !l.own_param and l.type != .err and l.type.isUnion() and holdsHeldOnly(c, l.type.unionValue())) return heldLocal(c, h, i);
        };
    }
    // As a `let`'s value: a view is no error of a move, but of the `hold` (`notHeld`).
    const sink: Sink = .{ .into = "into the `hold`", .span = .{ h.start, h.value.end }, .to = .let };
    const v = try c.moveResult(h.value, null, sink);
    const t = v.type;
    if (t == .err) return null;
    if (t.isUnion()) {
        // A forgotten `try`: the `hold` would hold the result, which lets go of nothing.
        const said = try c.print("`{s}` is {f}, a value or an error, and a `hold` holds a value: it would hold the error too, and hold nothing", .{ c.source(x), diag.an(try c.tn(t)) });
        if (!holdsHeldOnly(c, t.unionValue())) {
            try c.report(h.value.start, "hold-type", said, try c.print("bind it with `let` and test its error; a `hold` is for a value held only for its drop, as an `fs::Lock`, and {f} is no such value", .{diag.an(try c.tn(t.unionValue()))}));
        } else if (mayTry(c, t)) {
            try c.reportFix(h.value.start, "hold-type", said, try c.fixOf(.{ .start = h.value.start, .end = h.value.end, .text = try c.print("try {s}", .{c.source(h.value)}), .fails = true, .lead = "pass its error up: " }));
        } else {
            try c.report(h.value.start, "hold-type", said, try testedHold(c, c.source(x), t));
        }
        return null;
    }
    if (!holdsHeldOnly(c, t)) {
        try notHeld(c, h.value, t);
        return null;
    }
    return v;
}

/// The value of `hold name {`, local `i`: one whose error was tested on the line before,
/// moved in. Any other local is held from its `let`, so the `hold` holds it late
/// (`hold-late`).
fn heldLocal(c: *Checker, h: ast.Hold, i: u32) !?*C.Expr {
    const l = c.locals.items[i];
    const name = l.name;
    if (l.param) {
        const t = try c.tn(l.type);
        _ = try c.exprAny(pastOwn(h.value), null);
        try c.report(h.value.start, "hold-type", try c.print("`{s}` is a parameter, {f} the caller holds and lets go of: this function's `hold` can't", .{ name, diag.an(t) }), try c.print("remove the `hold`, and write its lines in its place: the caller holds `{s}` until the call returns", .{name}));
        return null;
    }
    if (l.own_param) {
        const t = try c.tn(l.type);
        _ = try c.exprAny(pastOwn(h.value), null);
        try c.report(h.value.start, "hold-type", try c.print("`{s}` is a parameter, {f} given with `own`, held from the call until this function returns: a `hold` can't hold it again", .{ name, diag.an(t) }), try c.print("remove the `hold`, and write its lines in its place: `{s}` lets go as this function returns", .{name}));
        return null;
    }
    // One of a type no `hold` takes, as a file, isn't held anywhere: no line moves it.
    if (l.type != .err) {
        const held = if (l.type.isUnion()) l.type.unionValue() else l.type;
        if (!holdsHeldOnly(c, held)) {
            _ = try c.exprAny(pastOwn(h.value), null);
            try notHeld(c, h.value, held);
            return null;
        }
    }
    const sink: Sink = .{ .into = "into the `hold`", .span = .{ h.start, h.value.end } };
    const tested: Test = if (c.statement.before) |b| testOf(b, name) else .none;
    const want: ?Type = if (l.type != .err and l.type.isUnion()) l.type.unionValue() else null;
    // `hold try name {`: `try` takes a call, and the local is held as `hold own name` is.
    const tried = stripParens(h.value).kind == .@"try";
    const value = if (tried) stripParens(h.value).kind.@"try" else h.value;
    // Under `try`, read only: the `hold` is an error, and its fix writes `own`.
    const v = if (tried) try c.exprAny(value, null) else try c.moveResult(value, want, sink);
    if (tried) c.locals.items[i].moves += 1;
    if (v.type == .err or l.type == .err) return null;
    const narrowed = want != null and v.type == want.?;
    const own = try c.print("own {s}", .{name});
    if (tested != .none and narrowed) {
        if (!tried) return v;
        try c.reportFix(h.value.start, "hold-type", try c.print("`try` takes a call, and `{s}` is a local whose error the line before tests: it is held with `own`", .{name}), try c.fixOf(.{ .start = h.value.start, .end = h.value.end, .text = own }));
        return null;
    }
    // One error tested, as `TimedOut`: the rest are tested on the line before, and passed
    // up, as a `try` written on the `hold` meant.
    if (tested == .one) {
        const message = try c.print("`{s}` may still hold an error here: the `if` on the line before leaves only where it holds `{s}`", .{ name, c.source(stripParens(c.statement.before.?.expr.kind.@"if".branches[0].cond).kind.binary.rhs) });
        const leave = try c.resultLeave(name, l.type);
        // `return name.error` passes it up, as `try` does, and a test's `panic` fails it.
        if (!std.mem.eql(u8, leave, "return") and !std.mem.startsWith(u8, leave, "return …")) {
            const src = c.src.text;
            const line = c.src.line_starts[c.lineOf(h.start) - 1];
            const indent = src[line..h.start];
            const test_ = try c.print("{s}if {s}.error != null {{\n{s}    {s}\n{s}}}\n", .{ indent, name, indent, leave, indent });
            const also = try c.arena.dupe(diag.Piece, &.{.{ .start = line, .end = line, .text = test_ }});
            const tests = try c.print("test the rest of its errors on the line before: `if {s}.error != null {{ {s} }}`", .{ name, leave });
            const edit: Checker.Edit = if (tried)
                .{ .start = h.value.start, .end = h.value.end, .text = own, .also = also, .note = try c.print(", and {s}", .{tests}) }
            else
                .{ .start = h.value.start, .end = h.value.end, .text = own, .also = also, .lead = try c.print("{s}, and keep ", .{tests}) };
            try c.reportFix(h.value.start, "hold-type", message, try c.fixOf(edit));
            return null;
        }
        try c.report(h.value.start, "hold-type", message, try c.print("test the rest of its errors on the line before, in an `if` that leaves, `if {s}.error != null {{ {s} }}`, and hold it with `hold own {s} {{`", .{ name, leave, name }));
        return null;
    }
    if (tested != .none) {
        const written = if (tried) try c.print(", and hold it with `hold own {s} {{`", .{name}) else "";
        if (tested == .match) {
            try c.report(h.value.start, "hold-type", try c.print("`{s}` may still hold an error here: the `match` on the line before tests it, and an arm where it holds one doesn't leave", .{name}), try c.print("leave in each arm but `null`, as `_ => {s}`{s}", .{ try c.resultLeave(name, l.type), written }));
            return null;
        }
        try c.report(h.value.start, "hold-type", try c.print("`{s}` may still hold an error here: the `if` on the line before tests it, and its block doesn't leave", .{name}), try c.print("leave in that block, as `if {s}.error != null {{ {s} }}`, so `{s}` holds the value here{s}", .{ name, try c.resultLeave(name, l.type), name, written }));
        return null;
    }
    const line = l.line;
    if (narrowed) {
        // The first line of a block, as the `else` of the test or the `null` arm of a
        // `match`, or of an `if` or loop after the test: the test is no line before it.
        if (c.statement.before == null) {
            try c.report(h.value.start, "hold-late", try c.print("`{s}` is held from its `let` on line {d}, and this `hold` is the first line of a block, not the line after the test of its error: a local is held there, outside any block", .{ name, line }), try c.print("write this `hold` on the line after the `if` or `match` that tests `{s}.error`, with the lines that need it, and leave in its branches where `{s}` holds an error; a `match` keeps its `null` arm, as `null => {{}}`", .{ name, name }));
            return null;
        }
        try c.report(h.value.start, "hold-late", try c.print("`{s}` is held from its `let` on line {d}, and lines run between the test of its error and this `hold`: they hold it with nothing to show it", .{ name, line }), try c.print("hold it on the line straight after the `if` that tests `{s}.error`, and move the lines between them into its block", .{name}));
        return null;
    }
    // Bound with `try`, or never tested: the `hold` takes the value where it is made.
    const b = l.bound orelse {
        try c.report(h.value.start, "hold-late", try c.print("`{s}` is held from where it is given its value, before this `hold`", .{name}), "hold the value where it is made: `hold try … {`, in place of the line that gives it, with no name");
        return null;
    };
    const lv = b.decl.value.?;
    const made = if (lv.kind == .@"try" or want == null) c.source(lv) else try c.print("try {s}", .{c.source(lv)});
    const message = try c.print("`{s}` is held from its `let` on line {d}, before this `hold`: a value is held where it is made, with no name", .{ name, line });
    const fixed = try c.print("hold {s} {{", .{made});
    // The `let` on the line before: the `hold` takes its place, and this line goes.
    if (c.statement.before) |prev| if (prev == .local and prev.local.start == b.decl.start) {
        const src = c.src.text;
        const hold_line = c.src.line_starts[c.lineOf(h.start) - 1];
        const after = std.mem.indexOfScalarPos(u8, src, h.start, '\n') orelse src.len;
        const also = try c.arena.dupe(diag.Piece, &.{.{ .start = hold_line, .end = @intCast(@min(after + 1, src.len)), .text = "" }});
        try c.reportFix(h.value.start, "hold-late", message, try c.fixOf(.{ .start = b.decl.start, .end = lv.end, .text = fixed, .also = also, .lead = "write ", .note = try c.print(" on line {d}, and remove this line", .{line}) }));
        return null;
    };
    try c.report(h.value.start, "hold-late", message, try c.print("write `{s}` in place of the `let` on line {d}, around the lines that need it, and remove the line of this `hold`", .{ fixed, line }));
    return null;
}

/// How a statement tests the error of a local: an `if` of `x.error` against `null`, as
/// `if board.error != null {`, one against another value, as `if board.error ==
/// std::IoError.TimedOut {`, which leaves only for it, or a `match x.error {`.
const Test = enum { none, null_test, one, match };

/// How `s` tests the error of `x` (see `Test`).
fn testOf(s: ast.Stmt, x: []const u8) Test {
    if (s != .expr) return .none;
    switch (s.expr.kind) {
        .@"if" => |i| {
            const cond = stripParens(i.branches[0].cond);
            if (cond.kind != .binary or !isErrorOf(cond.kind.binary.lhs, x)) return .none;
            return if (cond.kind.binary.op == .eq and stripParens(cond.kind.binary.rhs).kind != .null) .one else .null_test;
        },
        .match => |m| return if (isErrorOf(m.subject, x)) .match else .none,
        else => return .none,
    }
}

/// Whether `e` is `x.error`.
fn isErrorOf(e: *const ast.Expr, x: []const u8) bool {
    const lhs = stripParens(e);
    if (lhs.kind != .field or !std.mem.eql(u8, lhs.kind.field.name.text, "error")) return false;
    const object = stripParens(lhs.kind.field.object);
    return object.kind == .name and std.mem.eql(u8, object.kind.name, x);
}

/// Reports `value`, of type `t`, given to a `hold`: neither held only for its drop nor
/// holding such a value (`hold-type`).
fn notHeld(c: *Checker, value: *const ast.Expr, t: Type) !void {
    const x = c.source(stripParens(value));
    const name = try c.tn(t);
    if (c.table.list.isSlice(t)) {
        try c.report(value.start, "hold-type", try c.print("`{s}` is {f}, a view of items it doesn't own, so its drop runs nothing to hold it for", .{ x, diag.an(name) }), "remove the `hold`, and write its lines in its place");
        return;
    }
    if (try dropsCleanup(c, t)) {
        const reads = (try heldWhy(c, t.base())) orelse "it holds such values";
        // A local is read through its name already.
        if (stripParens(value).kind == .name) {
            try c.report(value.start, "hold-type", try c.print("`{s}` is {f}, which is read through its name, and a `hold` gives its value none: {s}", .{ x, diag.an(name), reads }), try c.print("remove the `hold`, and write its lines in its place: `{s}` is dropped as it goes out of scope", .{x}));
            return;
        }
        const y = try c.freshNamed((try ast.typeWord(c.arena, name)) orelse "value");
        try c.report(value.start, "hold-type", try c.print("`{s}` is {f}, which is read through a name, and a `hold` gives its value none: {s}", .{ x, diag.an(name), reads }), try c.print("bind it, `let {s} = {s}`, and read `{s}`: it is dropped as it goes out of scope", .{ y, x, y }));
        return;
    }
    const why = if (try holdsCleanup(c, t))
        "it only frees memory, as `std`'s containers do"
    else
        "neither it nor anything it holds implements `std::Cleanup`";
    try c.report(value.start, "hold-type", try c.print("`{s}` is {f}, whose drop runs no `cleanup` to hold it for: {s}", .{ x, diag.an(name), why }), "remove the `hold`, and write its lines in its place; a value they read is bound with `let`");
}

/// The fix that holds `x`, which gives `t`, a value held only for its drop or that value or
/// an error, by a block around the lines that need it: `hold try fs::Lock.open(p, io) { … }`,
/// in words, as it spans lines. Where `try` can't pass its error up, as in an anonymous
/// function, whose header is its parameter's type, it is bound, tested, and held on the line
/// after the test.
pub fn holdFix(c: *Checker, start: u32, end: u32, x: []const u8, t: Type) !Checker.Fix {
    const lead = "hold it by a block around the lines that need it: ";
    if (!t.isUnion() or mayTry(c, t))
        return .{ .text = (try c.fixOf(.{ .start = start, .end = end, .text = try c.print("hold {s}{s} {{ … }}", .{ if (t.isUnion()) "try " else "", x }), .fails = t.isUnion(), .lead = lead })).text };
    return .{ .text = try testedHold(c, x, t) };
}

/// The fix that binds `x`, a call that gives `t`, a value held only for its drop or that
/// value or an error, tests its error in an `if` whose block leaves, and holds it on the line
/// after: how a writer chooses what runs where it can't be held, as where another holds an
/// `fs::Lock` opened through `io.within(0s)`, a try.
pub fn testedHold(c: *Checker, x: []const u8, t: Type) ![]const u8 {
    return testedHoldSaying(c, x, try busy(c, x, t));
}

/// `testedHold`, with `said` after the test's block, as `busy`'s words.
fn testedHoldSaying(c: *Checker, x: []const u8, said: []const u8) ![]const u8 {
    const y = try c.freshName();
    return c.print("bind it and test its error, then hold it on the line after the test: `let {s} = {s}`, `if {s}.error != null {{ … }}`, whose block leaves{s}, then `hold own {s} {{ … }}`", .{ y, x, y, said, y });
}

/// Of `x`, a call that gives `t`: where it opens an `fs::Lock` through an `io` with a time
/// limit, as `io.within(0s)`, the words that name the error it fails with while another
/// holds the lock, after a test of its error.
fn busy(c: *Checker, x: []const u8, t: Type) ![]const u8 {
    return if (busyTry(c, x, t)) " (its error is `std::IoError.TimedOut` while another holds the lock)" else "";
}

/// Of `x`, a call that gives `t`, in a test file: where it tries an `fs::Lock` through an
/// `io` with a time limit, the words of a test's check that the lock is free, which drops it
/// at once (`expect.probe`); else null.
pub fn lockProbe(c: *Checker, x: []const u8, t: Type) !?[]const u8 {
    if (!c.file.is_test_file or !busyTry(c, x, t)) return null;
    return try c.print("to check that the lock is free, with nothing to run under it, write `testing::expect({s}.error == null)`, which lets go of it at once", .{x});
}

/// Whether `x`, a call that gives `t`, opens an `fs::Lock` through an `io` with a time
/// limit, as `io.within(0s)`: it fails with `TimedOut` while another holds the lock.
fn busyTry(c: *Checker, x: []const u8, t: Type) bool {
    return isLock(c, if (t.isUnion()) t.unionValue() else t) and std.mem.indexOf(u8, x, ".within(") != null;
}

/// The fix for `e`, of type `t`, a value held only for its drop or one that holds one, or
/// that value or an error, used as its value, as `if fs::Lock.open(p, io.within(0s)) {`:
/// such a value is held by a block, never read. A call is held where it is made, or bound
/// and tested to choose what runs where it fails; a local is tested and held.
pub fn heldUse(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    const x = c.source(stripParens(e));
    if (stripParens(e).kind == .name) return c.print("a `hold` holds it, by a block around the lines that need it: test its error in an `if` whose block leaves, `if {s}.error != null {{ … }}`{s}, and hold it on the line after the test, `hold own {s} {{ … }}`", .{ x, try busy(c, x, t), x });
    if (!t.isUnion() or !mayTry(c, t)) return testedHold(c, x, t);
    // The error a busy lock gives is said once, at the first form.
    const tested = try testedHoldSaying(c, x, "");
    return c.print("hold it by a block around the lines that need it, `hold try {s} {{ … }}`{s}; or, to choose what runs where it can't be held, {s}", .{ x, if (busyTry(c, x, t)) ", which fails with `std::IoError.TimedOut` while another holds the lock" else "", tested });
}

/// Whether `t` is `std`'s `fs::Lock`.
fn isLock(c: *Checker, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    const info = c.table.typeAt(i).*;
    return info.src.in_std and std.mem.eql(u8, info.name, "fs::Lock");
}

/// The `hold` that holds `x`, a name, as a fix writes it after a backtick: `hold try …` and
/// the call that gave it, where a local's value is one; else `fallback`.
pub fn holdOf(c: *Checker, x: []const u8, fallback: []const u8) ![]const u8 {
    if (c.findLocal(x)) |i| if (c.locals.items[i].call) |call| {
        const l = c.locals.items[i];
        const tried = std.mem.startsWith(u8, call, "try ") or !l.type.isUnion();
        return c.print("hold {s}{s} {{ … }}` in place of the `let` on line {d}", .{ if (tried) "" else "try ", call, l.line });
    };
    return fallback;
}

/// Local `i`, once the body is checked: of a type held only for its drop, or that type or an
/// error, and never held, returned or given on, it is dropped where it is made, as its
/// scope ends, holding nothing a reader sees (`dropped-result`). Returns whether it reported
/// one.
pub fn heldEnd(c: *Checker, i: u32) !bool {
    const l = c.locals.items[i];
    // A local a `let` or `var` declares, not a parameter, a binding or a loop's name.
    if (l.bound == null and !l.once) return false;
    if (l.held.hold != null or l.moves > 0 or l.type == .err) return false;
    const t = if (l.type.isUnion()) l.type.unionValue() else l.type;
    if (!heldOnly(c, t)) return false;
    const message = try c.print("`{s}` holds {f}, held only for its drop, and is never held, returned or given on: it lets go where it goes out of scope, with nothing to show it", .{ l.name, diag.an(try c.tn(t)) });
    const b = l.bound orelse {
        try c.report(l.start, "dropped-result", message, "hold the value where it is made, by a block around the lines that need it: `hold try … { … }`, with no name");
        return true;
    };
    const lv = b.decl.value.?;
    // Under `try`, its error is passed up already.
    var fix = try holdFix(c, b.decl.start, lv.end, c.source(lv), l.type);
    if (l.type.isUnion()) fix.text = try c.print("{s}; or, to test its error by hand, test it in an `if` whose block leaves, `if {s}.error != null {{ … }}`{s}, and hold it on the line after the test, `hold own {s} {{ … }}`", .{ fix.text, l.name, try busy(c, c.source(lv), l.type), l.name });
    try c.reportFix(l.start, "dropped-result", message, fix);
    return true;
}

/// The error of `let _ = value` (or `var _`), `l`, where `v`, the value, is one whose drop
/// runs a `cleanup`: it is dropped at once, and was most likely meant to be kept. One held
/// only for its drop is held (`holdFix`); any other is named, and read through the name, or
/// its call written on a line of its own, `keep` (see `keepCall`). Null for any other value.
pub fn discardedCleanup(c: *Checker, l: ast.Local, v: *const C.Expr, keep: ?Checker.Fix) !?struct { message: []const u8, fix: Checker.Fix } {
    if (v.type == .err or v.type.isUnion() or !try dropsCleanup(c, v.type)) return null;
    const keyword = if (l.mutable) "var" else "let";
    const t = try c.tn(v.type);
    const value = c.source(l.value.?);
    const message = try c.print("`{s} _` drops {f} at once: its `cleanup` runs here", .{ keyword, diag.an(t) });
    // One that must be ended, as an `fs::Draft`, is kept only to be ended.
    if (try c.bindAndEnd(value, v.type, "")) |fix| return .{ .message = message, .fix = .{ .text = fix } };
    if (heldOnly(c, v.type)) return .{ .message = message, .fix = try holdFix(c, l.start, l.value.?.end, value, v.type) };
    const name = try c.freshNamed((try ast.typeWord(c.arena, t)) orelse "value");
    const now = if (keep) |k| try c.print("; or, {s}", .{k.text}) else "";
    return .{ .message = message, .fix = .{ .text = try c.print("to keep it, name it, `{s} {s} = {s}`, and read `{s}` where it is needed{s}", .{ keyword, name, value, name, now }) } };
}

/// Whether `t` is held only for its drop, as an `fs::Lock` is: it implements `std::Cleanup`
/// itself, and gives a holder nothing else, no field it can read and no function on its
/// value but its `cleanup`, written or derived, as `==`. A value of it dropped where it is
/// made does nothing a reader can see.
pub fn heldOnly(c: *Checker, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    if (!c.table.typeAt(i).drops) return false;
    return (heldWhy(c, t) catch return false) == null;
}

/// What `t`, a type that implements `std::Cleanup`, gives a holder besides its drop, in
/// words; null for none, a type held only for its drop.
fn heldWhy(c: *Checker, t: Type) !?[]const u8 {
    const i = t.namedIndex() orelse return "it is no struct";
    const info = c.table.typeAt(i).*;
    if (info.param) return "it is a type parameter, which may be any type";
    if (info.isEnum()) return "its variant is read by a `match`";
    if (c.table.list.mutexOf(t) != null) return "its data is reached by `lock`";
    for (info.fields) |f| if (f.public) return try c.print("its field `{s}` is read", .{f.name});
    // Its own module reads its fields.
    if (info.fields.len > 0 and !c.hidden(i)) return try c.print("its module reads its field `{s}`", .{info.fields[0].name});
    var named = info.std_ifaces;
    named.remove(.any_thread);
    var it = named.iterator();
    if (it.next()) |k| return try c.print("it implements `{s}`, whose functions read it", .{k.name()});
    const decl = info.decl(i);
    if (c.table.value_fns.get(decl)) |k| return try c.print("its function `{s}` reads it", .{c.table.sigAt(k).short});
    return null;
}

/// Whether `t` is held only for its drop, or holds such a value: in an optional, a field, a
/// variant's field, or an item.
pub fn holdsHeldOnly(c: *Checker, t: Type) bool {
    const types = c.table.types();
    var seen = std.DynamicBitSetUnmanaged.initEmpty(c.arena, types.len) catch return false;
    return holdsHeld(c, t, &seen);
}

fn holdsHeld(c: *Checker, t: Type, seen: *std.DynamicBitSetUnmanaged) bool {
    const b = t.base();
    if (b.isUnion()) return false;
    if (heldOnly(c, b)) return true;
    const i = b.namedIndex() orelse return false;
    if (seen.isSet(i)) return false;
    seen.set(i);
    const info = c.table.typeAt(i).*;
    if (std.mem.eql(u8, c.table.typeAt(info.decl(i)).name, slice_decl)) return false;
    for (info.args) |a| if (holdsHeld(c, a, seen)) return true;
    for (info.fields) |f| if (holdsHeld(c, f.type, seen)) return true;
    for (info.variants orelse &.{}) |v| for (v.fields) |f| if (holdsHeld(c, f.type, seen)) return true;
    return false;
}

/// Whether a drop of a value of type `t` runs a `cleanup`: `t`, or a value it holds in a
/// field, a variant's field, an array's items or an optional, implements `std::Cleanup`.
/// A type parameter may be such a type. A slice is a view, whose drop drops nothing; a
/// container of `std` whose own `cleanup` only frees memory is judged by its items. A
/// `T!E` is judged by neither: a result is tested, not held.
pub fn dropsCleanup(c: *Checker, t: Type) !bool {
    const types = c.table.types();
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(c.arena, types.len);
    return runsCleanup(types, t, &seen, true);
}

/// Whether `t`, or a value it holds, implements `std::Cleanup`, as `std`'s containers do
/// to free their memory: a drop that runs no `cleanup` but theirs. An `own` parameter of
/// such a type is used by being dropped, and gets no `unused-own`.
pub fn holdsCleanup(c: *Checker, t: Type) !bool {
    const types = c.table.types();
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(c.arena, types.len);
    return runsCleanup(types, t, &seen, false);
}

/// The containers of `std` that implement `std::Cleanup` only to free their memory and drop
/// their items: a `Map` or a `Set` holds lists.
const memory_only = [_][]const u8{ "List", "std::HandleMap", "std::Mutex", "std::ReadWriteMutex" };

/// `items`: a container of `memory_only` is judged by its items, not by its own `cleanup`,
/// and a `T!E` by nothing.
fn runsCleanup(types: Infos, t: Type, seen: *std.DynamicBitSetUnmanaged, items: bool) bool {
    const b = t.base();
    if (b.isUnion()) return !items and (runsCleanup(types, b.unionValue(), seen, items) or runsCleanup(types, b.unionError(), seen, items));
    const i = b.namedIndex() orelse return false;
    // A type that holds itself, through an `indirect` field, is searched once.
    if (seen.isSet(i)) return false;
    seen.set(i);
    const info = infoAt(types, i).*;
    const decl = infoAt(types, info.decl(i)).name;
    if (std.mem.eql(u8, decl, slice_decl)) return false;
    if (items and info.src.in_std) for (memory_only) |m| if (std.mem.eql(u8, decl, m)) {
        for (info.args) |a| if (runsCleanup(types, a, seen, items)) return true;
        return false;
    };
    if (info.drops or info.param) return true;
    for (info.fields) |f| if (runsCleanup(types, f.type, seen, items)) return true;
    for (info.variants orelse &.{}) |v| for (v.fields) |f| if (runsCleanup(types, f.type, seen, items)) return true;
    return false;
}
