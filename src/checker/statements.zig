//! Statements: `stmt`, discarded values, locals, assignment, `return`, `try`.

const std = @import("std");
const declared_ops = @import("declared_operators.zig");
const binaryRangeBound = @import("../format.zig").binaryRangeBound;
const written_types = @import("written_types.zig");
const literal_uses = @import("literal_uses.zig");
const typed_locals = @import("typed_locals.zig");
const iterators = @import("iterators.zig");
const numeric = @import("numeric.zig");
const embedded = @import("embedded.zig");
const net_habits = @import("habits/net.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const isRun = @import("../checker.zig").Checker.isRun;
const writable = @import("../checker.zig").Checker.writable;
const pointers = @import("pointers.zig");
const spawnAt = @import("concurrency.zig").spawnAt;
const spawnOf = @import("concurrency.zig").spawnOf;
const Note = @import("flow.zig").Note;
const Path = @import("flow.zig").Path;
const holdsNothing = @import("flow.zig").holdsNothing;
const item_step = @import("flow.zig").item_step;
const lastNarrowing = @import("flow.zig").lastNarrowing;
const narrowsPlace = @import("flow.zig").narrowsPlace;
const resultNote = @import("flow.zig").resultNote;
const arrayExample = @import("helpers.zig").arrayExample;
const exampleType = @import("helpers.zig").exampleType;
const fromC = @import("helpers.zig").fromC;
const hasFloat = @import("helpers.zig").hasFloat;
const hasMinus = @import("helpers.zig").hasMinus;
const isArrayType = @import("helpers.zig").isArrayType;
const isCall = @import("helpers.zig").isCall;
const isCopyWord = @import("helpers.zig").isCopyWord;
const isPlace = @import("helpers.zig").isPlace;
const needsContext = @import("helpers.zig").needsContext;
const startsWith = @import("helpers.zig").startsWith;
const stripParens = @import("helpers.zig").stripParens;
const pastOwn = @import("helpers.zig").pastOwn;
const bytesAsString = @import("operators.zig").bytesAsString;
const zeroDivisor = @import("operators.zig").zeroDivisor;
const takesType = @import("helpers.zig").takesType;
const stmtStart = @import("match.zig").stmtStart;
const PartMove = @import("moves.zig").PartMove;
const Sink = @import("moves.zig").Sink;
const convertVerb = @import("operators.zig").convertVerb;
const converts = @import("operators.zig").converts;
const isNull = @import("operators.zig").isNull;
const Signature = @import("tables.zig").Signature;
const TypeInfo = @import("types.zig").TypeInfo;
const resultSpelling = @import("types.zig").resultSpelling;
const Fresh = @import("views.zig").Fresh;
const Borrowing = @import("views.zig").Borrowing;
const throughItem = @import("views.zig").throughItem;
const leftView = @import("views.zig").leftView;
const defaultView = @import("views.zig").defaultView;

/// What `Checker` holds about the statement being checked: `c.statement`.
pub const CheckerState = struct {
    /// The full body, for a fix that removes the only use of a parameter.
    body: []const ast.Stmt = &.{},
    /// The text of the whole function or test, its header included (an anonymous
    /// function's: the function it is written in): every name written in it is one a
    /// fix's new local avoids (`freshNamed`).
    text: []const u8 = "",
    /// An anonymous body starts with the enclosing locals, then its own parameters.
    first_param: u32 = 0,
    enclosing: ?*Checker = null,
    /// The try with a statement-specific diagnostic, or the try whose operand is being checked.
    try_at: ?TryAt = null,
    /// The value of the statement being checked where `try` passes its error up: a value
    /// alone on its line, as a call, or the value of a `return` (`ret`). A fix may put `try`
    /// before it.
    alone: ?struct { e: *const ast.Expr, ret: bool } = null,
    /// The value after `let x =`, `var x =`, `x =` or `return` in the statement being checked.
    value: ?*const ast.Expr = null,
    /// The value of the `let` or `var` without a type being checked, and how it starts, as
    /// `let b`, and the span from it to the value's end: a fix that writes `null` for the
    /// value writes the type too.
    untyped_let: ?struct { value: *const ast.Expr, decl: []const u8, span: [2]u32 } = null,
    /// The `a ?? b` whose left side is being checked, and whether the place it goes gives
    /// it a type: a fix that writes `null` for `a` writes `b` in place of the `??`.
    defaulted: ?struct { e: *const ast.Expr, typed: bool } = null,
    /// The `try` Go's `x, err := f()` and the test of `err` after it are read as
    /// (`short_decl`), and the type of `f()` where that `try` can't pass its error up, which
    /// the short declaration's error reports in place of `try`'s.
    go_try: ?struct { e: *const ast.Expr, unfit: ?Type = null } = null,
    /// The value of a `return` is being checked.
    returning: bool = false,
    /// The value of the `return` whose buffered writers are being checked (see
    /// `reportUnfinished`).
    returned: ?*const ast.Expr = null,
    /// The statement before the one being checked in its block, if there is one: a `hold`
    /// of a local takes it straight after the test of its error (see `holdStmt`).
    before: ?ast.Stmt = null,
    /// The statements after the one being checked in its block: a `let` of a literal finds
    /// its use there (see `Checker.letBorrow`).
    after: []const ast.Stmt = &.{},
    /// The statement being checked: a fix may bind a value on the line before it (see
    /// `habits/math.zig`, `Twice`).
    current: ?ast.Stmt = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .body = .unchanged, // set once
        .text = .unchanged, // set once
        .first_param = .unchanged,
        .enclosing = .unchanged,
        .try_at = .unchanged, // `stmt` restores it
        .alone = .unchanged, // `stmt` restores it
        .value = .unchanged, // `stmt` restores it
        .untyped_let = .unchanged, // `checkLocal` restores it
        .defaulted = .unchanged, // `coalesce` restores it
        .go_try = .unchanged, // `short_decl.stmt` restores it
        .returning = .unchanged, // `stmt` restores it
        .returned = .unchanged, // `stmt` restores it
        .before = .unchanged, // `Checker.statements` restores it
        .after = .unchanged, // `Checker.statements` restores it
        .current = .unchanged, // `stmt` restores it
    };
};

/// The count of items of `e` when it is an array literal, alone or given a type, as
/// `[_]u32([5, 1, 4])`: what `_` stands for in the length of the type it is given for.
pub fn literalLength(e: *const ast.Expr) ?u64 {
    const x = stripParens(e);
    return switch (x.kind) {
        .array_lit => |items| items.len,
        .call => |call| if (isArrayType(call.callee.text) and call.args.len == 1 and call.args[0].kind == .array_lit) call.args[0].kind.array_lit.len else null,
        else => null,
    };
}

/// The first of `fields` of type `t`.
fn fieldOfType(fields: []const TypeInfo.Field, t: Type) ?TypeInfo.Field {
    for (fields) |f| if (f.type == t) return f;
    return null;
}

/// Whether `e` is `x.error`.
fn isErrorOf(e: *const ast.Expr, x: []const u8) bool {
    const inner = stripParens(e);
    if (inner.kind != .field or !std.mem.eql(u8, inner.kind.field.name.text, "error")) return false;
    const object = stripParens(inner.kind.field.object);
    return object.kind == .name and std.mem.eql(u8, object.kind.name, x);
}

pub fn stmt(c: *Checker, s: ast.Stmt) error{OutOfMemory}!?C.Stmt {
    // Each place a call hands out in it is made where it is used.
    const locals = c.locals.items.len;
    const diags = c.diags;
    const reported = diags.items.items.len;
    defer @import("places.zig").allMade(c, locals, diags, reported);
    const try_at = c.statement.try_at;
    defer c.statement.try_at = try_at;
    c.statement.try_at = tryAt(c, s);
    const alone = c.statement.alone;
    defer c.statement.alone = alone;
    c.statement.alone = switch (s) {
        .expr => |e| .{ .e = e, .ret = false },
        .ret => |r| if (r.value) |v| .{ .e = v, .ret = true } else null,
        else => null,
    };
    const current = c.statement.current;
    defer c.statement.current = current;
    c.statement.current = s;
    const value = c.statement.value;
    defer c.statement.value = value;
    c.statement.value = switch (s) {
        .local => |l| l.value,
        .assign => |a| if (a.op == null) a.value else null,
        .ret => |r| r.value,
        .yield => |y| y.value,
        else => null,
    };
    // A call on a line of its own is checked here, not by `exprAny`.
    const outer_spot = c.table.list.spot;
    defer c.table.list.spot = outer_spot;
    c.table.list.spot = .{ .diags = c.diags, .src = c.src, .at = stmtStart(s) };
    if (spawnAt(s)) |at| return c.spawnStmt(s, at);
    // `counts->put(key, spawn f())`: the method would run at the `}`, its other
    // arguments worked out now.
    if (s == .expr and s.expr.kind == .method_call and s.expr.kind.method_call.args.len > 1) {
        const m = s.expr.kind.method_call;
        for (m.args) |a| if (spawnOf(a)) |sp| {
            for (m.args) |b| if (b != a) try c.argAlone(b);
            try c.taskArgsAlone(sp.kind.spawn);
            const method = c.source(s.expr)[0 .. m.name.start + m.name.text.len - s.expr.start];
            try c.report(sp.start, "spawn-place", try c.print("a spawned call is the only argument of the method its result goes to: `{s}` would run at the `}}`, with its other arguments worked out now", .{method}), try c.print("spawn a function that gives all `{s}` takes, into a list declared above the block, `results->push(spawn f(x))`, and call `{s}` with each after the `}}`", .{ m.name.text, method }));
            return null;
        };
    }
    switch (s) {
        .local => |l| {
            if (l.go) |go| return @import("short_decl.zig").stmt(c, l, go);
            // `let x = spawn f()`: `x` would end at the `}`, where the value arrives.
            if (l.value) |v| if (spawnOf(v) != null) {
                try c.spawnLocal(l, v);
                return null;
            };
            if (std.mem.eql(u8, l.name.text, "_")) {
                try discard(c, l);
                return null;
            }
            return try checkLocal(c, l);
        },
        .assign => |a| return checkAssign(c, a),
        .yield => |y| return c.yieldStmt(y),
        .ret => |r| {
            if (c.iter.sig != null) if (r.value) |v| {
                try c.iteratorReturn(r, v);
                c.flow.dead = true;
                return null;
            };
            const returning = c.statement.returning;
            defer c.statement.returning = returning;
            c.statement.returning = true;
            const checked = try checkReturn(c, r);
            // A `return` of an error leaves as a `try` does: the function is failing.
            const fails = if (checked) |x| x.ret.value != null and x.ret.value.?.kind == .fail else true;
            if (!fails) {
                c.statement.returned = r.value;
                defer c.statement.returned = null;
                try c.unfinished(0, r.start, .@"return");
            }
            c.flow.dead = true;
            return checked;
        },
        .@"for" => |f| return try c.forStmt(f),
        .@"break" => |at| return c.leave(at, true),
        .@"continue" => |at| return c.leave(at, false),
        .panic => |p| {
            // A reason that interpolates is worked out before the program stops.
            const message = if (p.interp) |x| try c.expr(x, null) else null;
            c.flow.dead = true;
            if (message) |m| return if (m.type == .err) null else .{ .panic = .{ .reason = "", .message = m, .loc = c.loc(p.start) } };
            const reason = p.reason orelse return null;
            return .{ .panic = .{ .reason = reason, .loc = c.loc(p.start) } };
        },
        .debug_print => |d| return c.debugPrint(d),
        // `unsafe { … }` had its error from the parser; the statements are still checked.
        .unsafe => |u| return .{ .block = .{ .stmts = try c.block(u.body), .end = c.loc(u.body.end) } },
        // A `yield` can't leave a block that holds something to its `}`.
        .taskgroup => |g| {
            const outer = iterators.within(c, "taskgroup", g.start);
            defer c.iter.blocked = outer;
            return c.taskGroupStmt(g);
        },
        .lock => |l| {
            const outer = iterators.within(c, "lock", l.start);
            defer c.iter.blocked = outer;
            return c.lockStmt(l);
        },
        .hold => |h| {
            const outer = iterators.within(c, "hold", h.start);
            defer c.iter.blocked = outer;
            return c.holdStmt(h);
        },
        .expr => |e| switch (e.kind) {
            .@"if", .match => return try c.choiceStmt(e),
            .path_call => |call| if (!call.value) return c.checkPathCall(e),
            // `try f()` on a line of its own drops the value, if there is one.
            .@"try" => {
                const v = try c.expr(e, null);
                // `try` that can't pass its error up (`failedTry`) of one that must be ended, as
                // `fs::Draft.open(p, io)`, had no error of its own: the line's is the drop's.
                if (v.type == .err) {
                    if (v.kind == .@"try") {
                        const t = v.kind.@"try".operand.type;
                        if (try endFix(c, c.source(e.kind.@"try"), t)) |fix| _ = try c.droppedUsedUp(e, t, fix);
                    }
                    return null;
                }
                if (v.kind == .@"try" and v.kind.@"try".operand.kind == .call and try dropsMarked(c, e, v.kind.@"try".operand.kind.call, null)) return null;
                if (try c.bindAndEnd(c.source(e), v.type, "")) |fix| if (try c.droppedUsedUp(e, v.type, fix)) return null;
                return .{ .eval = v };
            },
            // Rust's `f()?`, which has its error whatever it gives.
            .question => {
                _ = try c.expr(e, null);
                return null;
            },
            // A call on a line of its own drops its result, if it has one, but a value
            // or an error.
            .call => |call| if (Type.fromName(call.callee.text) == null and !c.namesType(call.callee.text)) {
                const checked = try c.checkCall(e) orelse return null;
                if (try dropsResult(c, e, checked)) return null;
                return .{ .call = try discardedCall(c, checked) };
            },
            // `x.clone()` on a line of its own makes a copy and drops it, and `x.copy()`
            // has its error.
            .method_call => |call| if (!isCopyWord(call.name.text)) {
                const errors = c.diags.items.items.len;
                const method = try c.methodCall(e) orelse return null;
                try @import("type_args.zig").unclaimed(c, e, errors);
                const checked = switch (method) {
                    .call => |checked| checked,
                    // A function `std` gives, as `s.len()`, which only gives a value.
                    .value => |v| {
                        // Formatting into a destination gives nothing.
                        if (v.type == .void) return .{ .eval = v };
                        try unusedValue(c, e);
                        return null;
                    },
                };
                if (!c.erredSince(errors) and try @import("habits/containers.zig").redundantSortComparator(c, e, checked)) return null;
                if (try dropsResult(c, e, checked)) return null;
                return .{ .call = try discardedCall(c, checked) };
            },
            else => {},
        },
    }
    // A literal has no type here, but the first thing wrong with it is that it is unused.
    const v = if (needsContext(s.expr)) null else try c.expr(s.expr, null);
    if (v == null or v.?.type != .err) try unusedValue(c, s.expr);
    return null;
}

/// Reports `e`, a call checked as `call` whose value is dropped: on a line of its own, under
/// `try` or not, or read for its field `field` and no more, where the
/// function is one `std` marks `#must_use`, whose value is bound, returned or passed; or
/// where the value is held only for its drop, as an `fs::Lock`, which the line lets go at
/// once, whatever function gives it. Returns whether it did.
pub fn dropsMarked(c: *Checker, e: *const ast.Expr, call: C.Call, field: ?[]const u8) !bool {
    const marked = call.through == null and c.table.sigAt(call.func).must_use;
    const ret = try c.callRet(call) orelse return false;
    const value = if (ret.isUnion()) ret.unionValue() else ret;
    // Read, one held only for its drop gives only its `error`: its module may read a field.
    const held = c.heldOnly(value) and (field == null or ret.isUnion());
    if (!marked and !held) return false;
    const x = c.source(e);
    if (field == null and held) {
        try droppedHeld(c, e, call, ret);
        return true;
    }
    const said = try c.print("`{s}` gives {f}, which can't be dropped: it is bound, returned or passed, and {s}", .{ try c.calleeName(e, call), diag.an(try c.tn(value)), if (field) |f| try c.print("this reads its `{s}` and drops it", .{f}) else "this line drops it" });
    const fix = if (call.through == null and c.table.sigAt(call.func).reader_read)
        try readPieceUse(c, x, e.kind == .@"try")
    else if (field) |f| blk: {
        // One held only for its drop is held after the test, not given on.
        if (held) {
            const tested = try c.testedHold(x, ret);
            if (try c.lockProbe(x, ret)) |probe| break :blk try c.print("{s}; or {s}", .{ probe, tested });
            break :blk tested;
        }
        const y = try c.freshName();
        break :blk try c.print("bind it: `let {s} = {s}`, then read `{s}.{s}`, and return `{s}` or pass it on", .{ y, x, y, f, y });
    } else try keepFix(c, x, ret, e.kind == .@"try");
    try c.report(e.start, "dropped-result", said, fix);
    return true;
}

/// A read's result is a view into the buffer; changing the function's return type alone
/// cannot give the caller that view. Use it where the buffer still lives.
fn readPieceUse(c: *Checker, call: []const u8, tried: bool) ![]const u8 {
    const name = try c.freshName();
    return c.print("bind it: `let {s} = {s}`, {s}then use the piece where it isn't null", .{ name, call, if (tried) "" else "test its error, " });
}

/// Reports `e`, `call` alone on its line, under `try` or not, which gives `ret`: a value
/// held only for its drop, or that value or an error. The line lets it go at once. The fix
/// holds it by a block, `hold try fs::Lock.open(p, io) { … }` (see `holdFix`).
fn droppedHeld(c: *Checker, e: *const ast.Expr, call: C.Call, ret: Type) !void {
    const value = if (ret.isUnion()) ret.unionValue() else ret;
    const x = if (e.kind == .@"try") e.kind.@"try" else e;
    const callee = try c.calleeName(x, call);
    const message = try c.print("`{s}` gives {f}, held until it is dropped, and this line drops it at once: its `cleanup` runs here", .{ callee, diag.an(try c.tn(value)) });
    // Under `try`, its error is passed up already.
    try c.reportFix(e.start, "dropped-result", message, try c.holdFix(e.start, e.end, c.source(e), if (e.kind == .@"try") value else ret));
}

/// Of `v`, a call of a function `std` marks `#must_use`, under `try` or not, that call;
/// null for any other value.
fn markedCall(c: *Checker, v: *const C.Expr) ?C.Call {
    const call = switch (v.kind) {
        .call => |k| k,
        .@"try" => |t| if (t.operand.kind == .call) t.operand.kind.call else return null,
        else => return null,
    };
    if (call.through != null or !c.table.sigAt(call.func).must_use) return null;
    return call;
}

/// The fix for the value of `x`, a call of a function marked `#must_use` that returns
/// `ret`, under `try` where `tried`, kept nowhere: returned, from a function that gives that
/// type, as a handler returns its stream's answer. A call that may fail is returned with
/// `try`, so its function passes that error up. A header fixed from outside (`fixedBy`)
/// isn't changed, nor one whose error isn't the call's.
fn keepFix(c: *Checker, x: []const u8, ret: Type, tried: bool) ![]const u8 {
    const v = if (ret.isUnion()) ret.unionValue() else ret;
    const returned = try c.print("return {s}{s}", .{ if (ret.isUnion() and !tried) "try " else "", x });
    const sig = c.sig orelse return "return it or pass it on";
    if (sig.ret) |r| if ((if (r.isUnion()) r.unionValue() else r) == v and (!ret.isUnion() or tryApplies(c, ret))) return c.print("return it: `{s}`", .{returned});
    if (c.anon or c.fixedBy() != null) return "return it or pass it on";
    const err: ?Type = if (sig.ret) |r| if (r.isUnion()) r.unionError() else null else null;
    if (ret.isUnion() and err != null and err.? != ret.unionError()) return "return it or pass it on";
    const gives = if (ret.isUnion() or err != null) try resultSpelling(c.arena, v, try c.tn(v), try c.tn(err orelse ret.unionError())) else try c.tn(v);
    return c.print("give it back to the caller: declare `{s}` to return `{s}`, and `{s}`", .{ try c.named(sig), gives, returned });
}

/// Reports `e`, a value on a line of its own.
pub fn unusedValue(c: *Checker, e: *const ast.Expr) !void {
    try c.report(e.start, "unused-value", "this value is not used", if (c.match.in_arm) "an arm has no implicit result: assign a typed `let` declared before the match, or write `return` on this line" else "bind it with `let`, or check it with `testing::expect`");
}

/// Reports `e`, a call on a line of its own, checked as `call`, when it returns a value
/// or an error, which can't be dropped. Returns whether it did.
pub fn discardedCall(c: *Checker, call: C.Call) !C.Call {
    var out = call;
    if (c.table.export_facts and (call.through != null or c.table.sigAt(call.func).view == null)) {
        if (try c.callRet(call)) |t| if (!c.isPlain(t) and !c.table.list.isSlice(t)) {
            out.facts_result = t;
        };
    }
    return out;
}

pub fn dropsResult(c: *Checker, e: *const ast.Expr, call: C.Call) !bool {
    if (try dropsMarked(c, e, call, null)) return true;
    const name = try c.calleeName(e, call);
    const ret = try c.callRet(call) orelse return false;
    if (!ret.isUnion()) return false;
    try c.reportFix(e.start, "dropped-error", try c.print("`{s}` returns {f}, and its error can't be dropped unseen", .{ name, diag.an(try c.tn(ret)) }), try dropFix(c, c.source(e), ret, e.start, e.end));
    return true;
}

/// The fix for `x`, a call that returns `ret`, a `T!E`, dropped: `try x`, written in place
/// of `start`..`end`, where the body can pass its error up, or a test of its error (see
/// `passOrTest`).
fn dropFix(c: *Checker, x: []const u8, ret: Type, start: u32, end: u32) !Checker.Fix {
    if (try endFix(c, x, ret)) |fix| return .{ .text = fix };
    const f = try passOrTest(c, .{ .start = start, .end = end, .text = x, .lead = "pass its error up: " }, ret);
    if (!mayTry(c, ret)) return f;
    return .{ .text = try c.print("{s}; or {s}", .{ f.text, try testIt(c, x) }), .edit = f.edit };
}

/// The fix that tests the error of `x`, a call, offered beside `try x`.
fn testIt(c: *Checker, x: []const u8) ![]const u8 {
    return c.print("test it: `if {s}.error != null {{ … }}`; to throw the error away on purpose, leave that block empty", .{x});
}

/// `e` as the fix that writes a call that returns `ret`, `e.text` with no `try`: where it
/// stands alone on its line and may fail, `try` goes before it, or its error is tested
/// (`passOrTest`); as the value of a `return`, `try` goes before it where it may
/// (`mayTry`). Every fix that writes a call that may fail decides `try` here.
pub fn callFix(c: *Checker, e: Checker.Edit, ret: Type) !Checker.Fix {
    const a = c.statement.alone orelse return c.fixOf(e);
    if (a.e.start != e.start or a.e.end != e.end or !ret.isUnion()) return c.fixOf(e);
    // A `return`'s value is tested on no line of its own.
    if (a.ret and !mayTry(c, ret)) return c.fixOf(e);
    return passOrTest(c, e, ret);
}

/// `edit`, which writes `try` and a call that returns `ret`, a `T!E`, leading a comparison or
/// a default, as `try fs::stat(p, io) != null`, as a fix in place of `e`: where `e` is the
/// whole value after `=` or `return` (`leadTry`) and a fix may write `try` (`mayTry`).
/// Else null.
pub fn leadFix(c: *Checker, e: *const ast.Expr, edit: Checker.Edit, ret: Type) !?Checker.Fix {
    if (c.statement.value != e or !mayTry(c, ret)) return null;
    var f = edit;
    f.fails = true;
    return try c.fixOf(f);
}

/// The fix for `x`, a call that returns `ret`, a `T!E` of a `T` that must be ended, as an
/// `fs::Draft`, kept nowhere: bound and ended, as `try x` alone would drop it unended
/// (`unfinished-writer`): with `try` where it may stand (`mayTry`), else with none and its
/// error tested (`bindTestAndEnd`). Null for any other `T`.
fn endFix(c: *Checker, x: []const u8, ret: Type) !?[]const u8 {
    if (!ret.isUnion()) return null;
    if (mayTry(c, ret)) return c.bindAndEnd(try c.print("try {s}", .{x}), ret, (try c.headerEdit(null, true)).text);
    return c.bindTestAndEnd(x, ret);
}

/// Whether a fix may write `try` before a call that returns `ret`, a `T!E`: where the body
/// passes `E` up (`tryApplies`), or `E` is a `std::IoError` and the body's function fails
/// with no error, which the fix declares (`Checker.Edit.fails`) where its header isn't
/// fixed from outside (`fixedBy`), nor an anonymous function's; an optional result,
/// `?(T!E)`, holds one already.
pub fn mayTry(c: *Checker, ret: Type) bool {
    if (!ret.isUnion()) return false;
    if (tryApplies(c, ret)) return true;
    const error_index = ret.unionError().namedIndex() orelse return false;
    return error_index == c.table.stdType("std::IoError") and mayTryIo(c);
}

/// For a fix whose call is known to return `std::IoError`, even if its module has not
/// been loaded by this build. A test can pass it up; a function must name it or be
/// able to add it to its signature.
pub fn mayTryIo(c: *Checker) bool {
    if (@import("habits/io.zig").passesIoError(c)) return true;
    // An anonymous function's header is the type of the parameter it is passed for.
    if (c.anon or c.fixedBy() != null) return false;
    const r = c.sig.?.ret orelse .void;
    return !r.base().isUnion();
}

/// `e` as the fix for a call alone on its line that returns `ret`, a `T!E`, `e.text` with
/// no `try`: `try` before it where `mayTry`; else, in words, its error tested, and in a
/// function that fails with another error, wrapped in it (`wrapFix`). A `T` that must be
/// ended is bound and ended (`endFix`).
fn passOrTest(c: *Checker, e: Checker.Edit, ret: Type) !Checker.Fix {
    if (try endFix(c, e.text, ret)) |fix| return .{ .text = fix };
    var f = e;
    if (mayTry(c, ret)) {
        f.text = try c.print("try {s}", .{e.text});
        f.fails = true;
        return c.fixOf(f);
    }
    const r = c.sig.?.ret orelse .void;
    if (r.isUnion()) {
        const y = try c.freshName();
        const w = try wrapFix(c, ret, r, y);
        f.lead = "bind it, ";
        const b = try typed_locals.binding(c, "let", y, ret, e.text, null, e.start);
        f.text = if (b.importInto(&f)) b.text else try c.print("let {s} = {s}", .{ y, e.text });
        f.note = try c.print(", then {s} `if {s}.error != null {{ {s} }}`", .{ w.lead, y, w.leave });
    } else {
        f.lead = "test it: ";
        f.text = try c.print("if {s}.error != null {{ … }}", .{e.text});
        f.note = "; to throw the error away on purpose, leave that block empty";
    }
    return .{ .text = (try c.fixOf(f)).text, .typed = true };
}

/// Reports `let _ = value` or `var _ = value`: `_` binds nothing, so the line keeps
/// nothing. The value is still checked. The fix removes the line only where the value
/// runs no call: a call is kept, on a line of its own, as a call is dropped.
fn discard(c: *Checker, l: ast.Local) !void {
    const keyword = if (l.mutable) "var" else "let";
    const lv = l.value orelse {
        try c.reportFix(l.name.start, "discard", "`let _` binds nothing, so this line declares nothing", try removeLine(c, l, "remove the line"));
        return;
    };
    const k = c.diags.items.items.len;
    try c.report(l.name.start, "discard", try c.print("`{s} _` binds nothing, so this line keeps no value", .{keyword}), "");
    if (l.type_name) |tn_| _ = try c.resolveType(tn_);
    const v = try c.exprAny(lv, if (needsContext(lv)) .err else null);
    // `try` that can't pass its error up here has its own error; the line is fixed as if it could.
    const tried = if (v.type == .err and v.kind == .@"try") v.kind.@"try".operand else null;
    const t = (tried orelse v).type;
    // One held only for its drop that may fail, as `fs::Lock.open(p, io)`, is held, its
    // error passed up: never dropped now, by `try` on a line of its own, nor given on.
    if (t != .err and t.isUnion() and c.heldOnly(t.unionValue())) {
        const fix = try c.holdFix(l.start, lv.end, c.source(if (tried != null) stripParens(lv).kind.@"try" else lv), t);
        c.diags.items.items[k].message = try c.print("`{s} _` drops {f} at once: its `cleanup` runs here", .{ keyword, diag.an(try c.tn(t.unionValue())) });
        c.diags.items.items[k].fix = fix.text;
        c.diags.items.items[k].edit = fix.edit;
        return;
    }
    const keep = try keepCall(c, l, v);
    // A value whose drop runs a `cleanup` is dropped at once, most likely meant to be kept.
    if (markedCall(c, v) == null or c.heldOnly(v.type)) if (try c.discardedCleanup(l, v, keep)) |d| {
        c.diags.items.items[k].message = d.message;
        c.diags.items.items[k].fix = d.fix.text;
        c.diags.items.items[k].edit = d.fix.edit;
        return;
    };
    const fix = keep orelse try removeLine(c, l, "remove the line: the value is not kept");
    c.diags.items.items[k].fix = fix.text;
    c.diags.items.items[k].edit = fix.edit;
}

/// The fix for `l`, a local never read: as `let _ =`'s (`keepCall`), its line removed
/// only where its value runs no call. Its assignments go too, with any calls kept.
pub fn unusedFix(c: *Checker, l: Checker.LocalDecl) !Checker.Fix {
    const calls = if (l.assigned_call) |x| try c.print(", keeping any call one runs on a line of its own, as `{s}`", .{x}) else "";
    const b = l.bound orelse return .{ .text = if (l.writes == 0) "remove it" else try c.print("remove it, and the assignments to it{s}", .{calls}) };
    const keep = try keepCall(c, b.decl, b.value) orelse
        return if (l.writes == 0) removeLine(c, b.decl, "remove it") else .{ .text = try c.print("remove it, and the assignments to it{s}", .{calls}) };
    if (l.writes == 0) return keep;
    return .{ .text = try c.print("{s}; then remove the assignments to it{s}", .{ keep.text, calls }) };
}

/// The call `e`, a value, runs, as written: itself, under `try` or not, or the first
/// within it (`firstCall`). Null where it runs none.
fn valueCall(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    const inner = stripParens(e);
    if (inner.kind == .@"try" or runs(c, inner)) return c.source(inner);
    return if (firstCall(c, inner)) |x| c.source(x) else null;
}

/// The fix for `l`, a `let` or `var` with a value, checked as `v`, where nothing keeps
/// that value: any call it runs is kept, never removed. Null where it runs none.
fn keepCall(c: *Checker, l: ast.Local, v: *const C.Expr) !?Checker.Fix {
    const lv = l.value.?;
    const inner = stripParens(lv);
    const x = c.source(inner);
    // A call `std` marks `#must_use` that may fail, as `client.send`, is kept, not
    // removed: its error is the keeping line's to pass up or test.
    if (markedCall(c, v)) |call| return .{ .text = if (c.table.sigAt(call.func).reader_read)
        try readPieceUse(c, x, v.kind == .@"try")
    else
        try keepFix(c, x, (try c.callRet(call)) orelse v.type, v.kind == .@"try") };
    if (v.type.isUnion() and v.kind == .call) return try dropFix(c, x, v.type, l.start, lv.end);
    // `try` that can't pass its error up here (`failedTry`) is fixed as the call alone.
    if (v.type == .err and v.kind == .@"try") if (v.kind.@"try".operand.type.isUnion())
        return try dropFix(c, c.source(inner.kind.@"try"), v.kind.@"try".operand.type, l.start, lv.end);
    // A call whose value has had its error, as one that returns nothing, is kept too.
    if (callStmt(c, inner, v) or (v.type == .err and (inner.kind == .@"try" or runs(c, inner))))
        return try c.fixOf(.{ .start = l.start, .end = lv.end, .text = x, .lead = "to run the call and drop its result, write it on a line of its own: " });
    if (firstCall(c, inner)) |call|
        return .{ .text = try c.print("to run `{s}` and drop its result, write it on a line of its own; to run nothing, remove the line", .{c.source(call)}) };
    return null;
}

/// The fix that removes the line of `l`, the whole statement, in `words`.
fn removeLine(c: *Checker, l: ast.Local, words: []const u8) !Checker.Fix {
    const text = c.src.text;
    const last = if (l.value) |v| v.end else if (l.type_name) |t| t.start + @as(u32, @intCast(t.text.len)) else l.name.start + 1;
    const start = c.src.line_starts[c.src.lineCol(l.start).line - 1];
    const end: u32 = if (std.mem.indexOfScalarPos(u8, text, last, '\n')) |nl| @intCast(nl + 1) else @intCast(text.len);
    const piece = try c.arena.create(diag.Piece);
    piece.* = .{ .start = start, .end = end, .text = "" };
    return .{ .text = words, .edit = piece[0..1] };
}

/// The first call `e` runs, of a function or a method, or spawned, where `e` is no call
/// on a line of its own would run (`callStmt`): a conversion, a copy, or a function `std`
/// gives that only gives a value, as `s.len()`, is searched within. None in the body of
/// an anonymous function, which the line doesn't run.
fn firstCall(c: *Checker, e: *const ast.Expr) ?*const ast.Expr {
    var calls: Calls = .{ .c = c };
    switch (e.kind) {
        .call, .method_call, .path_call => e.children(&calls),
        else => calls.expr(e),
    }
    return calls.found;
}

const Calls = struct {
    c: *Checker,
    found: ?*const ast.Expr = null,

    pub fn expr(v: *Calls, e: *const ast.Expr) void {
        if (v.found != null or e.kind == .anon) return;
        if (runs(v.c, e)) {
            v.found = e;
            return;
        }
        e.children(v);
    }
};

/// Whether `e` itself runs a call, written: of a function or a method, or spawned; not a
/// conversion, nor `.copy()` or `.clone()`.
fn runs(c: *Checker, e: *const ast.Expr) bool {
    return switch (e.kind) {
        .call => |call| Type.fromName(call.callee.text) == null and !c.namesType(call.callee.text),
        .method_call => |call| !isCopyWord(call.name.text),
        .path_call => |call| !call.value,
        .spawn => true,
        else => false,
    };
}

/// Checks a `let` or `var`.
fn checkLocal(c: *Checker, l: ast.Local) !C.Stmt {
    const checked = try checkedLocal(c, l);
    try typed_locals.record(c, l);
    return checked;
}

fn checkedLocal(c: *Checker, l: ast.Local) !C.Stmt {
    const lv = l.value orelse return onceLocal(c, l);
    const outer_cpu = c.cpu_initializer;
    c.cpu_initializer = if (!l.mutable and !l.pull) stripParens(lv) else null;
    defer c.cpu_initializer = outer_cpu;
    if (lv.kind == .borrow_mut) return writableLocal(c, l);
    if (l.place != null and lv.kind != .bad) {
        // Check a written place annotation as the writable binding it asks for.
        // The place checker decides whether the missing `mut` belongs on the value.
        var recovered = l;
        recovered.value = try c.arena.create(ast.Expr);
        recovered.value.?.* = .{ .start = lv.start, .end = lv.end, .kind = .{ .borrow_mut = lv } };
        return c.writableLet(recovered);
    }
    const errors_at = c.diags.items.items.len;
    const keyword = if (l.mutable) "var" else "let";
    const name = l.name.text;
    var declared: ?Type = null;
    if (l.type_name) |tn_| {
        if (std.mem.startsWith(u8, tn_.text, "[_]") and literalLength(lv) == null) {
            // `_` is a literal's length; any other value has a type of its own.
            const v = try c.text(lv);
            try c.report(tn_.start + 1, "array-length", try c.print("`_` in `{s}` is the length of an array literal, and `{s}` is no literal", .{ tn_.text, v }), try c.print("declare it without the type, `{s} {s} = {s}`: its value gives it one", .{ keyword, name, v }));
        } else declared = try c.resolveTypeOver(tn_, literalLength(lv));
    }
    try c.table.list.bindTypeSpelling(c.src, l.type_name, l.name.start);
    // A `var` of a slice's type could only ever be given a view, which no `var` holds:
    // reported once, and its value checked as a `let`'s.
    var slice_var = false;
    if (l.mutable) if (declared) |d| if (c.table.list.sliceIn(d)) |of| {
        slice_var = true;
        const tn_ = l.type_name.?;
        try c.report(tn_.start, "view-var", try c.print("`{s}` is declared `var` of a slice's type, `{s}`, but a `var` can't hold a view: a slice is bound with `let`", .{ name, tn_.text }), try c.print("bind it with `let` where the slice is known, as in `let {s} = xs[a..<b]`; or, for a `var` that owns its items, `var {s}: {s}List<{s}>`, given `.clone()` of the slice", .{ name, name, if (d.isOptional()) "?" else "", try c.tn(of) }));
        declared = .err;
    };

    var value: *C.Expr = c.err_expr;
    // The error of a literal nothing gives a type, by its index in the list, whose fix a
    // use of the local may give one (see `literal_uses`).
    var untyped: ?usize = null;
    const sink: Sink = .{ .into = try c.print("into `{s}`", .{name}), .local = name, .span = .{ l.start, lv.end }, .to = if (l.mutable and !slice_var) .@"var" else .let, .names = !l.mutable and !l.pull };
    const inner = stripParens(lv);
    if (inner.kind == .null and declared == null) {
        try c.report(inner.start, "untyped-null", "`null` needs an optional type from its context", try c.print("write the type, as in `{s} {s}: ?u32 = null`", .{ keyword, name }));
    } else if (declared) |d| {
        value = try pointers.initializer(c, l, d, sink);
        // A number is converted to the type an optional holds.
        const to = if (d.isOptional()) d.item() else d;
        if (value.type.isUnion() and value.type.unionValue() == d and c.diags.items.items.len != errors_at) {
            // Fix the initializer's own error before deciding how to handle its result.
        } else if (d != .err and value.type != .err and value.type != d and try pointers.voidInitializer(c, lv, value.type, d, l)) {
            value = c.err_expr;
        } else if (d.isInt() and value.type.isInt() and value.type != d and isVectorSum(inner, value)) {
            // An integer vector's `v.sum()` is a `u64` or an `i64`, whatever its lanes: the
            // narrower total is the checked conversion (design/expressions.md, SIMD vectors).
            var edit: Checker.Edit = .of(lv, try c.converted(d, lv));
            edit.lead = "convert the sum, which fails its check where the total doesn't fit: write ";
            try c.reportEdit(lv.start, "type-mismatch", try c.print("`{s}` is declared {f}, but its value is {f}: a vector's sum of integers is a `u64`, or an `i64` for signed lanes, whatever the lane type", .{ name, try written_types.typeAt(c, d, c.src, l.type_name.?.start), (try written_types.valueType(c, value)).withArticle() }), edit);
            value = c.err_expr;
        } else if (try c.defaultedFix(lv, d) orelse try bytesAsString(c, lv, value.type, d, l.mutable) orelse try tryInitializerFix(c, l, inner, value, d)) |f| {
            try c.reportFix(lv.start, "type-mismatch", try c.print("`{s}` is declared {f}, but its value is {f}", .{ name, try written_types.typeAt(c, d, c.src, l.type_name.?.start), (try written_types.valueType(c, value)).withArticle() }), f);
        } else if (d != .err and value.type != .err and value.type != d and !(value.type.isOptional() and value.type.item() == d and try c.notNarrowed(lv, value.type))) {
            const default = try c.print("{s} {s}: {s} = {s} ?? …", .{ keyword, name, try c.tn(d), try c.defaultSide(lv) });
            const fix: ?[]const u8 = if (value.type.isOptional() and value.type.item() == d and (try c.pathOf(lv)).local != null)
                try c.print("{s}; or give a default: `{s}`", .{ try c.guardFix(lv, .{ try c.print("write `{s} {s}: {s} = ", .{ keyword, name, try c.tn(d) }), "`" }), default })
            else if (try @import("functions.zig").callbackInterfaceFix(c, value, d)) |f|
                f
            else if (try callbackLocalFix(c, lv, name, value.type, d)) |f|
                f
            else if (value.type.isOptional() and value.type.item() == d)
                try c.print("declare it as the optional, `{s} {s}: {s} = {s}`, and leave when it is null, as in `if {s} == null {{ {s} }}`, after which it is {f}; or give a default: `{s}`", .{ keyword, name, try c.tn(value.type), try c.text(lv), name, try c.guardLeave(name, .null_value), diag.an(try c.tn(d)), default })
            else if (if (converts(value.type, to)) try c.cEnumResult(inner) else null) |en|
                // C's enum is the integer its target's compiler picks: its name is right on each.
                try c.print("declare `{s}: {s}`, right on every target, or {s}, as in `{s} {s}: {s} = {s}`", .{ name, en, convertVerb(lv, "the value"), keyword, name, try c.tn(d), try c.converted(to, lv) })
            else if (converts(value.type, to))
                try c.print("{s}, as in `{s} {s}: {s} = {s}`, or declare `{s}: {s}`", .{ convertVerb(lv, "the value"), keyword, name, try c.tn(d), try c.converted(to, lv), name, try c.tn(value.type) })
            else if (d == .bool and value.type.isNumber())
                try c.print("compare it, as in `{s} {s}: bool = {s} != 0`, or declare `{s}: {s}`", .{ keyword, name, try c.text(lv), name, try c.tn(value.type) })
            else if (c.bodyForText(d, value.type))
                try c.print("the body is still on the wire: read it whole, `{s} {s}: String = try {s}->read_all(1024 * 1024, io_request)`, through an `io` with a time limit", .{ keyword, name, try c.text(lv) })
            else if (c.table.list.sliceIn(d) != null and c.table.list.itemsOf(value.type) != null)
                try c.print("declare it a slice of the items `{s}` holds, `{s}: {s}[]{s}`", .{ try c.text(lv), name, if (d.isOptional()) "?" else "", try c.tn(c.table.list.itemsOf(value.type).?) })
            else if (value.type.isUnion() and value.type.unionValue() == d)
                try c.print("declare it with its error, `{s} {s}: {s} = {s}`, and test it, as in `if {s}.error != null {{ {s} }}`, after which `{s}` is the `{s}`", .{ keyword, name, try c.tn(value.type), try c.text(lv), name, try c.resultLeave(name, value.type), name, try c.tn(d) })
            else
                null;
            const message = try c.print("`{s}` is declared {f}, but its value is {f}", .{ name, try written_types.typeAt(c, d, c.src, l.type_name.?.start), (try written_types.valueType(c, value)).withArticle() });
            if (fix) |f| {
                try c.report(lv.start, "type-mismatch", message, f);
            } else if (try typed_locals.spelling(c, value.type, value, l.name.start, null)) |s| {
                // A type written stale, as after its value's function changed what it returns:
                // the value's own, as the build writes a missing one.
                const tn_ = l.type_name.?;
                try c.reportEdit(lv.start, "type-mismatch", message, .{
                    .start = l.name.start,
                    .end = tn_.start + @as(u32, @intCast(tn_.text.len)),
                    .text = try c.print("{s}: {s}", .{ name, s.text }),
                    .import = if (s.imports.len > 0) s.imports[0] else null,
                    .import_also = if (s.imports.len > 1) s.imports[1] else null,
                });
            } else try c.report(lv.start, "type-mismatch", message, try c.print("declare `{s}: {s}`", .{ name, try c.tn(value.type) }));
        }
    } else if (try c.literalDefault(lv) != null) {
        // A float literal nothing gives a type is an `f64`, an array of them `[_]f64`.
        value = try pointers.initializer(c, l, null, sink);
    } else if (inner.kind == .array_lit and inner.kind.array_lit.len > 0 and takesType(inner)) {
        const v = try c.text(lv);
        try c.report(lv.start, "untyped-literal", try c.print("the items of `{s}` need a type here", .{v}), try c.print("write the type, as in `{s} {s}: {s} = {s}`", .{ keyword, name, try arrayExample(c.arena, inner), v }));
        untyped = c.diags.items.items.len - 1;
        _ = try c.expr(lv, .err);
    } else if (c.literalLike(lv)) {
        const ty = exampleType(lv);
        const v = try c.text(lv);
        const from = fromC(lv);
        if (from != null) {
            // C's type is the one to write.
            try c.reportEdit(lv.start, "untyped-literal", try c.untypedC(from.?), .{ .start = l.start, .end = lv.end, .text = try c.print("{s} {s}: {s} = {s}", .{ keyword, name, ty, v }), .note = try c.print(" (C's type is `{s}`)", .{from.?.c_type}) });
        } else if (c.literalCall(lv)) {
            try c.untypedCall(lv, try c.print("{s} {s}", .{ keyword, name }));
        } else {
            try c.untyped(lv, try c.print("write the type, as in `{s} {s}: {s} = {s}`", .{ keyword, name, ty, v }));
            untyped = c.diags.items.items.len - 1;
        }
        // The rest of an `if` is still checked. Its literals meet the error type silently.
        _ = try c.expr(lv, .err);
    } else {
        const outer = c.statement.untyped_let;
        defer c.statement.untyped_let = outer;
        c.statement.untyped_let = .{ .value = inner, .decl = try c.print("{s} {s}", .{ keyword, name }), .span = .{ l.start, lv.end } };
        value = try pointers.initializer(c, l, null, sink);
    }
    const i = try c.declare(l.name, if (l.pull) try c.pullValue(l, lv, value.type) else declared orelse value.type, l.mutable, .local);
    c.locals.items[i].bound = .{ .decl = l, .value = value };
    if (untyped) |d| try literal_uses.bind(c, i, .{ .diag = d, .literal = lv, .decl = try c.print("{s} {s}", .{ keyword, name }), .start = l.start });
    c.locals.items[i].copied_from = try c.copiedPlace(lv, value.type);
    if (c.copiedView(value.type) and c.viewIn(lv, value.type) != null) c.locals.items[i].views.copied = .{ .place = try c.viewPlace(lv, value) };
    // A `let` holds a view as it is, but a copy of one of plain data; a `var` has had
    // its error.
    if (!l.mutable) if (c.boundView(lv, value.type)) |ws| try c.bindView(i, lv, value, ws, false);
    if (!l.mutable and c.views.named.contains(inner)) c.locals.items[i].views.named = inner;
    // The value of `for let` is made an owner in the loop's head.
    const views = &c.locals.items[i].views;
    if (l.pull and !views.tried and std.mem.startsWith(u8, views.owner_fix, "let ")) views.owner_fix = try c.print("for {s}", .{views.owner_fix});
    try c.bindNarrowed(i, lv, false);
    if (!l.mutable) c.bindUnlimited(i, lv);
    // A starting value that isn't null narrows the local.
    if (declared != null and value.type == declared.? and narrowsPlace(value)) {
        try c.flow.notes.append(c.arena, .{ .path = .{ .local = i, .text = name }, .test_ = lv, .kind = .narrowed, .by = .declared });
    }
    if (declared != null and value.type == declared.?) try narrowResult(c, .{ .local = i, .text = name }, lv, value, .declared);
    if (c.locals.items[i].unfinished.wraps > 0 and holdsNothing(value)) c.locals.items[i].flow.gone = true;
    if (l.mutable) c.locals.items[i].var_start = l.start;
    // A `let` with neither a value nor a type has had its error, whose fix may be one
    // assigned once: its assignments get none.
    if (!l.mutable and inner.kind == .bad and lv.start == lv.end and l.type_name == null) {
        c.locals.items[i].once = true;
        c.locals.items[i].once_failed = true;
    }
    c.locals.items[i].decl_end = lv.end;
    if (isCall(inner) or inner.kind == .@"try") c.locals.items[i].call = c.source(inner);
    if (!l.mutable) try c.letBorrow(i, l, errors_at);
    if (!c.flow.dead and c.diags.items.items.len == errors_at) try @import("concurrency.zig").bindEnds(c, i, value);
    return .{ .local = .{ .local = i, .value = value } };
}

fn tryInitializerFix(c: *Checker, l: ast.Local, call: *const ast.Expr, value: *const C.Expr, declared: Type) !?Checker.Fix {
    const t = value.type;
    if (!t.isUnion() or t.unionValue() != declared or !isCall(call) or value.kind != .call or !tryApplies(c, t)) return null;
    const lv = l.value.?;
    const file = c.src.text;
    const prefix = file[l.start..lv.start];
    const tried = try c.print("try {s}", .{c.source(call)});
    const words = try c.print("pass its error up: write `{s}`", .{tried});
    // Let the formatter wrap the call if `try` makes the line too long. Keep
    // comments inside any parentheses, and don't touch the written declaration.
    const statement = try c.print("{s}{s}{s}{s}", .{ prefix, file[lv.start..call.start], tried, file[call.end..lv.end] });
    const indent = c.src.lineCol(l.start).col - 1;
    const laid_out = try @import("../format.zig").replacementStmt(c.arena, statement, indent, c.src.in_std) orelse return .{ .text = words };
    if (!std.mem.startsWith(u8, laid_out, prefix)) return .{ .text = words };
    const edit: diag.Piece = .{ .start = lv.start, .end = lv.end, .text = laid_out[prefix.len..] };
    return .{ .text = words, .edit = try c.arena.dupe(diag.Piece, &.{edit}) };
}

/// The fix for binding a callback of the wrong type. A null check alone can't fix
/// different `export fn` signatures, even when C sees the same signature.
fn callbackLocalFix(c: *Checker, e: *const ast.Expr, name: []const u8, from: Type, to: Type) !?[]const u8 {
    const fn_pointers = @import("fn_pointers.zig");
    const cFunction = @import("c_callbacks.zig").cFunction;
    const types = c.table.types();
    const vf = cFunction(types, from) orelse return null;
    const wf = cFunction(types, to) orelse return null;
    if (fn_pointers.distinctExports(types, from, to)) {
        // Changing the type can change how the callback must be called, so don't edit it.
        return try c.print("give `{s}` a callback of type `{s}`, or declare `{s}: {s}` and update its uses to match", .{ name, try c.tn(to), name, try c.tn(from) });
    }
    const from_export = fn_pointers.ours(types, from) != null;
    const to_export = fn_pointers.ours(types, to) != null;
    if (fn_pointers.one(wf, vf)) {
        if (to_export and from.isOptional() and !to.isOptional()) {
            const x = try c.text(e);
            return try c.print("`{s}` may be null, as C's pointer may: test it first, as in `if {s} == null {{ {s} }}`, or declare `{s}: ?{s}`", .{ x, x, try c.guardLeave(x, .null_value), name, try c.tn(to) });
        }
    } else if (!from_export and to_export) {
        return try c.print("keep C's type: declare `{s}: {s}` and keep that type where you pass or return it. With `ptr::call`, use C's arguments. A stored callback can change types only if the C signatures match", .{ name, try c.tn(from) });
    } else if (from_export and !to_export and !wf.variadic and !wf.convention) {
        return try c.print("use a `{s}` from C, or use the name of an `export fn` declared as C calls it. A stored callback can change types only if the C signatures match", .{try c.tn(to)});
    }
    return null;
}

/// Checks `l`, a local whose value is `mut place`: a writable `let` (see
/// `Checker.writableLet`). A `var` owns its value, so it names no place.
fn writableLocal(c: *Checker, l: ast.Local) !C.Stmt {
    const lv = l.value.?;
    const place = lv.kind.borrow_mut;
    const checked = try c.writableLet(l);
    if (l.mutable) {
        const local = c.locals.items[checked.local.local];
        const s = if (local.type != .err) try typed_locals.placeSpelling(c, local.type, local.bound.?.value, l.name.start, local.binding.?.maybe) else null;
        const annotation = if (s) |t| try c.print(": {s}", .{t.text}) else "";
        var edit: Checker.Edit = .{ .start = l.start, .end = lv.end, .text = try c.print("let {s}{s} = {s}", .{ l.name.text, annotation, c.source(lv) }) };
        if (s) |t| {
            edit = t.forEdit(edit);
            edit.typed = true;
        }
        edit.lead = "name the place with `let`: write ";
        edit.note = "; or, for a `var` of its own, give it a copy of the place";
        try c.reportEdit(l.start, "view-var", try c.print("`{s}` is declared `var`, the function's own, and `mut {s}` is a writable view of a place another name owns: a view is bound with `let`", .{ l.name.text, c.source(stripParens(place)) }), edit);
    }
    return checked;
}

/// Whether `t` is `std::Stop`.
pub fn isStop(c: *Checker, t: Type) bool {
    const s = t.namedIndex() orelse return false;
    const info = c.table.typeAt(s).*;
    return info.src.in_std and std.mem.eql(u8, info.name, "std::Stop");
}

/// Whether `e`, checked as `v`, is a call that compiles on a line of its own, which
/// drops its result: not a conversion, nor `.clone()` or `.copy()`, nor a function of
/// `std` that only gives a value, as `s.len()`, nor one whose error would be dropped.
fn callStmt(c: *Checker, e: *const ast.Expr, v: *const C.Expr) bool {
    if (v.type.isUnion() or markedCall(c, v) != null) return false;
    switch (e.kind) {
        .@"try" => return true,
        .call => |call| if (Type.fromName(call.callee.text) != null or c.namesType(call.callee.text)) return false,
        .method_call => |call| if (isCopyWord(call.name.text)) return false,
        .path_call => {},
        else => return false,
    }
    return v.kind == .call;
}

/// Narrows `p`, a local given `value`, written `at`, by an assignment or a starting
/// value, when that is a `T!E` made here: `p` to the value, for a value, and its error
/// to the error, for an error.
fn narrowResult(c: *Checker, p: Path, at: *const ast.Expr, value: *const C.Expr, by: Note.By) !void {
    switch (value.kind) {
        .ok => try c.flow.notes.append(c.arena, .{ .path = p, .test_ = at, .kind = .narrowed, .by = by }),
        .fail => {
            const err: Path = .{ .local = p.local, .fields = &.{"error"}, .text = try c.print("{s}.error", .{p.text}) };
            try c.flow.notes.append(c.arena, .{ .path = err, .test_ = at, .kind = .narrowed, .by = by });
        },
        else => {},
    }
}

/// Checks `let name: Type`, declared with no value: it is assigned once on each path
/// after it (see `assignOnce`).
fn onceLocal(c: *Checker, l: ast.Local) !C.Stmt {
    const declared = try c.resolveType(l.type_name.?);
    try c.table.list.bindTypeSpelling(c.src, l.type_name, l.name.start);
    const i = try c.declare(l.name, declared, false, .local);
    const local = &c.locals.items[i];
    local.once = true;
    local.list = c.list;
    local.after = c.statement.after;
    local.flow.unset = .{ .why = .declared, .at = l.name.start };
    local.flow.gone = true;
    return .{ .local = .{ .local = i, .value = null } };
}

/// Checks `value`, the optional before the `??` at `op`, `want` the type its place names.
/// Returns it when it is an optional, and null after an error.
fn optionalOperand(c: *Checker, value: *const ast.Expr, op: u32, want: ?Type) !?*C.Expr {
    const x = try c.text(value);
    const fix = "remove `??` and what follows it";
    if (needsContext(value)) {
        try c.report(value.start, "not-optional", try c.print("`{s}` is a number, which is never null, so `??` has nothing to default", .{x}), fix);
        return null;
    }
    const v = try c.exprAny(value, want);
    if (v.type == .err) return null;
    if (v.type.isUnion()) {
        try c.report(op, "result-default", try c.print("`{s}` is {f}, a value or an error, and `??` takes an optional: a default would throw the error away", .{ x, diag.an(try c.tn(v.type)) }), try c.resultGuard(value, v.type));
        return null;
    }
    if (!v.type.isOptional()) {
        if (try c.narrowedBy(value)) |n| {
            try c.report(op, "not-optional", try c.print("`{s}` is {f} here: {s}, so `??` has nothing to default", .{ x, diag.an(try c.tn(v.type)), try c.whyNarrowed(n) }), fix);
            return null;
        }
        try c.report(op, "not-optional", try c.print("`{s}` is {f}, which is never null, so `??` has nothing to default", .{ x, diag.an(try c.tn(v.type)) }), fix);
        return null;
    }
    return v;
}

/// Reports `e`, Zig's `a catch b`, which the parser read as `a ?? b`, by the type of `a`:
/// a result's default would throw the error away, an optional's is written `??`, and any
/// other type has nothing to default.
fn catchDefault(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const b = e.kind.binary;
    const x = try c.text(b.lhs);
    const v = try c.exprAny(b.lhs, if (needsContext(b.lhs)) .err else null);
    if (v.type == .err) return c.err_expr;
    if (v.type.isUnion()) {
        try c.report(b.op_start, "result-default", try c.print("`{s}` is {f}, a value or an error, and there is no `catch`: a default would throw the error away", .{ x, diag.an(try c.tn(v.type)) }), try c.resultGuard(b.lhs, v.type));
    } else if (v.type.isOptional()) {
        try c.reportEdit(b.op_start, "catch", try c.print("there is no `catch`: `{s}` is {f}, and `??` gives what to use when it is null", .{ x, diag.an(try c.tn(v.type)) }), .{ .start = e.start, .end = e.end, .text = try c.print("{s} ?? {s}", .{ x, try c.text(b.rhs) }) });
    } else {
        try c.reportEdit(b.op_start, "catch", try c.print("there is no `catch`, and `{s}` is {f}, which is never an error or null, so there is nothing to default", .{ x, diag.an(try c.tn(v.type)) }), .{ .start = e.start, .end = e.end, .text = x, .note = " alone" });
    }
    return c.err_expr;
}

/// Checks `a ?? b`, `e`, whose value goes to `sink`, or into the value of the `??` when
/// there is none. `a` must be an optional, and is moved as a value bound is; `b` is a
/// value of the type it holds, which runs only when `a` is null, so for moves and
/// narrowings it counts as possibly run, as the right side of `&&` does. The result is
/// what `a` holds, or `b`, wrapped when `want` asks for that. Where `a` is a view, nothing
/// moves: the result is a view of what either side lies in (`defaultView`).
pub fn coalesce(c: *Checker, e: *const ast.Expr, want: ?Type, sink_: ?Sink) !*C.Expr {
    const b = e.kind.binary;
    if (b.@"catch") return catchDefault(c, e);
    // `??` of an owner moves the optional, so a view can't be one of its values.
    var sink = sink_ orelse Sink{ .into = "into the value of `??`", .span = .{ e.start, e.end } };
    sink.to = .default;
    sink.string_from = false; // Neither operand alone is the whole argument of `String.from`.
    if (stripParens(b.lhs).kind == .null) {
        _ = try c.expr(b.rhs, if (needsContext(b.rhs)) .err else null);
        try c.reportEdit(b.lhs.start, "null-default", try c.print("the left side of `??` is `null`, so the value is always `{s}`", .{try c.text(b.rhs)}), .{ .start = e.start, .end = e.end, .text = try c.text(b.rhs), .note = " alone" });
        return c.err_expr;
    }
    const outer = c.statement.defaulted;
    c.statement.defaulted = .{ .e = e, .typed = want != null and want.? != .err };
    const opt = try optionalOperand(c, pastOwn(b.lhs), b.op_start, null);
    c.statement.defaulted = outer;
    if (opt) |o| if (want) |w| if (pointers.voidTarget(c, o.type, w)) |to| {
        const lhs = pastOwn(b.lhs);
        const name = try c.freshNamed(if (c.pointers.initializer) |s| try c.print("{s}_ptr", .{s.local.name.text}) else "typed");
        const bind = try c.print("let {s}: {s} = ptr::cast({s})", .{ name, try c.tn(to.optional()), c.source(lhs) });
        const message = "the `AnyPtr` on the left of `??` must be cast before defaulting to this pointer type";
        if (c.pointers.initializer) |s| {
            const before = c.src.text[0..s.local.start];
            const line = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |k| k + 1 else 0;
            const indent = before[line..];
            if (stripParens(s.local.value.?) == e and std.mem.trim(u8, indent, " \t").len == 0) {
                const prefix = try c.print("{s}\n{s}", .{ bind, indent });
                try c.reportEdit(lhs.start, "pointer-cast-needed", message, .{
                    .start = lhs.start,
                    .end = lhs.end,
                    .text = name,
                    .also = &.{.{ .start = s.local.start, .end = s.local.start, .text = prefix }},
                    .note = try c.print(" after `{s}`", .{bind}),
                    .import = "std::ptr",
                });
                return c.err_expr;
            }
        }
        try c.report(lhs.start, "pointer-cast-needed", message, try c.print("bind `{s}` first, then use `{s}` before `??`", .{ bind, name }));
        return c.err_expr;
    };
    const item: Type = if (opt) |o| o.type.item() else .err;
    // A view on the left: neither side moves.
    const left_view = if (opt) |o| try leftView(c, b.lhs, o) else null;
    // `a` is moved once it is known to be an optional, so a value of another type gets
    // one error; and neither side is when the `??` gives a type that doesn't fit.
    if (opt) |o| {
        if (try c.misfit(try c.new(item, .{ .default = .{ .optional = o, .alt = o } }), want, sink)) sink.none = true;
        if (left_view == null) try c.moveOut(b.lhs, o, sink);
    }
    const before = try c.save();
    const notes = c.flow.notes.items.len;
    const alt = try defaultValue(c, b.rhs, item, b.lhs, if (left_view != null) null else sink);
    // The code after is reached with or without the right side run: what it narrows
    // doesn't hold after, and what it ends stays ended.
    c.flow.notes.shrinkRetainingCapacity(notes);
    try c.skippable(before, .{ .why = .right_side, .at = b.op_start });
    const o = opt orelse return c.err_expr;
    const v = alt orelse return c.err_expr;
    const made = try c.new(item, .{ .default = .{ .optional = o, .alt = v } });
    const result = try c.coerce(made, want);
    if (left_view) |ws| return defaultView(c, e, ws, made, result, sink_);
    return result;
}

/// Checks `v`, the value `??` gives when `value` is null: a value of `item`, the type
/// `value` holds, moved to `sink`, or only read where there is none, beside a view.
/// Returns null after an error.
fn defaultValue(c: *Checker, v: *const ast.Expr, item: Type, value: *const ast.Expr, sink: ?Sink) !?*C.Expr {
    const checked = if (sink) |s| try c.moveValue(v, item, s) else read: {
        const x = pastOwn(v);
        break :read try c.coerce(try c.wholeSlice(x, try c.expr(x, item), item), item);
    };
    if (checked.type == .err) return null;
    if (item == .err or checked.type == item) return checked;
    if (checked.type.isOptional() and checked.type.item() == item) {
        if (try c.notNarrowed(v, checked.type)) return null;
        const y = try c.text(v);
        try c.report(v.start, "optional-default", try c.print("`{s}` is {f}, but it is what `??` gives when `{s}` is null, so it must be {f}", .{ y, diag.an(try c.tn(checked.type)), try c.text(value), diag.an(try c.tn(item)) }), try c.print("give it a default too, as in `{s} ?? ({s} ?? {s})`, or test `{s}` first", .{ try c.text(value), y, try defaultExample(c, item), y }));
        return null;
    }
    const fix = if (converts(checked.type, item))
        try c.print("{s}, as in `{s}`", .{ convertVerb(v, "it"), try c.converted(item, v) })
    else
        try c.print("give {f}; there is no conversion from `{s}`", .{ diag.an(try c.tn(item)), try c.tn(checked.type) });
    try c.report(v.start, "type-mismatch", try c.print("this is {f}, but `{s}` holds {f}, and the right side of `??` takes its place when it is null", .{ diag.an(try c.tn(checked.type)), try c.text(value), diag.an(try c.tn(item)) }), fix);
    return null;
}

/// A value of type `t` for a fix to give as a default: `0`, `false`, or a literal.
fn defaultExample(c: *Checker, t: Type) ![]const u8 {
    if (t.isNumber()) return "0";
    if (t == .bool) return "false";
    if (t.isOptional()) return "null";
    return c.literalExample(t);
}

pub fn checkAssign(c: *Checker, a: ast.Assign) !?C.Stmt {
    if (a.go_more) |more| {
        try @import("go_forms.zig").assign(c, a, more.*);
        return null;
    }
    // A place a call hands out, changed where it stands: its address is the hidden local's,
    // worked out after the value (see `places.standPlace`).
    const outer = c.places.standing;
    c.places.standing = null;
    defer c.places.standing = outer;
    // `try t->at(k).n += 1`: the `try` is the call's that hands out the place, a `mut V!E`,
    // and the rest of the target is the place in it.
    const outer_tried = c.places.tried;
    c.places.tried = null;
    defer c.places.tried = outer_tried;
    var at = a;
    if (a.target.kind == .@"try") {
        at.target = a.target.kind.@"try";
        c.places.tried = a.target;
        if (!try c.triedPlace(at)) return null;
    }
    var s = try assignTo(c, at) orelse return null;
    if (c.places.standing) |st| if (s == .assign) {
        s.assign.bind = st.call;
    };
    return s;
}

fn assignTo(c: *Checker, a: ast.Assign) !?C.Stmt {
    // `x.* = v`: the whole value written through `x`, a writable name (design/memory.md,
    // Names for places).
    // C's, Go's and Rust's `*x = v` is checked as `x.* = v`, so its fix is that one's, and
    // where that one is right, the fix writes it.
    const star = cStar(a.target);
    const through = a.target.wholeWrite() orelse star;
    const written = through orelse stripParens(a.target);
    const symbol = if (a.op) |op| try c.print("{s}=", .{op.symbol()}) else "=";
    if (through) |x| if (x.kind != .name and !isCall(stripParens(x))) return wholeWriteOf(c, a, x, star != null);
    // `xs[a..<b] = src`: a run of items changes, and the place is what it is a run of, a
    // list, an array or a slice (design/memory.md, Arrays and slices).
    const run: ?*const ast.Expr = if (written.kind == .slice) written else null;
    if (run) |r| if (a.op != null) {
        try c.argAlone(a.target);
        const by = try c.argAloneType(a.value);
        const object = c.source(r.kind.slice.object);
        // A value of items changes the run's item by item; one value, each item.
        const loop = if (by != .err and c.table.list.itemsOf(by) != null)
            try c.print("for i, y in {s} {{ {s}[{s}i] {s} y }}", .{ c.source(a.value), object, if (r.kind.slice.start) |s| try c.print("{s} + ", .{c.source(s)}) else "", symbol })
        else
            try c.print("for i in {s} {{ {s}[i] {s} {s} }}", .{ try runRange(c, r), object, symbol, c.source(a.value) });
        try c.report(a.op_start, "run-op", try c.print("`{s}` changes one value, and `{s}` is a run of items, which `=` alone copies over", .{ symbol, c.source(r) }), try c.print("change each item in a loop: `{s}`", .{loop}));
        return null;
    };
    const target = if (run) |r| stripParens(r.kind.slice.object) else written;
    // The place is a local, then a field of it or an item of a list, then one of that,
    // and so on.
    var path: std.ArrayList(*const ast.Expr) = .empty;
    var root = target;
    while (root.kind == .field or root.kind == .index) {
        try path.append(c.arena, root);
        root = stripParens(if (root.kind == .field) root.kind.field.object else root.kind.index.object);
    }
    std.mem.reverse(*const ast.Expr, path.items);
    // Python's `os.environ[k] = v`, Node's `process.env[k] = v`: this program's environment
    // never changes (`checker/habits/process.zig`).
    if (root.kind == .name and c.findLocal(root.kind.name) == null and path.items.len == 2 and path.items[0].kind == .field) {
        const env = path.items[0].kind.field.name.text;
        if ((std.mem.eql(u8, root.kind.name, "os") and std.mem.eql(u8, env, "environ")) or (std.mem.eql(u8, root.kind.name, "process") and std.mem.eql(u8, env, "env"))) {
            const key = switch (path.items[1].kind) {
                .index => |x| c.source(x.index),
                .field => |f| try c.print("\"{s}\"", .{f.name.text}),
                else => unreachable,
            };
            try c.argAlone(a.value);
            try c.environHabit(target, key, c.source(a.value));
            return null;
        }
    }
    // `x.*.f = v`, C's `(*x).f = v`: a field or an item through a view takes no `.*`,
    // whose error the read gives.
    if (root.kind == .unary and (root.kind.unary.op == .deref_after or root.kind.unary.op == .deref)) {
        const object = if (path.items[0].kind == .field) path.items[0].kind.field.object else path.items[0].kind.index.object;
        _ = if (root.kind.unary.op == .deref) try c.dereferenceIn(root, object) else try c.expr(root, null);
        try c.argAlone(a.value);
        return null;
    }
    // `ptr::read(p).x = 3`: a field written through a raw pointer (`pointers.pointerField`).
    if (root.kind == .path_call and path.items.len > 0 and path.items[0].kind == .field and std.mem.eql(u8, root.kind.path_call.module.text, "ptr") and std.mem.eql(u8, root.kind.path_call.name.text, "read") and root.kind.path_call.args.len == 1) {
        const p = c.source(root.kind.path_call.args[0]);
        const whole = c.source(target);
        const rest = if (std.mem.startsWith(u8, whole, c.source(root))) whole[c.source(root).len..] else try c.print(".{s}", .{path.items[0].kind.field.name.text});
        try c.report(target.start, "assign-target", try c.print("`{s}` reads a copy of what `{s}` points to, so a change to it would be lost", .{ whole, p }), try c.print("`ptr::write` stores a whole value: `var v = ptr::read({s})`, `v{s} = …`, then `ptr::write({s}, v)`; or have a C function assign it", .{ p, rest, p }));
        return null;
    }
    // `tree->at(k).n += 1`: a place a call hands out, changed where it stands.
    var standing: ?u32 = null;
    if (isCall(root) and run == null) {
        if (try c.cAssigned(target, a.op, a.value)) return null;
        if (try c.entryAssign(a)) return null;
        standing = try c.standPlace(a, root) orelse return null;
    }
    if (standing == null and root.kind != .name) {
        // A byte of a string: read for the errors of the place, then reported.
        if (path.items.len > 0 and path.items[0].kind == .index and (try c.expr(path.items[0].kind.index.object, null)).type == .string) {
            const x = path.items[0].kind.index;
            _ = try c.expr(x.index, if (needsContext(x.index)) .usize else null);
            try c.report(path.items[0].kind.index.open, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be assigned", .{c.source(path.items[0])}), @import("members.zig").string_bytes_edit);
            return null;
        }
        if (run == null and try c.cAssigned(target, a.op, a.value)) return null;
        // Rust's `*m.entry(k).or_insert(0) += 1`.
        if (try c.entryAssign(a)) return null;
        if (try triedApart(c, a, root, path.items)) return null;
        try c.report(target.start, "assign-target", try c.print("only a variable, or a field or an item of one, can be on the left of `{s}`", .{symbol}), "assign to a `var` by its name, as in `total = 2`, or to a field or an item of one, as in `p.x = 2` or `xs[0] = 2`");
        return null;
    }
    const name = if (standing) |h| c.locals.items[h].name else root.kind.name;
    const i = standing orelse c.findLocal(name) orelse {
        if (c.findConst(name)) |k| {
            // A `var` declared at the top level, read as a constant, has had its error.
            const ct = c.table.consts.at(k).*;
            if (!std.mem.startsWith(u8, ct.src.text[ct.decl.start..], "var")) try c.report(root.start, "constant-assign", try c.print("`{s}` is a constant, and a constant never changes", .{name}), try c.print("to change a copy of it, declare a `var` that starts from it, as in `var n = {s}`, and change that", .{name}));
            return null;
        }
        if (c.findFn(name) != null or c.namesType(name)) {
            _ = try c.expr(target, null);
        } else {
            try c.unknownName(root.start, name, "var");
        }
        return null;
    };
    const l = c.locals.items[i];
    // The local itself is given a new value, not a part of it.
    const whole = path.items.len == 0 and run == null;
    // A name that views a place another owns, which `x.* = v` writes whole: a `mut`
    // parameter, the data of a `lock` (a place the mutex keeps), a loop's item, a binding.
    const view = l.mut_param or writable(l);
    // A slice views the same items for as long as it is in scope: its items change,
    // not what it views.
    if (whole and !l.once and c.table.list.isSlice(l.type)) {
        try c.argAlone(a.value);
        const message = try c.print("`{s}` is a slice, which views the same items for as long as it is in scope, so it can't be given another view", .{name});
        // `row.* = other`: the items copied over, which the fix writes.
        if (through != null and a.op == null and !l.own_param) {
            var edit = try assignEdit(c, a, try c.print("{s}[..]", .{name}));
            edit.note = ", which copies the items over its own";
            try c.reportEdit(target.start, "slice-assign", message, edit);
            return null;
        }
        // The items of an `own []T` don't change in place: a list of them does.
        const fix = if (l.own_param) fix: {
            const item = try c.tn(c.table.list.sliceItem(l.type).?);
            const other = if (stripParens(a.value).kind == .array_lit) c.source(a.value) else "…";
            break :fix try c.print("move them into a list and give that other items: `var ys = List<{s}>.from({s})`, then `ys = List<{s}>.from({s})`", .{ item, name, item, other });
        } else if (a.op == null)
            try c.print("to copy the items of `{s}` over its own, write `{s}[..] = {s}`; to view other items, slice where they are used, as `{s}[a..<b]`, or bind a `let` to them", .{ c.source(a.value), name, c.source(a.value), name })
        else
            try c.print("change its items, as in `{s}[i] {s} …`; for another run of items, slice where it is used, as `{s}[a..<b]`, or bind a `let` to it", .{ name, symbol, name });
        try c.report(target.start, "slice-assign", message, fix);
        return null;
    }
    // `x.*` on a raw pointer, or on the function's own name, which `=` assigns bare: the
    // name is then checked as written bare, for no error its fix doesn't leave.
    if (through != null and !view and l.type != .err and c.table.list.pointee(l.type) != null) {
        try c.argAlone(a.value);
        return pointerWrite(c, a, written, l.type, star != null);
    }
    const strings = @import("habits/strings.zig");
    // Appending also writes through the view. Don't first propose an assignment
    // that would still be rejected as a string join: its fix writes the line.
    const joins = l.type == .string and (a.op == .add or strings.selfJoin(c, a) != null);
    const adds_bytes = a.op == .add and (if (c.table.list.listOf(l.type)) |list| list.item == .u8 else false);
    if (through != null and !view and l.type != .err and (l.mutable or l.once) and !joins and !adds_bytes) {
        const what = if (l.own_param)
            "a parameter taken with `own`, the function's own"
        else if (l.once)
            "a `let` declared without a value, given its value here"
        else
            "a `var`, the function's own";
        try c.reportEdit(a.target.start, "dereference", try c.print("{s}, and `{s}` is {s}: `=` assigns it by its name", .{ wholeLead(star != null), name, what }), try assignEdit(c, a, name));
    }
    // A bare name left of `=` is the function's own: the whole value through a view is
    // written `x.* = v`. It is then checked as that write. The data of a `lock` that
    // only reads has `lock-read`, whose fix leaves this one.
    const reads_lock = if (l.tasks.locked) |k| k.mut == null else false;
    if (whole and view and !joins and !adds_bytes and !reads_lock and (star != null or through == null)) {
        const what = if (l.tasks.locked) |k|
            try c.print("the data of the `lock mut` on line {d}, a place the mutex keeps", .{c.lineOf(k.at)})
        else if (l.binding) |b| if (b.stands)
            try c.print("the place `{s}` hands out", .{try c.named(c.table.sigAt(b.call.?).*)})
        else
            try c.print("a writable view of `{s}`, named on line {d}", .{ b.subject, l.line }) else if (l.loop.item) |list|
            try c.print("an item of `{s}`, which the loop changes in place", .{list})
        else
            "a parameter taken `mut`, the caller's value";
        const edit = try assignEdit(c, a, try c.print("{s}.*", .{name}));
        if (star != null)
            try c.reportEdit(a.target.start, "dereference", try c.print("`{s}` is {s}, and there is no dereference: the whole value through a view is written with `.*`", .{ name, what }), edit)
        else
            try c.reportEdit(target.start, "write-through", try c.print("`{s}` is {s}, and a bare name left of `{s}` is the function's own: the whole value through a view is written with `.*`", .{ name, what, symbol }), edit);
    }
    // The items of an `own []T` may lie where the caller holds them, as a string's
    // bytes do: a body reads them and passes them on.
    if (l.own_param and (run != null or (path.items.len > 0 and path.items[0].kind == .index))) if (c.table.list.sliceItem(l.type)) |item| {
        try c.argAlone(a.value);
        try c.report(target.start, "own-items", try c.print("`{s}` holds the items `{s}` takes with `own`, which a body reads and passes on, so they can't change", .{ name, try c.named(c.sig.?) }), try c.print("move them into a list and change that: `var ys = List<{s}>.from({s})`, then `ys{s} {s} …`", .{ try c.tn(item), name, c.source(written)[name.len..], symbol }));
        return null;
    };
    // A read-only name of the place a call hands out: the change is meant for the place.
    if (!view) if (try c.readOnlyPlace(target.start, i, "assign-let", if (path.items.len == 0) "change" else "change, nor can its fields", a.value, if (whole and through == null) symbol else null)) return null;
    // The local counts as written once the value is worked out: the value is read
    // first, so a binding of a `match` on it may still move out of the old value, as
    // `x = Expr.Neg{ arg: a }` does in an arm that bound `a`.
    defer c.locals.items[i].writes += 1;
    if (l.assigned_call == null) c.locals.items[i].assigned_call = valueCall(c, a.value);
    if (l.copied_from) |from| if (l.writes == 0) {
        c.locals.items[i].first_change = try c.inPlace(from, name, target, a.value);
    };
    const names = try c.arena.alloc([]const u8, path.items.len);
    for (path.items, names) |f, *n| n.* = if (f.kind == .index) item_step else f.kind.field.name.text;
    // What the assignment writes: the place, or the items of a run of it.
    const part = if (run == null) names else try std.mem.concat(c.arena, []const u8, &.{ names, &.{item_step} });
    // A field of a moved value, or of a moved field, can't be assigned. The whole value
    // can, after the new value is worked out, and so can a moved field.
    if (!whole) {
        try c.usePart(i, root.start, part, true);
        // A field of a `let` that has no value yet has had its error.
        if (l.once and !l.once_failed and c.locals.items[i].once_failed) return null;
    } else if (writable(l)) {
        // A writable `let` is written where it lies, which must still be there.
        try c.usePart(i, root.start, names, true);
    }
    const mark = c.views.borrowed_log.items.len;
    // A `?mut V`'s name holds no place where it is null: its whole is the `V`, once a test
    // shows it is there.
    const maybe = if (l.binding) |b| b.maybe else false;
    const before = try placeOf(c, i, path.items, names, a.op != null or run != null or maybe, a) orelse return null;
    const place_type = before.type;
    const add_byte_list = a.op == .add and !c.table.list.isSlice(place_type) and (if (c.table.list.listOf(place_type)) |list| list.item == .u8 else false);
    if (maybe and whole and place_type.isOptional()) {
        try c.argAlone(a.value);
        try c.report(target.start, "maybe-place", try c.print("`{s}` is {f}, a place that may be absent, so its whole is written only where a test shows it isn't null", .{ name, diag.an(try c.resultText(c.table.sigAt(l.binding.?.call.?).*)) }), try c.print("test it first: `if {s} != null {{ {s}.* {s} … }}`", .{ name, name, symbol }));
        return null;
    }
    // A run's bounds, worked out after the place, as a slice's.
    const bounds: [2]?*C.Expr = if (run) |r| try runBounds(c, r, place_type, mark) orelse {
        try c.argAlone(a.value);
        return null;
    } else .{ null, null };
    const placed = c.views.borrowed_log.items.len;
    // Each field of a C struct as the place it is: two fields of one union meet.
    const target_path: Path = .{ .local = i, .fields = try @import("flow.zig").cPlaces(c, c.locals.items[i].type, part), .text = c.source(target) };
    const place = c.source(target);
    const value = if (run != null)
        try runSource(c, a.value, place_type)
    else if (if (c.places.standing) |st| st.value != null else false)
        try c.coerce(c.places.standing.?.value.?, place_type)
    else if (a.op == null)
        try c.moveResult(a.value, place_type, .{ .into = try c.print("into `{s}`", .{place}), .local = if (path.items.len == 0) place else null, .span = .{ a.target.start, a.value.end }, .to = if (l.once and path.items.len == 0) .let else .owner, .names = l.once and path.items.len == 0, .once = l.once and path.items.len == 0 })
    else
        try c.expr(a.value, if (add_byte_list and stripParens(a.value).kind == .int) .u8 else try c.compoundOperandType(a.op.?, place_type, a.value));
    // The place is written after the value is worked out, so a value that moves the
    // local the place is in, as `t.left.up = t` does, leaves no place to write. So does
    // one that moves what a binding's place lies in, as `s.* = take(own m)` after
    // `let s = mut m->at(5)`.
    if (!whole or writable(l)) try c.usePart(i, root.start, part, true);
    // The value or an index may end a narrowing the place goes through, as
    // `p.x = cleared(mut p)` does, and the place is written after both.
    const ended = try endedOnWay(c, i, names, before.steps);
    if (ended.len > 0) {
        const span = .{ target.start, a.value.end };
        const at = endedWithin(c, ended[0], span).ended.?.at;
        const k = placeOperand(written, at) orelse if (at >= a.value.start and at < a.value.end) Operand{ .expr = a.value, .word = "the value" } else null;
        try narrowingEndedIn(c, ended, written, "written", k, span, .{ "", "" });
        return null;
    }
    // The value is worked out first, so it may read the place as narrowed. A compound
    // assignment, as `x += 1`, can't store null, so it keeps the narrowing.
    // A writer the assignment leaves unfinished is ended before this line, narrowed as
    // it is there.
    if (whole and l.mutable and !l.param and !writable(l) and !c.flow.dead) try c.unfinishedAt(i, target.start, .assign);
    if (a.op == null and run == null) c.endNarrowing(target_path, .{ .at = target.start });
    if (whole and l.mutable and !l.param and !writable(l) and !c.flow.dead) {
        c.locals.items[i].flow = .{ .given = if (l.unfinished.writer) target.start else null, .gone = l.unfinished.wraps > 0 and holdsNothing(value) };
    }
    // A moved field given a new value is there again, and so is all it holds.
    if (path.items.len > 0 and a.op == null and run == null and l.mutable and !l.param and !writable(l) and !c.flow.dead) {
        const flow = &c.locals.items[i].flow;
        var parts: std.ArrayList(PartMove) = .empty;
        for (flow.parts) |p| if (!startsWith(p.names, names)) try parts.append(c.arena, p);
        var fresh: std.ArrayList(Fresh) = .empty;
        for (flow.fresh) |x| if (!startsWith(x.names, names)) try fresh.append(c.arena, x);
        try fresh.append(c.arena, .{ .names = names, .depth = @intCast(c.loop.flows.items.len) });
        flow.parts = parts.items;
        flow.fresh = fresh.items;
    }
    if (l.loop.counter != null) {
        try c.report(target.start, "assign-counter", try c.print("`{s}` is the counter of a range loop, which gives it a new value each pass, so the body can't change it", .{name}), try c.print("for your own step, declare a `var` before a `for cond`; or change a copy: `var {s}_copy = {s}`", .{ name, name }));
        return null;
    }
    if (l.loop.item) |list| if (l.loop.each == null or !l.loop.each.?.mut) {
        switch (l.loop.role) {
            .item => {},
            .yielded => {
                try c.report(target.start, "assign-item", try c.print("`{s}` is an item `{s}` gives, which the loop holds for its pass, so it can't change", .{ name, list }), try c.print("copy it into a `var` and change that: `var {s}_copy = {s}`", .{ name, try c.copyOf(name, l.type) orelse name }));
                return null;
            },
            .index => {
                try c.report(target.start, "assign-item", try c.print("`{s}` is the index of an item of `{s}`, which the loop gives each pass, so it can't change", .{ name, list }), try c.print("copy it into a `var` and change that: `var {s}_copy = {s}`", .{ name, try c.copyOf(name, l.type) orelse name }));
                return null;
            },
        }
        const fix = if (l.loop.literal_item) try @import("loops.zig").literalItemChangeFix(c, l, a.target.wholeWrite() != null) else try c.print("write `for {s} in mut {s} {{`, which makes each {s} a place the body can change", .{ try c.loopNamesOf(l), list, if (isRun(l)) "run" else "item" });
        try c.report(target.start, "assign-item", try c.print("`{s}` is {s} of `{s}`, which `for {s} in {s}` reads in place, so {s} can't change", .{ name, if (isRun(l)) "a run" else "an item", list, try c.loopNamesOf(l), list, if (path.items.len == 0) "it" else "what it holds" }), fix);
        return null;
    };
    if (l.anon.capture) {
        try c.captureChange(target.start, name, "change");
        return null;
    }
    if (l.tasks.locked) |k| if (k.mut == null) {
        try c.lockRead(target.start, l, if (path.items.len == 0) "change" else "change, nor can its fields");
        return null;
    };
    if (l.param and !l.mutable) {
        const message = if (path.items.len == 0)
            try c.print("`{s}` is a parameter taken read-only, so it can't change", .{name})
        else
            try c.print("`{s}` is a parameter taken read-only, so it can't change, nor can its fields", .{name});
        const sig = c.sig orelse {
            try c.report(target.start, "assign-parameter", message, "leave the test parameter unchanged and bind a separate local for the new value");
            return null;
        };
        const copy = try c.copyOf(name, l.type);
        const t = try c.tn(l.type);
        // For the caller to see the change, the parameter is taken as `mut`.
        const take = if (i == 0 and sig.on_value)
            try c.mutValue(sig.short, name, l.type)
        else if (l.type == .err)
            "take it as `mut`"
        else
            try c.print("take it as `mut`, `{s}: mut {s}`", .{ name, t });
        const fix = if (copy) |x| try c.print("copy it into a `var` and change that, as in `var {s} = {s}`; or, for the caller to see the change, {s}", .{ try c.typed(try c.print("{s}_copy", .{name}), l.type, try c.copyType(l.type)), x, take }) else take;
        try c.report(target.start, "assign-parameter", message, fix);
        return null;
    }
    if (l.once and whole) {
        if (!try assignOnce(c, i, a)) return null;
        if (l.unfinished.wraps > 0 and holdsNothing(value) and !c.flow.dead) c.locals.items[i].flow.gone = true;
    } else if (!l.mutable) {
        const message = if (path.items.len == 0)
            try c.print("`{s}` is declared with `let`, so it can't change", .{name})
        else
            try c.print("`{s}` is declared with `let`, so it can't change, nor can its fields: `let` is deeply immutable", .{name});
        // A `var` can't hold a slice: it owns the list instead.
        const var_fix = if (try c.ownedVar(l)) |v| v else try c.print("declare it with `var` on line {d}: `var {s} = …`", .{ l.line, try c.typed(name, l.type, try c.ownerType(l.type) orelse try c.tn(l.type)) });
        // The value of `for let`, which a `var` can't bind.
        if (l.pulled()) {
            const what = if (path.items.len == 0) "" else ", nor can its fields";
            try c.report(target.start, "assign-let", try c.print("`{s}` is the value of `for let`, a `let` new each pass, so it can't change{s}", .{ name, what }), try c.print("change a copy, declared in the body: `var {s}_copy = {s}`", .{ name, name }));
            return null;
        }
        // A copy of a place: the change was most likely meant for the place.
        if (l.copied_from) |from| {
            const what = if (path.items.len == 0) "" else ", nor can its fields";
            try c.report(target.start, "assign-let", try c.print("`{s}` is declared with `let`, so it can't change{s}; and it holds a copy of `{s}`, plain data copied where it is bound, so a change to it would leave `{s}` as it was", .{ name, what, from, from }), try c.print("change `{s}` where it lies: `{s}`; or, to change a copy of it, {s}", .{ from, try c.inPlace(from, name, target, a.value), var_fix }));
            return null;
        }
        try c.report(target.start, "assign-let", message, var_fix);
        return null;
    }
    // A `let` declared without a value held nothing on this path, so nothing viewed it.
    if (!l.once) try c.changedPlace(target_path, target.start, "assigned");
    if (place_type == .err or value.type == .err) return null;
    if (run) |r| return runCopy(c, a, r, i, before.steps, place_type, bounds, value, mark, placed);
    if (a.op != null and place_type.isUnion()) {
        try c.resultUse(target, place_type);
        return null;
    }
    if (a.op != null and a.op.?.isIntegerOnly() and place_type.isFloat()) {
        try c.floatBits(a.op_start, .{ .bin = a.op.? }, place, place_type);
        return null;
    }
    if (a.op) |op| if (try @import("habits/containers.zig").setOperator(c, op, a.op_start, target, a.value, place_type, value.type, true)) return null;
    // `flag &= other`: the fix writes the operator for `bool`s out.
    if (place_type == .bool) if (a.op) |op| {
        const instead: ?[]const u8 = switch (op) {
            .bit_and => "&&",
            .bit_or => "||",
            .bit_xor => "!=",
            else => null,
        };
        if (instead) |o| {
            try c.reportEdit(a.op_start, "operand-type", try c.print("`{s}` works on integers, and `{s}` is a `bool`", .{ symbol, place }), .{ .start = a.target.start, .end = a.value.end, .text = try c.print("{s} = {s} {s} {s}", .{ place, place, o, c.source(a.value) }) });
            return null;
        }
    };
    if (a.op) |op| {
        if (try c.timeScaleError(symbol, op, a.op_start, target, a.value, place_type, value.type)) return null;
        // A difference of points or the ratio of spans does not fit back into the place.
        if (op == .sub and c.isPoint(place_type) and c.isPoint(value.type)) {
            try c.timeError(symbol, op, a.op_start, target, a.value, .point, .point, place_type, value.type);
            return null;
        }
        if (op == .div and c.isStdType(place_type, "std::Duration") and c.isStdType(value.type, "std::Duration")) {
            try c.report(a.op_start, "operand-type", try c.print("`/=` would store a count, an `i64`, in `{s}`, a span: a span divided by a span is how many times one holds the other", .{place}), try c.print("bind the count: `let n = {s} / {s}`", .{ place, c.source(a.value) }));
            return null;
        }
    }
    if (a.op != null and c.table.operators.count() != 0) {
        if (try declared_ops.assignment(c, a, place_type, value.type)) |result| return switch (result) {
            .invalid => null,
            .call => |call| .{ .assign = .{ .local = i, .path = before.steps, .type = place_type, .op = a.op, .value = value, .loc = c.loc(a.op_start), .func = call.func, .type_args = call.args } },
        };
    }
    if (a.op) |op| {
        const ps = c.timeSide(place_type);
        if (ps == .span or ps == .point) {
            try c.timeError(symbol, op, a.op_start, target, a.value, ps, c.timeSide(value.type), place_type, value.type);
            return null;
        }
    }
    // `lanes += x` on vectors: both one type, and an operator the type has.
    if (a.op != null and place_type.isLanes()) {
        if (value.type != place_type) {
            const message = try c.print("`{s}` works lane by lane on two `{s}`s, and `{s}` is {f}", .{ symbol, try c.tn(place_type), c.source(a.value), diag.an(try c.tn(value.type)) });
            if (place_type.isVector() and value.type == place_type.lane()) {
                try c.reportEdit(a.value.start, "type-mismatch", message, .{ .start = a.value.start, .end = a.value.end, .text = try c.print("{s}.filled({s})", .{ try c.tn(place_type), c.source(a.value) }), .lead = "a number in every lane is a vector: write " });
            } else try c.report(a.value.start, "type-mismatch", message, try c.print("give the value the type `{s}`", .{try c.tn(place_type)}));
            return null;
        }
        if (!try c.lanesOpOk(a.op.?, a.op_start, place_type, a.target.start, a.value.end, place, c.source(a.value), true)) return null;
        return .{ .assign = .{ .local = i, .path = before.steps, .type = place_type, .op = a.op, .value = value, .loc = c.loc(a.op_start) } };
    }
    // `x += y` on a type parameter: what its numeric constraints grant `+`.
    if (a.op) |op| if (c.isParam(place_type)) if (numeric.Grant.ofOp(op)) |g| {
        if (!try numeric.grantOk(c, g, try c.print("`{s}`", .{symbol}), a.op_start, place, place_type)) return null;
    };
    if (place_type == .string and a.op == .add) {
        const message = "`+=` doesn't join strings: extend the existing `String` with `append`";
        const dest = through orelse target;
        const fix = if (try strings.appendText(c, dest, a.value, value.type)) |text|
            try strings.appendRepair(c, .{ .start = a.target.start, .end = a.value.end, .text = text })
        else
            null;
        if (fix) |f| {
            try c.reportFix(a.op_start, "operand-type", message, f);
        } else {
            try c.report(a.op_start, "operand-type", message, strings.append_advice);
        }
        return null;
    }
    if (add_byte_list) {
        const message = "`+=` doesn't add bytes to a `List<u8>`";
        const method = if (value.type == .u8) "push" else "append";
        const text = try c.print("{s}->{s}({s})", .{ c.source(through orelse target), method, c.source(a.value) });
        if (try strings.appendRepair(c, .{ .start = a.target.start, .end = a.value.end, .text = text })) |fix| {
            try c.reportFix(a.op_start, "operand-type", message, fix);
        } else {
            try c.report(a.op_start, "operand-type", message, "use `push` for one byte or `append` for a run of bytes");
        }
        return null;
    }
    if (a.op != null and !place_type.isNumber() and !(c.isParam(place_type) and numeric.Grant.ofOp(a.op.?) != null)) {
        if (try c.notNarrowed(target, place_type)) return null;
        // A compound assignment keeps a narrowing, so the optional is narrowed first.
        const fix = if (place_type.isOptional())
            try c.print("test it for null first, as in `if {s} == null {{ {s} }}`, then write `{s} {s} {s}`, which keeps it narrowed", .{ place, try c.guardLeave(place, .null_value), place, symbol, c.source(a.value) })
        else if (place_type == .bool) "`bool`s take `&&`, `||` and `!`, as in `flag = flag && other`" else if (a.op == .add and c.table.list.listOf(place_type) != null and !c.table.list.isSlice(place_type))
            try c.print("items are added at the end with `append`: `{s}->append({s})`", .{ place, c.source(a.value) })
        else
            try c.print("arithmetic works on numbers only; assign a new `{s}` with `=`", .{try c.tn(place_type)});
        try c.report(a.op_start, "operand-type", try c.print("`{s}` needs {s}, but `{s}` is {f}", .{ symbol, if (a.op.?.isIntegerOnly()) "an integer" else "a number", place, diag.an(try c.tn(place_type)) }), fix);
        return null;
    }
    if (a.op) |op| {
        if (try c.wideShift(op, a.op_start, target, a.value, place_type, value, true)) return null;
    }
    if (value.type != place_type) {
        if (value.type.isOptional() and value.type.item() == place_type and try c.notNarrowed(a.value, value.type)) return null;
        if (try c.voidBack(a.value, value.type, place_type)) return null;
        // What a list the place holds, or an optional of one, holds: a slice or an array
        // of those items has an owner of the place's type.
        const list_item: ?Type = if (c.table.list.isSlice(place_type.base())) null else if (c.table.list.listOf(place_type.base())) |o| o.item else null;
        const array_item: ?Type = if (c.table.list.arrayOf(value.type)) |o| o.item else null;
        const message = try c.print("`{s}` is {f}, but the value is {f}", .{ place, (try written_types.placeType(c, i, before.steps, place_type)).withArticle(), (try written_types.valueType(c, value)).withArticle() });
        // Go's `xs = xs[..<n]`: the list keeps the run in place.
        if (list_item != null and !place_type.isOptional() and c.table.list.sliceItem(value.type) == list_item.?) if (try c.resliceFix(target, a.value)) |f| {
            try c.reportFix(a.value.start, "type-mismatch", message, f);
            return null;
        };
        // A local a float literal made an `f64`, where an `f32` is: its type goes on its `let`.
        if (try c.defaultedFix(a.value, place_type) orelse try c.defaultedFix(target, value.type)) |f| {
            try c.reportFix(a.value.start, "type-mismatch", message, f);
            return null;
        }
        // A `let` declared without a value binds a view; any other place owns its value.
        if (try bytesAsString(c, a.value, value.type, place_type, !(l.once and whole))) |f| {
            try c.reportFix(a.value.start, "type-mismatch", message, f);
            return null;
        }
        const fix = if (value.type.isOptional() and value.type.item() == place_type)
            try c.print("{s}; or give a default: `{s} {s} {s} ?? …`", .{ try c.guardFix(a.value, .{ try c.print("write `{s} {s} ", .{ place, symbol }), "`" }), place, symbol, try c.defaultSide(a.value) })
        else if (converts(value.type, place_type))
            try c.print("{s}, as in `{s} {s} {s}`", .{ convertVerb(a.value, "the value"), place, symbol, try c.converted(place_type, a.value) })
        else if (place_type == .bool and value.type.isNumber())
            try c.print("compare it, as in `{s} = {s} != 0`", .{ place, try c.text(a.value) })
        else if (value.type.isUnion() and value.type.unionValue() == place_type)
            try c.resultGuard(a.value, value.type)
        else if (list_item != null and c.table.list.sliceItem(value.type) == list_item.? and try c.copyOf(try c.text(a.value), value.type) != null)
            // A slice into a list: the list its `.clone()` gives.
            try c.print("assign an owner: `{s} {s} {s}`", .{ place, symbol, (try c.copyOf(try c.text(a.value), value.type)).? })
        else if (list_item != null and array_item == list_item.?)
            try c.print("assign an owner: `{s} {s} List<{s}>.from({s})`", .{ place, symbol, try c.tn(list_item.?), try c.text(a.value) })
        else
            try c.print("assign {f}; there is no conversion from `{s}`", .{ diag.an(try c.tn(place_type)), try c.tn(value.type) });
        try c.report(a.value.start, "type-mismatch", message, fix);
        return null;
    }
    if (a.op) |op| if (try zeroDivisor(c, op, a.value, value, symbol)) return null;
    // A value that isn't null narrows the place from here on, and so does a value or an
    // error given to a `T!E`. An item of a list is never narrowed.
    const narrowable = target_path.narrowable().local != null;
    if (a.op == null and narrowable and narrowsPlace(value)) try c.flow.notes.append(c.arena, .{ .path = target_path, .test_ = target, .kind = .narrowed, .by = .assigned });
    if (a.op == null and narrowable) try narrowResult(c, target_path, target, value, .assigned);
    if (a.op == null and path.items.len == 0) {
        try selfGrown(c, i, a);
        try c.bindNarrowed(i, a.value, true);
    }
    // A `let` declared without a value holds a view as it is; any other place has had
    // its error.
    if (a.op == null and l.once and path.items.len == 0) {
        if (c.boundView(a.value, value.type)) |ws| {
            try c.bindView(i, a.value, value, ws, true);
        } else if (value.kind != .null and c.viewType(value.type) and !c.copiedView(value.type)) {
            if (c.locals.items[i].views.owned_at == null) c.locals.items[i].views.owned_at = c.lineOf(a.value.start);
            try c.viewsOwnedToo(i);
        }
    }
    return .{ .assign = .{ .local = i, .path = before.steps, .type = place_type, .op = a.op, .value = value, .loc = c.loc(a.op_start) } };
}

/// The edit that writes `target` in place of `a`'s target: the whole assignment where
/// it is on one line, so the fix reads as the line it makes.
fn assignEdit(c: *Checker, a: ast.Assign, target: []const u8) !Checker.Edit {
    const rest = c.src.text[a.target.end..a.value.end];
    if (std.mem.indexOfScalar(u8, rest, '\n') != null) return .{ .start = a.target.start, .end = a.target.end, .text = target };
    return .{ .start = a.target.start, .end = a.value.end, .text = try c.print("{s}{s}", .{ target, rest }) };
}

/// The operand of `target`, C's `*x`; null for another target.
pub fn cStar(target: *const ast.Expr) ?*const ast.Expr {
    const t = stripParens(target);
    if (t.kind != .unary or t.kind.unary.op != .deref) return null;
    return stripParens(t.kind.unary.operand);
}

/// How an error of a whole write starts: of `x.* = v`, what `.*` does; of C's `*x = v`
/// (`star`), that there is no dereference.
fn wholeLead(star: bool) []const u8 {
    return if (star) "there is no dereference" else "`.*` writes the whole value through a writable view";
}

/// Reports `a`, whose target is `x.*` with `x` no name, as `p.next.*` or `xs[0].*`, or C's
/// `*x` (`star`): `.*` writes through a writable name alone, so a field or an item is
/// assigned without it, what a raw pointer points to with `ptr::write`, and a call's
/// result not at all.
fn wholeWriteOf(c: *Checker, a: ast.Assign, x: *const ast.Expr, star: bool) !?C.Stmt {
    const v = try c.placeExpr(x);
    try c.argAlone(a.value);
    if (v.type == .err) return null;
    if (c.table.list.pointee(v.type) != null) return pointerWrite(c, a, x, v.type, star);
    const symbol = if (a.op) |op| try c.print("{s}=", .{op.symbol()}) else "=";
    var root = stripParens(x);
    while (root.kind == .field or root.kind == .index) root = stripParens(if (root.kind == .field) root.kind.field.object else root.kind.index.object);
    // A field or an item of a place a call hands out is assigned as it is.
    if (root.kind != .name and !isCall(root)) {
        try c.report(a.target.start, "assign-target", try c.print("{s}, and `{s}` is no place a name reaches: only a variable, or a field or an item of one, can be on the left of `{s}`", .{ wholeLead(star), c.source(x), symbol }), "assign to a `var` by its name, as in `total = 2`, or to a field or an item of one, as in `p.x = 2` or `xs[0] = 2`");
        return null;
    }
    const lead = if (star) wholeLead(star) else "`.*` stands after the name of a writable view alone";
    try c.reportEdit(a.target.start, "dereference", try c.print("{s}, and `{s}` is a field or an item, which `{s}` assigns as it is", .{ lead, c.source(x), symbol }), try assignEdit(c, a, c.source(x)));
    return null;
}

/// Reports `a`, `p.* = v` or `p.* += v` (C's `*p`: `star`) with `p`, the expression
/// `x` of type `t`, a raw pointer: the fix writes through it with `ptr::write`. `+=`
/// reads it too, so a pointer worked out by a call, `ps[i()]`, is bound first, for the
/// call to run once.
pub fn pointerWrite(c: *Checker, a: ast.Assign, x: *const ast.Expr, t: Type, star: bool) !?C.Stmt {
    const p = c.source(stripParens(x));
    const v = c.source(a.value);
    const message = try c.print("{s}, and `{s}` is a raw pointer, which is written through with `ptr::write`, marking its line", .{ wholeLead(star), p });
    const op = a.op orelse {
        try c.reportEdit(a.target.start, "dereference", message, .{ .start = a.target.start, .end = a.value.end, .text = try c.print("ptr::write({s}, {s})", .{ p, v }), .import = "std::ptr" });
        return null;
    };
    const once = isPlace(x);
    const q = if (once) p else try c.freshNamed("p");
    const write = try c.print("ptr::write({s}, ptr::read({s}) {s} {s})", .{ q, q, op.symbol(), if (stripParens(a.value).kind == .binary) try c.print("({s})", .{v}) else v });
    if (once) {
        try c.reportEdit(a.target.start, "dereference", message, .{ .start = a.target.start, .end = a.value.end, .text = write, .import = "std::ptr" });
        return null;
    }
    const bind = try c.print("let {s} = {s}", .{ try typed_locals.typedName(c, q, t, p, a.target.start), p });
    const file = c.src.text;
    const line = if (std.mem.lastIndexOfScalar(u8, file[0..a.target.start], '\n')) |n| n + 1 else 0;
    const indent = file[line..a.target.start];
    // Alone on its line, the statement becomes two; else the fix is said.
    if (std.mem.trim(u8, indent, " \t").len == 0) {
        try c.reportEdit(a.target.start, "dereference", message, .{ .start = a.target.start, .end = a.value.end, .text = try c.print("{s}\n{s}{s}", .{ bind, indent, write }), .import = "std::ptr" });
    } else {
        try c.report(a.target.start, "dereference", message, try c.print("bind the pointer first, so `{s}` runs once: `{s}`, then `{s}`", .{ p, bind, write }));
    }
    return null;
}

/// Whether the local `i` was declared before the innermost loop being checked: a value
/// it builds up in that loop lives through every pass.
fn outsideLoop(c: *Checker, i: u32) bool {
    const flows = c.loop.flows.items;
    return flows.len > 0 and i < flows[flows.len - 1].locals;
}

/// Warns where a String grows by copying itself on every loop pass.
fn selfGrown(c: *Checker, i: u32, a: ast.Assign) !void {
    const value = stripParens(a.value);
    const l = c.locals.items[i];
    if (c.diags.trial or l.type != .string or !outsideLoop(c, i) or c.flow.dead) return;
    const pieces = switch (value.kind) {
        // `"${out}"` alone copies it but doesn't grow it.
        .interp => |p| if (p.len > 1) p else return,
        else => return,
    };
    const first = switch (pieces[0]) {
        .value => |v| v,
        .bytes => return,
    };
    if (first.spec_start != 0 or first.expr.kind != .name or !std.mem.eql(u8, first.expr.kind.name, l.name)) return;
    // Remove just the first hole, leaving the literal's fence and the rest as written.
    const text = c.src.text;
    const open = std.mem.lastIndexOf(u8, text[value.start..first.expr.start], "${") orelse return;
    const close = std.mem.indexOfScalarPos(u8, text[0..value.end], first.expr.end, '}') orelse return;
    const rest = try c.print("{s}{s}", .{ text[value.start .. value.start + open], text[close + 1 .. value.end] });
    // A string alone after it is appended as it is: `out->append(line)`.
    const alone: ?[]const u8 = if (pieces.len == 2 and pieces[1] == .value and pieces[1].value.spec_start == 0 and pieces[1].value.expr.kind == .name) alone: {
        const x = pieces[1].value.expr.kind.name;
        const k = c.findLocal(x) orelse break :alone null;
        break :alone if (c.locals.items[k].type == .string) x else null;
    } else null;
    const call = try c.print("{s}->append({s})", .{ l.name, alone orelse rest });
    const message = try c.print("`{s}` grows by interpolating itself in a loop: each pass copies all of it, so the loop takes time in the square of its length", .{l.name});
    const edit = Checker.Edit{ .start = a.target.start, .end = a.value.end, .text = call };
    const strings = @import("habits/strings.zig");
    if (try strings.appendRepair(c, edit)) |fix| {
        try c.warnFix(value.start, "self-interpolation", message, fix);
    } else {
        try c.warn(value.start, "self-interpolation", message, strings.append_advice);
    }
}

/// The range of the run `r`, `xs[a..<b]`, as a loop over its indexes counts it: `a..<b`,
/// with `0` and `xs.len()` for a bound left out.
fn runRange(c: *Checker, r: *const ast.Expr) ![]const u8 {
    const x = r.kind.slice;
    const end = if (x.end) |b| try c.boundText(b) else try c.print("{s}.len()", .{c.source(x.object)});
    return c.print("{s}{s}{s}", .{ if (x.start) |b| try c.boundText(b) else "0", if (x.inclusive) "..=" else "..<", end });
}

/// The items of `t`, a list, an array or a slice.
fn runItem(c: *Checker, t: Type) Type {
    if (c.table.list.arrayOf(t)) |ar| return ar.item;
    return c.table.list.listOf(t).?.item;
}

/// Checks the bounds of the run `r`, of a place of type `t`, whose items `=` copies over:
/// a list's, an array's or a slice's, which can change, as a `String`'s bytes can't. `mark`
/// is the length of `borrowed_log` before the place was checked. Null after an error.
fn runBounds(c: *Checker, r: *const ast.Expr, t: Type, mark: usize) !?[2]?*C.Expr {
    const x = r.kind.slice;
    if (t == .string) {
        for ([_]?*ast.Expr{ x.start, x.end }) |b| if (b) |v| try c.argAlone(v);
        try c.report(x.open, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be assigned", .{c.source(r)}), @import("members.zig").string_bytes_edit);
        return null;
    }
    const sliced = if (c.table.list.arrayOf(t)) |ar| try c.table.list.slice(ar.item) else t;
    return c.sliceBounds(r, sliced, mark, true);
}

/// Checks `e`, the value a run of a place of type `t` is given: any slice of its items, a
/// list's or an array's borrowed whole, read where it lies and never moved.
fn runSource(c: *Checker, e: *const ast.Expr, t: Type) !*C.Expr {
    const want = try c.table.list.slice(runItem(c, t));
    return c.wholeSlice(e, try c.expr(e, want), want);
}

/// The length of the run `r`, of a place of type `t`, with bounds `bounds`, where it is a
/// constant: each bound a number, or left out, an array's end its length.
fn runLength(c: *Checker, r: *const ast.Expr, t: Type, bounds: [2]?*C.Expr) ?u64 {
    const start: i128 = if (bounds[0]) |b| (if (b.kind == .int) b.kind.int else return null) else 0;
    const end: i128 = if (bounds[1]) |b| (if (b.kind == .int) b.kind.int + @intFromBool(r.kind.slice.inclusive) else return null) else if (c.table.list.arrayOf(t)) |ar| ar.len else return null;
    return if (end >= start) @intCast(end - start) else null;
}

/// Whether the run `r` is written as one item, as `xs[i..<(i + 1)]` or `xs[i..=i]`.
fn oneItem(c: *Checker, r: *const ast.Expr) bool {
    const x = r.kind.slice;
    const start = x.start orelse return false;
    const end = stripParens(x.end orelse return false);
    if (x.inclusive) return std.mem.eql(u8, c.source(start), c.source(end));
    if (end.kind != .binary or end.kind.binary.op != .add) return false;
    const one = stripParens(end.kind.binary.rhs);
    return std.mem.eql(u8, c.source(start), c.source(end.kind.binary.lhs)) and one.kind == .int and one.kind.int.magnitude == 1 and !one.kind.int.negative;
}

/// Checks `a`, `xs[a..<b] = src`, whose target is `r`, a run of the place local `i` and
/// `steps` reach, of type `t`, with `bounds`; `value` is `src`, checked. Items that own, a
/// length of each side that differs, and one item written as a run are errors; and since
/// `src` is worked out first, nothing that finds the place, between `borrowed_log`'s `mark` and
/// `placed`, may change what it lies in.
fn runCopy(c: *Checker, a: ast.Assign, r: *const ast.Expr, i: u32, steps: []const C.Step, t: Type, bounds: [2]?*C.Expr, value: *C.Expr, mark: usize, placed: usize) !?C.Stmt {
    const x = r.kind.slice;
    const item = runItem(c, t);
    const want = try c.table.list.slice(item);
    const run = c.source(r);
    const object = c.source(x.object);
    const src = c.source(a.value);
    if (value.type != want) {
        try c.report(a.value.start, "type-mismatch", try c.print("`{s}` is a run of `{s}`s, and `{s}` is {f}", .{ run, try c.tn(item), src, diag.an(try c.tn(value.type)) }), try c.print("copy a list, an array or a slice of `{s}`s", .{try c.tn(item)}));
        return null;
    }
    // A copy bit for bit is right for plain data alone; a value that owns is cloned.
    if (!c.isPlain(item)) {
        const param = if (item.namedIndex()) |s| c.table.typeAt(s).param else false;
        const why = if (param) try c.print("`{s}`, a type parameter, which may own what it holds", .{try c.tn(item)}) else try c.print("`{s}`s, which own what they hold", .{try c.tn(item)});
        try c.report(r.start, "not-built", try c.print("`{s}` is a run of {s}, and a copy over a run of values that own is not built yet", .{ run, why }), try c.print("copy each in a loop, with `.clone()`: `for i, y in {s} {{ {s}[{s}{s}i] = y.clone() }}`", .{ src, object, if (x.start) |s| c.source(s) else "", if (x.start != null) " + " else "" }));
        return null;
    }
    const length = runLength(c, r, t, bounds);
    const lit = stripParens(a.value);
    if (lit.kind == .array_lit and lit.kind.array_lit.len == 1 and (length == 1 or oneItem(c, r))) {
        const at = if (x.start) |s| c.source(s) else "0";
        try c.reportEdit(r.start, "run-item", try c.print("`{s}` is a run of one item, which is assigned by its index", .{run}), .{ .start = a.target.start, .end = a.value.end, .text = try c.print("{s}[{s}] = {s}", .{ object, at, c.source(lit.kind.array_lit[0]) }) });
        return null;
    }
    const src_length: ?u64 = if (value.kind == .array_slice) c.table.list.arrayOf(value.kind.array_slice.type).?.len else null;
    if (length != null and src_length != null and length.? != src_length.?) {
        const n = src_length.?;
        const message = try c.print("`{s}` is a run of {d} item{s}, and `{s}` holds {d}: a copy needs a run of as many items as it copies", .{ run, length.?, if (length.? == 1) "" else "s", src, n });
        const start: i128 = if (bounds[0]) |b| b.kind.int else 0;
        // An array has no run of `src`'s length from `start`: fewer items are copied.
        if (c.table.list.arrayOf(t)) |ar| if (start + n > ar.len) {
            try c.report(r.start, "run-length", message, try c.print("`{s}` holds {d} items, so copy {d} of those `{s}` holds, or give `{s}` a longer type", .{ object, ar.len, length.?, src, object }));
            return null;
        };
        const fixed = if (bounds[0] != null) try c.print("{s}[{s}..<{d}]", .{ object, try c.boundText(x.start.?), start + n }) else try c.print("{s}[..<{d}]", .{ object, n });
        try c.reportEdit(r.start, "run-length", message, .{ .start = r.start, .end = r.end, .text = fixed, .lead = "copy over a run of its length: " });
        return null;
    }
    // `src` is read before the place is found, which mustn't change it.
    if (!c.flow.dead) {
        for (try c.heldPaths(.read(a.value, value.type))) |held| if (held.local != null) for (c.views.borrowed_log.items[mark..placed]) |ln| {
            if (!ln.path.holds(held) and !held.holds(ln.path)) continue;
            try c.report(ln.at, "same-value", try c.print("`{s}` is read for the copy before `{s}` is found, and `{s}` changes `{s}` there: the value of `=` is worked out first", .{ src, run, ln.callee, ln.written.text }), try c.print("make the change on a line before: bind what `{s}` gives with `let`, and use that", .{ln.callee}));
            return null;
        };
    }
    // The run as long as `src`: by its number where it has one.
    const len = if (src_length) |n| try c.print("{d}", .{n}) else try c.print("{s}.len()", .{src});
    const fix = if (x.start) |s| fix: {
        const at = try c.boundText(s);
        break :fix try c.print("{s}[{s}..<" ++ binaryRangeBound("{s} + {s}") ++ "]", .{ object, at, at, len });
    } else try c.print("{s}[..<{s}]", .{ object, len });
    return .{ .copy_run = .{ .local = i, .path = steps, .type = t, .start = bounds[0], .end = bounds[1], .inclusive = x.inclusive, .src = value, .fix = fix, .loc = c.loc(x.open), .at = c.loc(a.op_start) } };
}

/// Checks `a`, an assignment to local `i`, a `let` declared without a value, which is
/// assigned once on each path that reaches a read: not again, not in a loop it is
/// declared outside of, and not in the block that declares it with no branch between.
/// Returns whether it is such an assignment.
fn assignOnce(c: *Checker, i: u32, a: ast.Assign) !bool {
    const l = &c.locals.items[i];
    // Code that can't be reached gives it no value, and one that has had its error
    // gets no more.
    if (c.flow.dead or l.once_failed) return true;
    const x = l.name;
    const t = try c.tn(l.type);
    const target = a.target.start;
    // A `var` holds no view, so a slice that changes is held as its bounds, or as an
    // owner of its items.
    const as_var = if (c.table.list.sliceIn(l.type)) |of|
        try c.print("keep its bounds in `var`s, as `var start: usize = 0`, and slice once they are known; or hold an owner of the items, `var {s}: {s}List<{s}> = …`, given `.clone()` of each slice", .{ x, if (l.type.isOptional()) "?" else "", try c.tn(of) })
    else
        try c.print("declare it with `var` and a starting value: `var {s} = …`", .{try c.typed(x, l.type, t)});
    if (a.op) |op| {
        // `x += 1` reads it first.
        if (l.flow.unset) |u| {
            try c.reportUnset(i, target, u);
            return false;
        }
        l.once_failed = true;
        try c.report(a.op_start, "assigned-twice", try c.print("`{s}` is a `let`, so `{s}=` can't change the value it is assigned on line {d}", .{ x, op.symbol(), c.lineOf(l.flow.set.?) }), try c.print("work the new value out into another `let`, as in `let y = {s} {s} {s}`; or, if it must change, {s}", .{ x, op.symbol(), c.source(a.value), as_var }));
        return false;
    }
    if (c.loop.flows.items.len > 0) {
        const loop = c.loop.flows.items[c.loop.flows.items.len - 1];
        if (i < loop.locals) {
            l.once_failed = true;
            try c.report(target, "assigned-in-loop", try c.print("`{s}` is declared on line {d}, outside the loop on line {d}, so the loop's next pass would assign it again", .{ x, l.line, c.lineOf(loop.at) }), try c.print("declare it inside the loop, before the branch that assigns it{s}; or, if it must change from pass to pass, {s}", .{ if (l.type == .err) "" else try c.print(": `let {s}: {s}`", .{ x, t }), as_var }));
            return false;
        }
    }
    if (l.flow.set) |s| {
        l.once_failed = true;
        const message = if (l.flow.unset == null)
            try c.print("`{s}` is a `let`, assigned once, and it already has its value here: it is assigned on line {d}", .{ x, c.lineOf(s) })
        else
            try c.print("`{s}` is a `let`, assigned once, and it may already have its value here: it is assigned on line {d}, on a path that reaches this line", .{ x, c.lineOf(s) });
        try c.report(target, "assigned-twice", message, try c.print("remove one of the assignments; or, if it must change, {s}", .{as_var}));
        return false;
    }
    const u = l.flow.unset.?;
    if (u.why == .declared and c.list == l.list) {
        l.once_failed = true;
        try c.report(target, "assigned-at-declaration", try c.print("`{s}` is assigned in the block that declares it, with no `if` or `match` between, so its value doesn't depend on a branch", .{x}), try c.print("give it this value where it is declared, on line {d}, and remove this line: `let {s} = {s}`", .{ l.line, try c.typed(x, l.type, t), c.source(a.value) }));
        return false;
    }
    l.flow.set = target;
    l.flow.unset = null;
    l.flow.gone = false;
    l.flow.gone_if = null;
    // It held nothing on this path until now, so a change on this path, as moving into it
    // what its view on another path lies in, met no view of it.
    l.flow.changed = &.{};
    return true;
}

/// The place local `i`, then the fields `path`, named `names`, reach: its type and the
/// steps to it. An optional narrowed on the way is reached through what it holds, and
/// so is the place itself when `reads` it, as `x += 1` does. Null after an error.
fn placeOf(c: *Checker, i: u32, path: []const *const ast.Expr, names: []const []const u8, reads: bool, assign: ast.Assign) !?struct { type: Type, steps: []const C.Step } {
    var t = c.locals.items[i].type;
    var steps: std.ArrayList(C.Step) = .empty;
    const mark = c.views.borrowed_log.items.len;
    for (path, 0..) |f, j| {
        if (t == .err) break;
        t = try c.narrowPlace(.{ .local = i, .fields = names[0..j], .text = "" }, t, &steps);
        if (f.kind == .index) {
            const x = f.kind.index;
            if (t == .string) {
                _ = try c.expr(x.index, if (needsContext(x.index)) .usize else null);
                try c.report(x.open, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be assigned", .{c.source(f)}), @import("members.zig").string_bytes_edit);
                return null;
            }
            if (!try c.indexable(x.object, x.open, t, .{ .store = .{ .e = f, .whole = j == path.len - 1, .assign = assign } })) return null;
            const at = try c.indexStep(x.object, x.index, x.open, t) orelse return null;
            // An item is found as its index is evaluated, so a later index can't change
            // what holds it, as `f(mut xs)` in `xs[0][f(mut xs)] = 1` (see `indexRead`).
            if (throughItem(x.object) and try c.laterIndex(f, t, mark)) return null;
            try steps.append(c.arena, .{ .index = at.step });
            t = at.item;
            continue;
        }
        if (try c.pointerField(f, t, true)) return null;
        try c.arrowField(f);
        const s = try c.structOf(f.kind.field.object, t, f.kind.field.name) orelse return null;
        const before = c.diags.items.items.len;
        if (try @import("members.zig").variantMember(c, s, f.kind.field.object, f.kind.field.name, true)) |member| {
            try steps.append(c.arena, .{ .variant_field = member });
            t = c.table.typeAt(s).variantRecord(member.arm.index).fields[member.index].type;
            continue;
        }
        if (c.diags.items.items.len != before) return null;
        const k = try c.fieldOf(s, f, true) orelse return null;
        try steps.append(c.arena, .{ .field = k });
        t = c.table.typeAt(s).fields[k].type;
    }
    if (reads and t != .err) t = try c.narrowPlace(.{ .local = i, .fields = names, .text = "" }, t, &steps);
    return .{ .type = t, .steps = steps.items };
}

/// The places that `steps`, the steps from local `i` through the fields `names`, go
/// through narrowed and that are no longer narrowed, outermost first; empty when each
/// narrowing holds.
fn endedOnWay(c: *Checker, i: u32, names: []const []const u8, steps: []const C.Step) ![]const Path {
    var out: std.ArrayList(Path) = .empty;
    var j: usize = 0;
    var used: u32 = 0;
    for (steps) |step| switch (step) {
        .payload => used += 1,
        // A place written or borrowed never goes through the error of a `T!E`.
        .error_of => unreachable,
        .field, .index, .variant_field => {
            const p: Path = .{ .local = i, .fields = names[0..j], .text = "" };
            const lost_variant = step == .variant_field and for (c.flow.notes.items) |n| {
                if (n.variant != null and n.variant.? == step.variant_field.arm) break n.ended != null;
            } else true;
            if (lost_variant or c.narrowings(p) < used) try out.append(c.arena, p);
            j += 1;
            used = 0;
        },
    };
    const p: Path = .{ .local = i, .fields = names, .text = "" };
    if (c.narrowings(p) < used) try out.append(c.arena, p);
    return out.items;
}

/// A part of a place, worked out after the place is found, and what a message calls it:
/// "the index", "a bound", "an argument" or "the value".
const Operand = struct { expr: *const ast.Expr, word: []const u8 };

/// The index or the bound of the place `x`, at any depth, that holds `at`; null when
/// none does.
fn placeOperand(x: *const ast.Expr, at: u32) ?Operand {
    var p = stripParens(x);
    if (p.kind == .borrow_mut) p = stripParens(p.kind.borrow_mut);
    while (true) p = stripParens(switch (p.kind) {
        .index => |i| if (at >= i.index.start and at < i.index.end) return .{ .expr = i.index, .word = "the index" } else i.object,
        .slice => |s| s: {
            for ([_]?*ast.Expr{ s.start, s.end }) |b| if (b) |v| if (at >= v.start and at < v.end) return .{ .expr = v, .word = "a bound" };
            break :s s.object;
        },
        .field => |f| f.object,
        else => return null,
    });
}

/// The narrowing of `p` that ended between `span[0]` and `span[1]`, or else the last of
/// it that ended.
fn endedWithin(c: *Checker, p: Path, span: [2]u32) Note {
    var j = c.flow.notes.items.len;
    while (j > 0) {
        j -= 1;
        const n = c.flow.notes.items[j];
        const end = n.ended orelse continue;
        if ((n.kind == .narrowed or n.kind == .variant) and n.path.eql(p) and end.at >= span[0] and end.at < span[1]) return n;
    }
    return lastNarrowing(c.flow.notes.items, p, true) orelse @import("flow.zig").lastVariant(c.flow.notes.items, p).?;
}

/// Reports that the narrowings of `ended`, places that `place` goes through, outermost
/// first, ended while `k`, a part worked out after `place` was found, was evaluated, so
/// `place` is `done` ("written", "borrowed with `mut`") where it may be null, as
/// `cleared(mut xs)` does in `xs[cleared(mut xs)] = 1`. The fix works `k` out on a line
/// before, then tests each again around the source from `span[0]` to `span[1]` with `k`
/// in it, between `wrap[0]` and `wrap[1]`.
fn narrowingEndedIn(c: *Checker, ended: []const Path, place: *const ast.Expr, done: []const u8, k: ?Operand, span: [2]u32, wrap: [2][]const u8) !void {
    const note = endedWithin(c, ended[0], span);
    const x = note.path.text;
    for (ended) |p| {
        const n = endedWithin(c, p, span);
        if (n.kind != .variant) continue;
        return c.report(place.start, "narrowing-ended", try c.print("{s} ends the variant narrowing of `{s}` before `{s}` is {s}", .{ try c.endText(n.ended.?), n.path.text, c.source(place), done }), try c.print("make the change before the statement, then match `{s}` again before using its field", .{n.path.text}));
    }
    const result = resultNote(note);
    const where = if (k) |o| try c.print(", in {s},", .{o.word}) else "";
    const message = try c.print("`{s}` may {s} when `{s}` is {s}: {s}{s} ends {s}", .{ x, if (result) "hold an error" else "be null", c.source(place), done, try c.endText(note.ended.?), where, try c.narrowingText(note) });
    // Each narrowing on the way ended, as `l = null` ends `l.list`'s too: test them all.
    var names: std.ArrayList(u8) = .empty;
    var tests: std.ArrayList(u8) = .empty;
    for (ended, 0..) |p, j| {
        const n = endedWithin(c, p, span);
        const sep = if (j == 0) "" else if (j + 1 == ended.len) " and " else ", ";
        try names.print(c.arena, "{s}`{s}`", .{ sep, n.path.text });
        try tests.print(c.arena, "{s}{s}{s}", .{ if (j == 0) "" else " && ", n.path.text, if (resultNote(n)) ".error == null" else " != null" });
    }
    const all = c.src.text;
    const fix = if (k) |o| fix: {
        const y = try c.freshName();
        break :fix try c.print("make the change on a line before, as in `let {s} = {s}`, then test {s} again: `if {s} {{ {s}{s}{s}{s}{s} }}`", .{ y, c.source(o.expr), names.items, tests.items, wrap[0], all[span[0]..o.expr.start], y, all[o.expr.end..span[1]], wrap[1] });
    } else try c.print("make the change on a line before, then test {s} again: `if {s} {{ … }}`", .{ names.items, tests.items });
    try c.report(place.start, "narrowing-ended", message, fix);
}

/// Reports `l`, a place borrowed once the parts of `e` are evaluated, `object` (the value a
/// method is called on) and `args`, if one of them ended a narrowing that the place
/// goes through, as `cleared(mut xs)` does in `add(mut xs[cleared(mut xs)], 1)` and in
/// `xs->push(cleared(mut xs))`: the place is found only as it is borrowed. `by` is what
/// borrows it: a call or a writable `let`, by its name, of the place
/// `e`. Returns whether it reported one.
pub fn borrowedNarrowed(c: *Checker, e: *const ast.Expr, object: ?*const ast.Expr, args: []const *const ast.Expr, l: Borrowing, by: union(enum) { call, let: []const u8 }) !bool {
    if (c.flow.dead) return false;
    const ended = try endedOnWay(c, l.path.local.?, l.path.fields, l.steps);
    if (ended.len == 0) return false;
    const borrowed = l.end.borrowed.?;
    const at = endedWithin(c, ended[0], .{ e.start, e.end }).ended.?.at;
    const k: ?Operand = k: {
        if (object) |o| if (placeOperand(o, at)) |k| break :k k;
        for (args) |a| if (at >= a.start and at < a.end) break :k placeOperand(a, at) orelse .{ .expr = a, .word = "an argument" };
        break :k null;
    };
    const place = for (args) |a| {
        if (a.start <= borrowed.span[0] and borrowed.span[1] <= a.end) break stripParens(if (a.kind == .borrow_mut) a.kind.borrow_mut else a);
    } else object orelse e;
    const done = switch (by) {
        .let => "named by a writable `let`",
        .call => if (borrowed.arrow) "borrowed with `->`" else "borrowed with `mut`",
    };
    const wrap: [2][]const u8 = switch (by) {
        .let => |n| .{ try c.print("let {s} = mut ", .{n}), "" },
        .call => .{ "", "" },
    };
    try narrowingEndedIn(c, ended, place, done, k, .{ e.start, e.end }, wrap);
    return true;
}

pub fn checkReturn(c: *Checker, r: ast.Return) !?C.Stmt {
    if (r.go_more.len > 0) {
        try @import("go_forms.zig").ret(c, r);
        return null;
    }
    const sig = c.sig orelse {
        if (r.value) |v| {
            try c.reportEdit(v.start, "return-value", "a test returns nothing, so its `return` takes no value", .{ .start = r.start, .end = v.end, .text = "return", .note = " alone, which ends the test as a pass" });
            return null;
        }
        return .{ .ret = .{ .loc = c.loc(r.start) } };
    };
    const name = try c.named(sig);
    const ret = sig.ret orelse {
        if (r.value) |v| {
            const fix: Checker.Fix = if (c.anon) try c.fixOf(.{ .start = r.start, .end = v.end, .text = "return", .note = " alone: the function type it is passed for returns nothing" }) else .{ .text = try c.print("write `return` alone, or give `{s}` a return type, as in `{s}(…) u32 {{`", .{ name, try c.table.head(c.arena, sig.*) }) };
            try c.reportFix(v.start, "return-value", try c.print("`{s}` returns nothing, so its `return` takes no value", .{name}), fix);
            return null;
        }
        return .{ .ret = .{ .loc = c.loc(r.start) } };
    };
    // The words of its errors: a `yield`'s are of the item it gives.
    const w = iterators.said(c);
    const v = r.value orelse {
        // `return` alone is the success of a `!E` function.
        if (ret.isUnion() and ret.unionValue() == .void) return checkedReturnEdge(sig.*, c.loc(r.start), try c.new(ret, .{ .ok = null }));
        if (ret != .err) try c.report(r.start, "return-value", try c.print("`{s}` returns {f}, so its `return` needs a value", .{ name, diag.an(try c.tn(ret)) }), try c.print("write `return` and {f} value", .{diag.an(try c.tn(ret))}));
        return null;
    };
    const value = if (sig.place != .none)
        try c.placeReturn(r, v, ret, sig.view.?)
    else if (sig.view) |k|
        try c.viewReturn(r, v, ret, k)
    else if (sig.view_error)
        try c.coerce(try c.wholeSlice(v, try c.exprAny(v, ret), ret), ret)
    else
        try c.moveResult(v, ret, .{ .into = w.into, .span = .{ r.start, v.end }, .to = .ret });
    if (ret == .err or value.type == .err) return null;
    if (try c.returnedAddress(v)) return null;
    // `return try f()`, of a `!E` where one is returned: `try` has checked the rest.
    if (value.type == .void) return checkedReturnEdge(sig.*, c.loc(r.start), try c.new(ret, .{ .ok = value }));
    // A whole `T!E` is returned only as what a `?(T!E)` holds: one made here, of a value
    // or an error, is not whole.
    if (value.type.isUnion() and value.kind != .ok and value.kind != .fail) {
        try returnResult(c, v, value.type, sig.*);
        return null;
    }
    if (ret.isUnion() and value.type != ret) {
        try returnMismatch(c, v, value, ret, sig.*);
        return null;
    }
    if (value.type != ret) {
        if (value.type.isOptional() and value.type.item() == ret and try c.notNarrowed(v, value.type)) return null;
        if (try c.voidBack(v, value.type, ret)) return null;
        if (try c.defaultedFix(v, ret) orelse try bytesAsString(c, v, value.type, ret, sig.view == null)) |f| {
            try c.reportFix(v.start, "type-mismatch", try c.print("`{s}` {s} {f}, but this value is {f}", .{ name, w.gives, (try written_types.typeAt(c, ret, sig.src, sig.ret_at)).withArticle(), (try written_types.valueType(c, value)).withArticle() }), f);
            return null;
        }
        const fix = if (c.anon)
            try c.print("return {f}: the function type it is passed for gives it its return type", .{diag.an(try c.tn(ret))})
        else if (@import("fn_pointers.zig").distinctExports(c.table.types(), value.type, ret)) fix: {
            const replacement = if (ret.isOptional() and !value.type.isOptional()) value.type.optional() else value.type;
            break :fix try c.print("{s} a callback of type `{s}`, or change {s} to `{s}` and make its uses match", .{ w.word, try c.tn(ret), w.type, try c.tn(replacement) });
        } else if (value.type.isOptional() and value.type.item() == ret)
            try c.print("{s}; or {s} a default: `{s} {s} ?? …`; or make {s} `{s}`", .{ try c.guardFix(v, .{ try c.print("write `{s} ", .{w.word}), "`" }), w.word, w.word, try c.defaultSide(v), w.type, try c.tn(value.type) })
        else if (converts(value.type, ret))
            try c.print("{s}, as in `{s} {s}`, or make {s} `{s}`", .{ convertVerb(v, "it"), w.word, try c.converted(ret, v), w.type, try c.tn(value.type) })
        else if (ret == .bool and (value.type.isNumber() or value.type.isOptional()))
            try c.print("compare it, as in `{s} {s}`, or make {s} `{s}`", .{ w.word, try c.boolOf(v, value.type), w.type, try c.tn(value.type) })
        else if (ret == .bool and value.type.isMask())
            try c.print("test its lanes, `{s} {s}.any()` where any lane is true, `{s} {s}.all()` where every one is; or make {s} `{s}`", .{ w.word, try c.receiverText(v), w.word, try c.receiverText(v), w.type, try c.tn(value.type) })
        else if (c.table.list.sliceIn(ret) != null and c.table.list.itemsOf(value.type) != null)
            try c.print("make {s} a slice of the items `{s}` holds, `{s}[]{s}`", .{ w.type, try c.text(v), if (ret.isOptional()) "?" else "", try c.tn(c.table.list.itemsOf(value.type).?) })
        else
            try c.print("make {s} `{s}`", .{ w.type, try c.tn(value.type) });
        try c.report(v.start, "type-mismatch", try c.print("`{s}` {s} {f}, but this value is {f}", .{ name, w.gives, (try written_types.typeAt(c, ret, sig.src, sig.ret_at)).withArticle(), (try written_types.valueType(c, value)).withArticle() }), fix);
        return null;
    }
    return checkedReturnEdge(sig.*, c.loc(r.start), value);
}

fn checkedReturnEdge(sig: Signature, at: C.Loc, value: *C.Expr) C.Stmt {
    // Fix the delivery here: an injected error is not borrowed even when the
    // result's success borrows. A whole sum already carries both arm modes.
    if (sig.view != null) value.intent.output = switch (value.kind) {
        .fail => .by_value,
        .ok => .borrow_success,
        else => if (value.type.isUnion()) .forward else .borrow,
    };
    return .{ .ret = .{ .value = value, .loc = at } };
}

/// Reports `return e`, where `e` is a whole value or an error, of type `t`, in function
/// `sig`. A call's is passed up with `return try`; a local's, by `try` where it is bound,
/// or tested and returned one part at a time.
fn returnResult(c: *Checker, e: *const ast.Expr, t: Type, sig: Signature) !void {
    const ret = sig.ret.?;
    const x = try c.text(e);
    const p = try c.pathOf(e);
    const is_local = p.local != null;
    const y = if (is_local) x else try c.freshName();
    // Past the test, `y` is returned where it is what the function returns; else a value of
    // that type, made of it, as a handler's `http::Response` of a count.
    const value = t.unionValue();
    const want = if (ret.isUnion()) ret.unionValue() else value;
    const fits = value == want or (want.isOptional() and want.item() == value);
    const made = if (fits) "" else if (value == .void)
        try c.print("    return …  // {f}\n", .{diag.an(try c.tn(want))})
    else
        try c.print("    return …  // {f} made of `{s}`, {f}\n", .{ diag.an(try c.tn(want)), y, diag.an(try c.tn(value)) });
    const at: TryAt = .{ .e = e, .place = if (fits) .ret else .line };
    if (ret.isUnion()) {
        if (t.unionError() != ret.unionError()) {
            const f = try wrapFix(c, t, ret, y);
            try c.diags.addDetail(c.src, e.start, "return-result", try c.print("`{s}` is {f}, but `{s}` returns errors of `{s}`, {s}", .{ x, diag.an(try c.tn(t)), try c.named(sig), try c.tn(ret.unionError()), never_wraps }), f.lead, try c.print("{s}{s}", .{ try writtenOut(c, at, y, if (is_local) null else x, t, f.leave), made }));
            return;
        }
        if (!is_local) {
            try c.report(e.start, "return-try", try c.print("`{s}` is {f}, and a call that may fail is passed up with `try`, so the line shows it", .{ x, diag.an(try c.tn(t)) }), try c.print("write `return try {s}`", .{x}));
            return;
        }
        const message = try c.print("`{s}` is a whole `{s}`: a value or an error is passed up with `try`, where the call that gives it is made", .{ x, try c.tn(t) });
        if (p.fields.len == 0) if (try tryAtBinding(c, p.local.?)) |binding| {
            const then = if (!fits)
                try c.print("return {f} made of `{s}`", .{ diag.an(try c.tn(want)), x })
            else
                try c.print("`return{s}{s}`", .{ if (value == .void) "" else " ", if (value == .void) "" else x });
            try c.report(e.start, "return-result", message, try c.print("write {s}, then {s}", .{ binding, then }));
            return;
        };
        try c.diags.addDetail(c.src, e.start, "return-result", message, "test its error and return each part:", try c.print("{s}{s}", .{ try writtenOut(c, at, y, null, t, try c.print("return {s}.error", .{x})), made }));
        return;
    }
    if (try c.notNarrowed(e, t)) return;
    const r = diag.an(try c.tn(ret));
    if (t.unionValue() == .void) {
        try c.report(e.start, "return-result", try c.print("`{s}` is {f}, which holds no value, only an error or nothing, but `{s}` {s} {f}", .{ x, diag.an(try c.tn(t)), try c.named(sig), iterators.said(c).gives, r }), try c.print("test its error on a line of its own, as in `if {s}.error != null {{ {s} }}`, then {s} {f}", .{ x, try c.guardLeave(x, .error_value), iterators.said(c).word, r }));
        return;
    }
    const message = try c.print("`{s}` is {f}, which may hold an error, but `{s}` {s} {f}", .{ x, diag.an(try c.tn(t)), try c.named(sig), iterators.said(c).gives, r });
    const fix = try c.print("test its error first, as in `if {s}.error != null {{ {s} }}`, after which `{s}` is the `{s}`", .{ y, try c.guardLeave(y, .error_value), y, try c.tn(t.unionValue()) });
    if (!is_local) {
        try c.report(e.start, "return-result", message, try c.print("bind it, `let {s} = {s}`, then {s}", .{ y, x, fix }));
    } else {
        try c.report(e.start, "return-result", message, fix);
    }
}

/// Reports `return e`, where `e` is of type `t`, in function `sig`, which returns the
/// value or error `ret`, when `t` is neither.
fn returnMismatch(c: *Checker, e: *const ast.Expr, v: *const C.Expr, ret: Type, sig: Signature) !void {
    const t = v.type;
    const actual = (try written_types.valueType(c, v)).withArticle();
    const wanted = (try written_types.typeAt(c, ret, sig.src, sig.ret_at)).withArticle();
    const err = ret.unionError();
    const value = ret.unionValue();
    const err_type = try c.tn(err);
    const errors = if (wanted.written != null)
        try c.print("returns errors of `{s}` in {f}", .{ err_type, wanted })
    else
        try c.print("returns errors of `{s}`", .{err_type});
    if (t.namedIndex()) |i| if (c.table.typeAt(i).is_error) {
        try c.report(e.start, "type-mismatch", try c.print("`{s}` {s}, but this is {f}", .{ try c.named(sig), errors, actual }), try otherError(c, e, t, err));
        return;
    };
    if (value == .void) {
        try c.report(e.start, "type-mismatch", try c.print("`{s}` returns nothing or an error, {f}, but this is {f}", .{ try c.named(sig), wanted, actual }), try c.print("write `return` alone for success, or `return` and {f}", .{diag.an(try c.tn(err))}));
        return;
    }
    if (t.isOptional() and (t.item() == value or t.item() == err) and try c.notNarrowed(e, t)) return;
    if (t.isOptional() and t.item() == err) {
        const x = try c.text(e);
        try c.report(e.start, "type-mismatch", try c.print("`{s}` {s}, but `{s}` is {f}, which may be null", .{ try c.named(sig), errors, x, actual }), try c.print("return it where a test shows it isn't null: `if {s} != null {{ return {s} }}`", .{ x, x }));
        return;
    }
    const fix = if (converts(t, value))
        try c.print("{s}, as in `return {s}`", .{ convertVerb(e, "it"), try c.converted(value, e) })
    else if (try c.httpShapeFix(value, t, e, try c.named(sig))) |f|
        f
    else
        try c.print("return {f}, or an error, {f}", .{ diag.an(try c.tn(value)), diag.an(try c.tn(err)) });
    try c.report(e.start, "type-mismatch", try c.print("`{s}` returns {f}, {f} or an error, but this is {f}", .{ try c.named(sig), wanted, diag.an(try c.tn(value)), actual }), fix);
}

/// Context for explaining how to test an error explicitly in place of `try`.
const TryAt = struct {
    e: *const ast.Expr,
    place: enum { line, local, assign, ret, hold, nested },
    /// The local a `let` or `var` declares, or the place an assignment writes.
    name: []const u8 = "",
    /// `let` or `var`, for a local.
    keyword: []const u8 = "let",
    /// Where the `try` leads a comparison or a default, the rest of the value after it, as
    /// ` != null`, which applies to the call's value; else empty.
    rest: []const u8 = "",
    /// The local is the value of `for let`, whose loop a fix writes out.
    pull: bool = false,
    /// The value is a place changed past its error, `let e = mut try t->at(k)` or
    /// `try t->at(k).n += 1`, which no test written out reaches (see `placeTry`).
    writes: bool = false,

    /// Whether the value is bound to a local of its own, as in `let n = try f()`.
    fn binds(at: TryAt) bool {
        return at.place == .local and at.rest.len == 0 and !std.mem.eql(u8, at.name, "_");
    }

    /// Whether the value is kept nowhere: `try f()` on a line of its own, `let _ = try f()`.
    fn drops(at: TryAt) bool {
        return at.place == .line or (at.place == .local and at.rest.len == 0 and std.mem.eql(u8, at.name, "_"));
    }
};

/// Contexts with a statement-specific fix or where the call need not give a value.
fn tryAt(c: *Checker, s: ast.Stmt) ?TryAt {
    switch (s) {
        .local => |l| if (l.value) |v| {
            // `let e = mut try t->at(k)`: the place a `mut V!E` holds, past its error.
            const tried = if (v.kind == .borrow_mut and stripParens(v.kind.borrow_mut).kind == .@"try") stripParens(v.kind.borrow_mut) else v;
            if (leadTry(c, tried)) |t| return .{ .e = t.e, .rest = t.rest, .place = .local, .name = l.name.text, .keyword = if (l.mutable) "var" else "let", .pull = l.pull, .writes = tried != v };
        },
        // `try t->at(k).n += 1`, whose `try` is the place's (see `checkAssign`).
        .assign => |a| if (a.target.kind == .@"try") return .{ .e = a.target, .place = .line, .writes = true } else if (a.op == null) if (leadTry(c, a.value)) |t| return .{ .e = t.e, .rest = t.rest, .place = .assign, .name = c.source(a.target) },
        .ret => |r| if (r.value) |v| if (leadTry(c, v)) |t| return .{ .e = t.e, .rest = t.rest, .place = .ret },
        .expr => |e| if (isTried(e)) return .{ .e = e, .place = .line },
        .hold => |h| if (isTried(h.value)) return .{ .e = h.value, .place = .hold },
        else => {},
    }
    return null;
}

/// Where a test written out can reuse the statement's binding, assignment or return,
/// keep the comparison or default after its leading `try` as part of the fix.
fn leadTry(c: *Checker, v: *const ast.Expr) ?struct { e: *const ast.Expr, rest: []const u8 } {
    if (isTried(stripParens(v))) return .{ .e = stripParens(v), .rest = "" };
    if (v.kind != .binary) return null;
    const b = v.kind.binary;
    if (!isTried(b.lhs) or (b.lhs.kind == .@"try" and b.lhs.kind.@"try".kind == .spawn)) return null;
    if (!b.op.isComparison() and b.op != .default) return null;
    return .{ .e = b.lhs, .rest = c.src.text[b.lhs.end..v.end] };
}

/// Whether `e` is `try x`, or Rust's `x?`, checked as the `try` it means where `x` is a
/// `T!E` (see `questionValue`).
fn isTried(e: *const ast.Expr) bool {
    return e.kind == .@"try" or e.kind == .question;
}

/// Why `try` can't pass up an error of another type: it ends the message of each error
/// that says so.
pub const never_wraps = "and `try` passes up only an error of the function's own type, never wrapping one";

/// Whether `try` can pass up the error of `t`, a `T!E`, here: in a test, or in a
/// function that returns errors of `E`. `try` never wraps.
pub fn tryApplies(c: *Checker, t: Type) bool {
    const sig = c.sig orelse return true;
    const r = sig.ret orelse return false;
    return r.isUnion() and r.unionError() == t.unionError();
}

/// For local `i`, a `T!E` bound to a call and not assigned since, where `try` can take
/// that call: the line that binds it with `try`, as "`let d = try digit(c)` on line 4".
pub fn tryAtBinding(c: *Checker, i: u32) !?[]const u8 {
    const l = c.locals.items[i];
    const call = l.call orelse return null;
    if (l.writes > 0 or l.param or !l.type.isUnion() or !tryApplies(c, l.type)) return null;
    if (l.type.unionValue() == .void) return try c.print("`try {s}` on a line of its own, in place of line {d}", .{ call, l.line });
    return try c.print("`{s} {s} = try {s}` on line {d}", .{ if (l.var_start != null) "var" else "let", l.name, call, l.line });
}

/// For `a`, an assignment to a part of `root`, `(try t->at(k)).n += 1`: where the call hands
/// out a place, the error, whose fix lets the `try` lead the target, `try t->at(k).n += 1`;
/// true where it did. In parentheses the `try` gives a value, no place.
fn triedApart(c: *Checker, a: ast.Assign, root: *const ast.Expr, path: []const *const ast.Expr) !bool {
    if (root.kind != .@"try" or path.len == 0) return false;
    const call = stripParens(root.kind.@"try");
    if (!isCall(call)) return false;
    const v = try c.exprAny(call, null);
    try c.argAlone(a.value);
    if (v.type == .err) return true;
    if (!c.isPlaceCall(call)) return false;
    const tried = switch (path[0].kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        else => unreachable,
    };
    const changed = try c.print("try {s}{s}", .{ c.source(call), c.src.text[tried.end..a.value.end] });
    try c.reportEdit(a.target.start, "assign-target", try c.print("`{s}` is a value, no place, so a change to it would be lost: past its error, the place `{s}` hands out is changed with `try` before the whole left side", .{ c.source(tried), try c.named(c.table.sigAt(v.kind.call.func).*) }), .{ .start = a.target.start, .end = a.value.end, .text = changed });
    return true;
}

/// Checks `try operand` where it stands. Its successful value flows into the enclosing
/// expression; the error returns directly from the function.
pub fn tryValue(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr) !*C.Expr {
    const context = c.statement.try_at;
    const at = if (context != null and context.?.e == e) context.? else TryAt{ .e = e, .place = .nested };
    const v = checked: {
        c.statement.try_at = at;
        defer c.statement.try_at = context;
        break :checked try c.exprAny(operand, null);
    };
    if (v.type == .err) return c.err_expr;
    if (c.statement.go_try) |*go| if (go.e == e and !@import("short_decl.zig").fits(c, v)) {
        go.unfit = v.type;
        return c.err_expr;
    };
    if (e.kind == .question) return questionValue(c, e, v, at);
    return tryOf(c, e, operand, v, at);
}

/// Reports `e`, Rust's `x?`, with `v`, `x` checked, where the statement around it is `at`.
/// On a `T!E` it is the `try` it means: the fix writes it, or where `try` can't stand
/// there, the error `try` would have is given, which says why. On anything else, the
/// test for null the parser worded. The value is what `try x` gives, or an error.
fn questionValue(c: *Checker, e: *const ast.Expr, v: *C.Expr, at: TryAt) !*C.Expr {
    const q = e.kind.question;
    if (!v.type.isUnion()) {
        if (!v.type.isOptional()) {
            const x = try c.text(q.operand);
            try c.reportEdit(q.at, "unwrap", try c.print("there is no `?` after a value, and `{s}` is {f}, never null or an error", .{ x, diag.an(try c.tn(v.type)) }), .{ .start = e.start, .end = e.end, .text = x, .note = " alone" });
        } else try c.diags.addDetail(c.src, q.at, "unwrap", q.unwrap.message, q.unwrap.fix, q.unwrap.detail);
        return c.err_expr;
    }
    const errors = c.diags.items.items.len;
    const value = try tryOf(c, e, q.operand, v, at);
    if (c.diags.items.items.len > errors) {
        // `try` can't stand here: its error says why, and what to write.
        for (c.diags.items.items[errors..]) |*d| d.message = try c.print("there is no `?` after a value, and `try`, which passes an error up, can't here: {s}", .{d.message});
        return value;
    }
    const x = try c.text(q.operand);
    try c.reportEdit(q.at, "question-try", try c.print("there is no `?` after a value: `{s}` is {f}, and `try` before a call passes its error up", .{ x, diag.an(try c.tn(v.type)) }), .{
        .start = e.start,
        .end = e.end,
        .text = if (q.chained) try c.print("(try {s})", .{x}) else try c.print("try {s}", .{x}),
    });
    return value;
}

/// `try operand`, or Rust's `operand?` (`e`) on a `T!E`, with `v`, the operand checked, of
/// no error type, where the statement around it is `at`.
fn tryOf(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, v: *C.Expr, at: TryAt) !*C.Expr {
    const t = v.type;
    if (!isCall(stripParens(operand)) or v.kind != .call) {
        try tryOperand(c, e, operand, t);
        return c.err_expr;
    }
    const x = try c.text(operand);
    if (!t.isUnion()) {
        if (t.isOptional() and t.base().isUnion()) {
            const y = try c.freshName();
            try c.report(e.start, "try-operand", try c.print("`{s}` is {f}, an optional result, which is tested for null before its error", .{ x, diag.an(try c.tn(t)) }), try c.print("bind it, `let {s} = {s}`, and test it for null first, as in `if {s} == null {{ {s} }}`; then test its error", .{ y, x, y, try c.guardLeave(y, .null_value) }));
        } else {
            try c.report(e.start, "try-operand", try c.print("`{s}` is {f}, which holds no error, so there is nothing for `try` to pass up", .{ x, diag.an(try c.tn(t)) }), try c.print("remove `try`: `{s}`", .{x}));
        }
        return c.err_expr;
    }
    var ret: ?Type = null;
    if (c.sig) |sig| {
        if (sig.ret == .err) return c.err_expr;
        // One that must be ended, kept nowhere, has the drop's error alone, whose fix ends it
        // (`droppedUsedUp`, `discard`).
        if (at.drops() and c.usedUpOf(t) != null and !tryApplies(c, t) and !c.src.in_std and !c.flow.dead) return failedTry(c, e, v);
        const r = sig.ret orelse .void;
        // A place changed, named or handed on past its error: no test written out reaches it.
        const placed = at.writes or (at.place == .ret and sig.place != .none);
        if (placed and c.isPlaceCall(operand) and (!r.isUnion() or t.unionError() != r.unionError())) {
            try placeTry(c, e, operand, t, sig.*);
            return failedTry(c, e, v);
        }
        if (c.iter.sig != null) {
            try c.iteratorTry(e.start, x);
            return failedTry(c, e, v);
        }
        if (!r.isUnion()) {
            try tryOutside(c, e, operand, t, at, sig.*);
            return failedTry(c, e, v);
        }
        ret = r;
        if (t.unionError() != r.unionError()) {
            if (try embedded.tryFix(c, e, operand, v, r.unionError())) return failedTry(c, e, v);
            // A handler's body read as JSON by hand: `read_json` refuses it as `try` needs.
            const callee = c.table.sigAt(v.kind.call.func).*;
            const read: ?net_habits.BodyRead = if (v.kind.call.through == null and callee.src.in_std and std.mem.eql(u8, callee.name, "json::deserialize") and c.isStdType(r.unionError(), "std::IoError")) net_habits.bodyRead(c, operand) else null;
            if (read) |b| {
                try c.report(e.start, "try-wrap", try c.print("`{s}` may hold {f}, but `{s}` returns errors of `{s}`, {s}", .{ x, diag.an(try c.tn(t.unionError())), try c.named(sig), try c.tn(r.unionError()), never_wraps }), try net_habits.readJsonFix(c, c.source(operand), b.req, b.args));
                return failedTry(c, e, v);
            }
            const y = try tryName(c, at);
            const f = try wrapFix(c, t, r, y);
            try c.diags.addDetail(c.src, e.start, "try-wrap", try c.print("`{s}` may hold {f}, but `{s}` returns errors of `{s}`, {s}", .{ x, diag.an(try c.tn(t.unionError())), try c.named(sig), try c.tn(r.unionError()), never_wraps }), f.lead, try writtenOut(c, at, y, x, t, f.leave));
            return failedTry(c, e, v);
        }
    }
    const value = t.unionValue();
    if (value == .void and at.place != .line and !(at.place == .ret and ret != null and ret.?.unionValue() == .void)) {
        const name = try c.calleeName(operand, v.kind.call);
        try c.report(e.start, "try-void", try c.print("`{s}` returns nothing or an error, {f}, so `try {s}` gives no value", .{ name, diag.an(try c.tn(t)), x }), try c.print("write `try {s}` on a line of its own{s}", .{ x, if (at.place == .ret) ", then `return` and a value" else "" }));
        return c.err_expr;
    }
    // In a test, an error that leaves it is printed, as its type formats it.
    if (ret == null) try c.formatted(t.unionError());
    return c.new(value, .{ .@"try" = .{ .operand = v, .ret = ret, .loc = c.loc(e.start) } });
}

/// `e`, `try` on `v`, a call, where its error can't be passed up (`try-outside`,
/// `try-wrap`, reported): an error, as `err_expr`, that keeps the call, so a line that
/// drops its value is fixed as if `try` stood (`discard`, `keepCall`).
fn failedTry(c: *Checker, e: *const ast.Expr, v: *C.Expr) !*C.Expr {
    return c.new(.err, .{ .@"try" = .{ .operand = v, .ret = null, .loc = c.loc(e.start) } });
}

/// The name a fix that writes out `try` binds the call to: the local the statement
/// declares, or a free one, as `let _` binds none.
fn tryName(c: *Checker, at: TryAt) ![]const u8 {
    return if (at.binds()) at.name else c.freshName();
}

/// The lines `try call` stands for, written out for a fix, with `y` bound to the call:
/// a test of its error, whose block does `exit`, then what the statement did with the
/// value. `t` is the call's type. With no `call`, `y` is a local that holds it already.
/// For the value of `for let`, the loop written out around them.
fn writtenOut(c: *Checker, at: TryAt, y: []const u8, call: ?[]const u8, t: Type, exit: []const u8) ![]const u8 {
    const binds = if (call) |x| try c.print("    {s} {s} = {s}\n", .{ if (at.binds()) at.keyword else "let", y, x }) else "";
    // `y` is a local now, taken where it goes (design/memory.md, Names for places).
    const own = if (t.unionValue() != .err and c.isPlain(t.unionValue())) "" else "own ";
    const after = switch (at.place) {
        .line => "",
        .local => if (at.rest.len == 0) "" else try c.print("    {s} {s} = {s}{s}{s}\n", .{ at.keyword, at.name, own, y, at.rest }),
        .assign => try c.print("    {s} = {s}{s}{s}\n", .{ at.name, own, y, at.rest }),
        .ret => if (t.unionValue() == .void) "    return\n" else try c.print("    return {s}{s}\n", .{ y, at.rest }),
        .hold => try c.print("    hold {s}{s} {{ … }}\n", .{ own, y }),
        .nested => try c.print("    // on success, use `{s}{s}` in place of `try {s}`\n", .{ own, y, call.? }),
    };
    // `for let y = try call`: the loop, the error tested before the null.
    if (at.pull) return c.print("    for {{\n    {s}        if {s}.error != null {{\n            {s}\n        }}\n        if {s} == null {{\n            break\n        }}\n        …\n    }}\n", .{ binds, y, exit, y });
    return c.print("{s}    if {s}.error != null {{\n        {s}\n    }}\n{s}", .{ binds, y, exit, after });
}

/// The fix for `try` on `t`, a `T!E`, where errors of another type are returned, as
/// `ret` says: the test written out, with `y` bound to the call. `lead` starts it, and
/// `leave` is the `return` its block holds. A handler answers the client instead
/// (`net_habits.answersClient`).
pub fn wrapFix(c: *Checker, t: Type, ret: Type, y: []const u8) !struct { lead: []const u8, leave: []const u8 } {
    if (net_habits.answersClient(c, ret)) {
        const a = try net_habits.handlerAnswer(c);
        return .{ .lead = a.lead, .leave = a.leave };
    }
    const from = t.unionError();
    const to = ret.unionError();
    const value = try c.print("{s}.error", .{y});
    return .{
        .lead = try c.print("{s}test the error and {s}, as in:", .{ try ownTypeFirst(c, from, to), try wrapHow(c, from, to) }),
        .leave = try c.print("return {s}", .{try wrapExample(c, from, to, value)}),
    };
}

/// How an error of type `from` is returned where errors of type `to` are: in the variant
/// of `to` that says what failed, with the variants that hold a `from` listed, or in a
/// struct `to`, a `to` that holds it or one in its place. The variant is the writer's to
/// choose: two failures can hold one type, so a variant picked by type could report the
/// wrong one. An enum of `std` that holds no `from` gets no variant added: a `to` in its
/// place, after `ownTypeFirst`.
fn wrapHow(c: *Checker, from: Type, to: Type) ![]const u8 {
    const info = c.table.typeAt(to.namedIndex().?).*;
    const ours = try c.tn(to);
    const theirs = diag.an(try c.tn(from));
    const variants = info.variants orelse return c.print("return {f} {s}", .{ diag.an(ours), if (fieldOfType(info.fields, from) != null) "that holds it" else "in its place" });
    var list: std.ArrayList([]const u8) = .empty;
    for (variants) |v| if (fieldOfType(v.fields, from) != null) try list.append(c.arena, try c.print("{s}.{s}", .{ ours, v.name.text }));
    var names: std.ArrayList(u8) = .empty;
    for (list.items, 0..) |v, n| try names.print(c.arena, "{s}`{s}`", .{ if (n == 0) "" else if (n + 1 == list.items.len) " and " else ", ", v });
    const held = switch (list.items.len) {
        0 => if (info.src.in_std) return c.print("return {f} in its place", .{diag.an(ours)}) else try c.print("none holds {f} yet: add one", .{theirs}),
        1 => try c.print("{s} holds {f}", .{ names.items, theirs }),
        else => try c.print("{s} hold {f}", .{ names.items, theirs }),
    };
    return c.print("wrap it in the variant of `{s}` that says what failed ({s})", .{ ours, held });
}

/// Where `to` is an enum of `std` with no variant that holds a `from`, which can't have
/// one added: the fix that comes before returning a `to` in its place, which would
/// report the failure as another; else nothing.
fn ownTypeFirst(c: *Checker, from: Type, to: Type) ![]const u8 {
    const info = c.table.typeAt(to.namedIndex().?).*;
    if (!info.src.in_std or !info.isEnum()) return "";
    for (info.variants.?) |v| if (fieldOfType(v.fields, from) != null) return "";
    return c.print("return an error type of your own, with a variant that holds {f}, as `{s}` can't have one added; or ", .{ diag.an(try c.tn(from)), try c.tn(to) });
}

/// The value `return` gives for an error, `value`, of type `from` where errors of type `to`
/// are returned, as `wrapHow` says: a variant of `to` left blank, as
/// `CalcError.…{ cause: y.error }`, its field named as every variant that holds a `from`
/// names it, else `cause`; or a struct `to` with `value` in each field of type `from`.
fn wrapExample(c: *Checker, from: Type, to: Type, value: []const u8) ![]const u8 {
    const info = c.table.typeAt(to.namedIndex().?).*;
    if (info.isEnum()) {
        var name: ?[]const u8 = null;
        for (info.variants.?) |v| if (fieldOfType(v.fields, from)) |f| {
            name = if (name == null or std.mem.eql(u8, name.?, f.name)) f.name else "cause";
        };
        if (info.src.in_std and name == null) return c.literalExample(to);
        return c.print("{s}.…{{ {s}: {s} }}", .{ try c.tn(to), name orelse "cause", value });
    }
    if (c.hidden(to.namedIndex().?)) return c.literalExample(to);
    const values = try c.arena.alloc([]const u8, info.fields.len);
    for (info.fields, values) |f, *v| v.* = if (f.type == from) value else "…";
    return c.writeFields(try c.named(info), info.fields, values);
}

/// Reports `e`, `try operand`, of type `t`, in function `sig`, which doesn't return a
/// value or an error, so it has no error to pass up.
fn tryOutside(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, t: Type, at: TryAt, sig: Signature) !void {
    const message = if (sig.ret) |r|
        try c.print("`{s}` returns {f}, which holds no error, so `try` can't pass one up from it", .{ try c.named(sig), diag.an(try c.tn(r)) })
    else
        try c.print("`{s}` returns nothing, so `try` can't pass an error up from it", .{try c.named(sig)});
    const r = sig.ret orelse .void;
    const fix = if (r.base().isUnion())
        "test the error here, as in:"
    else
        try c.print("make it return a value or an error, `{s}(…) {s} {{`; or test the error here, as in:", .{ try c.table.head(c.arena, sig), try c.tn(Type.errorUnion(r, t.unionError())) });
    const y = try tryName(c, at);
    try c.diags.addDetail(c.src, e.start, "try-outside", message, fix, try writtenOut(c, at, y, try c.text(operand), t, try c.guardLeave(y, .error_value)));
}

/// Reports `e`, `try operand`, where `operand`, of type `t`, a call that hands out
/// `mut V!E`, is changed, named writable or handed on past its error in function `sig`, whose result
/// holds no error or another type's (`try-outside`, `try-wrap`). No test written out names
/// the place past the error (provisional), so the fix is the result type.
fn placeTry(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, t: Type, sig: Signature) !void {
    const x = try c.text(operand);
    const r = sig.ret orelse .void;
    const result = try c.tn(Type.errorUnion(if (r.isUnion()) r.unionValue() else r, t.unionError()));
    // A function that hands out a place or a view keeps it: `mut Cell!Gone in b`.
    const fixed = if (sig.view) |k| try c.print("{s}{s} in {s}", .{ if (sig.place != .none) "mut " else "", result, sig.params[k].name }) else result;
    const fix = try c.print("return errors of `{s}` from it, `{s}(…) {s} {{`: a place beside an error is changed only past it, with `try`, which passes the error up as it is", .{ try c.tn(t.unionError()), try c.table.head(c.arena, sig), fixed });
    if (r.isUnion()) return c.report(e.start, "try-wrap", try c.print("`{s}` may hold {f}, but `{s}` returns errors of `{s}`, {s}", .{ x, diag.an(try c.tn(t.unionError())), try c.named(sig), try c.tn(r.unionError()), never_wraps }), fix);
    const message = if (sig.place != .none)
        try c.print("`{s}` returns `{s}`, which holds no error, so `try` can't pass one up from it", .{ try c.named(sig), try c.resultText(sig) })
    else if (sig.ret) |rt|
        try c.print("`{s}` returns {f}, which holds no error, so `try` can't pass one up from it", .{ try c.named(sig), diag.an(try c.tn(rt)) })
    else
        try c.print("`{s}` returns nothing, so `try` can't pass an error up from it", .{try c.named(sig)});
    try c.report(e.start, "try-outside", message, fix);
}

/// Reports `e`, `try operand`, where `operand`, of type `t`, is not a call.
fn tryOperand(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, t: Type) !void {
    const x = try c.text(operand);
    if (!t.isUnion()) {
        try c.report(e.start, "try-operand", try c.print("`try` takes a call that returns a value or an error, and `{s}` is {f}", .{ x, diag.an(try c.tn(t)) }), try c.print("remove `try`: `{s}`", .{x}));
        return;
    }
    const message = try c.print("`try` takes the call that gives a value or an error, and `{s}` is not a call", .{x});
    // Meant to take a buffered writer out of a local, it has its error here.
    c.writerEnded(operand);
    const p = try c.pathOf(operand);
    if (p.local) |i| if (p.fields.len == 0) if (try tryAtBinding(c, i)) |binding| {
        try c.report(e.start, "try-operand", message, try c.print("write `try` where `{s}` is bound: {s}", .{ x, binding }));
        return;
    };
    const after = if (t.unionValue() == .void) "" else try c.print(", after which `{s}` is the `{s}`", .{ x, try c.tn(t.unionValue()) });
    try c.report(e.start, "try-operand", message, try c.print("test its error instead, as in `if {s}.error != null {{ {s} }}`{s}", .{ x, try c.resultLeave(x, t), after }));
}

/// An `if` that is `try` written out (see `guardTry`), reported when its block ends,
/// once it is known whether the local is read after it.
pub const GuardTry = struct {
    /// The `if`.
    at: u32,
    local: u32,
    /// The reads of the local once the `if` is checked.
    reads: u32 = 0,
    message: []const u8,
    /// The `let` or `var` with `try`, as `let d = try digit(c)`.
    binding: []const u8,
    /// The call alone, as `digit(c)`.
    call: []const u8,
};

/// `s`, an `if` right after `before`, the `let` or `var` that binds a call, when it tests
/// the call's error and only returns it, of the function's own error type: that is `try`,
/// written out. A wrap stays written out: `try` never wraps.
pub fn guardTry(c: *Checker, before: ast.Stmt, s: ast.Stmt) !?GuardTry {
    const sig = c.sig orelse return null;
    const ret = sig.ret orelse return null;
    if (!ret.isUnion() or before != .local or s != .expr) return null;
    const l = before.local;
    const call = stripParens(l.value orelse return null);
    if (!isCall(call)) return null;
    const i = c.findLocal(l.name.text) orelse return null;
    const t = c.locals.items[i].type;
    if (!t.isUnion()) return null;
    const e = s.expr;
    if (e.kind != .@"if") return null;
    const branch = e.kind.@"if".branches;
    if (branch.len != 1 or e.kind.@"if".else_block != null) return null;
    const x = l.name.text;
    const cond = stripParens(branch[0].cond);
    if (cond.kind != .binary or cond.kind.binary.op != .ne or !isNull(cond.kind.binary.rhs) or !isErrorOf(cond.kind.binary.lhs, x)) return null;
    const body = branch[0].block.stmts;
    if (body.len != 1 or body[0] != .ret) return null;
    const rv = stripParens(body[0].ret.value orelse return null);
    if (t.unionError() != ret.unionError() or !isErrorOf(rv, x)) return null;
    return .{
        .at = e.start,
        .local = i,
        .message = try c.print("this `if` does only what `try` does: it passes the error of `{s}` up", .{x}),
        .binding = if (t.unionValue() == .void) "" else try c.print("{s} {s}{s}{s} = try {s}", .{ if (l.mutable) "var" else "let", x, if (l.type_name != null) ": " else "", if (l.type_name != null) try c.tn(t.unionValue()) else "", c.source(call) }),
        .call = c.source(call),
    };
}

/// Reports `g` once its block is checked: the fix binds the local with `try`, or where
/// nothing reads it after the `if`, writes `try` and the call on a line of their own.
pub fn reportGuardTry(c: *Checker, g: GuardTry) !void {
    const line = c.locals.items[g.local].line;
    // One held only for its drop is held where it is made, by a block with no name.
    const t = c.locals.items[g.local].type;
    if (t.isUnion() and c.holdsHeldOnly(t.unionValue())) {
        const held = if (c.locals.items[g.local].held.hold != null or c.locals.items[g.local].moves > 0) try c.print(" and the `hold` of `{s}`", .{c.locals.items[g.local].name}) else "";
        return c.report(g.at, "use-try", g.message, try c.print("write `hold try {s} {{ … }}` in place of line {d}, this `if`{s}, around the lines that need it", .{ g.call, line, held }));
    }
    const fix = if (g.binding.len == 0 or c.locals.items[g.local].reads == g.reads)
        try c.print("write `try {s}` on a line of its own in place of line {d}, and remove this `if`", .{ g.call, line })
    else
        try c.print("write `{s}` on line {d}, and remove this `if`", .{ g.binding, line });
    try c.report(g.at, "use-try", g.message, fix);
}

/// The fix for `return e`, an error of type `t` in a function that returns errors of
/// `err`, as `wrapHow` says; first, where no variant of an enum `err` holds a `t`, an
/// error of `err` in its place, which may be what was meant.
fn otherError(c: *Checker, e: *const ast.Expr, t: Type, err: Type) ![]const u8 {
    const wrap = try c.print("{s}{s}, as in `return {s}`", .{ try ownTypeFirst(c, t, err), try wrapHow(c, t, err), try wrapExample(c, t, err, try c.text(e)) });
    const info = c.table.typeAt(err.namedIndex().?).*;
    if (!info.isEnum() or info.src.in_std) return wrap;
    for (info.variants.?) |v| if (fieldOfType(v.fields, t) != null) return wrap;
    return c.print("return {f}, as in `return {s}`; or {s}", .{ diag.an(try c.tn(err)), try c.literalExample(err), wrap });
}

/// Whether `e`, checked as `value`, is `v.sum()` of an integer vector.
fn isVectorSum(e: *const ast.Expr, value: *const C.Expr) bool {
    if (e.kind != .method_call or !std.mem.eql(u8, e.kind.method_call.name.text, "sum") or value.kind != .call) return false;
    const args = value.kind.call.args;
    return args.len == 1 and args[0].type.isVector();
}
