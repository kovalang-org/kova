//! Places a function hands out (design/memory.md, Names for places): `mut V in m`,
//! `mut ?V in m`, `?mut V in m` and `mut V!E in m`, a place inside the `mut` parameter `in`
//! names, which the caller changes where it stands or names with a writable `let`, past
//! the error of a `mut V!E` with `try`. Its body returns a place inside that parameter,
//! never a literal, a copy or a new value, or an error.

const std = @import("std");
const views = @import("views.zig");
const typed_locals = @import("typed_locals.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Path = @import("flow.zig").Path;
const Checker = @import("../checker.zig").Checker;
const twins = @import("twins.zig");
const statements = @import("statements.zig");
const writable = @import("../checker.zig").Checker.writable;
const placeIn = @import("../checker.zig").Checker.placeIn;
const WritablePlace = views.WritablePlace;
const stripParens = @import("helpers.zig").stripParens;
const isCall = @import("helpers.zig").isCall;

/// What `Checker` holds about places handed out: `c.places`.
pub const CheckerState = struct {
    /// Each call of a function that hands out a place, once it is checked, with the place
    /// its `in` argument names, which the place lies in (no path: a value nothing names).
    called: std.AutoArrayHashMapUnmanaged(*const ast.Expr, Path) = .empty,

    /// The place an assignment's target stands in, a call's (see `standPlace`), while it
    /// is checked.
    standing: ?Standing = null,
    /// The `try` before an assignment's target, `try t->at(k).n += 1`, while it is checked:
    /// the call that hands out the place passes its error up (see `standPlace`).
    tried: ?*const ast.Expr = null,
    /// Each call a place to borrow stands in, by the call, as the hidden local that holds it
    /// (see `standBorrowed`); and the call, checked, until the place's check reads it.
    /// Like `called`, these can refer to locals made during a walk, so rollback drops
    /// the entries added by that walk, in insertion order.
    stood: std.AutoArrayHashMapUnmanaged(*const ast.Expr, u32) = .empty,
    checked: std.AutoArrayHashMapUnmanaged(*const ast.Expr, *C.Expr) = .empty,
    /// Of each such hidden local, the call, until the place is borrowed, where it is made.
    binds: std.AutoHashMapUnmanaged(u32, *C.Expr) = .empty,

    pub const walk_state = .{
        .called = .grown,
        .standing = .unchanged, // `checkAssign` restores it
        .tried = .unchanged, // `checkAssign` restores it
        .stood = .grown,
        .checked = .grown,
        .binds = .scoped, // `madeAt` takes a binding from its own place check; `stmt` clears leftovers
    };
};

/// The hidden local that holds the place a call hands out, `call`, checked, and the
/// assignment's value, where it was worked out before the call (see `standPlace`).
pub const Standing = struct { local: u32, call: *C.Expr, value: ?*C.Expr };

/// Checks `e`, returned by `r` in a function that hands out a place in parameter `k` of
/// type `ret` (see `C.Place`): a place inside that parameter, a field or an item of it, of a
/// writable name into it or of a call that hands out one, `try` on one included; or `null`
/// for `?mut V`, an error for `mut V!E`, an owner returned as any is.
pub fn placeReturn(c: *Checker, r: ast.Return, e: *const ast.Expr, ret: Type, k: u32) !*C.Expr {
    const sig = c.sig.?;
    const inner = stripParens(e);
    const v = try c.exprAny(inner, ret);
    if (v.type == .err or ret == .err) return v;
    if (inner.kind == .null and sig.place == .maybe) return c.coerce(v, ret);
    // The conversion picks the arm: a narrowed `?E` given for `mut ?E!E` is the place.
    const coerced = try c.coerce(v, ret);
    if (coerced != v and coerced.kind == .fail) {
        try c.moveOut(e, v, .{ .into = "into the returned value", .span = .{ r.start, e.end }, .to = .ret });
        return coerced;
    }
    if (views.copyOrigin(try views.withinOfValue(c, inner, v))) |field|
        return views.offAlignmentReturn(c, e, field);
    // A `?mut V`'s optional is no storage, only whether the place is there: handed out as
    // `mut ?V`, a `null` written through it would change nothing.
    if (sig.place != .maybe and v.type == ret and maybeValue(c, inner, v)) {
        const item = try c.tn(ret.item());
        try c.report(e.start, "maybe-place", try c.print("`{s}` is a `?mut {s}`, a place that may be absent, not a place that holds a `?{s}`, so `{s}` can't hand it out as `{s} in {s}`", .{ c.source(e), item, item, try c.named(sig), try resultText(c, sig.*), c.locals.items[k].name }), try c.print("hand out the place or none: make the result `?mut {s} in {s}`", .{ item, c.locals.items[k].name }));
        return c.err_expr;
    }
    const why = try notInside(c, inner, k) orelse {
        if (sig.iterator and v.type != ret and coerced.type == ret) {
            try c.report(e.start, "place-return", try c.print("`{s}` yields a writable place of type `{s}`, and converting `{s}` to that type would yield a copy, not a place", .{ try c.named(sig), try c.tn(ret), c.source(e) }), try c.print("yield a field or an item of `{s}` whose type is already `{s}`", .{ c.locals.items[k].name, try c.tn(ret) }));
            return c.err_expr;
        }
        // A `?V` made of a `V` is a new value: the place holds a `V`, and a `null` has nowhere to go.
        if (sig.place != .maybe and v.type != ret and coerced.type == ret and ret.isOptional() and ret.item() == v.type) {
            const item = try c.tn(v.type);
            try c.report(e.start, "place-return", try c.print("`{s}` returns `{s} in {s}`, a place that holds a `?{s}`, and `{s}` is a place that holds a `{s}`, so converting it would return a copy, not a place", .{ try c.named(sig), try resultText(c, sig.*), c.locals.items[k].name, item, c.source(e), item }), try c.print("hand out the `{s}`: make the result `mut {s} in {s}`", .{ item, item, c.locals.items[k].name }));
            return c.err_expr;
        }
        if (sig.iterator and coerced.type == ret) {
            try endYield(c, inner, coerced);
        }
        // A place a call hands out, handed out in turn.
        try twins.wrote(c, placeRoot(inner));
        // A writable name the place is handed out through is changed by the caller.
        if (rootName(inner)) |n| if (c.findLocal(n)) |i| {
            if (writable(c.locals.items[i])) c.locals.items[i].writes += 1;
            c.noteIndirectWrite(i);
        };
        return coerced;
    };
    const m = c.locals.items[k].name;
    const written = try resultText(c, sig.*);
    const x = c.source(inner);
    if (sig.iterator and sig.twin) {
        const dot = try c.named(c.table.sigAt(sig.pair.?).*);
        try c.report(e.start, "place-return", try c.print("`{s}` yields `{s} in {s}`, a writable place for the loop's pass, and `{s}` is {s}", .{ try c.named(sig), written, m, x, why }), try c.print("in `{s}`'s body, yield a field or item of `{s}` through a writable path; for example, `yield {s}.…`", .{ dot, m, m }));
        return c.err_expr;
    }
    // A twin is checked from its `.` function's body, where this return is.
    const fix = if (sig.twin)
        try c.print("`{s}` is checked from this body, of `{s}`: return a place inside `{s}`, a field or an item of it, as `return {s}.…`, which `{s}` reads and `{s}` hands out", .{ try c.named(sig), try c.named(c.table.sigAt(sig.pair.?).*), m, m, try c.named(c.table.sigAt(sig.pair.?).*), try c.named(sig) })
    else if (c.table.list.isSlice(ret)) try c.print("return a place inside `{s}`, a field or an item of it, as `return {s}.…`; or return a read-only view: drop the `mut` from the result type, `{s} in {s}`", .{ m, m, try c.tn(ret), m }) else try c.print("return a place inside `{s}`, a field or an item of it, as `return {s}.…`; or return a copy: drop the `mut` from the result type, `{s}`", .{ m, m, try c.tn(ret) });
    try c.report(e.start, "place-return", try c.print("`{s}` returns `{s} in {s}`, a place inside `{s}` that the caller changes, and `{s}` is {s}", .{ try c.named(sig), written, m, m, x, why }), fix);
    return c.err_expr;
}

/// Whether `v`, `e` checked, is a place that may be absent, `?mut V`: a name of one or a
/// call that hands one out.
fn maybeValue(c: *Checker, e: *const ast.Expr, v: *const C.Expr) bool {
    if (views.maybePlace(c, v) != null) return true;
    return isPlaceCall(c, e) and v.kind == .call and c.table.sigAt(v.kind.call.func).place == .maybe;
}

/// The loop body runs here and may replace the yielded value. Unlike a `return`,
/// this edge resumes execution in the iterator, so it ends live views and narrowings.
fn endYield(c: *Checker, inner: *const ast.Expr, v: *const C.Expr) !void {
    // A call on the path already ended the receiver's borrows when checked.
    const p = try c.pathOf(inner);
    if (p.local == null or c.flow.dead) return;
    try c.endViews(p, inner.start, "yielded writable");
    var keep: u32 = 0;
    var at = v;
    while (at.kind == .payload) : (at = at.kind.payload) keep += 1;
    c.endBorrowed(.{ .path = p, .keep = keep, .steps = &.{}, .end = .{ .at = inner.start, .yielded = true } });
}

/// The root of `e`, a place: what it is a field or an item of, at any depth, past a `try`.
pub fn placeRoot(e: *const ast.Expr) *const ast.Expr {
    var root = e;
    while (true) root = switch (root.kind) {
        .field => |f| stripParens(f.object),
        .index => |x| stripParens(x.object),
        .paren => |p| stripParens(p),
        .@"try" => |p| stripParens(p),
        else => return root,
    };
}

/// The name `e`, a place, is a field or an item of, or is; null for a call's.
fn rootName(e: *const ast.Expr) ?[]const u8 {
    var root = e;
    while (true) root = switch (root.kind) {
        .field => |f| stripParens(f.object),
        .index => |x| stripParens(x.object),
        .paren => |p| stripParens(p),
        .name => |n| return n,
        else => return null,
    };
}

/// Why `e`, returned, is no place inside parameter `k`, for a message; null where it is one.
fn notInside(c: *Checker, e: *const ast.Expr, k: u32) !?[]const u8 {
    const root = placeRoot(e);
    switch (root.kind) {
        .string, .int, .float, .bool, .char, .null => return "a literal, which lies in no parameter",
        .slice => return "a slice, a view made here, which is no place: hand out what holds the items",
        .name => |n| {
            const i = c.findLocal(n) orelse return "no place in it";
            if (i == k) return null;
            const l = c.locals.items[i];
            // A writable name into it: a writable `let` or a loop's item.
            if (placeIn(l)) for (l.views.holds) |w| {
                if (w == .place and w.place.local == k) return null;
            };
            const in = if (root == e) "" else try c.print("in `{s}`, ", .{n});
            if (c.iter.sig != null and l.loop.role == .yielded) return try c.print("{s}an item of `{s}`, whose iterator has no writable twin", .{ in, l.loop.item.? });
            if (l.param) return try c.print("in the parameter `{s}`", .{n});
            // A name of a place in another value, or a read-only one of a place in it.
            for (if (placeIn(l)) l.views.holds else l.views.within) |w| if (w == .place) if (w.place.local) |j| if (j != i) {
                // In a twin's body, the `.` function's, a `let` stays read-only: only the calls
                // in a `return` are taken as their twins.
                if (j == k and c.sig != null and c.sig.?.twin) return try c.print("{s}a read-only name of `{s}`, which nothing changes through: in the `.` body a twin is checked from, a call hands out its place only where it is written in the `{s}`", .{ in, w.place.text, if (c.iter.sig != null) "yield" else "return" });
                if (j == k) return try c.print("{s}a read-only name of `{s}`, which nothing changes through: name it with `mut`, `let {s} = mut {s}`", .{ in, w.place.text, n, w.place.text });
                return try c.print("{s}{s}", .{ in, try lying(c, j, w.place.text) });
            };
            return try c.print("{s}a value the function holds, a copy of a place or a new value, which it drops as it returns", .{in});
        },
        else => {},
    }
    if (c.views.within.get(root)) |ws| {
        // A call that hands out a place inside it.
        if (isPlaceCall(c, root)) {
            for (ws) |w| if (w == .place and w.place.local == k) return null;
            for (ws) |w| if (w == .place) if (w.place.local) |j| return try lying(c, j, w.place.text);
            return "a place in another value";
        }
        if (isCall(root)) return "a read-only view the call returns, which nothing changes through";
    }
    if (c.iter.sig != null and isCall(root)) return "a value the call gives, not a writable place";
    return "a new value, which lies in no parameter";
}

/// Where a place in local `j`, `text` as written, lies, for `notInside`'s message.
fn lying(c: *Checker, j: u32, text: []const u8) ![]const u8 {
    const l = c.locals.items[j];
    if (l.param) return c.print("a place in the parameter `{s}`", .{l.name});
    return c.print("a place in `{s}`, a value the function holds, which it drops as it returns", .{text});
}

/// Whether `e` is a call of a function that hands out a place (see `C.Place`), or `try` on
/// one that hands out `mut V!E`.
pub fn isPlaceCall(c: *Checker, e: *const ast.Expr) bool {
    return callPlace(c, e) != null;
}

/// The place the place `e` hands out lies in, its `in` argument's (see `isPlaceCall`);
/// null for any other value.
pub fn callPlace(c: *Checker, e: *const ast.Expr) ?Path {
    const x = stripParens(e);
    return c.places.called.get(if (x.kind == .@"try") stripParens(x.kind.@"try") else x);
}

/// Reports `v`, the call `e` that hands out a place, where it is used as one while it gives
/// `mut V!E`, a place or an error: `try` takes it past the error, as `fix` writes it; true
/// where it did. `led` is what a `try` leading the line takes instead, if one does.
fn untried(c: *Checker, e: *const ast.Expr, v: *C.Expr, led: ?*const ast.Expr, fix: Checker.Fix) !bool {
    if (!v.type.isUnion()) return false;
    const other = if (led) |x| try c.print(", and the `try` that leads the line takes `{s}`", .{c.source(x)}) else "";
    try c.reportFix(e.start, "result-value", try c.print("`{s}` gives `{s}`, a place or an error, so it is changed only past its error, which `try` passes up{s}", .{ c.source(e), try c.resultText(c.table.sigAt(v.kind.call.func).*), other }), fix);
    return true;
}

/// For `a`, an assignment whose target follows `try`, `try t->at(k).n += 1` (see
/// `checkAssign`): whether that target is a place in a call's result; else the error,
/// whose fix drops the `try`.
pub fn triedPlace(c: *Checker, a: ast.Assign) !bool {
    var root = a.target.wholeWrite() orelse stripParens(a.target);
    while (true) root = switch (root.kind) {
        .field => |f| stripParens(f.object),
        .index => |x| stripParens(x.object),
        .slice => |x| stripParens(x.object),
        else => break,
    };
    if (isCall(root)) return true;
    const t = c.places.tried.?;
    try c.argAlone(a.target);
    try c.argAlone(a.value);
    try c.reportEdit(t.start, "try-operand", try c.print("`try` before an assignment passes up the error of the call that hands out the place it changes, as in `try t->at(k).n += 1`, and `{s}` is in no call's result", .{c.source(a.target)}), .{ .start = t.start, .end = a.value.end, .text = c.src.text[a.target.start..a.value.end], .lead = "remove `try`: write " });
    return false;
}

/// `sig`'s result as written: `mut V`, `?mut V`.
pub fn resultText(c: *Checker, sig: anytype) ![]const u8 {
    const t = try c.tn(sig.ret.?);
    return if (sig.place == .maybe) c.print("?mut {s}", .{t[1..]}) else c.print("mut {s}", .{t});
}

/// The place of a writable `let`, `l`, given `v`, the call `e` that hands it out:
/// `let row = mut grid->row(3)`. The name holds what the place lies in, the argument for
/// the parameter `in` names, until its last use, as a writable `let` of a place does.
pub fn namedCall(c: *Checker, l: ast.Local, e: *const ast.Expr, v: *C.Expr, declared: ?Type) !?WritablePlace {
    // `let e = mut try t->at(k)`: the place past the error of a `mut V!E`.
    const call = if (stripParens(e).kind == .@"try") stripParens(stripParens(e).kind.@"try") else stripParens(e);
    if (try untried(c, call, v, null, try c.fixOf(.{ .start = l.start, .end = l.value.?.end, .text = try c.print("{s}{s}try {s}", .{ c.src.text[l.start..call.start], if (l.value.?.start == e.start) "mut " else "", c.src.text[call.start..l.value.?.end] }), .lead = "pass its error up: write " }))) return null;
    const f = callOf(v);
    const maybe = c.table.sigAt(f).place == .maybe;
    if (!try views.checkWritableType(c, l, declared, v, maybe, "")) return null;
    const lies = c.views.within.get(call) orelse &.{};
    try twins.wrote(c, call);
    return .{ .value = v, .type = v.type, .lies = lies, .holds = lies, .origin = if (callPlace(c, call)) |p| .{ .path = p, .exact = false } else null, .call = f, .maybe = maybe };
}

/// For local `i`, a read-only `let` of a call that hands out a place, `let d = b->at(0)`,
/// changed or borrowed with `mut` at `at`, as `what` says ("change, nor can its fields"):
/// the error `code`, whose fix names the place writable, `let d = mut b->at(0)`, past the
/// error of a `mut V!E` with `try`; for `whole`, the operator of a bare `d = v`, in words,
/// as that name then writes `d.* = v`, or, for `v` an error, which no place holds, a `var`
/// of its own. `right`, an assignment's right side, is checked alone where this reports.
/// False for any other local, left to its own error.
pub fn readOnlyPlace(c: *Checker, at: u32, i: u32, code: []const u8, what: []const u8, right: ?*const ast.Expr, whole: ?[]const u8) !bool {
    const l = c.locals.items[i];
    if (l.mutable or l.param or l.binding != null or l.pulled()) return false;
    const b = l.bound orelse return false;
    const value = b.decl.value orelse return false;
    if (!isPlaceCall(c, value)) return false;
    const v = b.value;
    if (v.kind != .call and !(v.kind == .@"try" and v.kind.@"try".operand.kind == .call)) return false;
    const sig = c.table.sigAt(callOf(v)).*;
    const ty = if (v.type.isUnion()) v.type.unionValue() else v.type;
    const s = try typed_locals.placeSpelling(c, ty, v, l.start, sig.place == .maybe);
    const annotation = if (s) |t| if (t.imports.len == 0) try c.print(": {s}", .{t.text}) else "" else "";
    const named = try c.print("let {s}{s} = mut {s}{s}", .{ l.name, annotation, if (l.type.isUnion()) "try " else "", c.source(value) });
    const message = try c.print("`{s}` is bound with `let` to `{s}`, {f} that `{s}` hands out, and with no `mut` the name is read-only, so it can't {s}", .{ l.name, c.source(stripParens(value)), diag.an(try resultText(c, sig)), try c.named(sig), what });
    const by: Type = if (right) |r| try c.argAloneType(r) else .err;
    if (whole) |symbol| {
        if (l.type.isUnion() and by == l.type.unionError()) {
            try c.report(at, code, message, try c.print("the place holds a `{s}`, never an error: to hold a `{s}` of its own, declare it with `var` on line {d}: `var {s}: {s} = …`", .{ try c.tn(l.type.unionValue()), try c.tn(l.type), l.line, l.name, try c.tn(l.type) }));
            return true;
        }
        const owner = if (try c.ownedVar(l)) |o| try c.print("; or, to hold a value of its own, {s}", .{o}) else "";
        try c.report(at, code, message, try c.print("name it writable on line {d}, `{s}`, and write the whole place through it, `{s}.* {s} …`{s}", .{ l.line, named, l.name, symbol, owner }));
        return true;
    }
    try c.reportEdit(at, code, message, .{ .start = b.decl.start, .end = value.end, .text = named, .lead = try c.print("name it writable on line {d}: write ", .{l.line}) });
    return true;
}

/// The place a call hands out, `root`, at the left of assignment `a`, changed where it
/// stands, `tree->at(k).n += 1`, or written whole, `totals->at(w).* += 1`: a hidden local,
/// a writable `let` of the call, which holds what its `in` argument lies in for the rest of
/// the statement. The value is worked out first, then the call (design/expressions.md, Literals, operators and expressions): so a value that changes the container, `tree->bump()`, does so before
/// the place is found. A literal, which needs the place's type and changes nothing, is
/// checked after it. Null after an error, or for a call that hands out no place.
pub fn standPlace(c: *Checker, a: ast.Assign, root: *const ast.Expr) !?u32 {
    const pre: ?*C.Expr = if (orderFree(a.value)) null else if (a.op == null)
        try c.moveResult(a.value, null, .{ .into = try c.print("into `{s}`", .{c.source(a.target)}), .span = .{ a.target.start, a.value.end }, .to = .owner })
    else
        try c.expr(a.value, null);
    // `try t->at(k).n += 1`: the place past the call's error.
    const v = if (c.places.tried) |t| try c.tryValue(t, root) else try c.exprAny(root, null);
    if (v.type == .err or (pre != null and pre.?.type == .err)) {
        if (pre == null) try c.argAlone(a.value);
        return null;
    }
    const x = c.source(root);
    if (!isPlaceCall(c, root)) {
        if (pre == null) try c.argAlone(a.value);
        if (v.type.isUnion()) {
            try c.resultUse(root, v.type);
            return null;
        }
        // `next(p).* = v`, C's `*next(p) = v`: written through the raw pointer it gives.
        const star = statements.cStar(a.target);
        if (c.table.list.pointee(v.type) != null and stripParens(a.target.wholeWrite() orelse star orelse a.target) == root) {
            _ = try statements.pointerWrite(c, a, root, v.type, star != null);
            return null;
        }
        const symbol = if (a.op) |op| try c.print("{s}=", .{op.symbol()}) else "=";
        const what = if (v.kind == .call and v.kind.call.through == null and c.table.sigAt(v.kind.call.func).view != null) "a read-only view" else "a new value";
        if (try twins.writeError(c, root, v, a.target.start, "assign-target", try c.print("`{s}` gives {s}, no place, so a change to it with `{s}` would be lost", .{ x, what, symbol }))) return null;
        try c.report(a.target.start, "assign-target", try c.print("`{s}` gives {s}, no place, so a change to it with `{s}` would be lost: only a variable, a field or an item of one, or a place a call hands out with `mut` on its result can be on the left", .{ x, what, symbol }), "assign to a `var` by its name, as in `total = 2`, or to a field or an item of one; or hand out a place: `fn (m: mut T)->f(…) mut V in m`");
        return null;
    }
    // `mut V!E` with no `try`: the fix writes it.
    if (try untried(c, root, v, null, try c.fixOf(.{ .start = a.target.start, .end = a.value.end, .text = try c.print("try {s}", .{c.src.text[a.target.start..a.value.end]}), .lead = "pass its error up: write " }))) {
        if (pre == null) try c.argAlone(a.value);
        return null;
    }
    const h = try hiddenLocal(c, root, v);
    c.places.standing = .{ .local = h, .call = v, .value = pre };
    return h;
}

/// Whether `e`, the value of an assignment, is the same worked out before or after the
/// place it goes to: a literal of literals, which changes nothing and reads no name.
fn orderFree(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int, .float, .bool, .char, .string, .null => true,
        .paren => |p| orderFree(p),
        .unary => |u| orderFree(u.operand),
        .binary => |b| orderFree(b.lhs) and orderFree(b.rhs),
        else => false,
    };
}

/// For `place`, to be borrowed with `mut` or `->`, or named by a writable `let`, inside the
/// place a call hands out, `tree->at(k)->push(x)`, `f(mut grid->row(3).cells)`: checks the
/// call, and where it hands out a place, a hidden local holds it, as `standPlace`'s does,
/// which `pathOf` and the check of the place then read as the place's root; the call is
/// made where the place is used (see `madeAt`). Any other call is left to the place's own
/// error, read once. False after the call's error.
pub fn standBorrowed(c: *Checker, place: *const ast.Expr) !bool {
    const base = borrowedBase(place);
    const root = stripParens(base);
    const tried = root.kind == .@"try";
    if (!isCall(root) and !tried) return true;
    // Checked already, in this walk of a loop for a place.
    if (c.places.stood.get(root)) |h| if (h < c.locals.items.len) if (c.locals.items[h].binding) |b| if (b.stands and c.locals.items[h].start == root.start) return true;
    if (c.places.checked.get(root)) |v| if (v.kind != .local) return true;
    const v = checked: {
        const outer = c.statement.try_at;
        defer c.statement.try_at = outer;
        if (tried) c.statement.try_at = .{ .e = root, .place = .nested, .writes = true };
        break :checked try c.exprAny(root, null);
    };
    if (v.type == .err) return false;
    if (!isPlaceCall(c, root)) {
        if (v.type.isUnion()) {
            try c.resultUse(root, v.type);
            return false;
        }
        try c.places.checked.put(c.arena, root, v);
        return true;
    }
    // `mut try call()` borrows the whole place past its error. `(try call()).field`
    // projects from a value instead; name the writable place before taking its part.
    if (tried and base != place) {
        const y = try c.freshName();
        try c.report(place.start, "borrow-value", try c.print("`{s}` is a value, not a writable place: `mut try` borrows the whole result of the call", .{c.source(base)}), try c.print("name the writable place on the line before, `let {s} = mut {s}`, then use `{s}{s}` in place of `{s}`", .{ y, c.source(root), y, c.src.text[base.end..place.end], c.source(place) }));
        return false;
    }
    // `mut V!E`, borrowed with no `try`: named past its error first.
    if (v.type.isUnion()) {
        const y = try c.freshName();
        const x = c.source(root);
        // `try t->at(k)->push(x)`: the `try` is `push`'s.
        const led = if (c.statement.try_at) |at| if (at.e.kind == .@"try") stripParens(at.e.kind.@"try") else null else null;
        _ = try untried(c, root, v, led, .{ .text = try c.print("name the place on the line before, `let {s} = mut try {s}`, and write `{s}` here", .{ y, x, try std.mem.replaceOwned(u8, c.arena, c.source(place), x, y) }) });
        return false;
    }
    const h = try hiddenLocal(c, root, v);
    try c.places.stood.put(c.arena, root, h);
    try c.places.binds.put(c.arena, h, v);
    try c.places.checked.put(c.arena, root, try c.new(v.type, .{ .local = h }));
    return true;
}

fn borrowedBase(place: *const ast.Expr) *const ast.Expr {
    var base = place;
    while (true) base = switch (stripParens(base).kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        .slice => |x| x.object,
        else => return base,
    };
}

/// A receiver that stood in a handed-out place but has no call using it. Drop the
/// pending binding and its cached local rather than expecting `madeAt` to take it.
pub fn abandonBorrowed(c: *Checker, place: *const ast.Expr) void {
    if (c.places.binds.count() == 0) return;
    const root = stripParens(borrowedBase(place));
    const h = c.places.stood.get(root) orelse return;
    if (!c.places.binds.remove(h)) return;
    _ = c.places.stood.orderedRemove(root);
    _ = c.places.checked.orderedRemove(root);
    // Keep its slot stable, but it is not a declaration the user can use.
    c.locals.items[h].discard = true;
}

/// `v`, a value made from the place in local `i`, where it is used: for a hidden local of
/// `standBorrowed`'s, the call that hands out the place is made first, there, once; `v`
/// alone where the call is made already, or `i` is any other local.
pub fn madeAt(c: *Checker, i: ?u32, v: *C.Expr) !*C.Expr {
    const kv = c.places.binds.fetchRemove(i orelse return v) orelse return v;
    return c.new(v.type, .{ .place_bound = .{ .local = kv.key, .call = kv.value, .then = v } });
}

/// `v`, a value made from the place `borrowed` borrows (see `borrowedRef`), used in its
/// stead, as a slice of the place's items: the call `madeAt` made before `borrowed`, if
/// any, is made before `v` instead.
pub fn madeFor(c: *Checker, borrowed: *C.Expr, v: *C.Expr) !*C.Expr {
    if (borrowed.kind != .place_bound) return v;
    const b = borrowed.kind.place_bound;
    return c.new(v.type, .{ .place_bound = .{ .local = b.local, .call = b.call, .then = v } });
}

/// Ends a statement that started with `locals` locals declared and `reported` diagnostics in
/// `diags`: each hidden local `standBorrowed` made in it has had its call made where the
/// place is used (`madeAt`, `madeFor`). One left is a use that drops the call, whose C would
/// name a local it never declares: a panic, in a build with safety checks, where the
/// statement has no error; after an error it is forgotten.
pub fn allMade(c: *Checker, locals: usize, diags: *const diag.List, reported: usize) void {
    while (true) {
        var keys = c.places.binds.keyIterator();
        const h = while (keys.next()) |k| {
            if (k.* >= locals) break k.*;
        } else return;
        if (std.debug.runtime_safety and !@import("tables.zig").hasError(diags.items.items[@min(reported, diags.items.items.len)..]))
            @panic("a hidden local for a place a call hands out was never made by its use: call `madeAt` or `madeFor` where the value built from the place is used");
        _ = c.places.binds.remove(h);
    }
}

/// Function `f`, called by `v`, a call that hands out a place or `try` on one.
fn callOf(v: *const C.Expr) u32 {
    return (if (v.kind == .@"try") v.kind.@"try".operand else v).kind.call.func;
}

/// A hidden local, a writable `let` of `v`, the call `root`, or `try` on it, that hands out
/// a place: it holds what the call's `in` argument lies in while it is used.
fn hiddenLocal(c: *Checker, root: *const ast.Expr, v: *C.Expr) !u32 {
    try twins.wrote(c, root);
    const x = c.source(root);
    const f = callOf(v);
    const lies = c.views.within.get(root) orelse &.{};
    try c.appendLocal(.{
        .name = x,
        .type = v.type,
        .start = root.start,
        .line = c.src.lineCol(root.start).line,
        .mutable = true,
        .param = false,
        .in_unreachable_code = c.unreachable_code,
        .block_start = c.block_start,
    });
    const h: u32 = @intCast(c.locals.items.len - 1);
    const l = &c.locals.items[h];
    l.binding = .{ .subject = x, .match_at = root.start, .call = f, .maybe = c.table.sigAt(f).place == .maybe, .stands = true };
    l.views.lies = lies;
    l.views.holds = lies;
    if (callPlace(c, root)) |p| l.views.origin = .{ .path = p, .exact = false };
    return h;
}

/// Gives each error since the first `errors` about local `i`, a name bound from a call that
/// hands out a place, the note that names the call's signature: the holder is made there.
pub fn callNoteSince(c: *Checker, i: u32, errors: usize) !void {
    const b = c.locals.items[i].binding orelse return;
    const f = b.call orelse return;
    const note = try returnsNote(c, f);
    for (c.diags.items.items[errors..]) |*d| if (d.detail == null) {
        d.detail = note;
    };
}

/// The note that names the signature of function `f`, which returns a view or hands out a
/// place `in` a parameter: "`Tree.at` returns `mut V in m` (tree.kova:12)", a line of its own.
fn returnsNote(c: *Checker, f: u32) ![]const u8 {
    const sig = c.table.sigAt(f).*;
    const ret = if (sig.place != .none) try resultText(c, sig) else try c.tn(sig.ret.?);
    const in = if (sig.view) |k| try c.print(" in {s}", .{sig.params[k].name}) else "";
    return c.print("  note: `{s}` returns `{s}{s}` ({s}:{d})\n", .{ try c.named(sig), ret, in, sig.src.name, sig.line });
}
