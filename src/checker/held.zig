//! Holds: `hold try fs::Lock.open(path, io) { … }`, a value held only for its drop, with no
//! name, through a block. The block is checked as one whose
//! first local, which no name reaches, is the value (`holdStmt`), dropped on every way out
//! of it as any local is, so the back end needs nothing of its own. Its value is a type held
//! only for its drop (`heldOnly`), or one that holds one (`holdsHeldOnly`); a local is held
//! only on the line after the test of its error. Such a value is never dropped where it is
//! made: on its line, under `let _ =`, or in a local never held, returned or given on
//! (`heldEnd`); each fix holds it. `let _ =` of any other value whose drop runs a `cleanup`
//! drops it at once, Rust's `let _ = lock()` (`discardedCleanup`).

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
    if (h.body.stmts.len == 0) try c.report(h.start, "hold-empty", "this `hold` has an empty block, so it lets go of its value as soon as it holds it", "write the lines that need the value inside its block");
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

/// The value of `h`, checked and moved into the `hold`: null after an error.
fn holdValue(c: *Checker, h: ast.Hold) !?*C.Expr {
    const x = stripParens(h.value);
    if (x.kind == .name) if (c.findLocal(x.kind.name)) |i| return heldLocal(c, h, i);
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
            const y = try c.freshName();
            try c.report(h.value.start, "hold-type", said, try c.print("bind it and test its error, then hold it on the line after the test: `let {s} = {s}`, `if {s}.error != null {{ … }}`, then `hold own {s} {{ … }}`", .{ y, c.source(x), y, y }));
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
    const tested = if (c.statement.before) |b| testsError(b, name) else false;
    const want: ?Type = if (l.type != .err and l.type.isUnion()) l.type.unionValue() else null;
    const v = try c.moveResult(h.value, want, sink);
    if (v.type == .err or l.type == .err) return null;
    const narrowed = want != null and v.type == want.?;
    if (tested and narrowed) return v;
    if (tested) {
        try c.report(h.value.start, "hold-type", try c.print("`{s}` may still hold an error here: the `if` on the line before tests it, and its block doesn't leave", .{name}), try c.print("leave in that block, as `if {s}.error != null {{ {s} }}`, so `{s}` holds the value here", .{ name, try c.resultLeave(name, l.type), name }));
        return null;
    }
    const line = l.line;
    if (narrowed) {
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

/// Whether `s` is an `if` that tests `x.error`, as `if board.error != null {`.
fn testsError(s: ast.Stmt, x: []const u8) bool {
    if (s != .expr or s.expr.kind != .@"if") return false;
    const cond = stripParens(s.expr.kind.@"if".branches[0].cond);
    if (cond.kind != .binary) return false;
    const lhs = stripParens(cond.kind.binary.lhs);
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
    const y = try c.freshName();
    return .{ .text = try c.print("bind it and test its error, then hold it on the line after the test: `let {s} = {s}`, `if {s}.error != null {{ … }}`, then `hold own {s} {{ … }}`", .{ y, x, y, y }) };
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
    if (l.type.isUnion()) fix.text = try c.print("{s}; or, to test its error by hand, hold it on the line after the test, `hold own {s} {{ … }}`", .{ fix.text, l.name });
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
    if (!c.table.types()[i].drops) return false;
    return (heldWhy(c, t) catch return false) == null;
}

/// What `t`, a type that implements `std::Cleanup`, gives a holder besides its drop, in
/// words; null for none, a type held only for its drop.
fn heldWhy(c: *Checker, t: Type) !?[]const u8 {
    const i = t.namedIndex() orelse return "it is no struct";
    const info = c.table.types()[i];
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
    if (c.table.value_fns.get(decl)) |k| return try c.print("its function `{s}` reads it", .{c.table.sigs[k].short});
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
    const info = c.table.types()[i];
    if (std.mem.eql(u8, c.table.types()[info.decl(i)].name, slice_decl)) return false;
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
fn runsCleanup(types: []const TypeInfo, t: Type, seen: *std.DynamicBitSetUnmanaged, items: bool) bool {
    const b = t.base();
    if (b.isUnion()) return !items and (runsCleanup(types, b.unionValue(), seen, items) or runsCleanup(types, b.unionError(), seen, items));
    const i = b.namedIndex() orelse return false;
    // A type that holds itself, through an `indirect` field, is searched once.
    if (seen.isSet(i)) return false;
    seen.set(i);
    const info = types[i];
    const decl = types[info.decl(i)].name;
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
