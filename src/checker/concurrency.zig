//! Concurrency: `lock`, `taskgroup`, `spawn`, what tasks borrow, channels.
//!
//! A `taskgroup` block (design/concurrency.md, Task blocks) is a local of its own, of type `void`, which
//! no name reaches, open until its `}` (`taskGroupStmt`). A `spawn` belongs to the innermost
//! open one and stands in one of four places on its line (`spawnAt`): alone, the value of
//! `p =` or `p op=`, or the only argument of a `->` method. The line is checked as written,
//! the spawned call checked as the call and giving a `task_result` of its type, its value's
//! under `try` (`spawnCall`); the assignment or the method call, its indexes made slots the
//! record keeps, is the write the block's `}` makes (`spawnStmt`). What a task borrows, and
//! the place it writes, stays borrowed until the block's `}`, which the block's flow holds, as a
//! view's does what it lies in: a change, a move, or for `mut` and a write a read too, of it
//! meets it there (`borrowMet`), but for another `spawn`'s write to that place, made at the
//! same `}` (`atDest`); and in a loop of the block, a change anywhere in its body, on any
//! path, which the next pass makes while the task still borrows it (`loopBorrows`). The one
//! `mut` borrow in a loop is the item or the run of a `for x in mut xs` (`LocalDecl.loop.each`), borrowed for
//! its pass, with its list, which a read anywhere in the loop then meets too (`borrowItem`).
//!
//! A `lock m { … }` or `lock mut m { … }` (`lockStmt`) reads `m`, a mutex that a place
//! holds, and freezes that place for the block, as a loop does its list, with each name in
//! its index (`Frozen`), so nothing in the block changes or moves the mutex. Before the block
//! is checked, each mention of the place in it becomes a name (`Rename`), that of a local of
//! the block, its data, named as the place is written and found before the mutex
//! (`findLocal`), changed as a `mut` parameter is under `lock mut` only, and never moved out
//! (`LocalDecl.tasks.locked`), so a view of it is a view of a local of the block, as a narrowed
//! `?T` is read in place. A second `lock` of the same place inside the block is an error.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const threadWhy = @import("interfaces.zig").threadWhy;
const threadFix = @import("interfaces.zig").threadFix;
const Types = @import("types.zig").Types;
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const formatter = @import("../format.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const LocalDecl = @import("../checker.zig").Checker.LocalDecl;
const LoopFlow = @import("../checker.zig").Checker.LoopFlow;
const isRun = @import("../checker.zig").Checker.isRun;
const mutItem = @import("../checker.zig").Checker.mutItem;
const placeIn = @import("../checker.zig").Checker.placeIn;
const writable = @import("../checker.zig").Checker.writable;
const Flow = @import("flow.zig").Flow;
const slice_decl = @import("types.zig").slice_decl;
const State = @import("flow.zig").State;
const Path = @import("flow.zig").Path;
const timeLimited = @import("flow.zig").timeLimited;
const item_step = @import("flow.zig").item_step;
const isCancelCall = @import("habits/time.zig").isCancelCall;
const leave_fix = @import("habits/time.zig").leave_fix;
const isCopyWord = @import("helpers.zig").isCopyWord;
const isOneOf = @import("helpers.zig").isOneOf;
const startsWith = @import("helpers.zig").startsWith;
const stripParens = @import("helpers.zig").stripParens;
const ownMark = @import("helpers.zig").ownMark;
const Move = @import("moves.zig").Move;
const moveKey = @import("moves.zig").moveKey;
const never_wraps = @import("statements.zig").never_wraps;
const Modules = @import("tables.zig").Modules;
const Signature = @import("tables.zig").Signature;
const sameModule = @import("tables.zig").sameModule;
const views = @import("views.zig");
const TaskBorrow = views.TaskBorrow;
const Within = views.Within;

/// What `Checker` holds about the `spawn` being checked: `c.spawn`.
pub const CheckerState = struct {
    /// The `spawn`, or the `try spawn`, that may stand in the statement being checked (see
    /// `spawnAt`); the call it checked (see `spawnCall`); and, while the line around it is
    /// checked, the place it writes at the `}`, whose uses there meet no borrow, since the
    /// write is made once every task has ended.
    at: ?SpawnAt = null,
    out: ?SpawnOut = null,
    dest: ?struct { path: Path, gi: u32 } = null,
    /// The call of a `spawn` being checked: the arguments written `own x`, each the `x`,
    /// which the task keeps, and what they move into, for a message (see `spawnCall`).
    give: ?struct { args: []const *const ast.Expr, words: []const u32, into: []const u8, call: *const ast.Expr } = null,
    /// The call of the `spawn` being checked, as `f(args)` checks it: an array literal it
    /// is given for a read-only slice owns its items, as the task keeps it past the line.
    call: ?*const ast.Expr = null,
    /// Every change to a place checked so far, in order, for a `spawn` in a loop, whose
    /// task borrows what any change in the loop's body makes in the next pass (see
    /// `loopBorrows`).
    /// A change through the item of a `for x in mut xs` or a writable `let` is logged as
    /// one to what it lies in, `path`, written `shown`; `through` the item of the `for x in mut xs`
    /// at that offset (see `TaskBorrow.through`).
    /// With `write`, the place a `spawn` on the line writes at the `}` of the block whose
    /// group is that local, which meets no borrow of that block's.
    change_log: std.ArrayList(struct { path: Path, at: u32, how: ?[]const u8, shown: ?[]const u8 = null, through: ?u32 = null, write: ?u32 = null }) = .empty,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .give = .unchanged, // `spawnCall` restores it
        .call = .unchanged, // `spawnCall` restores it
        .at = .unchanged, // `spawnStmt` restores it
        .out = .unchanged, // `spawnStmt` restores it
        .dest = .unchanged, // `spawnStmt` and `spawnCall` restore it
        .change_log = .grown,
    };
};

/// What a `Checker.LocalDecl` holds about a local of a `taskgroup` or a `lock`: `l.tasks`.
pub const LocalState = struct {
    /// A `taskgroup` block, open until its `}` (see `taskGroupStmt`). Its flow's `borrows`
    /// are what its tasks borrow, and the places they write.
    group: ?GroupDecl = null,
    /// The data of a mutex in the block of a `lock`, named as the mutex is written:
    /// a place changed as a `mut` parameter is, under `lock mut` only, never moved out
    /// (see `lockStmt`).
    locked: ?Locked = null,
    /// The local of a `lock` that unlocks its mutex at every exit from the block, as a
    /// drop does: no name a program can write (see `lockStmt`).
    lock: ?C.LockKind = null,
    /// Channel ends in this local's initializer (see `bindEnds`). The move checker says
    /// which ones are still held; a write makes the initializer cease to be evidence.
    ends: []const EndHold = &.{},
};

/// The `lock` whose data a local is: its offset, and that of its `mut`, if it has
/// one.
const Locked = struct { at: u32, mut: ?u32 };

const GroupDecl = struct {
    /// The capability its header names, as written, for a fix.
    cap: []const u8,
    /// The number of loops around its block.
    loops: usize,
    body: []const ast.Stmt,
    enclosing: usize,
    /// The line of its `}`, once its block has ended.
    end_line: ?u32 = null,
    /// Rejected `group name(cap) {` syntax: the name is retained so that
    /// `name.wait_all(cap)` gets one too.
    old: bool = false,
    /// The distinct errors its `try spawn`s can pass on at the `}`. A function
    /// can only pass on its own error type; a test can report any type.
    errors: std.ArrayList(Type) = .empty,
};

/// Inside the block of a `lock` of `place`, each mention of the place is the data the
/// mutex holds (design/concurrency.md, Mutexes), as a test for null narrows a `?T` in
/// place: walking the block (`ast.walk`) makes each a name, `name`, the data's local in it, and adds
/// each mention to `out`. A mention is an expression the formatter would write as the
/// place is written, at any depth, in nested blocks and anonymous functions too.
const Rename = struct {
    place: *const ast.Expr,
    name: []const u8,
    arena: Allocator,
    out: *std.ArrayList(*const ast.Expr),

    pub fn expr(r: Rename, e: *const ast.Expr) error{OutOfMemory}!void {
        if (formatter.sameExpr(e, r.place)) {
            // Parentheses around the place stay, around the name.
            const inner = e.stripParens();
            @constCast(inner).kind = .{ .name = r.name };
            try r.out.append(r.arena, inner);
            return;
        }
        try e.children(r);
    }
};

/// The first call in an index of the place `e`, as `next()` in `ms[next()]`, with the
/// index it is in; `in_index` is the index `e` lies in, null for none.
fn indexCall(e: *const ast.Expr, in_index: ?*const ast.Expr) ?struct { call: *const ast.Expr, index: *const ast.Expr } {
    switch (e.kind) {
        .call, .path_call, .method_call => if (in_index) |x| return .{ .call = e, .index = x },
        else => {},
    }
    return switch (e.kind) {
        .paren, .borrow_mut, .give, .@"try" => |inner| indexCall(inner, in_index),
        .field => |f| indexCall(f.object, in_index),
        .index => |x| indexCall(x.object, in_index) orelse indexCall(x.index, in_index orelse e),
        .unary => |u| indexCall(u.operand, in_index),
        .binary => |b| indexCall(b.lhs, in_index) orelse indexCall(b.rhs, in_index),
        else => null,
    };
}

/// Adds each name in an index of the place `e`, as `i` in `ms[i]` or `ms[i + 1].count`, to
/// `out`: `in_index` while inside one.
fn indexNames(arena: Allocator, e: *const ast.Expr, in_index: bool, out: *std.ArrayList(*const ast.Expr)) error{OutOfMemory}!void {
    switch (e.kind) {
        .name => if (in_index) try out.append(arena, e),
        .paren, .borrow_mut, .give, .@"try" => |inner| try indexNames(arena, inner, in_index, out),
        .field => |f| try indexNames(arena, f.object, in_index, out),
        .index => |x| {
            try indexNames(arena, x.object, in_index, out);
            try indexNames(arena, x.index, true, out);
        },
        .unary => |u| try indexNames(arena, u.operand, in_index, out),
        .binary => |b| {
            try indexNames(arena, b.lhs, in_index, out);
            try indexNames(arena, b.rhs, in_index, out);
        },
        .method_call => |call| {
            try indexNames(arena, call.object, in_index, out);
            for (call.args) |a| try indexNames(arena, a, in_index, out);
        },
        .call => |call| for (call.args) |a| try indexNames(arena, a, in_index, out),
        .path_call => |call| for (call.args) |a| try indexNames(arena, a, in_index, out),
        else => {},
    }
}

// Mutexes (design/concurrency.md, Mutexes).

/// Reports `arg`, at `at`, borrowed by a task of the block whose group is local `gi` and
/// lying in local `i`, when that is the data a `lock` inside the block gives: the `lock`
/// unlocks before the block's `}`, which the task's borrow lasts to. Returns whether it
/// did.
fn lockedBorrow(c: *Checker, at: u32, i: u32, arg: []const u8, gi: u32) !bool {
    const l = c.locals.items[i];
    const k = l.tasks.locked orelse return false;
    const g = c.locals.items[gi];
    const lies = if (std.mem.eql(u8, arg, l.name)) try c.print("`{s}` is", .{arg}) else try c.print("`{s}` lies in `{s}`,", .{ arg, l.name });
    try c.report(at, "spawn-borrow", try c.print("{s} the data of a `lock`, which unlocks before the `}}` of {s}, and the task borrows it until that `}}`", .{ lies, try blockName(c, gi) }), try c.print("open the block inside the `lock`'s block, so that its tasks end first: `lock {s}{s} {{ taskgroup ({s}) {{ … }} }}`", .{ if (k.mut != null) "mut " else "", l.name, g.tasks.group.?.cap }));
    return true;
}

/// The fix that reaches the data of `m`, a mutex, by `lock`.
pub fn lockFix(c: *Checker, m: *const ast.Expr) ![]const u8 {
    const x = c.source(stripParens(m));
    return c.print("write `lock {s} {{ … }}` to read, or `lock mut {s} {{ … }}` to change: inside the block `{s}` is the data", .{ x, x, x });
}

/// Reports `l`, the data of a bare `lock`, which only reads it, changed at `at`: it
/// can't `what`.
pub fn lockRead(c: *Checker, at: u32, l: LocalDecl, what: []const u8) !void {
    try c.report(at, "lock-read", try c.print("`{s}` is the data of the `lock` on line {d}, which only reads it, so it can't {s}", .{ l.name, l.line, what }), try c.print("write `lock mut {s} {{` on line {d}, which may change it", .{ l.name, l.line }));
}

/// `lock m { … }` or `lock mut m { … }`: `m`, a `std::Mutex<T>` or a
/// `std::ReadWriteMutex<T>` that a local holds, or a part of one, is borrowed read-only
/// for the block, which can't change or move it, nor what holds it, nor a name in its
/// index (see `endViews`). In the block, each mention of `m` is its data (`Rename`), a
/// local of the block named as `m` is written, a place changed as a `mut` parameter is,
/// under `lock mut` only, and never moved out. The mutex can't be named there: a use
/// of it as one has the error its type gives, with a note naming the `lock`. Another
/// `lock` of the same mutex inside the block doesn't compile: the task would wait for
/// itself. A local of no name a program can write, `lock`, unlocks at every exit from
/// the block, as a drop does. Null after an error, its block checked all the same.
pub fn lockStmt(c: *Checker, l: ast.Lock) !?C.Stmt {
    var ok = true;
    const m_e = stripParens(l.mutex);
    const text_ = c.source(m_e);
    const word = if (l.mut != null) "lock mut" else "lock";
    // The mutex of a `lock` around this one, which is its data here.
    if (m_e.kind == .name) for (c.locks.items) |held| if (std.mem.eql(u8, held.data, m_e.kind.name)) {
        const fix = if (l.mut != null and !held.mut)
            try c.print("remove this `lock`, and write `lock mut {s} {{` on line {d}: inside its block `{s}` is the data already", .{ text_, c.lineOf(held.at), text_ })
        else
            try c.print("remove this `lock`: inside the block of the `lock` on line {d}, `{s}` is the data already", .{ c.lineOf(held.at), text_ });
        try c.report(l.start, "lock-twice", try c.print("`{s}` is locked already, by the `lock` on line {d} around this one, and a task that locks a mutex it holds would wait for itself", .{ text_, c.lineOf(held.at) }), fix);
        // The block is checked as the fix leaves it: a `lock mut` inside a bare `lock`
        // changes the data as the outer one, made `lock mut`, would.
        const data = c.findLocal(m_e.kind.name);
        const widen = l.mut != null and !held.mut and data != null and c.locals.items[data.?].tasks.locked != null;
        if (widen) c.locals.items[data.?].tasks.locked.?.mut = l.mut;
        var out: std.ArrayList(C.Stmt) = .empty;
        _ = try c.statements(l.body.stmts, &out);
        if (widen) c.locals.items[data.?].tasks.locked.?.mut = null;
        return null;
    };
    const v = try c.expr(m_e, null);
    const found = if (v.type == .err) null else c.table.list.mutexOf(v.type);
    if (v.type == .err) {
        ok = false;
    } else if (found == null) {
        const t = try c.tn(v.type);
        try c.report(l.mutex.start, "lock-type", try c.print("`lock` reaches the data of a `std::Mutex` or a `std::ReadWriteMutex`, and `{s}` is {f}", .{ text_, diag.an(t) }), try c.print("keep the value in a `std::Mutex<{s}>`, made with `std::Mutex<{s}>.new(value)`, and lock that; a value that tasks only read needs no lock", .{ t, t }));
        ok = false;
    }
    const p = try c.pathOf(m_e);
    if (found != null and p.local == null) {
        try c.report(l.mutex.start, "lock-place", try c.print("`{s}` is a mutex that nothing names, which no other task can reach, dropped at the end of the statement", .{text_}), try c.print("name it first, `let m = {s}`, share it with the tasks that change its data, and lock it there: `{s} m {{`", .{ text_, word }));
        ok = false;
    }
    // A call in an index: the `lock` makes it once, and each mention of the place in the
    // block, the same data, would call nothing, as a narrowed `?T` is never a call.
    if (found != null and p.local != null) if (indexCall(m_e, null)) |at| {
        const x = at.index.kind.index;
        const src = c.src.text;
        try c.report(at.call.start, "lock-place", try c.print("`{s}` is a call in the index of `{s}`, which the `lock` makes once: a mention of `{s}` in the block is the same data, and calls nothing", .{ c.source(at.call), text_, text_ }), try c.print("copy the index into a `let` before the `lock`, and index with that: `let k = {s}`, then `{s} {s}k{s} {{`", .{ c.source(x.index), word, src[m_e.start..x.index.start], src[x.index.end..m_e.end] }));
        ok = false;
    };
    // A list's item is any of its items: two may be two mutexes, which a panic tells
    // apart when they are one.
    const exact = for (p.fields) |f| {
        if (std.mem.eql(u8, f, item_step)) break false;
    } else true;
    if (ok and exact) for (c.locks.items) |held| if (held.path.eql(p)) {
        try c.report(l.start, "lock-twice", try c.print("`{s}` is locked already, by the `lock` on line {d} around this one, and a task that locks a mutex it holds would wait for itself", .{ text_, c.lineOf(held.at) }), try c.print("remove this `lock`: inside the block of the `lock` on line {d}, `{s}` is the data already", .{ c.lineOf(held.at), held.data }));
        ok = false;
        break;
    };
    // The mutex, what it lies in when it is a view or a writable `let`, and each
    // name in an index, so that every mention of it reaches the same data.
    const frozen = c.loop.frozen.items.len;
    defer c.loop.frozen.shrinkRetainingCapacity(frozen);
    if (p.local) |i| {
        try c.loop.frozen.append(c.arena, .{ .path = p, .list = text_, .at = l.start, .over = .mutex });
        const held = if (c.locals.items[i].once) c.viewsHere(i) else c.locals.items[i].views.holds;
        for (held) |w| if (w == .place) try c.loop.frozen.append(c.arena, .{ .path = w.place, .list = text_, .at = l.start, .over = .mutex, .held = true });
        var names: std.ArrayList(*const ast.Expr) = .empty;
        try indexNames(c.arena, m_e, false, &names);
        for (names.items) |n| {
            const np = try c.pathOf(n);
            if (np.local != null) try c.loop.frozen.append(c.arena, .{ .path = np, .list = text_, .at = l.start, .over = .mutex, .index = true });
        }
    }
    // Each mention of the place in the block is the data.
    var mentions: std.ArrayList(*const ast.Expr) = .empty;
    if (p.local != null) try ast.walk(l.body, Rename{ .place = m_e, .name = text_, .arena = c.arena, .out = &mentions });
    // Only a mutex that a name holds is locked: a `lock` of anything else, as a name
    // that isn't declared, had its error, and one inside its block has its own.
    const locks = found != null and p.local != null;
    if (locks) try c.locks.append(c.arena, .{ .path = p, .at = l.start, .data = text_, .mut = l.mut != null, .field = if (ok and m_e.kind == .field) m_e.kind.field.name.text else null });
    defer if (locks) {
        _ = c.locks.pop();
    };
    // The block, with the lock and the data its first locals.
    const scope = c.locals.items.len;
    const outer = c.block_start;
    c.block_start = scope;
    defer c.block_start = outer;
    const notes = c.flow.notes.items.len;
    const hold: u32 = @intCast(c.locals.items.len);
    const kind: C.LockKind = if (found == null or !found.?.rw) .mutex else if (l.mut != null) .write else .read;
    try c.appendLocal(.{ .name = try c.print("{d}lock", .{hold}), .type = .void, .start = l.start, .line = c.lineOf(l.start), .mutable = false, .param = false, .hidden = true, .reads = 1, .tasks = .{ .lock = kind }, .block_start = scope });
    var item: ?u32 = null;
    if (p.local != null) {
        item = @intCast(c.locals.items.len);
        try c.appendLocal(.{
            .name = text_,
            .type = if (found) |f| f.item else .err,
            .start = m_e.start,
            .line = c.lineOf(l.start),
            .mutable = true,
            .param = false,
            .mut_param = true,
            .tasks = .{ .locked = .{ .at = l.start, .mut = l.mut } },
            .in_unreachable_code = c.unreachable_code,
            .block_start = scope,
        });
    }
    const diags = c.diags.items.items.len;
    var out: std.ArrayList(C.Stmt) = .empty;
    _ = try c.statements(l.body.stmts, &out);
    if (item) |k| try mutexNamed(c, diags, mentions.items, c.locals.items[k]);
    try c.unfinished(scope, l.body.end, .end);
    c.closeScope(scope);
    c.flow.notes.shrinkRetainingCapacity(notes);
    if (!ok) return null;
    if (l.mut != null) c.noteIndirectWrite(p.local.?);
    return .{ .lock = .{ .hold = hold, .item = item.?, .mutex = v, .state = found.?.state, .value = found.?.value, .read_only = l.mut == null, .body = out.items, .loc = c.loc(l.start), .end = c.loc(l.body.end) } };
}

/// After the block of a `lock`, whose data is `data`: each error from `diags` on in it
/// that takes a mention of the place, `mentions`, for the mutex gets a note that the
/// mention is the data there: one at the mention that asks for a mutex, as `f(m)` where
/// `f` takes one, or one at the name of a function or a field after it, as `m.unlock()`.
fn mutexNamed(c: *Checker, diags: usize, mentions: []const *const ast.Expr, data: LocalDecl) !void {
    if (mentions.len == 0) return;
    for (c.diags.items.items[diags..]) |*d| {
        if (d.warning or d.detail != null or !std.mem.eql(u8, d.file, c.src.name)) continue;
        const asks = std.mem.indexOf(u8, d.message, "`std::Mutex<") != null or std.mem.indexOf(u8, d.message, "`std::ReadWriteMutex<") != null;
        const after = for ([_][]const u8{ "unknown-function", "unknown-field", "no-field", "private-field" }) |name| {
            if (std.mem.eql(u8, d.name, name)) break true;
        } else false;
        for (mentions) |x| {
            const at = c.src.lineCol(x.start);
            const end = at.col + (x.end - x.start);
            if (d.line != at.line or !((asks and d.col == at.col) or (after and d.col > end and d.col <= end + 2))) continue;
            d.detail = try c.print("  note: inside the block of the `lock` on line {d}, `{s}` is the data, {f}, and not the mutex, which the block can't name\n", .{ data.line, data.name, diag.an(try c.tn(data.type)) });
            break;
        }
    }
}

// Blocks and tasks. A `taskgroup` block is a local of its own,
// which no name reaches, open until its `}` (`taskGroupStmt`). A `spawn` belongs to the
// innermost open one (`innerBlock`), and stands in one of four places on its line
// (`spawnAt`); the line is checked as written, the spawned call giving a `task_result`
// (`spawnCall`), and its place or receiver is borrowed by the block until the `}`, where
// the result is written (`spawnStmt`).

/// The text that names the block in local `gi` in a message: "the `taskgroup` on line 4".
pub fn blockName(c: *Checker, gi: u32) ![]const u8 {
    return c.print("the `taskgroup` on line {d}", .{c.locals.items[gi].line});
}

/// Check the limit in the enclosing scope, before the group borrows its capability.
fn taskGroupLimit(c: *Checker, n: *const ast.Expr) !*C.Expr {
    const v = try c.expr(n, .usize);
    if (v.type == .err) return v;
    if (v.type != .usize) {
        const fix = if (v.type.isInt())
            try c.print("use a `usize`, as in `limit: usize({s})` if that count fits", .{c.source(n)})
        else
            "write a positive count of type `usize`, as in `limit: 8`";
        try c.report(n.start, "taskgroup-limit", try c.print("the `taskgroup` limit must be a `usize`, not {f}", .{diag.an(try c.tn(v.type))}), fix);
        return c.err_expr;
    }
    const inner = stripParens(n);
    if (inner.kind == .int and inner.kind.int.c == null and inner.kind.int.magnitude == 0) {
        try c.report(n.start, "taskgroup-limit", "the `taskgroup` limit is zero, so no task could run", "use a positive limit, as in `limit: 1`, or omit `limit:` to run without a group cap");
        return c.err_expr;
    }
    return v;
}

/// `taskgroup (cap, limit: n) { … }`: the capability is a name in scope. A block in which a
/// `try spawn` stands returns, at its `}`, the error of the first such task that failed.
/// Null after an error, its block checked all the same.
pub fn taskGroupStmt(c: *Checker, g: ast.TaskGroup) !?C.Stmt {
    var ok = true;
    const cap_e = stripParens(g.cap);
    const cap_text = if (cap_e.kind == .name) cap_e.kind.name else "io";
    var cap = c.err_expr;
    var cpu = false;
    if (cap_e.kind == .bad) {
        ok = false;
    } else if (cap_e.kind != .name) {
        // Provisional: the header holds a name, never an expression.
        const derives_cpu = cap_e.kind == .method_call and std.mem.eql(u8, cap_e.kind.method_call.name.text, "cpu");
        if (!derives_cpu) try c.argAlone(g.cap);
        const name = if (derives_cpu) try c.freshCpu() else "io_x";
        try c.report(g.cap.start, "taskgroup-header", try c.print("a `taskgroup`'s header names the capability its tasks run on, and `{s}` is an expression", .{c.source(g.cap)}), try c.print("bind it on a line of its own before the block, as `let {s} = {s}`, and name it: `taskgroup ({s}) {{`", .{ name, c.source(g.cap), name }));
        ok = false;
    } else {
        const v = try c.expr(cap_e, null);
        if (v.type == .err) {
            ok = false;
        } else if (c.table.list.capability(v.type) == null) {
            const fix = if (c.table.list.isTestingWorld(v.type)) make: {
                const name = try c.freshNamed("io_sim");
                break :make try c.print("bind `let {s}: std::Io = {s}.io()` before the block, then write `taskgroup ({s}) {{`", .{ name, cap_text, name });
            } else "write `taskgroup (io) {` with `io: std::Io` among the function's parameters, or `taskgroup (cpu) {` with `cpu: std::Cpu`";
            try c.report(g.cap.start, "taskgroup-header", try c.print("`{s}` is {f}, and a block's tasks run on a capability: `io`, a `std::Io`, where each task gets a thread, or `cpu`, a `std::Cpu`, where they share a pool", .{ cap_text, diag.an(try c.tn(v.type)) }), fix);
            ok = false;
        } else {
            cpu = c.table.list.capability(v.type) == .cpu;
            cap = try c.coerce(v, Type.ofNamed(c.table.stdType("std::Capability").?));
        }
    }
    const limit = if (g.limit) |n| try taskGroupLimit(c, n) else null;
    if (limit) |n| ok = ok and n.type != .err;
    // Keep the name of a rejected `group name(cap)` to diagnose `name.wait_all(cap)`.
    const i: u32 = if (g.old) |name| try c.declare(name, .void, false, .local) else blk: {
        const k: u32 = @intCast(c.locals.items.len);
        try c.appendLocal(.{ .name = try c.print("{d}taskgroup", .{k}), .type = .void, .start = g.start, .line = c.lineOf(g.start), .mutable = false, .param = false, .block_start = c.block_start });
        break :blk k;
    };
    c.locals.items[i].tasks.group = .{ .cap = cap_text, .loops = c.loop.flows.items.len, .body = g.body.stmts, .enclosing = c.block_start, .old = g.old != null };
    c.locals.items[i].line = c.lineOf(g.start);
    c.locals.items[i].reads = 1;
    // The block runs its tasks on the header's capability until the `}`: the block borrows
    // it from the `{`, read-only, as a task does a `spawn`'s argument.
    if (cap.type != .err) {
        var borrows: std.ArrayList(TaskBorrow) = .empty;
        for (try c.withinOf(cap_e)) |w| if (w == .place and w.place.local != null)
            try borrows.append(c.arena, .{ .path = w.place, .at = g.start, .task = "", .arg = cap_text, .mut = false, .header = true });
        // A narrowed `io` runs on the world of the `io` it was made from.
        for (c.narrowedOf(cap_e)) |w| try borrows.append(c.arena, .{ .path = w.place, .at = g.start, .task = "", .arg = cap_text, .mut = false, .header = true, .narrowed = true });
        c.locals.items[i].flow.borrows = borrows.items;
    }
    const body = try c.block(g.body);
    const l = &c.locals.items[i];
    l.hidden = true;
    l.tasks.group.?.end_line = c.lineOf(g.body.end);
    if (!ok or g.old != null) return null;
    // The error of the first task under `try` that failed leaves at the `}`.
    var fail: ?*C.Expr = null;
    const errors = l.tasks.group.?.errors.items;
    if (errors.len != 0) {
        const ret: ?Type = if (c.sig) |sig| sig.ret else null;
        if (ret == null) for (errors) |err| try c.formatted(err);
        const failed = try c.new(Type.errorUnion(.void, errors[0]), .group_error);
        fail = try c.new(.void, .{ .@"try" = .{ .operand = failed, .ret = ret, .loc = c.loc(g.body.end) } });
    }
    return .{ .group = .{ .local = i, .cpu = cpu, .cap = cap, .limit = limit, .loc = c.loc(g.start), .body = body, .end = c.loc(g.body.end), .fail = fail, .errors = errors } };
}

/// The open block a `spawn` here belongs to, by its local: the innermost.
pub fn innerBlock(c: *Checker) ?u32 {
    var i = c.locals.items.len;
    while (i > 0) {
        i -= 1;
        const l = c.locals.items[i];
        if (l.tasks.group != null and !l.hidden) return @intCast(i);
    }
    return null;
}

/// The open block of a rejected named group, by its local, when it names one.
pub fn groupNamed(c: *Checker, e: *const ast.Expr) ?u32 {
    const x = stripParens(e);
    if (x.kind != .name) return null;
    const i = c.findLocal(x.kind.name) orelse return null;
    return if (c.locals.items[i].tasks.group != null) i else null;
}

/// Reports `name.wait_all(…)`, `e`, or any other call on a rejected named group, or a
/// `wait_all` on a name that is no local: the `}` waits, and writes each result to its
/// place. `k` is the group's local, if there is one.
pub fn noWaitAll(c: *Checker, e: *const ast.Expr, k: ?u32) !void {
    const call = e.kind.method_call;
    for (call.args) |a| try c.argAlone(a);
    if (isCancelCall(call.name.text)) {
        try c.report(call.name.start, "taskgroup-form", try c.print("there is no `{s}.{s}()`: a `taskgroup` block is no value, and leaving it before the `}}` cancels the tasks still at work; the first task under `try` that fails cancels the rest", .{ c.source(stripParens(call.object)), call.name.text }), leave_fix);
        return;
    }
    const name = c.source(stripParens(call.object));
    const message = if (std.mem.eql(u8, call.name.text, "wait_all"))
        try c.print("there is no `{s}.wait_all`: the `}}` of a `taskgroup` waits for its tasks, and writes each task's result to its place, declared above the block", .{name})
    else
        try c.print("`{s}` is no value with functions: a `taskgroup` block is no value, its `}}` waits for its tasks, and each result goes to a place", .{name});
    _ = k;
    try c.report(e.start, "taskgroup-form", message, "remove it: declare the results above the block, as `var results = List<T>.new()`, write `results->push(spawn f(x))` in it, `try spawn` for an error of the function's own type, and use `results` after its `}`; a single result is `let r: T` above and `r = spawn f(x)`");
}

/// Reports the block in local `k` reached, at `at`, by a `spawn` inside an anonymous
/// function inside its block (provisional: the stricter side), when it is. The
/// function's body is a body of its own, which the block doesn't show, and its caller
/// may call it any number of times.
fn blockCaptured(c: *Checker, k: u32, at: u32) !bool {
    if (!c.locals.items[k].anon.capture) return false;
    try c.report(at, "spawn-outside", try c.print("this anonymous function can't start a task of {s}, around the body it is written in: a `spawn` stands in the block itself", .{try blockName(c, k)}), "write the loop in place, in the block, so its `spawn` stands there: `for x in xs { spawn f(x) }`");
    return true;
}

/// Reports a `spawn` at `at` inside a `hold` opened within the block whose group is local
/// `gi`: the `hold` lets go before the block's `}`, which the task runs until. Returns whether it did.
fn spawnInHold(c: *Checker, gi: u32, at: u32) !bool {
    for (c.locals.items[gi + 1 ..]) |l| {
        if (!l.held.open) continue;
        const held = l.held.hold.?;
        try c.report(at, "spawn-in-hold", try c.print("this task runs until the `}}` of {s}, and the `hold` on line {d}, inside it, lets go before that `}}`", .{ try blockName(c, gi), l.line }), try c.print("open the `taskgroup` inside the `hold`, so its tasks end first: `hold {s} {{ taskgroup ({s}) {{ … }} }}`", .{ held, c.locals.items[gi].tasks.group.?.cap }));
        return true;
    }
    return false;
}

/// A `spawn` where it may stand, in the statement being checked (see `spawnAt`).
const SpawnAt = struct {
    /// The `spawn`, or the `try` before it.
    e: *const ast.Expr,
    spawn: *const ast.Expr,
    place: enum { line, assign, method },
};

/// The `spawn` of `e`, `spawn f()` or `try spawn f()`, if it is one.
pub fn spawnOf(e: *const ast.Expr) ?*const ast.Expr {
    if (e.kind == .spawn) return e;
    if (e.kind == .@"try" and e.kind.@"try".kind == .spawn) return e.kind.@"try";
    return null;
}

/// Where a `spawn` may stand in statement `s` (design/concurrency.md, Starting a task): alone on its line,
/// after `try` if any; the value of `p =` or `p op=`; the only argument of a method call.
pub fn spawnAt(s: ast.Stmt) ?SpawnAt {
    switch (s) {
        .expr => |e| {
            if (spawnOf(e)) |x| return .{ .e = e, .spawn = x, .place = .line };
            if (e.kind == .method_call and e.kind.method_call.args.len == 1) {
                const a = e.kind.method_call.args[0];
                if (spawnOf(a)) |x| return .{ .e = a, .spawn = x, .place = .method };
            }
        },
        .assign => |a| if (spawnOf(a.value)) |x| return .{ .e = a.value, .spawn = x, .place = .assign },
        else => {},
    }
    return null;
}

/// The innermost loop, of those from `first` on in `loop.flows`, in which `=` to `target`
/// may write one place in two passes; null if each pass of each writes another item.
/// That is so for a loop whose own counter, or index of `for i, x in xs`, indexes
/// `target` as written (`out[i]`, `grid[i][j]`, `out[usize(i)]`), since neither changes
/// in a pass and a conversion that loses a value fails (provisional: the stricter side,
/// so `out[i + 1]` is refused too).
fn samePlaceLoop(c: *Checker, target: *const ast.Expr, first: usize) ?usize {
    var k = c.loop.flows.items.len;
    while (k > first) {
        k -= 1;
        if (!indexedBy(c, target, k)) return k;
    }
    return null;
}

/// Whether an index of `place`, as written, is loop `k`'s counter (see `samePlaceLoop`).
fn indexedBy(c: *Checker, place: *const ast.Expr, k: usize) bool {
    const counter = loopCounter(c, k) orelse return false;
    var e = stripParens(place);
    while (e.kind == .field or e.kind == .index) : (e = stripParens(switch (e.kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        else => unreachable,
    })) {
        if (e.kind != .index) continue;
        var index = stripParens(e.kind.index.index);
        if (index.kind == .call and std.mem.eql(u8, index.kind.call.callee.text, "usize") and index.kind.call.args.len == 1)
            index = stripParens(index.kind.call.args[0]);
        if (index.kind == .name and c.findLocal(index.kind.name) == counter) return true;
    }
    return false;
}

/// The local that is the own counter of loop `k` of `loop.flows`, or the index of its
/// `for i, x in xs`, if it has one: neither can be assigned.
fn loopCounter(c: *Checker, k: usize) ?u32 {
    const loop = c.loop.flows.items[k];
    // Its header declares it after the `for`, before the check of the loop starts (see
    // `LoopFlow.locals`).
    var i = loop.locals;
    while (i > 0) {
        i -= 1;
        const l = c.locals.items[i];
        if (l.start < loop.at) return null;
        if (!l.hidden and (l.loop.counter != null or (l.loop.item != null and l.loop.role == .index))) return @intCast(i);
    }
    return null;
}

/// A `spawn`'s call, checked (see `spawnCall`), waiting for its statement to be checked.
const SpawnOut = struct {
    gi: u32,
    at: u32,
    call: C.Call,
    given: []const bool,
    caps: []const bool,
    borrows: []const TaskBorrow,
    /// The call's result, `try` aside; null for nothing.
    ret: ?Type,
    fails: bool,
    callee: []const u8,
    /// Each argument as written.
    written: []const *ast.Expr,
};

/// Checks statement `s`, whose `spawn` stands at `at`: the call, then the line around
/// it, whose place or receiver is borrowed by the block until the `}`, where its write is
/// made. Null after an error.
pub fn spawnStmt(c: *Checker, s: ast.Stmt, at: SpawnAt) !?C.Stmt {
    const call_e = at.spawn.kind.spawn;
    const gi = innerBlock(c) orelse {
        try taskArgsAlone(c, call_e);
        try c.report(at.spawn.start, "spawn-outside", "`spawn` runs its call on a task of the `taskgroup` block around it, and this line is in none", "open a block around it, `taskgroup (io) {`, whose `}` waits for its tasks; a function that needs tasks opens a block of its own");
        return null;
    };
    if (try blockCaptured(c, gi, at.spawn.start) or try spawnInHold(c, gi, at.spawn.start)) {
        try taskArgsAlone(c, call_e);
        return null;
    }
    if (c.locals.items[gi].tasks.group.?.old) {
        try taskArgsAlone(c, call_e);
        return null;
    }
    const outer_at = c.spawn.at;
    const outer_out = c.spawn.out;
    const outer_dest = c.spawn.dest;
    defer {
        c.spawn.at = outer_at;
        c.spawn.out = outer_out;
        c.spawn.dest = outer_dest;
    }
    c.spawn.at = at;
    c.spawn.out = null;
    c.spawn.dest = null;
    const bname = try blockName(c, gi);
    const g = c.locals.items[gi].tasks.group.?;
    // The place the result is written to, as written.
    const target: ?*const ast.Expr = switch (at.place) {
        .line => null,
        .assign => s.assign.target,
        .method => s.expr.kind.method_call.object,
    };
    var dest: ?Path = null;
    if (target) |t| {
        const p = try c.pathOf(t);
        dest = p;
        if (p.local) |li| if (li > gi) {
            try taskArgsAlone(c, call_e);
            const l = c.locals.items[li];
            const what = if (l.tasks.locked != null) try c.print("`{s}` is the data of a `lock` inside {s}, which unlocks before the `}}`", .{ l.name, bname }) else try c.print("`{s}` is declared inside {s}", .{ l.name, bname });
            // A `var` starts with a value; a `let` declared with its type alone is
            // assigned once, by `=`.
            const fix = if (l.tasks.locked) |k|
                try c.print("open the block inside the `lock`'s block, so that its `}}` writes `{s}` before the `lock` unlocks: `lock {s}{s} {{ taskgroup ({s}) {{ … }} }}`", .{ p.text, if (k.mut != null) "mut " else "", l.name, g.cap })
            else if (l.loop.each != null and l.loop.each.?.distinct and l.loop.item != null and !isRun(l))
                try c.print("reach the item through its list, declared above the block: loop over the indexes, `for i in 0..<{s}.len() {{`, and write `{s}[i]` where `{s}` stood", .{ l.loop.item.?, l.loop.item.?, if (t.wholeWrite() != null) c.source(t) else l.name })
            else if (at.place == .assign and s.assign.op == null and l.type != .err)
                try c.print("declare it above the block, `let {s}: {s}`, and use it after the `}}`", .{ l.name, try c.tn(l.type) })
            else
                try c.print("move the declaration of `{s}`, with its starting value, above the block, and use it after the `}}`", .{l.name});
            try c.report(t.start, "spawn-place", try c.print("{s}, and a task's result is written at the `}}`, where `{s}` is gone", .{ what, l.name }), fix);
            return null;
        };
        // `=` in a loop of the block: the last pass's write would win, unless each
        // pass writes another item.
        if (at.place == .assign and s.assign.op == null and c.loop.flows.items.len > g.loops and p.local != null) {
            if (samePlaceLoop(c, t, g.loops)) |k| {
                try taskArgsAlone(c, call_e);
                const line = c.lineOf(c.loop.flows.items[k].at);
                const push = try c.print("collect the results in a list declared above the block, `results->push({s})`, and use it after the `}}`", .{c.source(at.e)});
                const top = stripParens(t);
                if (top.kind == .index) {
                    // Another item each pass: the loop's own counter as the last index,
                    // if the indexes before it cover every other loop.
                    const object = top.kind.index.object;
                    const rest = for (g.loops..c.loop.flows.items.len) |o| {
                        if (o != k and !indexedBy(c, object, o)) break false;
                    } else true;
                    const fix = if (!rest) push else if (loopCounter(c, k)) |li| own: {
                        const l = c.locals.items[li];
                        const index = if (l.type == .usize) l.name else try c.print("usize({s})", .{l.name});
                        break :own try c.print("{s}; or write `{s}[{s}]`, indexed by the loop's own counter", .{ push, c.source(object), index });
                    } else try c.print("{s}; or loop over a range and index the item by its counter, `for i in 0..<n {{ {s}[i] = … }}`", .{ push, c.source(object) });
                    try c.report(t.start, "spawn-place", try c.print("this `spawn` is in the loop on line {d}, inside {s}, and no index of `{s}` is that loop's own range counter or list index, so one item may be written in more than one pass, at the `}}`, and the last write would win", .{ line, bname, p.text }), fix);
                } else try c.report(t.start, "spawn-place", try c.print("this `spawn` is in the loop on line {d}, inside {s}, so `{s}` would be written once for each pass, at the `}}`, and the last write would win", .{ line, bname, p.text }), push);
                return null;
            }
        }
        c.spawn.dest = .{ .path = p, .gi = gi };
    }
    const checked: C.Stmt = switch (at.place) {
        .line => line: {
            const v = try c.exprAny(at.e, null);
            const out = c.spawn.out orelse return null;
            if (v.type == .err) return null;
            const gives = if (out.ret) |r| r else Type.void;
            if (out.fails and gives.isUnion() and gives.unionValue() != .void) {
                try c.report(at.spawn.start, "spawn-result", try c.print("`{s}` gives {f} when it doesn't fail, and a `spawn` alone on its line writes it nowhere", .{ out.callee, diag.an(try c.tn(gives.unionValue())) }), try c.print("write it to a place declared above the block, `let r: {s}`, as `r = {s}`, or into a list, `results->push({s})`", .{ try c.tn(gives.unionValue()), c.source(at.e), c.source(at.e) }));
                return null;
            }
            if (!out.fails and gives.isUnion()) {
                const fix = if (gives.unionValue() == .void)
                    try c.print("write `try {s}`, which returns the error at the `}}` and cancels the other tasks; or keep it in a place declared above the block, `let r: {s}`, as `r = {s}`, and test its error after the `}}`", .{ c.source(at.e), try c.tn(gives), c.source(at.e) })
                else
                    try c.print("write it to a place declared above the block, `p = try {s}`, or `p = {s}` for a `p` of type `{s}`, and test its error after the `}}`", .{ c.source(at.e), c.source(at.e), try c.tn(gives) });
                try c.report(at.spawn.start, "spawn-result", try c.print("`{s}` returns {f}, and a `spawn` alone on its line would lose {s}", .{ out.callee, diag.an(try c.tn(gives)), if (gives.unionValue() == .void) "its error" else "its result and its error" }), fix);
                return null;
            }
            if (!out.fails and gives != .void) {
                try c.report(at.spawn.start, "spawn-result", try c.print("`{s}` returns {f}, and a `spawn` alone on its line would lose it", .{ out.callee, diag.an(try c.tn(gives)) }), try c.print("write it to a place declared above the block, `let r: {s}`, as `r = {s}`, or into a list, `results->push({s})`", .{ try c.tn(gives), c.source(at.e), c.source(at.e) }));
                return null;
            }
            break :line .{ .call = out.call };
        },
        .assign => assign: {
            const w = try c.checkAssign(s.assign);
            if (c.spawn.out == null) return null;
            break :assign w orelse return null;
        },
        .method => method: {
            const e = s.expr;
            const m = e.kind.method_call;
            const r = try c.methodCall(e) orelse return null;
            if (c.spawn.out == null) return null;
            const write_fix = try c.print("write the result to a place declared above the block, `p = {s}`, and call `{s}` with `p` after the `}}`", .{ c.source(at.e), c.source(e)[0 .. m.name.start + m.name.text.len - e.start] });
            switch (r) {
                .value => {
                    try c.report(m.name.start, "spawn-place", try c.print("`{s}` gives a value, and a result is written at the `}}` only by a method that gives nothing", .{c.source(e)[0 .. m.name.start + m.name.text.len - e.start]}), write_fix);
                    return null;
                },
                .call => |checked| {
                    const sig = c.table.sigAt(checked.func).*;
                    if (sig.ret != null) {
                        const ret = try c.callRet(checked);
                        try c.report(m.name.start, "spawn-place", try c.print("`{s}` returns {f}, and at the `}}` it would go nowhere: a result is written at the `}}` by a method that gives nothing", .{ try c.named(sig), diag.an(try c.tn(ret orelse .void)) }), write_fix);
                        return null;
                    }
                    if (!m.arrow or checked.args.len == 0 or checked.args[0].kind != .ref) {
                        try c.report(m.name.start, "spawn-place", try c.print("`{s}` changes nothing it is called on, so a result given to it at the `}}` would go nowhere", .{try c.named(sig)}), write_fix);
                        return null;
                    }
                    break :method .{ .call = checked };
                },
            }
        },
    };
    const out = c.spawn.out.?;
    // A place among its own call's arguments: `x = spawn f(x)`.
    if (dest) |d| if (d.local != null) for (out.written) |a| {
        const inner = if (a.kind == .give) a.kind.give else if (a.kind == .borrow_mut) a.kind.borrow_mut else a;
        const p = try c.pathOf(inner);
        if (p.local == null or !(p.holds(d) or d.holds(p))) continue;
        try c.report(a.start, "spawn-place", try c.print("`{s}` is given to the task, and is also the place its result is written to at the `}}`", .{c.source(inner)}), try c.print("write the result to another place, declared above the block, and assign `{s}` from it after the `}}`", .{d.text}));
        return null;
    };
    // The indexes on the way to the place, evaluated here into the record.
    var slots: std.ArrayList(*C.Expr) = .empty;
    var write: ?*const C.Stmt = null;
    if (at.place != .line) {
        const w = try c.arena.create(C.Stmt);
        w.* = switch (checked) {
            .assign => |a| .{ .assign = blk: {
                var x = a;
                x.path = try slotted(c, a.path, &slots);
                break :blk x;
            } },
            .call => |call| .{ .call = blk: {
                var x = call;
                x.args = try c.arena.dupe(*C.Expr, call.args);
                const r = call.args[0].kind.ref;
                const path = try slotted(c, r.path, &slots);
                x.args[0] = try c.new(call.args[0].type, .{ .ref = .{ .local = r.local, .path = path } });
                break :blk x;
            } },
            else => unreachable,
        };
        write = w;
    }
    // What the task borrows, and the place, from here on this path, until the `}`; and
    // in a loop of the block, in the next pass too, so a change anywhere in the loop's
    // body, on any path, meets it once the loop is checked (see `loopEnd`). A place in
    // the item of a loop is borrowed for its pass, so a task borrows it again only in a
    // loop inside that one.
    var borrows = std.ArrayList(TaskBorrow).fromOwnedSlice(try c.arena.dupe(TaskBorrow, out.borrows));
    if (dest) |d| if (d.local != null) try borrows.append(c.arena, .{ .path = d, .at = at.spawn.start, .task = c.source(call_e), .arg = d.text, .mut = true, .write = true });
    // A writable `let` names a place in another value, which is borrowed with it: a
    // change to that value would change, or drop, what the task changes or the `}`
    // writes.
    for (0..borrows.items.len) |k| {
        const ln = borrows.items[k];
        if (!ln.mut) continue;
        const li = ln.path.local orelse continue;
        if (!writable(c.locals.items[li])) continue;
        for (c.locals.items[li].views.holds) |h| if (h == .place and h.place.local != null) {
            var held = ln;
            held.path = h.place;
            try borrows.append(c.arena, held);
        };
    }
    for (borrows.items) |ln| {
        const depth = if (ln.item_loop) |il| il + 1 else g.loops;
        if (depth >= c.loop.flows.items.len) continue;
        const lf = &c.loop.flows.items[depth];
        const BlockBorrow = @typeInfo(@TypeOf(lf.borrows)).pointer.child;
        lf.borrows = try std.mem.concat(c.arena, BlockBorrow, &.{ lf.borrows, &.{BlockBorrow{ .group = bname, .gi = gi, .borrow = ln }} });
    }
    const l = &c.locals.items[gi];
    l.flow.borrows = try std.mem.concat(c.arena, TaskBorrow, &.{ l.flow.borrows, borrows.items });
    var task_call = out.call;
    if (c.table.export_facts) task_call.facts_result = out.ret;
    return .{ .spawn = .{ .group = gi, .call = task_call, .given = out.given, .caps = out.caps, .loc = c.loc(at.spawn.start), .fails = out.fails, .write = write, .slots = slots.items } };
}

/// `path`, the steps to a place a `spawn` writes at the `}`, with each index a
/// `task_slot`, its value added to `slots`.
fn slotted(c: *Checker, path: []const C.Step, slots: *std.ArrayList(*C.Expr)) ![]const C.Step {
    const out = try c.arena.dupe(C.Step, path);
    for (out) |*step| if (step.* == .index) {
        var ix = step.index;
        try slots.append(c.arena, ix.index);
        ix.index = try c.new(ix.index.type, .{ .task_slot = @intCast(slots.items.len - 1) });
        step.* = .{ .index = ix };
    };
    return out;
}

/// Reports `e`, a `spawn` or a `try spawn`, where none may stand. `e` is checked as the
/// call alone.
pub fn misplacedSpawn(c: *Checker, e: *const ast.Expr) !*C.Expr {
    const sp = spawnOf(e).?;
    try taskArgsAlone(c, sp.kind.spawn);
    if (c.spawn.at != null) {
        try c.report(sp.start, "spawn-place", "a line starts one task: this is its second `spawn`", "write each `spawn` on a line of its own, its result to a place of its own");
        return c.err_expr;
    }
    try c.report(sp.start, "spawn-place", "a `spawn` stands alone on its line, after `p =` or `p op=` for a place declared above the block, or as the only argument of a `->` method that gives nothing, as `results->push(spawn f(x))`: its result is written there at the `}`", try c.print("write the result to a place declared above the block, `p = {s}`, and use `p` after the `}}`", .{c.source(e)}));
    return c.err_expr;
}

/// Reports each argument of the `spawn` line's call `checked`, written `written`, and the
/// call's result and error, of `ret`, that has no `std::AnyThread`: the task runs on another
/// thread, and a C library may tie an object to the thread that made it (design/
/// concurrency.md, Starting a task). Borrowed or given, read-only or `mut`, each is a use there.
/// False when one is reported.
fn anyThread(c: *Checker, checked: C.Call, written: []const *ast.Expr, x_call: *const ast.Expr, callee: []const u8, ret: ?Type) !bool {
    var ok = true;
    for (checked.args, 0..) |a, j| {
        // `null` carries nothing.
        if (a.type == .err or a.kind == .null) continue;
        // A value borrowed as an interface is the value's type's to judge.
        const t = if (a.kind == .dyn) a.kind.dyn.operand.type else a.type;
        const b = c.table.list.threadBound(t) orelse continue;
        // `std`'s own pointers count as what they point to, as in its types.
        if (b == .pointer and c.src.in_std) continue;
        const w: ?*const ast.Expr = if (j < written.len) written[j] else null;
        const at = if (w) |v| v.start else x_call.start;
        const inner = if (w) |v| stripParens(switch (v.kind) {
            .borrow_mut => |x| x,
            .give => |x| x,
            else => v,
        }) else x_call;
        const x = c.source(inner);
        const message = switch (b) {
            .param => |p| try c.print("`{s}` {s} {f} and goes to another task here, which runs on another thread: {s}", .{ x, if (t.base() == p) "is" else "holds", diag.an(try c.tn(p)), try threadWhy(c.diags, c.table.list, t, b, c.src) }),
            .pointer => |p| if (t.base() == p)
                try c.print("`{s}` is a raw pointer, {f}, and goes to another task here, which runs on another thread: what it points to may be tied to the thread that made it", .{ x, diag.an(try c.tn(p)) })
            else
                try c.print("`{s}` holds a raw pointer, {f}, and goes to another task here, which runs on another thread: what it points to may be tied to the thread that made it", .{ x, diag.an(try c.tn(p)) }),
            else => try c.print("`{s}` goes to another task here, which runs on another thread, and {s}: a C library may tie an object to the thread that made it", .{ x, try threadWhy(c.diags, c.table.list, t, b, c.src) }),
        };
        try c.report(at, "thread-bound", message, try spawnThreadFix(c, b));
        ok = false;
    }
    const r = ret orelse return ok;
    const parts = [_]struct { t: Type, what: []const u8 }{
        .{ .t = if (r.isUnion()) r.unionValue() else r, .what = "result" },
        .{ .t = if (r.isUnion()) r.unionError() else .void, .what = "error" },
    };
    for (parts) |part| {
        if (part.t == .void or part.t == .err) continue;
        const b = c.table.list.threadBound(part.t) orelse continue;
        try c.report(x_call.start, "thread-bound", try c.print("`{s}`'s {s}, {f}, comes back from another task here, which ran on another thread, and {s}", .{ callee, part.what, diag.an(try c.tn(part.t)), try threadWhy(c.diags, c.table.list, part.t, b, c.src) }), try spawnThreadFix(c, b));
        ok = false;
    }
    return ok;
}

/// The fix for a value on a `spawn` line that stays on its thread, `b`: of the body's own
/// type parameter, its constraint written in the function's header.
fn spawnThreadFix(c: *Checker, b: Types.ThreadBound) ![]const u8 {
    if (b == .param) if (c.sig) |sig| {
        const name = try c.tn(b.param);
        if (sig.owner == null and std.mem.indexOfScalar(Type, sig.type_params, b.param) != null) return c.print("write `fn {s}<{s}: std::AnyThread>(…)`, so its callers give a type that may go to another thread", .{ sig.short, name });
    };
    return threadFix(c.diags, c.table.list, b, c.src);
}

/// Reports `let x = spawn f()`, the local's declaration `l`, whose value is `e`: `x`
/// would end at the `}`, where the value arrives.
pub fn spawnLocal(c: *Checker, l: ast.Local, e: *const ast.Expr) !void {
    const sp = spawnOf(e).?;
    // The call alone, for the type the fix declares.
    const v = try c.exprAny(sp.kind.spawn, null);
    var t: Type = v.type;
    if (e.kind == .@"try" and t.isUnion()) t = t.unionValue();
    const ty = if (t == .err or t == .void) "T" else try c.tn(t);
    if (innerBlock(c) == null) {
        try c.report(sp.start, "spawn-outside", "`spawn` runs its call on a task of the `taskgroup` block around it, and this line is in none", "open a block around it, `taskgroup (io) {`, whose `}` waits for its tasks; a function that needs tasks opens a block of its own");
        return;
    }
    try c.report(sp.start, "spawn-place", try c.print("`{s}` would be declared in the block and end at its `}}`, where the task's result is written", .{l.name.text}), try c.print("declare it above the block with its type, `{s} {s}: {s}`, and write `{s} = {s}` here", .{ if (l.mutable) "var" else "let", l.name.text, ty, l.name.text, c.source(e) }));
}

/// The call of a `spawn`, `e`, which `try_` passes the error of up, as `f(args)`
/// checks it: inside its block, a call of a declared function, never giving a view.
/// Each argument moves in, is written `own x`, which the task keeps, is plain data or a
/// declared function, copied, or is borrowed until the block's `}`: a capability, or what
/// lies in something declared outside the block (see `TaskBorrow`): a change or a move of
/// it is an error until the `}`, and with `mut` a read too (see `borrowMet`). Gives the
/// `task_result`, of the call's type, its value's with `try`; `spawn.out` holds the
/// rest for `spawnStmt`.
pub fn spawnCall(c: *Checker, sp: *const ast.Expr, try_: ?*const ast.Expr) !*C.Expr {
    const x_call = sp.kind.spawn;
    const gi = innerBlock(c).?;
    const bname = try blockName(c, gi);
    // The call's own arguments are no place the line writes.
    const dest = c.spawn.dest;
    c.spawn.dest = null;
    defer c.spawn.dest = dest;
    const g = c.locals.items[gi].tasks.group.?;
    var ok = true;
    // `spawn own f(x)`: `own` before a call reads as taking its result, which the task
    // gives to the line; the word goes before what the call takes.
    if (ownMark(x_call)) |w| {
        // The call goes unchecked, the words in it with it.
        try c.judgeWithin(w);
        const call = stripParens(w.kind.give);
        if (call.kind == .method_call and !call.kind.method_call.arrow) {
            const object = call.kind.method_call.object;
            const x = c.source(object);
            const written = try c.print("{s}(own {s}){s}", .{ c.src.text[w.kind.give.start..object.start], x, c.src.text[object.end..w.end] });
            try c.reportEdit(w.start, "own-call", try c.print("`own` before a call reads as taking its result, which the task gives to this line; a value the call takes with `own` is marked where it stands, `(own {s})` for the value it is called on", .{x}), .{ .start = w.start, .end = w.end, .text = written });
        } else {
            try c.reportEdit(w.start, "own-new", try c.print("`own` before a call reads as taking its result, which the task gives to this line, so nothing is given up: `own` stands before a name, a field or a binding whose value is taken", .{}), .{ .start = w.start, .end = w.end, .text = c.source(w.kind.give), .lead = "remove `own`: " });
        }
        return c.err_expr;
    }
    // The call as `f(args)` checks it, each `own x` read as `x`, which the task keeps.
    const e = try withoutGive(c, stripParens(x_call));
    defer c.spawn.give = null;
    const outer_call = c.spawn.call;
    c.spawn.call = e;
    defer c.spawn.call = outer_call;
    const declared_fix = "spawn a call of a declared function, by its name, as `spawn handle(x)`";
    // The call, and the argument each parameter is given, as written.
    var written: []const *ast.Expr = &.{};
    const checked: C.Call = switch (e.kind) {
        .call => |call| blk: {
            const callee = call.callee.text;
            if (c.findLocal(callee)) |j| {
                for (call.args) |a| try c.argAlone(a);
                const what = if (c.locals.items[j].param) "a parameter" else "a local";
                try c.report(call.callee.start, "spawn-callee", try c.print("`{s}` is {s} that holds a function value, and a task calls a declared function by its name, so the `spawn` line shows everything the task reaches", .{ callee, what }), declared_fix);
                return c.err_expr;
            }
            if (Type.fromName(callee) != null or c.namesType(callee)) {
                for (call.args) |a| try c.argAlone(a);
                try c.report(call.callee.start, "spawn-callee", try c.print("`{s}` makes a value, and a task is a call of a declared function", .{c.source(e)}), declared_fix);
                return c.err_expr;
            }
            written = call.args;
            break :blk try c.checkCall(e) orelse return c.err_expr;
        },
        .path_call => |call| blk: {
            // A C function: its pointer parameters borrow for a call on its line, and no
            // Kova signature says what the task would borrow until the `}`. The rejection
            // is provisional (design/concurrency.md, Starting a task).
            if (std.mem.eql(u8, call.module.text, "c")) {
                for (call.args) |a| try c.argAlone(a);
                const name = call.name.text;
                try c.report(e.start, "spawn-callee", try c.print("`c::{s}` is a C function, and a task runs a function declared in Kova, whose signature says what the task holds until the `}}`", .{name}), try c.print("declare a `fn` marked `#c(…)` whose body makes the C call, `c::{s}(…)`, and spawn a call of it, as `spawn f(…)`; use `#c(thread_bound)` if unsure", .{name}));
                return c.err_expr;
            }
            const m = try c.pathModule(e) orelse return c.err_expr;
            if (call.value or m == Modules.ptr) {
                try c.argAlone(e);
                try c.report(e.start, "spawn-callee", try c.print("`{s}` is no call of a declared function, which a task is", .{c.source(e)}), declared_fix);
                return c.err_expr;
            }
            written = call.args;
            break :blk try c.moduleCall(e, m) orelse return c.err_expr;
        },
        .method_call => |call| blk: {
            const method = if (isCopyWord(call.name.text)) null else try c.methodCall(e);
            const m = method orelse {
                if (isCopyWord(call.name.text)) try c.report(call.name.start, "spawn-callee", try c.print("`{s}` makes a copy here, and a task is a call of a declared function", .{c.source(e)}), declared_fix);
                return c.err_expr;
            };
            switch (m) {
                .call => |checked| {
                    const sig = c.table.sigAt(checked.func).*;
                    written = if (sig.on_value) try std.mem.concat(c.arena, *ast.Expr, &.{ &.{call.object}, call.args }) else call.args;
                    break :blk checked;
                },
                .value => {
                    try c.report(call.name.start, "spawn-callee", try c.print("`{s}` is worked out by the compiler, not a call of a declared function, so it can't run as a task", .{c.source(e)}), declared_fix);
                    return c.err_expr;
                },
            }
        },
        .anon => {
            try c.report(e.start, "spawn-callee", "an anonymous function can't run as a task: a task reaches only the arguments on its `spawn` line, and an anonymous function reads the names around it", "declare a function at the top level with its body, which takes what it reads as parameters, and spawn a call of it, as `spawn handle(x)`");
            return c.err_expr;
        },
        else => {
            try taskArgsAlone(c, x_call);
            try c.report(x_call.start, "spawn-callee", try c.print("a `spawn` runs a call of a declared function, and `{s}` is no call", .{c.source(x_call)}), "write the call after `spawn`, as `spawn f(x)`");
            return c.err_expr;
        },
    };
    const sig = c.table.sigAt(checked.func).*;
    const callee = try c.calleeName(x_call, checked);
    if (sig.view != null) {
        try c.report(x_call.start, "spawn-view", try c.print("`{s}` returns a view into its argument, which the task's result would outlive", .{callee}), "spawn a function that returns an owner, as one that returns `.clone()` of the view");
        return c.err_expr;
    }
    const ret = try c.callRet(checked);
    if (ret) |t| if (c.table.list.capability(t)) |cap| {
        try c.report(x_call.start, "spawn-capability", try c.print("`{s}` returns `{s}`, a capability that borrows its world and may keep the task's stop chain: it can't be a task result", .{ c.source(x_call), cap.typeName() }), "narrow the capability outside `spawn`, then pass it to the task by name; or narrow it in the task and return only the result of its work");
        return c.err_expr;
    };
    var borrows: std.ArrayList(TaskBorrow) = .empty;
    const given = try c.arena.alloc(bool, checked.args.len);
    @memset(given, false);
    const task = c.source(x_call);
    const sl: SpawnLine = .{ .start = sp.start, .call = x_call, .gi = gi, .block = bname };
    for (checked.args, sig.params, 0..) |a, p, j| {
        const w: ?*const ast.Expr = if (j < written.len) written[j] else null;
        const at = if (w) |v| v.start else x_call.start;
        const arg = if (w) |v| c.source(v) else p.name;
        // `own x` for a parameter that borrows, which has had any error of its own: the task
        // keeps it. For one that takes it with `own` the word marks the take, as at any call.
        if (w != null and isGiven(c, w.?) and !p.own) {
            given[j] = true;
            continue;
        }
        if (a.type == .err) continue;
        // A function value is plain data, copied, but an anonymous function, which a
        // parameter of a function type may hold, runs on the task that calls with it.
        // Borrowed with `mut`, it is a place the task changes, borrowed as any other.
        if (c.table.list.funcOf(p.type) != null or c.table.list.funcOf(a.type) != null) {
            const anon = a.kind == .anon or (a.kind == .local and c.locals.items[a.kind.local].anon.callback);
            if (anon) {
                const runs = try c.print("runs during the call it is passed to, on the task that makes that call, and `{s}` would run it on another task", .{callee});
                if (a.kind == .anon)
                    try c.report(at, "spawn-anonymous", try c.print("an anonymous function {s}", .{runs}), "declare a function at the top level with its body, which takes what it reads as parameters, and pass it by its name: the task is given a copy of a declared function")
                else
                    try c.report(at, "spawn-anonymous", try c.print("`{s}` may hold an anonymous function, which {s}", .{ arg, runs }), try c.print("take it with `own`, `{s}: own {s}`, which holds a declared function only, and the task is given a copy of it", .{ arg, try c.tn(c.locals.items[a.kind.local].type) }));
                ok = false;
            } else if (a.kind == .local) {
                // The task is given a copy of it: an `own` one is kept.
                c.ownKept(a.kind.local);
            }
            if (!p.mut) continue;
        }
        if (p.own) continue;
        if (p.mut) {
            // `mut x`, or the value a `->` call is made on; a slice of a place lies in it.
            const place = if (w) |v| (if (v.kind == .borrow_mut) v.kind.borrow_mut else v) else continue;
            var root = stripParens(place);
            while (root.kind == .slice) root = stripParens(root.kind.slice.object);
            const path = try c.pathOf(root);
            const ptext = c.source(stripParens(place));
            // A field C put off its alignment is borrowed as a copy, written back when the call
            // returns, which a task does after its line.
            if (a.kind == .ref and a.kind.ref.copied) {
                const cs = @import("c_structs.zig");
                const off = cs.offAlign(c, a.kind.ref.local, a.kind.ref.path).?;
                const y = try c.freshNamed(@import("pointers.zig").lastName(stripParens(place)));
                try c.report(at, "off-alignment", try c.print("`{s}` is a field C put off its alignment: {s}, and {f} is aligned to {d}, so it is borrowed as a copy, written back when a call returns, and a task changes it until the `}}`", .{ ptext, try cs.lies(c, off), diag.an(try c.tn(a.type)), off.need }), try c.print("copy it into a `var` above the block, pass that, and assign it back after the `}}`: `var {s} = {s}`, `mut {s}`, then `{s} = {s}`", .{ y, ptext, y, ptext, y }));
                ok = false;
                continue;
            }
            // The item or the run of a `for x in mut xs` in the block.
            if (path.local) |li| if (li > gi and mutItem(c.locals.items[li])) {
                if (!try borrowItem(c, sl, path, ptext, at, &borrows)) ok = false;
                continue;
            };
            if (path.local != null and path.local.? > gi) {
                if (try lockedBorrow(c, at, path.local.?, ptext, gi)) {
                    ok = false;
                    continue;
                }
                // The place a call hands out, made where it stands, inside the block.
                if (c.locals.items[path.local.?].binding) |b| if (b.stands) {
                    const named = try c.freshNamed(c.table.sigAt(b.call.?).short);
                    try c.report(at, "spawn-borrow", try c.print("`{s}` is the place `{s}` hands out, found inside {s}, and the task changes it until the `}}`: a place a task borrows with `mut` is found outside the block, where what it lies in stays borrowed until the task has ended", .{ b.subject, try c.named(c.table.sigAt(b.call.?).*), bname }), try c.print("name it above the block, `let {s} = mut {s}`, and give the task `{s}` instead", .{ named, b.subject, named }));
                    ok = false;
                    continue;
                };
                try c.report(at, "spawn-borrow", try c.print("`{s}` is declared inside {s}, and the task changes it until the `}}`: what a task borrows with `mut` lies in something declared outside the block, which the block reads once the task has ended", .{ c.locals.items[path.local.?].name, bname }), try c.print("declare `{s}` above the block, and read it after its `}}`; or have `{s}` take it with `own` and return it changed, written to a place declared above the block: `{s} = spawn …`", .{ c.locals.items[path.local.?].name, callee, c.locals.items[path.local.?].name }));
                ok = false;
                continue;
            }
            if (c.loop.flows.items.len > g.loops) {
                const loop_at = c.loop.flows.items[g.loops].at;
                // An item of a list, or a run of one, is borrowed each pass through `for x in mut xs`.
                const list = std.mem.findScalar(u8, ptext, '[');
                const fix = if (list) |b|
                    try c.print("loop over the items with `for x in mut {s} {{`, and spawn with `mut x`: the task of each pass borrows its own item; or over runs of them with `for part in mut {s}.chunks(n) {{`", .{ ptext[0..b], ptext[0..b] })
                else
                    try c.print("have `{s}` take it with `own` and return it changed, and collect the results in a list declared above the block, `results->push(spawn …)`; or spawn the task once, before the loop", .{callee});
                try c.report(at, "spawn-borrow", try c.print("this `spawn` is in the loop on line {d}, inside {s}, so in each pass one more task would borrow `{s}` with `mut`, and a place is changed by one task at a time", .{ c.lineOf(loop_at), bname, ptext }), fix);
                ok = false;
                continue;
            }
            if (path.local != null) try borrows.append(c.arena, .{ .path = path, .at = sp.start, .task = task, .arg = ptext, .mut = true, .slice = root != stripParens(place) });
            continue;
        }
        const t = a.type;
        if (c.table.list.capability(t) != null) {
            var v = a;
            while (true) switch (v.kind) {
                .upcast => |u| v = u.operand,
                .dyn => |d| v = d.operand,
                else => break,
            };
            // A capability argument must name a binding outside the group, not a call.
            if (v.kind == .call) {
                const fix = if (w != null and c.flow.sim_root.contains(w.?.stripParens())) fix: {
                    const io = try c.freshNamed("io_sim");
                    break :fix try c.print("bind the view above the block: `let {s}: std::Io = {s}`; pass `{s}` on the spawn line", .{ io, arg, io });
                } else if (c.table.list.capability(v.type) == .cpu) fix: {
                    const cpu = try c.freshCpu();
                    break :fix try c.print("narrow `cpu` inside the task, or bind it before the block: `let {s}: std::Cpu = {s}`; pass `{s}` on the spawn line", .{ cpu, arg, cpu });
                } else try c.print("narrow `io` inside the function the task runs, from the `io` it is given, where a time limit counts from the task's start: a function of your own around `{s}` if it is another's; or declare `let io_x = {s}` above the block, one for every task, and pass `io_x`", .{ callee, arg });
                try c.report(at, "spawn-capability", try c.print("`{s}` is made on the `spawn` line, and a capability a task is given outlives the task: it is declared outside the block", .{arg}), fix);
                ok = false;
                continue;
            }
            if (v.kind == .local and v.kind.local > gi) {
                // A limit for each task is made inside the function it runs
                // (design/effects.md, Effects): from the task's start, as a queued one's.
                const limited = c.table.list.isIo(v.type) and c.locals.items[v.kind.local].views.narrowed;
                const fix = if (limited)
                    try c.print("narrow `io` inside the function the task runs, from the `io` it is given, where a time limit counts from the task's start: a function of your own around `{s}` if it is another's; or declare `{s}` above the block, one for every task", .{ callee, arg })
                else
                    try c.print("declare `{s}` above the block", .{arg});
                try c.report(at, "spawn-capability", try c.print("`{s}` is declared inside {s}, and a capability a task is given outlives the task: it is declared outside the block", .{ arg, bname }), fix);
                ok = false;
            }
            // A local above the block is borrowed as any value: a `var` assigned in the
            // block would drop the narrowed `io` the task polls.
            if (v.kind != .local or v.kind.local > gi) continue;
        }
        // An interface value holds the address of what it is made of, which the task
        // would read where it lies: a copy, for plain data, a local of the block or a
        // value made on the line.
        if (a.kind == .dyn) {
            const of = a.kind.dyn.operand;
            const plain = c.isPlain(of.type);
            if (plain or !c.keptForTask(of, gi)) {
                try c.report(at, "not-built", try c.print("a task that borrows `{s}`, {f}, as {f} is not built yet", .{ arg, diag.an(try c.tn(of.type)), diag.an(try c.tn(t)) }), try c.print("have `{s}` take {f}{s}", .{ callee, diag.an(try c.tn(of.type)), if (plain) ", which the task is given a copy of" else "" }));
                ok = false;
                continue;
            }
        }
        if (a.kind != .dyn and c.isPlain(t)) continue;
        const v = w orelse continue;
        // The repair uses the type of the expression as written, not its implicit slice.
        const value_type = switch (a.kind) {
            .as_slice, .array_slice, .str_bytes => |of| of.type,
            else => a.type,
        };
        // A method's receiver, `shelf` in `spawn shelf.len()`, takes no `own`.
        const receiver: ?Receiver = if (j == 0 and sig.on_value and e.kind == .method_call) .{ .func = checked.func, .type = value_type } else null;
        if (!try borrowedByTask(c, .{ .expr = v, .type = value_type, .param = p.type, .receiver = receiver }, sl, &borrows)) ok = false;
    }
    if (!try anyThread(c, checked, written, x_call, callee, ret)) ok = false;
    // `try spawn`: the error leaves at the `}`, as the function's own.
    var gives: Type = ret orelse .void;
    if (try_) |te| {
        if (!gives.isUnion()) {
            try c.report(te.start, "try-operand", try c.print("`{s}` returns {s}, which holds no error, so there is nothing for `try` to pass up", .{ callee, if (ret) |r| try c.print("{f}", .{diag.an(try c.tn(r))}) else "nothing" }), try c.print("remove `try`: `spawn {s}`", .{c.source(x_call)}));
            return c.err_expr;
        }
        if (c.sig) |s| {
            if (s.ret == .err) return c.err_expr;
            const r = s.ret orelse .void;
            if (!r.isUnion()) {
                const has = if (s.ret) |x| try c.print("{f}, which holds no error", .{diag.an(try c.tn(x))}) else "nothing";
                try c.report(te.start, "try-outside", try c.print("`{s}` returns {s}, so `try spawn` can't pass an error up from it", .{ try c.named(s), has }), try c.print("make it return a value or an error, `{s}`; or keep the whole result, {f}, in a place declared above the block, without `try`, and test its error after the `}}`", .{ try c.tn(Type.errorUnion(r.base(), gives.unionError())), diag.an(try c.tn(gives)) }));
                return c.err_expr;
            }
            if (r.unionError() != gives.unionError()) {
                try c.report(te.start, "try-wrap", try c.print("`{s}` may fail with {f}, but `{s}` returns errors of `{s}`, {s}", .{ callee, diag.an(try c.tn(gives.unionError())), try c.named(s), try c.tn(r.unionError()), never_wraps }), try c.print("keep the whole result, {f}, in a place declared above the block, without `try`, and wrap its error after the `}}`; or spawn a function of your own that calls `{s}` and wraps it", .{ diag.an(try c.tn(gives)), callee }));
                return c.err_expr;
            }
        }
        const errors = &c.locals.items[gi].tasks.group.?.errors;
        if (std.mem.indexOfScalar(Type, errors.items, gives.unionError()) == null)
            try errors.append(c.arena, gives.unionError());
        gives = gives.unionValue();
    }
    // A call that gives nothing, under `try` an error alone, has nothing to write.
    if (c.spawn.at.?.place != .line and gives == .void) {
        try c.report(sp.start, "spawn-result", try c.print("`{s}` gives {s}, so there is no result to write at the `}}`", .{ callee, if (try_ != null) "nothing but its error, which `try` passes up" else "nothing" }), try c.print("write `{s}spawn {s}` on a line of its own", .{ if (try_ != null) "try " else "", c.source(x_call) }));
        return c.err_expr;
    }
    if (!ok) return c.err_expr;
    // Each capability reaches the task narrowed by the block.
    const caps = try c.arena.alloc(bool, checked.args.len);
    for (caps, checked.args) |*is, a| is.* = c.table.list.capability(a.type) != null;
    c.spawn.out = .{ .gi = gi, .at = sp.start, .call = checked, .given = given, .caps = caps, .borrows = borrows.items, .ret = ret, .fails = try_ != null, .callee = callee, .written = try c.arena.dupe(*ast.Expr, written) };
    return c.new(gives, .{ .task_result = .{ .value = try_ != null } });
}

/// The `spawn` being checked, for what its task borrows (see `borrowItem`, `borrowedByTask`):
/// its offset, its call as written, and its block, by its local and as a message names it.
const SpawnLine = struct { start: u32, call: *const ast.Expr, gi: u32, block: []const u8 };

/// Records in `borrows` the place at `path`, written `ptext` at `at`, in the item or the
/// run of a `for x in mut xs` inside the block of `spawn` `x`, which its task borrows with `mut`: borrowed
/// with the list it lies in until the block's `}`, the item for its pass
/// only. That loop is the outermost of the block, and the `spawn` is in no loop inside
/// it, so each item is borrowed once (design/concurrency.md, Starting a task). Reports any
/// other, and returns false.
fn borrowItem(c: *Checker, x: SpawnLine, path: Path, ptext: []const u8, at: u32, borrows: *std.ArrayList(TaskBorrow)) !bool {
    const gi = x.gi;
    const l = c.locals.items[path.local.?];
    const it = l.loop.each.?;
    if (!it.distinct) {
        try c.report(at, "spawn-borrow", try c.print("`{s}` is a writable iterator item, and the iterator may yield it again while the task still borrows it", .{ptext}), "open the `taskgroup` inside the iterator loop, so its `}` waits for each pass's tasks");
        return false;
    }
    const name = x.block;
    const what = if (it.run) "run" else "item";
    const header = try c.print("for {s} in mut {s}", .{ l.name, l.loop.item.? });
    const for_line = c.lineOf(c.loop.flows.items[it.loop].at);
    const g = c.locals.items[gi].tasks.group.?;
    if (it.loop != g.loops) {
        const outer = c.lineOf(c.loop.flows.items[g.loops].at);
        try c.report(at, "spawn-borrow", try c.print("`{s}` is borrowed with `mut` from `{s}` on line {d}, inside the loop on line {d} in {s}: in the next pass of that loop one more task borrows each {s} again, while the task of the pass before still changes it", .{ ptext, header, for_line, outer, name, what }), try c.print("open the `taskgroup` inside the loop on line {d}, around `{s}`, so its `}}` waits for the tasks of each pass", .{ outer, header }));
        return false;
    }
    if (c.loop.flows.items.len > it.loop + 1) {
        const inner = c.lineOf(c.loop.flows.items[it.loop + 1].at);
        try c.report(at, "spawn-borrow", try c.print("this `spawn` is in the loop on line {d}, inside `{s}` on line {d}, so in each of its passes one more task would borrow `{s}` with `mut`, and a place is changed by one task at a time", .{ inner, header, for_line, ptext }), try c.print("move the `spawn` out of the loop on line {d}, into the body of `{s}`, so each {s} is borrowed by one task", .{ inner, header, what }));
        return false;
    }
    // A list that is no place has had its error.
    const li = it.list.local orelse return false;
    const list = c.locals.items[li];
    if (li > gi) {
        try c.report(at, "spawn-borrow", try c.print("`{s}` lies in `{s}`, which is declared inside {s}, and the task changes it until the `}}`: what a task borrows with `mut` lies in something declared outside the block, which the block reads once the task has ended", .{ ptext, list.name, name }), try c.print("declare `{s}` above the block, and read it after its `}}`", .{list.name}));
        return false;
    }
    const task = c.source(x.call);
    try borrows.append(c.arena, .{ .path = path, .at = x.start, .task = task, .arg = ptext, .mut = true, .item_loop = it.loop });
    try borrows.append(c.arena, .{ .path = it.list, .at = x.start, .task = task, .arg = ptext, .mut = true, .through = c.loop.flows.items[it.loop].at });
    return true;
}

/// For a borrow of what a narrowed `io` was made from, the end of the error's message
/// that says so: ", and `io_t` is narrowed from `io_sim`, whose world it runs on".
fn narrowedFrom(c: *Checker, ln: TaskBorrow) ![]const u8 {
    if (!ln.narrowed) return "";
    return c.print(", and `{s}` is narrowed from `{s}`, whose world it runs on", .{ ln.arg, ln.path.text });
}

/// The fix of a change, `how`, to what a narrowed `io`, borrowed by a block's tasks, was made
/// from: before the block it would meet the narrowed `io` itself.
fn narrowedFix(c: *Checker, ln: TaskBorrow, how: ?[]const u8) ![]const u8 {
    const moved = how != null and std.mem.startsWith(u8, how.?, "moved");
    return c.print("{s} after the `}}` of the block, where its tasks have ended, and below the last read of `{s}`", .{ if (moved) "move it" else "make the change", ln.arg });
}

/// The value a read-only method of a `spawn` is called on: the method, and the value's
/// type, before any conversion to the method's (a `List` to a slice).
const Receiver = struct { func: u32, type: Type };

/// The fix for `arg`, the value read-only method `r.func` of a `spawn` in `block` is called
/// on, which takes no `own`, declared inside the block, in local `owner`,
/// or a value nothing names: declare it above the block, or spawn a method that takes its
/// receiver with `own`, which `moved` moves into (`arg`, or a copy of an item or a view;
/// null when it has none); for a type of another module, which has no methods of this
/// one, a function. The `own` one only for a type that, or a value it holds, implements
/// `std::Cleanup` (`holdsCleanup`): one that only reads a receiver of another type gets
/// `unused-own`, whose fix borrows it again.
fn receiverFix(c: *Checker, r: Receiver, arg: []const u8, moved: ?[]const u8, owner: ?[]const u8, block: []const u8) ![]const u8 {
    const sig = c.table.sigAt(r.func).*;
    const above = if (owner) |o| try c.print("declare `{s}` above {s}, and the task borrows it", .{ o, block }) else try c.print("make it above {s}, in a local the task borrows", .{block});
    const m = moved orelse return above;
    if (!try c.holdsCleanup(r.type)) return above;
    const own = if (sameModule(c.src, sig.src))
        try c.print("spawn a method that takes its receiver with `own`, as `fn ({s}: own {s}).{s}({s})` does", .{ sig.params[0].name, try c.tn(sig.params[0].type), sig.short, if (sig.params.len > 1) "…" else "" })
    else
        try c.print("spawn a function of your own that takes it with `own` and calls `{s}` on it", .{sig.short});
    if (std.mem.eql(u8, m, arg)) return c.print("{s}; or {s}, and `{s}` moves into the task", .{ above, own, arg });
    return c.print("{s}; or {s}, and a copy, `{s}`, moves into the task", .{ above, own, m });
}

const TaskArg = struct { expr: *const ast.Expr, type: Type, param: Type, receiver: ?Receiver };

/// A borrow can't outlive its backing. Give the task an owner, not a move out of a view
/// or an item. A view with no usable copy needs backing that lives past the `taskgroup`.
fn shortTaskBorrow(c: *Checker, task_arg: TaskArg, block: []const u8, backing: Within) !void {
    const v = task_arg.expr;
    const t = task_arg.type;
    const receiver = task_arg.receiver;
    const inner = stripParens(v);
    const arg = c.source(inner);
    const owner = if (backing == .place) c.locals.items[backing.place.local.?].name else null;
    const view = c.viewIn(inner, t) != null or views.throughItem(inner) or
        (backing == .place and !(try c.pathOf(inner)).eql(backing.place));
    const message = switch (backing) {
        .place => msg: {
            const lies = if (std.mem.eql(u8, owner.?, arg)) try c.print("`{s}` is", .{arg}) else try c.print("`{s}` lies in `{s}`, which is", .{ arg, owner.? });
            break :msg try c.print("{s} declared inside {s}, and the task borrows it until the `}}`: what a task borrows lies in something declared outside the block, which outlives the task", .{ lies, block });
        },
        .temp => try c.print("`{s}` is {s} dropped at the end of this line, and the task would borrow it until the `}}` of {s}", .{ arg, if (view) "a view of a temporary" else "a value that nothing names,", block }),
        .copy => |of| if (view)
            try c.print("`{s}` borrows a copy of the unaligned field `{s}`, dropped at the end of this line, and the task would borrow it until the `}}` of {s}", .{ arg, of, block })
        else
            try c.print("`{s}` is read as a copy, as C put it off its alignment, which nothing names, dropped at the end of this line, and the task would borrow it until the `}}` of {s}", .{ arg, block }),
        .static => unreachable,
    };
    const code = "spawn-borrow";
    if (view) {
        const operand = if (inner.kind == .@"try") try c.print("({s})", .{arg}) else arg;
        // A slice clone is a List: the task can keep it for a direct slice parameter.
        const ts = c.table.list;
        const copy_fits = !ts.isSlice(t) or ts.isSlice(task_arg.param);
        const copy = if (c.moves(t) and copy_fits) try c.copyOf(operand, t) else null;
        if (receiver == null) if (copy) |text| return c.reportEdit(v.start, code, message, .{
            .start = v.start,
            .end = v.end,
            .text = try c.print("own {s}", .{text}),
            .lead = "give the task a copy of its own, which it drops when it ends: ",
        });
        if (owner != null and copy != null) if (receiver) |r| {
            return c.report(v.start, code, message, try receiverFix(c, r, arg, copy, owner, block));
        };
        const bind = switch (backing) {
            .place => try c.print("declare `{s}`", .{owner.?}),
            .copy => |of| try c.print("bind a copy of `{s}` to a local", .{of}),
            .temp => |of| if (std.mem.eql(u8, of, arg)) "bind the backing owner to a local" else try c.print("bind `{s}` to a local", .{of}),
            .static => unreachable,
        };
        return c.report(v.start, code, message, try c.print("{s} before {s} and borrow from that local, if moving the binding preserves evaluation order and which values are made; otherwise bind it on the `spawn` path and open the group after the binding in that scope, if the tasks can join there", .{ bind, block }));
    }
    if (receiver) |r| return c.report(v.start, code, message, try receiverFix(c, r, arg, arg, owner, block));
    // The error of a result moves out of a local only (`error-temp`): bind the result first.
    if (backing == .temp and inner.kind == .field and std.mem.eql(u8, inner.kind.field.name.text, "error")) {
        const got = try c.freshNamed("got");
        return c.report(v.start, code, message, try c.print("bind the result first, `let {s} = {s}`, and give the task its error: `own {s}.error`", .{ got, try c.letText(stripParens(inner.kind.field.object)), got }));
    }
    return c.report(v.start, code, message, try c.print("give the task a value of its own, which it drops when it ends: `own {s}`", .{arg}));
}

/// Records in `borrows` what `v`, an argument of `spawn` `x` its task borrows read-only,
/// lies in, borrowed until the `}` of its block: something declared
/// outside the block, or a constant. Reports a value declared inside the block, or a
/// value nothing names, which the task would outlive, and returns false.
fn borrowedByTask(c: *Checker, task_arg: TaskArg, x: SpawnLine, borrows: *std.ArrayList(TaskBorrow)) !bool {
    const v = task_arg.expr;
    const gi = x.gi;
    const name = x.block;
    const inner = stripParens(v);
    const arg = c.source(inner);
    if (inner.kind == .name) if (c.findLocal(inner.kind.name)) |i| {
        const item = c.locals.items[i];
        if (item.loop.literal_item) {
            const copy = if (c.table.list.sliceItem(item.type) == null) try c.copyOf(arg, item.type) else null;
            const fix = if (copy) |text_| (if (task_arg.receiver == null)
                try c.print("give the task a copy of its own: `own {s}`", .{text_})
            else
                try c.print("spawn a function that takes a copy of the item, with `own {s}` as its argument", .{text_})) else "keep the read in the loop body, or have the task take a value it can own instead";
            try c.report(v.start, "spawn-borrow", try c.print("`{s}` is an item borrowed from the loop's array literal; the task would keep borrowing it until the `}}` of {s}", .{ arg, name }), fix);
            return false;
        }
    };
    const ws = try c.withinOf(v);
    for (ws) |w| switch (w) {
        .place => |p| {
            const i = p.local.?;
            if (i <= gi) {
                try borrows.append(c.arena, .{
                    .path = p,
                    .at = x.start,
                    .task = c.source(x.call),
                    .arg = arg,
                    .mut = false,
                    .arg_site = if (task_arg.receiver == null) .{ .start = inner.start, .repeated = for (c.loop.flows.items) |loop| {
                        if (i < loop.locals) break true;
                    } else false } else null,
                });
                continue;
            }
            // The item or the run of a `for x in mut xs`: borrowed for its pass, with the items of
            // the list it lies in, which is declared outside the block or has had its error.
            if (c.locals.items[i].loop.each) |it| if (it.mut and it.distinct and it.list.local != null and it.list.local.? <= gi) {
                try borrows.append(c.arena, .{ .path = p, .at = x.start, .task = c.source(x.call), .arg = arg, .mut = false, .item_loop = it.loop });
                for (c.locals.items[i].views.holds) |h| if (h == .place) try borrows.append(c.arena, .{ .path = h.place, .at = x.start, .task = c.source(x.call), .arg = arg, .mut = false, .through = c.loop.flows.items[it.loop].at });
                continue;
            };
            if (try lockedBorrow(c, v.start, i, arg, gi)) return false;
            try shortTaskBorrow(c, task_arg, name, w);
            return false;
        },
        // A constant, or a literal: its bytes outlive every task.
        .static => {},
        .temp, .copy => {
            try shortTaskBorrow(c, task_arg, name, w);
            return false;
        },
    };
    // A narrowed capability borrows the world it runs on. The world is also declared
    // outside the block: the capability can't outlive it (`bindNarrowed`).
    for (c.narrowedOf(v)) |w| try borrows.append(c.arena, .{ .path = w.place, .at = x.start, .task = c.source(x.call), .arg = arg, .mut = false, .narrowed = true });
    return true;
}

/// Reports each change checked in the loop `loop`, on any path, to what a `spawn` in
/// it borrows: the next pass makes it while the task a pass before spawned still borrows
/// it. One after the `spawn` on its path has had its error (see `borrowMet`).
pub fn loopBorrows(c: *Checker, loop: LoopFlow) !void {
    if (loop.borrows.len == 0) return;
    for (c.spawn.change_log.items[loop.changes..]) |ch| for (loop.borrows) |ln| {
        // A `spawn`'s write is made at its block's `}`, once that block's tasks have ended.
        if (ch.write != null and ch.write == ln.gi) continue;
        // A read meets only what is borrowed with `mut`.
        if (ch.how == null and !ln.borrow.mut) continue;
        if (ch.through != null and ch.through == ln.borrow.through) continue;
        if (!(ln.borrow.path.holds(ch.path) or ch.path.holds(ln.borrow.path))) continue;
        var shown = ch.path;
        if (ch.shown) |t| shown.text = t;
        try reportBorrow(c, ln.group, ln.borrow, shown, ch.at, ch.how, loop.at, ch.through);
        break;
    };
}

/// Reports a use at `at` of the place `p` that meets what the tasks of an open block
/// borrow, and returns whether there was one: a change or a move, `how`, of anything borrowed;
/// with no `how`, a read of what is borrowed with `mut`.
pub fn borrowMet(c: *Checker, p: Path, at: u32, how: ?[]const u8) !bool {
    return borrowMetIn(c, p, p, at, how, null);
}

/// The block, by its group's local, at whose `}` the `spawn` on the line being checked
/// writes `p`, a part of its place, or what holds it (see `spawn.dest`): a use there meets
/// no borrow of that block's tasks, which have ended by then; null for any other use.
pub fn atDest(c: *Checker, p: Path) ?u32 {
    const d = c.spawn.dest orelse return null;
    const li = d.path.local orelse return null;
    if (d.path.holds(p) or p.holds(d.path)) return d.gi;
    // What a writable `let` or the item of a `for x in mut xs` lies in (see `spawnStmt`).
    if (placeIn(c.locals.items[li])) for (c.locals.items[li].views.holds) |h| {
        if (h == .place and (h.place.holds(p) or p.holds(h.place))) return d.gi;
    };
    return null;
}

/// `borrowMet` for a use of `shown` that is one of `p`, what it lies in, made `through` the
/// item of the `for x in mut xs` at that offset, which meets no borrow made in its other passes (see
/// `TaskBorrow.through`).
pub fn borrowMetIn(c: *Checker, p: Path, shown: Path, at: u32, how: ?[]const u8, through: ?u32) !bool {
    if (c.flow.dead) return false;
    // A `spawn`'s write is made at its block's `}`, once that block's tasks have ended:
    // an outer block's still run.
    const written = atDest(c, p);
    for (c.locals.items, 0..) |l, k| {
        if (l.tasks.group == null or l.hidden or written == @as(?u32, @intCast(k))) continue;
        for (l.flow.borrows) |ln| {
            if (how == null and !ln.mut) continue;
            if (through != null and through == ln.through) continue;
            if (!(ln.path.holds(p) or p.holds(ln.path))) continue;
            try reportBorrow(c, try blockName(c, @intCast(k)), ln, shown, at, how, null, through);
            return true;
        }
    }
    return false;
}

// Channels (design/concurrency.md, Channels): the habits of other languages' channels,
// and a `receive` while the function holds a sender of the channel.

/// Which of `std`'s channel types type `s` is an instance of, if any.
pub fn channelKind(c: *Checker, s: u32) ?enum { channel, sender, receiver } {
    const info = c.table.typeAt(s).*;
    if (!info.src.in_std or info.param) return null;
    const d = c.table.typeAt(info.decl(s)).name;
    if (std.mem.eql(u8, d, "std::Channel")) return .channel;
    if (std.mem.eql(u8, d, "std::Sender")) return .sender;
    if (std.mem.eql(u8, d, "std::Receiver")) return .receiver;
    return null;
}

/// The capability a channel call's fix passes: `io` where the body has one, else `cpu`
/// where it has that, else `io`.
pub fn waitCapability(c: *Checker) []const u8 {
    if (c.findLocal("io") == null and c.findLocal("cpu") != null) return "cpu";
    return "io";
}

/// Reports `name`, at `at`, another language's function of a channel or one of its ends,
/// type `s`, called on `object`, or with `on_type` on the type, and returns whether it
/// was one.
pub fn channelHabit(c: *Checker, at: u32, s: u32, object: *const ast.Expr, name: []const u8, on_type: bool) !bool {
    const kind = channelKind(c, s) orelse return false;
    const x = c.source(object);
    const t = try c.named(c.table.typeAt(s).*);
    const io = waitCapability(c);
    const nowait = [_][]const u8{ "try_send", "send_now", "offer", "try_recv", "try_receive", "receive_now", "recv_timeout", "send_timeout", "poll", "try_next", "try_take" };
    const counts = [_][]const u8{ "len", "length", "size", "count", "is_empty", "is_full", "capacity", "cap" };
    const message = try c.print("`{s}` has no function `{s}`", .{ t, name });
    if (on_type) {
        if (kind != .channel or !isOneOf(name, &.{ "unbounded", "bounded", "with_capacity", "create", "make", "open", "pair", "init", "sync_channel", "channel" })) return false;
        const why = if (std.mem.eql(u8, name, "unbounded")) ": there is no unbounded channel, whose queue would grow with nobody seeing it" else "";
        try c.report(at, "unknown-function", try c.print("{s}{s}", .{ message, why }), try c.print("a channel is made with its capacity, the most values queued before a send waits: `{s}.new(16)`; `new(0)` makes each send wait for a receive", .{x}));
        return true;
    }
    if (isOneOf(name, &nowait)) {
        const fix = switch (kind) {
            .receiver => try c.print("write `{s}.receive({s})`, which waits while nothing is queued and gives null once every sender is gone", .{ x, io }),
            .sender => try c.print("write `{s}.send(x, {s})`, which waits while the channel is full and fails once every receiver is gone", .{ x, io }),
            .channel => try c.print("receive with `{s}.receiver.receive({s})`, send with `{s}.sender.send(x, {s})`", .{ x, io, x, io }),
        };
        try c.report(at, "unknown-function", try c.print("{s}: every send and receive waits, on the capability it is given, and there is no call that doesn't", .{message}), fix);
        return true;
    }
    if (isOneOf(name, &counts)) {
        try c.report(at, "unknown-function", try c.print("{s}: a channel tells no count of what it holds, which is out of date as soon as it is read", .{message}), try c.print("receive until it gives null, `{s}.receive({s})`, or send, which waits while the channel is full", .{ if (kind == .receiver) x else "rx", io }));
        return true;
    }
    switch (kind) {
        .receiver => {
            if (isOneOf(name, &.{ "recv", "next", "take", "get", "pop", "read", "wait", "blocking_recv" })) {
                try c.report(at, "unknown-function", message, try c.print("write `{s}.receive({s})`, which gives null once every sender is gone and nothing is left", .{ x, io }));
                return true;
            }
            if (isOneOf(name, &.{ "sender", "new_sender", "make_sender", "subscribe" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a sender comes only from a sender, so a channel stays closed once every sender is gone", .{message}), "keep a sender of the channel, and clone it, `ch.sender.clone()`, while it is still there");
                return true;
            }
            if (isOneOf(name, &.{ "send", "push", "put", "write" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a receiver only receives", .{message}), try c.print("send on the channel's sender, `ch.sender.send(x, {s})`", .{io}));
                return true;
            }
            if (isOneOf(name, &.{ "iter", "into_iter", "range" })) {
                try c.report(at, "unknown-function", message, try c.print("receive until null, in a `for let`: `for let x = {s}.receive({s}) {{`", .{ x, io }));
                return true;
            }
        },
        .sender => {
            if (isOneOf(name, &.{ "push", "put", "write", "post", "emit", "blocking_send", "send_blocking" })) {
                try c.report(at, "unknown-function", message, try c.print("write `{s}.send(x, {s})`, which fails once every receiver is gone", .{ x, io }));
                return true;
            }
            if (isOneOf(name, &.{ "receiver", "subscribe", "new_receiver" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a receiver comes only from a receiver", .{message}), "keep a receiver of the channel, and clone it, `ch.receiver.clone()`");
                return true;
            }
            if (isOneOf(name, &.{ "receive", "recv" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a sender only sends", .{message}), try c.print("receive on the channel's receiver, `ch.receiver.receive({s})`", .{io}));
                return true;
            }
        },
        .channel => {
            if (isOneOf(name, &.{ "send", "push", "put" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a channel is its two ends, and its sender sends", .{message}), try c.print("write `{s}.sender.send(x, {s})`", .{ x, io }));
                return true;
            }
            if (isOneOf(name, &.{ "receive", "recv", "next", "take" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a channel is its two ends, and its receiver receives", .{message}), try c.print("write `{s}.receiver.receive({s})`", .{ x, io }));
                return true;
            }
            if (isOneOf(name, &.{ "close", "drop" })) {
                try c.report(at, "unknown-function", try c.print("{s}: a channel closes once every sender is gone", .{message}), try c.print("close its sender, `(own {s}.sender).close()`, and every clone of it", .{x}));
                return true;
            }
            if (isOneOf(name, &.{ "sender", "receiver", "split", "ends" })) {
                try c.report(at, "unknown-function", try c.print("{s}: its ends are its fields", .{message}), try c.print("read `{s}.sender` and `{s}.receiver`", .{ x, x }));
                return true;
            }
        },
    }
    return false;
}

/// Reports a call of `sig`, `e`, given `args`, too few: `std::Channel<T>.new()`, or a
/// send or a receive with no capability. Returns whether it was one.
pub fn channelArgCount(c: *Checker, e: *const ast.Expr, sig: Signature, args: []const *ast.Expr) !bool {
    if (!sig.src.in_std) return false;
    if (std.mem.eql(u8, sig.name, "std::Channel<T>.new") and args.len == 0) {
        const made = if (e.kind == .method_call) c.source(e.kind.method_call.object) else "std::Channel<T>";
        try c.report(e.start, "argument-count", "`std::Channel<T>.new` takes the channel's capacity, and is given none: there is no unbounded channel, whose queue would grow with nobody seeing it", try c.print("write `{s}.new(16)`, the most values queued before a send waits; `new(0)` makes each send wait for a receive", .{made}));
        return true;
    }
    const send = std.mem.eql(u8, sig.name, "std::Sender<T>.send");
    if (!send and !std.mem.eql(u8, sig.name, "std::Receiver<T>.receive")) return false;
    if (args.len + 2 != sig.params.len or e.kind != .method_call) return false;
    var written: std.ArrayList(u8) = .empty;
    try written.print(c.arena, "{s}.{s}(", .{ c.source(e.kind.method_call.object), sig.short });
    for (args) |a| try written.print(c.arena, "{s}, ", .{c.source(a)});
    try c.report(e.start, "argument-count", try c.print("`{s}` waits, and takes what it waits on as its last argument, a capability (`io` or `cpu`), and is given nothing", .{try c.named(sig)}), try c.print("write `{s}{s})`", .{ written.items, waitCapability(c) }));
    return true;
}

/// Reports a use, at `at`, of `what`, a channel end that `m`, its `close()`, closed.
pub fn reportClosed(c: *Checker, at: u32, what: []const u8, m: Move, earlier_pass: bool) !void {
    const line = c.src.lineCol(m.at).line;
    const where = if (c.src.lineCol(at).line == line) "on this line" else try c.print("on line {d}", .{line});
    const pass = if (earlier_pass) " in an earlier pass of the loop" else "";
    try c.report(at, "moved", try c.print("`{s}` was closed {s}{s}, so it can't be used here: `close()` ends it, as a drop does", .{ what, where, pass }), try c.print("close it once, after its last use: `(own {s}).close()` there; or keep another end of the channel, `{s}`, made before the close", .{ what, (try c.copyOf(what, null)).? }));
}

/// A channel end held at `fields` of a local's initializer, from a known channel: its
/// `origin` is the place of the end the channel was made with, `x.sender` or `x.receiver`
/// of a `std::Channel` that pairs its ends (see `pairedAt`). A collection owns its ends as
/// a whole, not by index. `clone` when a `clone()` made it, not a move of that end.
const EndHold = struct {
    origin: Path,
    fields: []const []const u8,
    collection: bool = false,
    clone: bool = false,
};

/// The field a literal puts the value in, with its containing fields on the walk's
/// stack. Only materialize a path for an end we can trace.
const EndField = struct {
    parent: ?*const EndField,
    name: []const u8,

    fn withTail(field: ?*const EndField, arena: Allocator, tail: []const []const u8) Allocator.Error![]const []const u8 {
        if (field == null) return tail;
        var count: usize = 0;
        var p = field;
        while (p) |f| : (p = f.parent) count += 1;
        const path = try arena.alloc([]const u8, count + tail.len);
        @memcpy(path[count..], tail);
        p = field;
        while (p) |f| : (p = f.parent) {
            count -= 1;
            path[count] = f.name;
        }
        return path;
    }
};

fn unchanged(l: LocalDecl) bool {
    return l.writes == 0 and l.indirect_writes == 0 and !l.anon.capture and !placeIn(l);
}

/// Records ends moved or cloned into a local, including into its struct fields and
/// collections built with an array literal or `List.from`. No inference through calls
/// other than these std operations, or through writes after initialization.
pub fn bindEnds(c: *Checker, i: u32, value: *const C.Expr) !void {
    var holds: std.ArrayList(EndHold) = .empty;
    try collectEnds(c, value, null, .{}, &holds);
    c.locals.items[i].tasks.ends = holds.items;
}

/// How an end reaches the place being collected: into a collection, by a clone.
const Reach = struct { collection: bool = false, clone: bool = false };

fn collectEnds(c: *Checker, value: *const C.Expr, into: ?*const EndField, how: Reach, out: *std.ArrayList(EndHold)) Allocator.Error!void {
    switch (value.kind) {
        .struct_lit => |lit| {
            if (lit.view or lit.borrowed or c.isPlain(value.type)) return;
            const info = c.table.typeAt(value.type.namedIndex() orelse return).*;
            for (lit.fields, info.fields) |v, f| {
                const field: EndField = .{ .parent = into, .name = f.name };
                try collectEnds(c, v, if (how.collection) into else &field, how, out);
            }
        },
        .array_lit => |items| {
            if (c.isPlain(value.type)) return;
            for (items) |v| try collectEnds(c, v, into, .{ .collection = true, .clone = how.clone }, out);
        },
        .clone => |clone| {
            const s = value.type.namedIndex() orelse return;
            if (channelKind(c, s) != .sender and channelKind(c, s) != .receiver) return;
            if (try checkedEndPlace(c, clone.operand)) |p| try collectFromPlace(c, p, into, .{ .collection = how.collection, .clone = true }, out);
        },
        .call => |call| {
            if (call.through != null or call.args.len != 1 or call.args[0].kind != .own_items) return;
            const sig = c.table.sigAt(call.func).*;
            if (sig.src.in_std and @import("calls.zig").isListFrom(c.table.types(), sig))
                try collectEnds(c, call.args[0].kind.own_items, into, .{ .collection = true, .clone = how.clone }, out);
        },
        .moved, .taken => if (try checkedEndPlace(c, value)) |p| try collectFromPlace(c, p, into, how, out),
        else => {},
    }
}

/// The checked place a clone reads or a move takes. Indexes and narrowed variants
/// aren't followed: their paths alone don't identify an end.
fn checkedEndPlace(c: *Checker, v: *const C.Expr) Allocator.Error!?Path {
    switch (v.kind) {
        .local, .moved => |i| return .{ .local = i, .text = "" },
        .field => |f| {
            if (f.arm != null) return null;
            const s = f.object.type.namedIndex() orelse return null;
            var p = try checkedEndPlace(c, f.object) orelse return null;
            p.fields = try std.mem.concat(c.arena, []const u8, &.{ p.fields, &.{c.table.typeAt(s).fields[f.index].name} });
            return p;
        },
        .taken => |take| {
            const names = try c.arena.alloc([]const u8, take.path.len);
            var t = c.locals.items[take.local].type;
            for (take.path, names) |part, *name| {
                if (part.variant != null) return null;
                const s = t.namedIndex() orelse return null;
                const field = c.table.typeAt(s).fields[part.field];
                name.* = field.name;
                t = field.type;
            }
            return .{ .local = take.local, .fields = names, .text = "" };
        },
        else => return null,
    }
}

fn collectFromPlace(c: *Checker, from: Path, into: ?*const EndField, how: Reach, out: *std.ArrayList(EndHold)) Allocator.Error!void {
    const l = c.locals.items[from.local.?];
    if (!unchanged(l)) return;
    if (from.fields.len > 0 and isOneOf(from.fields[from.fields.len - 1], &.{ "sender", "receiver" })) {
        var parent = from;
        parent.fields = parent.fields[0 .. parent.fields.len - 1];
        if (pairedAt(c, parent)) {
            try addEndHold(c, out, .{ .origin = from, .fields = try EndField.withTail(into, c.arena, &.{}), .collection = how.collection, .clone = how.clone });
        }
    }
    for (l.tasks.ends) |held| {
        if (!startsWith(held.fields, from.fields)) continue;
        const tail = if (how.collection) &.{} else held.fields[from.fields.len..];
        const dest = try EndField.withTail(into, c.arena, tail);
        try addEndHold(c, out, .{ .origin = held.origin, .fields = dest, .collection = how.collection or held.collection, .clone = how.clone or held.clone });
    }
}

fn addEndHold(c: *Checker, out: *std.ArrayList(EndHold), held: EndHold) Allocator.Error!void {
    if (held.collection) for (out.items) |h| {
        if (h.collection and h.origin.eql(held.origin) and h.fields.len == held.fields.len and startsWith(h.fields, held.fields)) return;
    };
    try out.append(c.arena, held);
}

/// The type of `end`, a channel's `sender` or `receiver`.
fn channelEndType(c: *Checker, end: Path) Type {
    var t = c.locals.items[end.local.?].type.base();
    for (end.fields) |f| {
        const s = t.namedIndex().?;
        t = c.table.typeAt(s).fields[c.table.typeAt(s).field(f).?].type.base();
    }
    return t;
}

/// The `std::Channel` type of the place `p`, if it is one.
fn channelAt(c: *Checker, p: Path) ?u32 {
    var t = c.locals.items[p.local.?].type.base();
    for (p.fields) |f| {
        const s = t.namedIndex() orelse return null;
        const k = c.table.typeAt(s).field(f) orelse return null;
        t = c.table.typeAt(s).fields[k].type.base();
    }
    const s = t.namedIndex() orelse return null;
    return if (channelKind(c, s) == .channel) s else null;
}

/// Whether the `std::Channel` at `p`, a place in a local's initializer, holds the two ends
/// of one channel: `new` made it, or a call whose result is taken to be as `new` made it.
/// A literal can pair ends of two channels; each end's `EndHold` says where it came from.
fn pairedAt(c: *Checker, p: Path) bool {
    if (channelAt(c, p) == null) return false;
    var v: *const C.Expr = (c.locals.items[p.local.?].bound orelse return false).value;
    for (p.fields) |name| {
        if (v.kind != .struct_lit) break;
        const s = v.type.namedIndex() orelse return false;
        const field = c.table.typeAt(s).field(name) orelse return false;
        v = v.kind.struct_lit.fields[field];
    }
    return v.kind == .call;
}

/// The channel the `std::Channel` at `rec` receives from, by the place it was made at:
/// `rec` itself, unless a literal there holds a receiver whose origin is known.
fn channelOf(c: *Checker, rec: Path) !Path {
    const l = c.locals.items[rec.local.?];
    if (l.bound == null or !unchanged(l) or pairedAt(c, rec)) return rec;
    for (l.tasks.ends) |h| {
        const o = h.origin.fields;
        if (h.collection or h.fields.len != rec.fields.len + 1 or !startsWith(h.fields, rec.fields)) continue;
        if (!std.mem.eql(u8, h.fields[rec.fields.len], "receiver") or !std.mem.eql(u8, o[o.len - 1], "receiver")) continue;
        const fields = o[0 .. o.len - 1];
        return .{ .local = h.origin.local, .fields = fields, .text = try placeText(c, h.origin.local.?, fields) };
    }
    return rec;
}

fn placeText(c: *Checker, i: u32, fields: []const []const u8) ![]const u8 {
    const name = c.locals.items[i].name;
    return if (fields.len == 0) name else c.print("{s}.{s}", .{ name, try std.mem.join(c.arena, ".", fields) });
}

/// Whether local `i`, with the flow in `flows` if it has one there, still holds the part
/// `fields` reach on some path: a move on only some paths leaves it held on the others.
fn stillHeld(c: *Checker, i: usize, fields: []const []const u8, flows: ?[]const Flow) bool {
    const f = if (flows != null and i < flows.?.len) flows.?[i] else c.locals.items[i].flow;
    return !f.movedOut(fields);
}

/// The state a drain's next receive starts from: `flows`, and the locals whose ends the
/// check followed at its head, `tracked`. A write in the body doesn't drop them. `uses`:
/// each local's counts of reads and writes at the head, so a use in the body shows.
const Pass = struct {
    flows: []const Flow,
    tracked: []const bool,
    uses: []const Uses,

    /// Whether list `i` is empty on every path: a `->clear()` of it on each, and no write
    /// since. Any other write may add an end, so it keeps the list held.
    fn emptied(p: Pass, c: *Checker, i: usize) bool {
        const l = c.locals.items[i];
        const at = (if (i < p.flows.len) p.flows[i].cleared else null) orelse return false;
        return at == l.writes + l.indirect_writes and !l.anon.capture and !placeIn(l);
    }

    /// Whether the body may have put a `sender` into local `i`, made before the head, where
    /// the check doesn't follow it: by a write, if `i` can hold one; by a read, if `i` holds
    /// a channel that carries one, which a `send` adds. Not where `i` is emptied or moved
    /// out on every path.
    fn gained(p: Pass, c: *Checker, i: usize, sender: Type) !bool {
        const l = c.locals.items[i];
        if (i >= p.uses.len or l.hidden) return false;
        const now = Uses.of(l);
        const written = now.writes != p.uses[i].writes;
        if (!written and now.reads == p.uses[i].reads) return false;
        if (p.emptied(c, i) or !stillHeld(c, i, &.{}, p.flows)) return false;
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(c.arena, c.table.types().len);
        return mayHold(c, l.type, sender, !written, &seen);
    }
};

const Uses = struct {
    reads: u32,
    writes: u32,

    fn of(l: LocalDecl) Uses {
        return .{ .reads = l.reads, .writes = l.writes + l.indirect_writes };
    }
};

/// Whether a value of type `t` can hold one of type `h`: is one, or holds one in an
/// optional, a field, a variant's field or a type argument; with `sent`, only as what a
/// channel in it carries. An interface value, a borrow of the caller's, gets one only by
/// a function of the interface that takes one. A slice is a view and holds nothing.
fn mayHold(c: *Checker, t: Type, h: Type, sent: bool, seen: *std.DynamicBitSetUnmanaged) Allocator.Error!bool {
    if (t == .err) return false;
    const b = t.base();
    if (b.isUnion()) return try mayHold(c, b.unionValue(), h, sent, seen) or try mayHold(c, b.unionError(), h, sent, seen);
    if (!sent and b == h.base()) return true;
    const i = b.namedIndex() orelse return false;
    if (seen.isSet(i)) return false;
    seen.set(i);
    const types = c.table.types();
    const info = infoAt(types, i).*;
    if (info.iface) |it| {
        for (it.slots) |slot| for (c.table.sigAt(slot.sig).params) |param| {
            var taken = try std.DynamicBitSetUnmanaged.initEmpty(c.arena, types.len);
            taken.set(i);
            if (try mayHold(c, param.type, h, false, &taken)) return true;
        };
        return false;
    }
    if (std.mem.eql(u8, infoAt(types, info.decl(i)).name, slice_decl)) return false;
    if (sent and channelKind(c, i) != null) for (info.args) |a| {
        var carried = try std.DynamicBitSetUnmanaged.initEmpty(c.arena, types.len);
        if (try mayHold(c, a, h, false, &carried)) return true;
    };
    for (info.args) |a| if (try mayHold(c, a, h, sent, seen)) return true;
    for (info.fields) |f| if (try mayHold(c, f.type, h, sent, seen)) return true;
    for (info.variants orelse &.{}) |v| for (v.fields) |f| if (try mayHold(c, f.type, h, sent, seen)) return true;
    return false;
}

/// Where the channel's own sender, `original`, is still held on some path: in place, or as
/// the `sender` of a `std::Channel` it was moved into. Elsewhere it counts as a clone does.
fn originalHolder(c: *Checker, original: Path) !?Path {
    if (stillHeld(c, original.local.?, original.fields, null)) return original;
    for (c.locals.items, 0..) |l, i| {
        if (l.hidden or !unchanged(l)) continue;
        for (l.tasks.ends) |held| {
            if (held.clone or held.collection or !held.origin.eql(original) or !stillHeld(c, i, held.fields, null)) continue;
            const f = held.fields;
            if (f.len == 0 or !std.mem.eql(u8, f[f.len - 1], "sender") or channelAt(c, .{ .local = @intCast(i), .fields = f[0 .. f.len - 1], .text = "" }) == null) continue;
            return .{ .local = @intCast(i), .fields = f, .text = try placeText(c, @intCast(i), f) };
        }
    }
    return null;
}

const SenderBorrower = struct { borrow: TaskBorrow, group: u32 };

fn senderBorrower(c: *Checker, where: Path, several: *bool) ?SenderBorrower {
    var borrower: ?SenderBorrower = null;
    for (c.locals.items, 0..) |g, k| {
        if (g.tasks.group == null or g.hidden) continue;
        for (g.flow.borrows) |ln| {
            if (!ln.path.holds(where) and !where.holds(ln.path)) continue;
            if (borrower != null) several.* = true else borrower = .{ .borrow = ln, .group = @intCast(k) };
        }
    }
    return borrower;
}

const HeldEnds = struct {
    names: std.ArrayList(u8) = .empty,
    closes: std.ArrayList(u8) = .empty,
    task_sender: ?[]const u8 = null,

    /// How `where` holds a sender: as itself, `end`; in a collection made with it; or, as a
    /// `value` the body of a drain used, in a way the check doesn't follow.
    fn add(ends: *HeldEnds, c: *Checker, where: Path, how: enum { end, collection, value }, caller_owns: bool) !void {
        if (ends.names.items.len != 0) try ends.names.appendSlice(c.arena, ", ");
        try ends.names.print(c.arena, "`{s}`", .{where.text});
        if (caller_owns) return;
        if (ends.closes.items.len != 0) try ends.closes.appendSlice(c.arena, "; ");
        switch (how) {
            .end => try ends.closes.print(c.arena, "`(own {s}).close()`", .{where.text}),
            .collection => try ends.closes.print(c.arena, "let the collection in `{s}` go out of scope", .{where.text}),
            .value => try ends.closes.print(c.arena, "keep no sender in `{s}` past a pass of the loop", .{where.text}),
        }
        if (ends.task_sender == null) {
            var several = false;
            if (senderBorrower(c, where, &several)) |b| {
                ends.task_sender = if (how == .end and b.borrow.arg_site != null and b.borrow.path.eql(where) and std.mem.eql(u8, b.borrow.arg, where.text)) where.text else "";
            }
        }
    }
};

/// Reports all known holders when there is at least one end besides `holder`, where the
/// channel's own sender, `original`, is still held, if it is. With `pass`, the state at
/// the end of a pass, which the receive of the next pass starts from.
/// Words, not an edit: a close may have to move across a branch, a scope or a task borrow.
fn reportOtherSenders(c: *Checker, at: u32, ch: []const u8, original: Path, holder: ?Path, pass: ?Pass) !bool {
    if (!followed(c, original.local.?, pass)) return false;
    const caller_owns = if (holder) |h| c.locals.items[h.local.?].param else false;
    var ends: HeldEnds = .{};
    const sender = channelEndType(c, original);
    for (c.locals.items, 0..) |l, i| {
        const before = ends.names.items.len;
        if (followed(c, i, pass)) for (l.tasks.ends) |held| {
            if (!held.origin.eql(original) or !stillHeld(c, i, held.fields, if (pass) |p| p.flows else null)) continue;
            if (pass) |p| if (held.collection and held.fields.len == 0 and p.emptied(c, i)) continue;
            if (holder) |h| if (h.local.? == i and h.fields.len == held.fields.len and startsWith(h.fields, held.fields)) continue;
            if (ends.names.items.len == 0) if (holder) |h| try ends.add(c, h, .end, caller_owns);
            try ends.add(c, .{ .local = @intCast(i), .fields = held.fields, .text = try placeText(c, @intCast(i), held.fields) }, if (held.collection) .collection else .end, false);
        };
        if (pass) |p| if (ends.names.items.len == before and try p.gained(c, i, sender))
            try ends.add(c, .{ .local = @intCast(i), .text = l.name }, .value, false);
    }
    if (ends.names.items.len == 0) return false;
    const message = try c.print("this receive could never see `{s}` close: this function can still hold a sender of it in {s}", .{ ch, ends.names.items });
    const caller = if (caller_owns) "take the receiver alone once the caller has closed its sender; " else "";
    const tasks = if (ends.task_sender) |end| if (end.len > 0)
        try c.print("give each task that borrows a sender its own end, for example `own {s}.clone()`; ", .{end})
    else
        "give tasks that borrow these ends a sender of their own first; " else "";
    try c.report(at, "receive-holds-sender", message, try c.print("{s}{s}close every locally held sender before receiving, after its last use on each path: {s}", .{ caller, tasks, ends.closes.items }));
    return true;
}

/// Whether the check follows the ends local `i` holds: those from its initializer, while
/// nothing wrote it; for a drain's `pass`, as at the drain's head.
fn followed(c: *Checker, i: usize, pass: ?Pass) bool {
    if (pass) |p| return i < p.tracked.len and p.tracked[i];
    const l = c.locals.items[i];
    return !l.hidden and unchanged(l);
}

/// Direct drains test a receive for null. A loop that can leave by a `break`
/// or `return` need not wait for the channel to close.
pub const ReceiveDrain = struct {
    head: *const ast.Expr,
    body: []const ast.Stmt,
    /// Set by the check of `head` when the channel's own sender is closed, with the state
    /// there: the clones are checked once the body is (see `drainEnd`).
    end: ?struct { ch: []const u8, original: Path, entry: []const Flow, tracked: []const bool, uses: []const Uses } = null,

    pub fn of(f: ast.For) ?ReceiveDrain {
        if (f.has_break) return null;
        const value = if (f.pull()) |p| stripParens(p.value orelse return null) else blk: {
            if (f.header != .cond) return null;
            const cond = stripParens(f.header.cond);
            if (cond.kind != .binary or cond.kind.binary.op != .ne) return null;
            const left = stripParens(cond.kind.binary.lhs);
            const right = stripParens(cond.kind.binary.rhs);
            break :blk if (right.kind == .null) left else if (left.kind == .null) right else return null;
        };
        if (value.kind != .method_call or !std.mem.eql(u8, value.kind.method_call.name.text, "receive")) return null;
        return .{ .head = value, .body = f.body.stmts };
    }
};

fn mayReturn(body: []const ast.Stmt) bool {
    for (body) |s| switch (s) {
        .ret => return true,
        .@"for" => |f| if (mayReturn(f.body.stmts)) return true,
        .taskgroup => |g| if (mayReturn(g.body.stmts)) return true,
        .hold => |h| if (mayReturn(h.body.stmts)) return true,
        .lock => |l| if (mayReturn(l.body.stmts)) return true,
        .expr => |e| if (ast.Choice.of(stripParens(e))) |choice| {
            for (0..choice.len()) |i| if (mayReturn(choice.block(i).stmts)) return true;
        },
        else => {},
    };
    return false;
}

fn drainWaitsForClose(c: *Checker, e: *const ast.Expr) bool {
    const loop = c.loop.flows.getLastOrNull() orelse return false;
    const drain = loop.receive_drain orelse return false;
    if (drain.head != e) return false;
    const io = stripParens(e.kind.method_call.args[0]);
    // A deadline or a stop supplied with `io` can yield null with senders still open.
    return !c.flow.narrowed_capability.contains(io) and c.narrowedOf(io).len == 0 and !mayReturn(drain.body);
}

/// Reports `object.receive(…)`, at `at`, where `object` is the `receiver` of a
/// `std::Channel` whose own sender is still held on some path, or whose drain would also
/// wait for another end this function holds. A receive through a capability with a time
/// limit of its own ends without the channel closing, and is never reported.
pub fn heldSender(c: *Checker, e: *const ast.Expr) !void {
    if (c.flow.dead) return;
    const at = e.start;
    const call = e.kind.method_call;
    if (call.args.len == 1 and timeLimited(c, call.args[0])) return;
    const o = stripParens(call.object);
    if (o.kind != .field or !std.mem.eql(u8, o.kind.field.name.text, "receiver")) return;
    const p = try c.pathOf(o);
    const i = p.local orelse return;
    const rec: Path = .{ .local = i, .fields = p.fields[0 .. p.fields.len - 1], .text = c.source(o.kind.field.object) };
    const s = channelAt(c, rec) orelse return;
    if (c.locals.items[i].flow.moved != null) return;
    const channel = try channelOf(c, rec);
    const ch = channel.text;
    const original: Path = .{ .local = channel.local, .fields = try std.mem.concat(c.arena, []const u8, &.{ channel.fields, &.{"sender"} }), .text = try c.print("{s}.sender", .{ch}) };
    const holder = try originalHolder(c, original);
    if (drainWaitsForClose(c, e)) {
        if (holder == null) {
            const entry = try c.arena.alloc(Flow, c.locals.items.len);
            const tracked = try c.arena.alloc(bool, c.locals.items.len);
            const counts = try c.arena.alloc(Uses, c.locals.items.len);
            for (entry, tracked, counts, c.locals.items, 0..) |*f, *t, *n, x, k| {
                f.* = x.flow;
                t.* = followed(c, k, null);
                n.* = .of(x);
            }
            c.loop.flows.items[c.loop.flows.items.len - 1].receive_drain.?.end = .{ .ch = ch, .original = original, .entry = entry, .tracked = tracked, .uses = counts };
            return;
        }
        if (try reportOtherSenders(c, at, ch, original, holder, null)) return;
    }
    const where = holder orelse return;
    const l = c.locals.items[where.local.?];
    // Borrowed by a task: give it a sender of its own. A repeated spawn can't
    // take the same sender on every pass.
    var several = false;
    if (senderBorrower(c, where, &several)) |b| {
        const ln = b.borrow;
        const message = try c.print("this receive could never see `{s}` close: the task `{s}`, spawned on line {d}, borrows `{s}` until the `}}` of {s}, so this function still holds a sender of it", .{ ch, ln.task, c.lineOf(ln.at), where.text, try blockName(c, b.group) });
        const direct = ln.path.eql(where) and std.mem.eql(u8, ln.arg, where.text);
        if (ln.arg_site) |site| if (site.repeated and direct) {
            const clone = try c.print("own {s}.clone()", .{where.text});
            const close = try c.print("(own {s}).close()", .{where.text});
            const text = try c.print("give each task a sender of its own, `{s}`, then close the original after the spawn loop and before receiving: `{s}`", .{ clone, close });
            const g = c.locals.items[b.group].tasks.group.?;
            const insertion = if (!several and where.fields.len == 1 and freshChannel(c, l, g))
                try closeAfterLoop(c, g, at, ln.at, site.start, l.name, close)
            else
                null;
            if (insertion) |piece| return c.reportFix(at, "receive-holds-sender", message, .{
                .text = text,
                .edit = try c.arena.dupe(diag.Piece, &.{ .{ .start = site.start, .end = site.start + @as(u32, @intCast(ln.arg.len)), .text = clone }, piece }),
            });
            return c.report(at, "receive-holds-sender", message, try c.print("give each task its own sender, `{s}`. Close the original, `{s}`, after its last use and before receiving; if it must stay open, use a separate channel for these tasks", .{ clone, close }));
        };
        return c.report(at, "receive-holds-sender", message, if (several or !direct or ln.arg_site == null)
            try c.print("have the tasks take only a sender of their own, then close the original before receiving: `(own {s}).close()`", .{where.text})
        else
            try c.print("give the task the sender, `own {s}`, which it drops as it ends", .{ln.arg}));
    }
    // Borrowed: the caller keeps the sender until the call ends.
    if (l.param) {
        const rx = try c.tn(c.table.typeAt(s).fields[c.table.typeAt(s).field("receiver").?].type);
        return c.report(at, "receive-holds-sender", try c.print("this receive could never see `{s}` close: `{s}` is borrowed, so the caller holds its sender, `{s}`, until this call ends", .{ ch, l.name, where.text }), try c.print("take the receiver alone, a `{s}` parameter, and pass the channel's `receiver` once the caller has closed its sender", .{rx}));
    }
    const moved_some = l.flow.moved != null or for (l.flow.parts) |m| {
        if (startsWith(where.fields, m.names)) break true;
    } else false;
    const message = try c.print("this receive could never see `{s}` close: this function still holds its sender, `{s}`{s}", .{ ch, where.text, if (moved_some) ", on a path that reaches this line" else "" });
    try c.report(at, "receive-holds-sender", message, try c.print("close the sender before the receive, `(own {s}).close()`, once its clones are given to the tasks that send; or give the sender itself to one of them, in place of a clone", .{where.text}));
}

/// Checks the drain whose receive `d.head` is, once its body is checked: `back` is the
/// state as a pass ends, where the next receive starts. The receive that must see the
/// channel close is the last, after a pass, so a release in the body counts where it is
/// made on every path to the next receive: a move, or a `->clear()` with no write after
/// it, where the body may put no sender in a place the check doesn't follow (see
/// `Pass.gained`). The first receive may still hold a clone, as a receive that doesn't
/// wait for the close may; in a loop whose body never ends a pass, the first receive is
/// the only one, and the state it has counts.
pub fn drainEnd(c: *Checker, d: ReceiveDrain, back: State) !void {
    const end = d.end orelse return;
    _ = try reportOtherSenders(c, d.head.start, end.ch, end.original, null, .{
        .flows = if (back.dead) end.entry else back.flows,
        .tracked = end.tracked,
        .uses = if (back.dead) &.{} else end.uses,
    });
}

fn channelNew(c: *Checker, v: *const C.Expr) bool {
    if (v.kind != .call or v.kind.call.through != null) return false;
    const sig = c.table.sigAt(v.kind.call.func).*;
    return sig.src.in_std and std.mem.eql(u8, sig.name, "std::Channel<T>.new");
}

/// A channel made in the group's enclosing block is fresh on each execution of
/// the group, provided nothing else uses it. A returned channel need not be fresh.
fn freshChannel(c: *Checker, l: Checker.LocalDecl, g: GroupDecl) bool {
    if (l.block_start != g.enclosing or l.mutable or l.flow.parts.len != 0) return false;
    return channelNew(c, (l.bound orelse return false).value);
}

/// Edit only adjacent loops in the same group: one spawning line per pass,
/// then a receive at the start of each pass. Other shapes need the writer to
/// place the close while the sending tasks can still run.
fn closeAfterLoop(c: *Checker, g: GroupDecl, receive_at: u32, spawn_at: u32, arg_at: u32, channel: []const u8, close: []const u8) !?diag.Piece {
    for (g.body, 0..) |stmt, i| {
        if (stmt != .@"for" or spawn_at < stmt.@"for".start or spawn_at >= stmt.@"for".body.end) continue;
        const loop = stmt.@"for";
        if (loop.has_break or (loop.header != .range and loop.header != .each)) return null;
        if (loop.body.stmts.len != 1 or loop.body.stmts[0] != .expr) return null;
        const expr = stripParens(loop.body.stmts[0].expr);
        const spawned = if (expr.kind == .@"try") stripParens(expr.kind.@"try") else expr;
        if (spawned.kind != .spawn or spawned.start != spawn_at) return null;
        if (i + 1 == g.body.len or g.body[i + 1] != .@"for") return null;
        const next = g.body[i + 1].@"for";
        const binding = next.pull() orelse blk: {
            // A counted receive loop must visibly expect one value per spawn.
            // In particular, receiving one rendezvous cannot drain several tasks.
            if (next.has_break or loop.header != .range or next.header != .range) return null;
            const sent = loop.header.range;
            const read = next.header.range;
            if (sent.inclusive != read.inclusive or !sameLiteralBound(sent.start, read.start) or !sameLiteralBound(sent.end, read.end)) return null;
            if (next.body.stmts.len == 0 or next.body.stmts[0] != .local) return null;
            break :blk next.body.stmts[0].local;
        };
        const receive = stripParens(binding.value orelse return null);
        if (receive.kind != .method_call or receive.start != receive_at) return null;
        // Reject any other use, not just later uses. A clone made before the
        // group can keep the channel open even after every task has ended.
        var uses: SenderUse = .{ .receive = receive, .arg_at = arg_at, .channel = channel };
        ast.walk(c.statement.body, &uses);
        if (uses.found) return null;
        const line = c.src.line_starts[c.lineOf(next.start) - 1];
        const indent = c.src.text[line..next.start];
        if (std.mem.trim(u8, indent, " \t").len != 0) return null;
        return .{ .start = next.start, .end = next.start, .text = try c.print("{s}\n{s}", .{ close, indent }) };
    }
    return null;
}

fn sameLiteralBound(a: *const ast.Expr, b: *const ast.Expr) bool {
    const x = stripParens(a);
    const y = stripParens(b);
    return x.kind == .int and y.kind == .int and x.kind.int.c == null and y.kind.int.c == null and
        x.kind.int.magnitude == y.kind.int.magnitude and x.kind.int.negative == y.kind.int.negative;
}

const SenderUse = struct {
    receive: *const ast.Expr,
    arg_at: u32,
    channel: []const u8,
    found: bool = false,

    pub fn expr(self: *SenderUse, e: *const ast.Expr) void {
        if (self.found) return;
        if (e.kind == .field and e.start == self.arg_at and std.mem.eql(u8, e.kind.field.name.text, "sender")) return;
        if (e == self.receive) {
            ast.walk(e.kind.method_call.args, self);
            return;
        }
        self.found = @import("calls.zig").namesUse(e, self.channel);
        if (!self.found) e.children(self);
    }
};

/// Reports the use at `at` of `p`, a change or a move, `how`, or with none a read,
/// which meets `ln`, what a task of the block `name` borrows; in the next pass of the loop
/// at `loop_at`, for a use earlier in it than the `spawn`; `through` the item of the
/// `for x in mut xs` at that offset, which is in that loop.
fn reportBorrow(c: *Checker, name: []const u8, ln: TaskBorrow, p: Path, at: u32, how: ?[]const u8, loop_at: ?u32, through: ?u32) !void {
    const key = moveKey(std.math.maxInt(u32) - 1, at);
    for (c.ownership.reported_moves.items) |r| if (r == key) return;
    try c.ownership.reported_moves.append(c.arena, key);
    const line = c.lineOf(ln.at);
    const when = if (loop_at) |l| try c.print("in the next pass of the loop on line {d}, ", .{c.lineOf(l)}) else "";
    if (ln.write) {
        const what = if (std.mem.eql(u8, ln.arg, p.text)) "it" else try c.print("`{s}`", .{ln.arg});
        const message = try c.print("`{s}` can't be {s} here: {s}the `spawn` on line {d} writes {s} at the `}}` of {s}, the result of `{s}`, and nothing looks at it before then", .{ p.text, how orelse "read", when, line, what, name, ln.task });
        const fix = if (how == null)
            try c.print("read it after the `}}`, or before the `spawn` on line {d}", .{line})
        else
            try c.print("make the change after the `}}`, or before the `spawn` on line {d}; a second result goes to a place of its own", .{line});
        try c.report(at, "borrowed-by-task", message, fix);
        return;
    }
    if (ln.header) {
        const what = if (std.mem.eql(u8, ln.arg, p.text)) "it" else try c.print("`{s}`", .{ln.arg});
        const message = try c.print("`{s}` can't be {s} here: {s} runs its tasks on {s}, `taskgroup ({s}) {{`, until its `}}`{s}", .{ p.text, how orelse "read", name, what, ln.arg, try narrowedFrom(c, ln) });
        const fix = if (ln.narrowed)
            try narrowedFix(c, ln, how)
        else if (how != null and std.mem.startsWith(u8, how.?, "moved"))
            "move it after the `}` of the block, where its tasks have ended"
        else
            try c.print("make the change after the `}}` of the block, where its tasks have ended, or before the block on line {d}", .{line});
        try c.report(at, "borrowed-by-task", message, fix);
        return;
    }
    const what = if (std.mem.eql(u8, ln.arg, p.text)) "it" else if (std.mem.eql(u8, ln.arg, ln.path.text)) try c.print("`{s}`", .{ln.arg}) else if (ln.narrowed) try c.print("`{s}`", .{ln.arg}) else try c.print("`{s}`, which lies in `{s}`,", .{ ln.arg, ln.path.text });
    const does = if (ln.mut) "may change" else "reads";
    const tail = if (ln.mut) " with `mut`," else if (std.mem.endsWith(u8, what, ",")) "" else ",";
    const message = try c.print("`{s}` can't be {s} here: {s}the task `{s}`, spawned on line {d}, borrows {s}{s} and {s} it until the `}}` of {s}{s}", .{ p.text, how orelse "read", when, ln.task, line, what, tail, does, name, try narrowedFrom(c, ln) });
    // A list a task borrows through the items of a `for x in mut xs` stays borrowed from that loop on.
    const before = if (loop_at orelse ln.through) |l| try c.print("before the loop on line {d}", .{c.lineOf(l)}) else try c.print("before the `spawn` on line {d}", .{line});
    // A use by another task of the block meets the borrow wherever it is spawned in it.
    const in_task = c.spawn.at != null;
    const fix = if (ln.narrowed)
        try narrowedFix(c, ln, how)
    else if (through) |l|
        try c.print("make the change after the `}}` of the block, where its tasks have ended; or spawn `{s}` after the loop on line {d}, once every item is changed", .{ ln.task, c.lineOf(l) })
    else if (ln.slice and ln.mut and how != null and std.mem.eql(u8, how.?, "borrowed with `mut`"))
        try c.print("split `{s}` into runs with `for part in mut {s}.chunks(n) {{`, and spawn with `mut part`: the compiler tells the runs of `chunks` apart, but not two parts split at an index", .{ ln.path.text, ln.path.text })
    else if (how != null and std.mem.startsWith(u8, how.?, "moved"))
        if (try c.copyOf(ln.arg, c.pathType(ln.path))) |copy| try c.print("move it after the `}}` of the block, where its tasks have ended; or give the task a copy of its own: `own {s}`", .{copy}) else "move it after the `}` of the block, where its tasks have ended"
    else if (in_task)
        try c.print("{s} it in a task of a `taskgroup` block after the `}}` of this one, where its tasks have ended", .{if (how == null) "read" else "change"})
    else if (how == null)
        try c.print("read it after the `}}` of the block, where its tasks have ended, or {s}", .{before})
    else
        try c.print("make the change after the `}}` of the block, where its tasks have ended, or {s}", .{before});
    try c.report(at, "borrowed-by-task", message, fix);
}

/// `e`, the call of a `spawn`, as `f(args)` checks it: each argument written `own x`
/// read as `x`, which `give` records (see `checkArgsOf`).
fn withoutGive(c: *Checker, e: *const ast.Expr) !*const ast.Expr {
    const args = switch (e.kind) {
        .call => |call| call.args,
        .path_call => |call| call.args,
        .method_call => |call| call.args,
        else => return e,
    };
    var out: std.ArrayList(*const ast.Expr) = .empty;
    var words: std.ArrayList(u32) = .empty;
    const unwrapped = try c.arena.dupe(*ast.Expr, args);
    for (unwrapped) |*a| if (a.*.kind == .give) {
        // The task keeps it: `isGiven` judges it with its parameter.
        try c.judge(a.*);
        try words.append(c.arena, a.*.start);
        a.* = a.*.kind.give;
        // `own (own x)`: one word gives it.
        if (ownMark(a.*)) |twice| try c.ownUntaken(twice);
        try out.append(c.arena, a.*);
    };
    if (out.items.len == 0) return e;
    c.spawn.give = .{ .args = out.items, .words = words.items, .into = "into the task", .call = e };
    const copy = try c.arena.create(ast.Expr);
    copy.* = e.*;
    switch (copy.kind) {
        .call => |*call| call.args = unwrapped,
        .path_call => |*call| call.args = unwrapped,
        .method_call => |*call| call.args = unwrapped,
        else => unreachable,
    }
    return copy;
}

/// Whether `arg` is written `own x` among the arguments of the `spawn` being checked.
pub fn isGiven(c: *Checker, arg: *const ast.Expr) bool {
    const g = c.spawn.give orelse return false;
    return std.mem.indexOfScalar(*const ast.Expr, g.args, arg) != null;
}

/// The offset of the `own` written before `arg`, an argument `isGiven`.
fn ownAt(c: *Checker, arg: *const ast.Expr) u32 {
    const g = c.spawn.give.?;
    return g.words[std.mem.indexOfScalar(*const ast.Expr, g.args, arg).?];
}

/// The fix that takes `own` off `arg`: the call of the `spawn` being checked, written
/// without it, and `note` after.
fn withoutOwn(c: *Checker, arg: *const ast.Expr, note: []const u8) !Checker.Fix {
    const call = c.spawn.give.?.call;
    const text = try c.print("{s}{s}", .{ c.src.text[call.start..ownAt(c, arg)], c.src.text[arg.start..call.end] });
    return c.fixOf(.{ .start = call.start, .end = call.end, .text = text, .note = note });
}

/// Reports `own x`, `arg`, given for `p`, a parameter that borrows it: a string
/// literal, a constant or `null` it borrows read-only, or a capability, and returns
/// whether it did. `own` gives a task a value its function only borrows, and marks the
/// take of one its function takes with `own`, as at any call.
pub fn givenWrong(c: *Checker, arg: *const ast.Expr, p: Signature.Param) !bool {
    if (p.own) return false;
    const x = c.source(arg);
    const at = ownAt(c, arg);
    if (p.type.namedIndex()) |k| if (c.table.typeAt(k).iface != null and c.table.list.capability(p.type) == null) {
        try c.report(at, "not-built", try c.print("`own x` for a parameter that takes an interface, `{s}: {s}`, is not built yet", .{ p.name, try c.tn(p.type) }), "give the task a value of the type itself: declare a function that takes it with `own` and calls this one, and spawn a call of that");
        return true;
    };
    const inner = stripParens(arg);
    // One `f` takes with `mut` is no borrow: `own` gives the task a copy it may change.
    if (!p.mut) if (staticWhat(c, inner, p.type)) |what| {
        try c.reportFix(at, "own-literal", try c.print("`{s}` is {s}, so a task borrows it with no word: `own x` gives a task a value that its function only borrows", .{ x, what }), try withoutOwn(c, arg, ""));
        return true;
    };
    // A parameter the function borrows lies outside the block, and the task borrows it.
    if (inner.kind == .name) if (c.findLocal(inner.kind.name)) |i| if (c.locals.items[i].param and c.table.list.capability(p.type) == null) {
        const l = c.locals.items[i];
        const call = c.spawn.give.?.call;
        const borrowed = try c.print("{s}{s}{s}", .{ c.src.text[call.start..at], if (p.mut) "mut " else "", c.src.text[arg.start..call.end] });
        try c.report(at, "move-parameter", try c.print("`{s}` is a parameter, which borrows {f} the caller still owns, so it can't be moved {s}; it lies outside the block, so the task can borrow it", .{ l.name, diag.an(try c.tn(l.type)), c.spawn.give.?.into }), try c.print("write `{s}`: the task borrows `{s}` until the `}}`", .{ borrowed, l.name }));
        return true;
    };
    if (c.table.list.capability(p.type) != null) {
        // Taking `own` off one declared inside the block leaves `spawn-capability`: words.
        const outside = inner.kind == .name and if (c.findLocal(inner.kind.name)) |i| i <= innerBlock(c).? else false;
        const fix = try withoutOwn(c, arg, try c.print(", with `{s}` declared outside the block", .{x}));
        try c.reportFix(at, "own-capability", try c.print("`{s}` is a capability, which a task borrows as it does any argument, and a capability is never given away: it outlives whatever holds it", .{x}), if (outside) fix else .{ .text = fix.text });
        return true;
    }
    return false;
}

/// What `e`, an argument for a parameter of type `t`, is, for a message, when it outlives
/// every task and is no plain data, which `givenPlain` reports: a string literal, a
/// constant or an item of one, or `null`.
fn staticWhat(c: *Checker, e: *const ast.Expr, t: Type) ?[]const u8 {
    switch (e.kind) {
        .string => return "a string literal, whose bytes outlive every task",
        // One for a type that is no optional has its error when the argument is checked.
        .null => if (t.isOptional() and !c.isPlain(t)) return "a literal, which outlives every task",
        else => if (c.constOf(e)) |k| {
            const ct = c.table.consts.at(k).type;
            if (ct == .err or c.isPlain(ct)) return null;
            return if (e.kind == .index) "an item of a constant, whose value outlives every task" else "a constant, whose value outlives every task";
        },
    }
    return null;
}

/// Reports `own x`, `arg`, a new value given to a parameter that takes it with `own`: nothing
/// named is given up.
pub fn givenNew(c: *Checker, arg: *const ast.Expr) !void {
    try c.reportFix(ownAt(c, arg), "own-new", try c.print("`{s}` is a new value that no name holds, so nothing is given up: `own` stands before a name, a field or a binding whose value is taken", .{c.source(arg)}), try withoutOwn(c, arg, ""));
}

/// Reports `own x`, `arg`, a value of type `t`, plain data, which a task is given a
/// copy of with no word.
pub fn givenPlain(c: *Checker, arg: *const ast.Expr, t: Type) !void {
    try c.reportFix(ownAt(c, arg), "own-plain", try c.print("`{s}` is plain data, {f}, which a task is given a copy of with no word: `own x` gives a task a value that its function only borrows", .{ c.source(arg), diag.an(try c.tn(t)) }), try withoutOwn(c, arg, ""));
}

/// Checks the arguments of `e`, a `spawn`'s call that has an error of its own, each
/// alone; anything else that is no call, as a value.
pub fn taskArgsAlone(c: *Checker, e: *const ast.Expr) !void {
    const x = stripParens(e);
    switch (x.kind) {
        .call => |call| for (call.args) |a| try c.argAlone(a),
        .path_call => |call| for (call.args) |a| try c.argAlone(a),
        .method_call => |call| {
            try c.argAlone(call.object);
            for (call.args) |a| try c.argAlone(a);
        },
        .anon => {},
        else => try c.argAlone(e),
    }
}
