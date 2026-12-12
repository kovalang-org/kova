//! Flow and narrowing: paths, notes, branches, narrowing after tests and calls, the state joined at
//! a block's end.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Signature = @import("tables.zig").Signature;
const Method = @import("calls.zig").Method;
const isCall = @import("helpers.zig").isCall;
const narrowed = @import("helpers.zig").narrowed;
const startsWith = @import("helpers.zig").startsWith;
const stripParens = @import("helpers.zig").stripParens;
const Change = @import("moves.zig").Change;
const Move = @import("moves.zig").Move;
const PartMove = @import("moves.zig").PartMove;
const isNull = @import("operators.zig").isNull;
const Bound = @import("views.zig").Bound;
const Fresh = @import("views.zig").Fresh;
const TaskBorrow = @import("views.zig").TaskBorrow;
const Within = @import("views.zig").Within;
const sameWithin = @import("views.zig").sameWithin;

/// What `Checker` holds about flow and narrowing: `c.flow`.
pub const CheckerState = struct {
    // The move check. It follows the order the code runs in: each local's `Flow` says
    // whether its value is moved at the point being checked, or which of its parts are: a
    // field moved out, or a field of the variant a `match` found, moved out through a
    // binding. A use meets a moved part when it uses the part, what is inside it or what
    // holds it (see `meets`). `Flow.gone` says that a local holds no value on every path, as a
    // buffered writer must where it leaves its scope (see `unfinished`). An `if` checks each block
    // from the state before it and joins their ends; a loop is checked once, with each
    // local from outside marked `pending`, and at its end a value that the next pass
    // would find moved is reported at its first use in the body.

    /// Whether the point being checked can't be reached: after a `return`, `break`,
    /// `continue` or `panic`. The code there is not checked for moves.
    dead: bool = false,
    /// Calls that resolved to the simulator fixture’s unrestricted root projection.
    sim_root: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// The world each capability narrowing borrows, by the checked expression.
    narrowed_capability: std.AutoArrayHashMapUnmanaged(*const ast.Expr, NarrowedCapability) = .empty,

    // Narrowing. A test for null narrows a value in the code it guards: the block of an
    // `if`, the code after the conditions that failed, the body of a `for` (see
    // `loopBody`), or the right side of `&&` or `||`;
    // and after an `if`, a `match` or a loop, the rest of the block, when every path through
    // it that reaches there narrows the value (see `branches`). Each place adds its notes as
    // it starts and removes them as it ends, so a narrowing never outlives its place. An
    // assignment marks every narrowing of the value it changes as ended, in place, so the
    // mark outlives the block it is in: after a statement that holds an assignment on a
    // path that reaches the code after it, the value is optional again. A pass of a loop
    // starts narrowed only where every path to it is (see `repeat`).

    /// The notes for the point being checked, the most recent last.
    notes: std.ArrayList(Note) = .empty,
    /// The comparison on the right of `&&` or `||` that tests a prefix by its length, and where the
    /// length test before it starts, which its fix takes too (see `operators.lengthTest`).
    prefix_from: ?struct { compare: *const ast.Expr, start: u32 } = null,
    /// The null test or `match` checking its operand `side`, so that `never-error` on
    /// `x.error` there, `side`, gives the fix that reader needs (see `exprs.noError`).
    error_reader: ?ErrorReader = null,
    /// The condition, or the `&&`, `||` or `!` in a value, that the test being checked may
    /// stand in, so that the fix of a test that can't fail folds its constant through what
    /// is around it (see `operators.neverNullFix`).
    test_root: ?TestRoot = null,

    pub const ErrorReader = struct {
        /// The `match`, or the null test.
        at: *const ast.Expr,
        side: *const ast.Expr,
    };

    pub const TestRoot = struct {
        expr: *const ast.Expr,
        /// What `expr` is the whole condition of, if anything.
        of: Head = .value,

        pub const Head = union(enum) {
            value,
            /// Condition `k` of the `if` `e`: of its `if`, or of an `else if`.
            @"if": struct { e: *const ast.Expr, k: usize },
            /// `for cond {`.
            loop: ast.For,
        };
    };

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .dead = .saved,
        .sim_root = .grown,
        .narrowed_capability = .grown,
        .notes = .saved,
        .prefix_from = .unchanged, // `logic` restores it
        .error_reader = .unchanged, // each reader restores it
        .test_root = .unchanged, // each root restores it
    };
};

fn samePath(a: []const []const u8, b: []const []const u8) bool {
    return a.len == b.len and startsWith(a, b);
}

/// The state of a local's value at a point of a body, over every path to it.
pub const Flow = struct {
    /// Set when the value is moved on some path.
    moved: ?Move = null,
    /// The parts moved out of it on some path, each once.
    parts: []const PartMove = &.{},
    /// The parts given a new value on every path (see `Fresh`).
    fresh: []const Fresh = &.{},
    /// Set when, on some path, the value comes unchanged from the head of the loop at this
    /// depth, and so from the head of each loop inside that one too.
    pending: ?u32 = null,
    /// For a `let` declared without a value: set when it has none on some path, with why.
    unset: ?Unset = null,
    /// For such a `let`: the assignment that gave it its value on some path, by the offset
    /// of its target.
    set: ?u32 = null,
    /// For a local that holds a view: each change, on some path since it was bound, to what
    /// the view lies in. The view is gone, and a read of it is the error at each change.
    changed: []const Change = &.{},
    /// For a `let` declared without a value: each view it is given, on some path.
    bound: []const Bound = &.{},
    /// For a block: what its tasks have borrowed, and the places they write, on some path,
    /// until its `}`.
    borrows: []const TaskBorrow = &.{},
    /// Set when the local holds no value on every path: each moved it, or none gave it
    /// one yet. A buffered writer leaves its scope so (see `Checker.unfinished`). For a
    /// local that may hold a buffered writer, also a path where it holds its null or its
    /// error: a test shows it, or it was given so (see `Checker.holdsNone`).
    gone: bool = false,
    /// For a buffered writer: the assignment that gave it its value on some path, by the
    /// offset of its target, for the error when a pass of a loop leaves it unfinished;
    /// or the place borrowed with `mut` that may have (see `Checker.endBorrowed`).
    given: ?u32 = null,
    /// Not `gone`, but moved on every path where `guard` holds: moved in the block of an
    /// `if` on it and not on the other path. A later test of the guard makes it `gone`
    /// where the guard holds (see `guardShows`).
    gone_if: ?Guard = null,
    /// For a `List`: its count of writes (`writes + indirect_writes`) just after a `->clear()`
    /// of it on every path. Equal to the count now: no write since, so it holds nothing.
    cleared: ?u32 = null,

    /// Whether the part `names` reach, or the whole with none, is moved on every path.
    pub fn movedOut(f: Flow, names: []const []const u8) bool {
        if (f.gone) return true;
        for (f.parts) |q| if (q.every and startsWith(names, q.names)) return true;
        return false;
    }

    pub fn join(arena: Allocator, a: Flow, b: Flow) !Flow {
        var parts: std.ArrayList(PartMove) = .empty;
        for (a.parts) |p| {
            var x = p;
            x.every = p.every and b.movedOut(p.names);
            try parts.append(arena, x);
        }
        for (b.parts) |p| {
            for (a.parts) |q| {
                if (samePath(p.names, q.names)) break;
            } else {
                var x = p;
                x.every = p.every and a.movedOut(p.names);
                try parts.append(arena, x);
            }
        }
        var fresh: std.ArrayList(Fresh) = .empty;
        for (a.fresh) |x| for (b.fresh) |y| {
            if (samePath(x.names, y.names)) try fresh.append(arena, .{ .names = x.names, .depth = @min(x.depth, y.depth) });
        };
        var changed: std.ArrayList(Change) = .empty;
        try changed.appendSlice(arena, a.changed);
        for (b.changed) |x| {
            for (a.changed) |y| {
                if (x.at == y.at) break;
            } else try changed.append(arena, x);
        }
        var bound: std.ArrayList(Bound) = .empty;
        try bound.appendSlice(arena, a.bound);
        for (b.bound) |x| {
            for (a.bound) |y| {
                if (x.at == y.at) break;
            } else try bound.append(arena, x);
        }
        var borrows: std.ArrayList(TaskBorrow) = .empty;
        try borrows.appendSlice(arena, a.borrows);
        for (b.borrows) |x| {
            for (a.borrows) |y| {
                if (x.at == y.at and x.path.eql(y.path)) break;
            } else try borrows.append(arena, x);
        }
        return .{
            .moved = a.moved orelse b.moved,
            .changed = changed.items,
            .bound = bound.items,
            .borrows = borrows.items,
            .parts = parts.items,
            .fresh = fresh.items,
            .pending = if (a.pending) |x| (if (b.pending) |y| @min(x, y) else x) else b.pending,
            .unset = a.unset orelse b.unset,
            .set = a.set orelse b.set,
            .gone = a.gone and b.gone,
            .given = a.given orelse b.given,
            .gone_if = if (a.gone) b.gone_if else if (b.gone) a.gone_if else if (Guard.eql(a.gone_if, b.gone_if)) a.gone_if else null,
            .cleared = if (a.cleared != null and b.cleared != null and a.cleared.? == b.cleared.?) a.cleared else null,
        };
    }
};

/// A test of an immutable `bool` local, `local`, as an `if` writes it, `g` or `!g`: it holds
/// where the local is `value`. The local never changes, so every test of it agrees.
pub const Guard = struct {
    local: u32,
    value: bool,

    pub fn eql(a: ?Guard, b: ?Guard) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.local == y.local and x.value == y.value;
    }

    fn not(g: Guard) Guard {
        return .{ .local = g.local, .value = !g.value };
    }
};

/// The guard a checked condition `v` is, if it is one: an immutable `bool` local, or `!` of one.
pub fn guardOf(c: *Checker, v: *const C.Expr) ?Guard {
    return switch (v.kind) {
        .local => |i| if (v.type == .bool and !c.locals.items[i].mutable) .{ .local = i, .value = true } else null,
        .not => |x| if (guardOf(c, x)) |g| g.not() else null,
        else => null,
    };
}

/// Where test `t` holds (`holds`), or fails, and is a guard: each local moved on every path
/// where that guard holds is moved on every path here. In `flows`, or with none, here.
pub fn guardShows(c: *Checker, t: Tests, holds: bool, flows: ?[]Flow) void {
    const g = t.guard orelse return;
    const here: Guard = if (holds) g else g.not();
    for (c.locals.items, 0..) |*l, i| {
        const f = if (flows) |fs| (if (i < fs.len) &fs[i] else continue) else &l.flow;
        if (Guard.eql(f.gone_if, here)) f.gone = true;
    }
}

/// After an `if` with one condition, `t`, and its paths: `yes`, the end of its block,
/// and `no`, the end of its `else` or the path where the condition fails. A local moved
/// on every path of one and not of the other is moved where the guard says so, in `after`,
/// the paths joined.
pub fn guardJoin(c: *Checker, t: Tests, yes: State, no: State, after: State) !State {
    const g = t.guard orelse return after;
    if (yes.dead or no.dead or after.dead) return after;
    const flows = try c.scratchAlloc().dupe(Flow, after.flows);
    const n = @min(flows.len, yes.flows.len, no.flows.len);
    for (flows[0..n], yes.flows[0..n], no.flows[0..n]) |*f, y, x| {
        if (f.gone or y.gone == x.gone) continue;
        f.gone_if = if (y.gone) g else g.not();
    }
    return .{ .dead = false, .flows = flows };
}

/// Why a `let` declared without a value, as `let size: u8`, has no value on a path, for
/// the error at a read there. A branch it is assigned in gives each of its paths that
/// doesn't assign it the reason of its own (see `Checker.arrive`).
pub const Unset = struct {
    why: Why,
    /// What the message names: the name declared, the `if`, the block, the arm's first
    /// pattern or the operator, by its offset.
    at: u32,
    /// For `arm`, the patterns.
    span: [2]u32 = .{ 0, 0 },
    /// For `no_else`, the number of conditions of the `if`.
    conds: usize = 0,

    const Why = enum {
        /// Nothing has assigned it since it was declared.
        declared,
        /// The `if` has no `else`, and the path where its conditions fail doesn't assign it.
        no_else,
        /// A block of an `if` doesn't assign it.
        block,
        /// An arm of a `match` doesn't assign it.
        arm,
        /// It is assigned on the right of `&&`, `||` or `??`, which runs only sometimes.
        right_side,
    };

    pub fn eql(a: Unset, b: Unset) bool {
        return a.why == b.why and a.at == b.at;
    }
};

/// The step of a path to an item of a list, as `xs[i]`, whichever item it is: two meet, so
/// two items of one list are never borrowed apart, and a path through one is never narrowed,
/// since the next `xs[i]` may be another (see `Path.narrowable`).
pub const item_step = "[]";
const union_mark = @import("c_structs.zig").union_mark;

/// A value a test for null can narrow: a local or a parameter, then the fields reached
/// from it, as `line.to.tag`. Any other value tested, such as a call, has no `local`, and
/// is known by its text, for the error when it is tested and then used as what it holds.
pub const Path = struct {
    local: ?u32,
    fields: []const []const u8 = &.{},
    /// As written, without outer parentheses.
    text: []const u8,
    /// The view an argument is, as written, when the path is the place it lies in, which
    /// the argument holds borrowed (see `Checker.heldPaths`).
    via: ?[]const u8 = null,

    /// The path as a test for null narrows it: the same, or for one through an item of a
    /// list, a value known by its text alone, which no test narrows.
    pub fn narrowable(p: Path) Path {
        for (p.fields) |f| if (std.mem.eql(u8, f, item_step)) return .{ .local = null, .text = p.text };
        return p;
    }

    pub fn eql(a: Path, b: Path) bool {
        if (a.local == null or b.local == null) return a.local == null and b.local == null and std.mem.eql(u8, a.text, b.text);
        if (a.local != b.local or a.fields.len != b.fields.len) return false;
        for (a.fields, b.fields) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }

    /// Whether `a` is `b` or a value that holds it: `p` and `p.at` hold `p.at.x`. Two fields
    /// of one C union are one place (`c_structs.union_mark`), so each holds the other.
    pub fn holds(a: Path, b: Path) bool {
        if (a.local == null or a.local != b.local or a.fields.len > b.fields.len) return false;
        for (a.fields, b.fields[0..a.fields.len]) |x, y| {
            if (std.mem.eql(u8, x, y)) continue;
            if (std.mem.startsWith(u8, x, union_mark) and std.mem.startsWith(u8, y, union_mark)) continue;
            return false;
        }
        return true;
    }
};

test "paths" {
    const p: Path = .{ .local = 1, .text = "p" };
    const at: Path = .{ .local = 1, .fields = &.{"at"}, .text = "p.at" };
    const at_x: Path = .{ .local = 1, .fields = &.{ "at", "x" }, .text = "p.at.x" };
    const weight: Path = .{ .local = 1, .fields = &.{"weight"}, .text = "p.weight" };
    // A value holds itself and what is inside it, not a sibling or what holds it.
    try std.testing.expect(p.holds(at_x) and at.holds(at_x) and at.holds(at));
    try std.testing.expect(!at_x.holds(at) and !weight.holds(at_x));
    try std.testing.expect(!(Path{ .local = 2, .text = "q" }).holds(at));
    try std.testing.expect(at.eql(.{ .local = 1, .fields = &.{"at"}, .text = "(p).at" }) and !at.eql(at_x));
    // A value that is not a path is known by its text, and holds nothing.
    const call: Path = .{ .local = null, .text = "f(n)" };
    try std.testing.expect(call.eql(.{ .local = null, .text = "f(n)" }) and !call.eql(p) and !call.holds(call));
}

/// A value tested for null, and the test, as `x != null`. `ended` is set when an assignment
/// after the test ended what it showed.
pub const Tested = struct { path: Path, test_: *const ast.Expr, ended: ?Note.End = null, by: Note.By = .tested };

/// What a condition shows about the values it tests for null, where it holds and where it
/// fails. A test shows that `x` is not null wherever the program can only be if the test
/// came out that way.
pub const Tests = struct {
    /// Not null where it holds, and where it fails.
    some_true: []const Tested = &.{},
    some_false: []const Tested = &.{},
    /// Null where it holds, and where it fails.
    none_true: []const Tested = &.{},
    none_false: []const Tested = &.{},
    /// What the test showed not null where it holds, and where it fails, before an
    /// assignment in the condition ended it: for the error at a use.
    ended_true: []const Tested = &.{},
    ended_false: []const Tested = &.{},
    /// Every value tested.
    all: []const Tested = &.{},
    /// Set when the condition is a guard (see `guardShows`).
    guard: ?Guard = null,
};

/// A condition, checked, and what it shows.
pub const Cond = struct { value: *C.Expr, tests: Tests = .{} };

/// What the code being checked knows of a value that may be null: that a test narrowed it,
/// or, for the error when it is used as what it holds, why no test does.
pub const Note = struct {
    path: Path,
    /// The test the note comes from, as `x != null`, or for a narrowing `by` an assignment
    /// or a starting value, the place assigned or the value (see `By`).
    test_: *const ast.Expr,
    kind: Kind,
    variant: ?*const C.VariantArm = null,
    /// For `narrowed` and `null_here`: set once an assignment to the value, or to one that
    /// holds it, ends it.
    ended: ?End = null,
    /// For `narrowed`, `partial` and `loop_exit`: the `if`, `match` or loop after which every
    /// path, or only some, narrows the value, for a note made after one.
    after: ?After = null,
    /// For `narrowed` and `partial`: what showed the value isn't null. After an `if`, a
    /// `match` or a loop, `assigned` when an assignment did so on any path through it.
    /// For `null_here`, `matched` in a `null` arm.
    by: By = .tested,
    /// For `loop_exit`: the path out of the loop that doesn't narrow the value.
    exit: ?Exit = null,

    pub const By = enum {
        /// A test for null, `test_`.
        tested,
        /// An assignment of a value that isn't null to the place `test_`.
        assigned,
        /// A starting value that isn't null, `test_`.
        declared,
        /// An arm of the `match` `test_` on it, which takes its values alone or its null.
        matched,
    };

    pub const Kind = enum {
        /// Not null here: the value has the type its optional holds.
        narrowed,
        /// A single enum variant tested by a match arm. Scoped to that arm.
        variant,
        /// After an `if` or a `match` that narrows it on some paths that reach the code after
        /// it, but not all.
        partial,
        /// After an `if` that narrows it in a block.
        after_block,
        /// After `&&` or `||`, which narrows it on the right.
        after_operand,
        /// Where `test_` shows it is null.
        null_here,
        /// Where `test_` doesn't show whether it is null.
        maybe_null,
        /// Tested, but not a path, so never narrowed.
        not_a_path,
        /// After a `for` whose condition, which `test_` is part of, narrows it in the body.
        after_loop,
        /// After a loop that some paths out of narrow it, but not `exit`. `ended` is the
        /// assignment that ended its narrowing on `exit`, if one did.
        loop_exit,
    };

    /// The assignment at `at`, by the offset of its target, or with `borrowed`, the place
    /// borrowed there with `mut` or `->`. `loop` is set where it ends the narrowing at the
    /// start of a later pass of a loop, which it reaches on a path from the end of a pass.
    pub const End = struct { at: u32, borrowed: ?Borrowed = null, loop: ?InLoop = null, yielded: bool = false };

    /// A place borrowed with `mut`, or with `->` when `arrow`, by its span in the source.
    const Borrowed = struct { span: [2]u32, arrow: bool };

    const InLoop = struct {
        /// The loop, from its `for` to the end of its body.
        span: [2]u32,
        /// The path the assignment reaches there by.
        via: Via,
    };
};

/// A path back to the loop head, through fallthrough or `continue`.
const Via = union(enum) { end: u32, @"continue": u32 };
pub const Pass = struct { notes: []const Note, via: Via };

pub const Plan = struct {
    lost: std.ArrayList(Lost) = .empty,
    passes: std.ArrayList(Pass) = .empty,
    /// Locals which on entry don't hold a buffered writer but on a later pass might.
    held: std.ArrayList(u32) = .empty,

    pub const Lost = struct { index: usize, end: Note.End };
};

/// The number of narrowings of `p` in `notes` that hold.
pub fn liveCount(notes: []const Note, p: Path) u32 {
    var n: u32 = 0;
    for (notes) |x| {
        if (x.kind == .narrowed and x.ended == null and x.path.eql(p)) n += 1;
    }
    return n;
}

/// The last note in `notes` that narrows `p`, ended (`ended`) or not.
pub fn lastNarrowing(notes: []const Note, p: Path, ended: bool) ?Note {
    var i = notes.len;
    while (i > 0) {
        i -= 1;
        const x = notes[i];
        if (x.kind == .narrowed and (x.ended != null) == ended and x.path.eql(p)) return x;
    }
    return null;
}

/// The innermost single-variant arm on this path, including an ended proof.
pub fn lastVariant(notes: []const Note, p: Path) ?Note {
    var i = notes.len;
    while (i > 0) {
        i -= 1;
        const note = notes[i];
        if (note.kind == .variant and note.path.eql(p)) return note;
    }
    return null;
}

/// The assignment that ends a narrowing on a path to the next pass.
pub fn passEnd(end: Note.End, via: Via, span: [2]u32) Note.End {
    return .{ .at = end.at, .borrowed = end.borrowed, .loop = .{ .span = span, .via = via } };
}

/// An `if`, a `match` or a loop, after which a note holds.
pub const After = struct {
    /// The offset of its keyword.
    at: u32,
    kind: enum { @"if", match, loop },

    pub fn of(e: *const ast.Expr) After {
        return .{ .at = e.start, .kind = if (e.kind == .@"if") .@"if" else .match };
    }

    /// The keyword, quoted for a message, or `loop`.
    pub fn word(a: After) []const u8 {
        return switch (a.kind) {
            .@"if" => "`if`",
            .match => "`match`",
            .loop => "loop",
        };
    }
};

/// A path out of a loop to the code after it.
const Exit = struct {
    way: union(enum) {
        /// Where the condition, this one, fails.
        cond: *const ast.Expr,
        /// The `break` at this offset.
        @"break": u32,
        /// A range loop that runs no passes.
        zero,
        /// The end of a range loop's last pass: the `continue` at this offset, or with
        /// none, the end of the body.
        last: ?u32,
    },
    /// For a note made of it: whether a test shows the value is null there.
    null_there: bool = false,
};

/// A path that reaches the code after an `if`, a `match` or a loop: the notes at its end,
/// and for a loop, which path out it is.
const Arrival = struct { notes: []const Note, exit: ?Exit = null };

/// The narrowing of an `if`, a `match` or a loop while its blocks are checked (see
/// `Checker.branches`).
pub const Branches = struct {
    after: After,
    /// The number of notes from before it, and their ends then.
    outer: usize,
    before: []?Note.End,
    /// The ends of every note as the current block starts, and so the notes then.
    chain: []?Note.End = &.{},
    /// The values a block, or a loop's body, sees narrowed by a condition.
    narrowed: std.ArrayList(Tested) = .empty,
    /// What the last condition so far shows where it fails: narrowed in the next block, if
    /// there is one.
    pending: []const Tested = &.{},
    /// Each path that reaches the code after it.
    paths: std.ArrayList(Arrival) = .empty,
};

/// Whether `v`, assigned or given as a starting value, narrows the place it goes to: it is
/// a `?T` that is never null. Not when `T` is itself an optional, as in a `??u8`: a test
/// of the place would then test the inner optional rather than the outer one.
pub fn narrowsPlace(v: *const C.Expr) bool {
    return v.type.isOptional() and !v.type.item().isOptional() and nonNull(v);
}

/// Whether `v`, a value of an optional type or of a `T!E`, is null or an error as written,
/// so that it holds nothing of what its type may.
pub fn holdsNothing(v: *const C.Expr) bool {
    return switch (v.kind) {
        .null, .fail => true,
        .ok => |x| if (x) |inner| holdsNothing(inner) else false,
        .wrap => |inner| holdsNothing(inner),
        else => false,
    };
}

/// Whether `v`, a value of an optional type, is never null.
fn nonNull(v: *const C.Expr) bool {
    const blocks = switch (v.kind) {
        .wrap => return true,
        // With no `else`, the path where every condition fails gives nothing.
        .@"if" => |i| if (i.blocks.len > i.conds.len) i.blocks else return false,
        else => return false,
    };
    for (blocks) |b| {
        if (b.value) |x| if (!nonNull(x)) return false;
    }
    return true;
}

/// Whether `n` narrows a `T!E` to its value, by a test of its error: the note of `x` from
/// `x.error == null` or a `match x.error`, not that of `x.error` itself.
pub fn resultNote(n: Note) bool {
    const t = stripParens(n.test_);
    const side = stripParens(switch (t.kind) {
        .binary => |b| if (isNull(b.lhs)) b.rhs else b.lhs,
        .match => |m| m.subject,
        else => return false,
    });
    if (side.kind != .field or !std.mem.eql(u8, side.kind.field.name.text, "error")) return false;
    const f = n.path.fields;
    return f.len == 0 or !std.mem.eql(u8, f[f.len - 1], "error");
}

fn hasPath(list: []const Tested, p: Path) bool {
    for (list) |x| {
        if (x.path.eql(p)) return true;
    }
    return false;
}

pub fn unite(arena: Allocator, a: []const Tested, b: []const Tested) ![]const Tested {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return std.mem.concat(arena, Tested, &.{ a, b });
}

pub fn intersect(arena: Allocator, a: []const Tested, b: []const Tested) ![]const Tested {
    var out: std.ArrayList(Tested) = .empty;
    for (a) |x| {
        if (hasPath(b, x.path)) try out.append(arena, x);
    }
    return out.items;
}

/// Adds the place each assignment with `=` in `e` assigns, at any depth, to `out`.
pub fn assignsInExpr(arena: Allocator, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) error{OutOfMemory}!void {
    try ast.walk(e, Assigns{ .arena = arena, .out = out });
}

const Assigns = struct {
    arena: Allocator,
    out: *std.ArrayList(*const ast.Expr),

    pub fn expr(w: Assigns, e: *const ast.Expr) error{OutOfMemory}!void {
        // An anonymous function assigns no name outside it: it reads them. Borrowing is no
        // assignment: what it ends is known only with its parameter.
        if (e.kind != .anon) try e.children(w);
    }

    // A compound assignment, as `x += 1`, can't store null, so it ends no narrowing.
    pub fn assign(w: Assigns, a: ast.Assign) error{OutOfMemory}!void {
        if (a.op == null) try w.out.append(w.arena, a.target);
        try w.expr(a.value);
    }
};

/// The flow of each local at a point, or a point that can't be reached.
pub const State = struct {
    dead: bool,
    flows: []const Flow,
};

/// The state where two paths meet. `a` is null before the first path is known.
pub fn joinStates(arena: Allocator, snapshots: Allocator, a: ?State, b: State) !State {
    const x = a orelse return b;
    if (x.dead) return b;
    if (b.dead) return x;
    const n = @min(x.flows.len, b.flows.len);
    const out = try snapshots.alloc(Flow, n);
    for (out, x.flows[0..n], b.flows[0..n]) |*o, p, q| o.* = try Flow.join(arena, p, q);
    return .{ .dead = false, .flows = out };
}

test "Flow.join: a part is moved on every path only where each path moved it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Move = .{ .at = 4, .end = 5, .into = "into `close`", .span = .{ 0, 5 } };
    const sender: PartMove = .{ .names = &.{"sender"}, .move = m, .text = "`ch.sender`", .type = .u8, .assignable = true };
    const receiver: PartMove = .{ .names = &.{"receiver"}, .move = m, .text = "`ch.receiver`", .type = .u8, .assignable = true };
    const both: Flow = .{ .parts = &.{ sender, receiver } };
    const one: Flow = .{ .parts = &.{sender} };
    for ([_][2]Flow{ .{ both, one }, .{ one, both } }) |pair| {
        const joined = try Flow.join(a, pair[0], pair[1]);
        try std.testing.expectEqual(2, joined.parts.len);
        for (joined.parts) |p| try std.testing.expectEqual(std.mem.eql(u8, p.names[0], "sender"), p.every);
    }
}

test "joinStates" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Move = .{ .at = 4, .end = 5, .into = "into `b`", .span = .{ 0, 5 } };
    const left: State = .{ .dead = false, .flows = &.{ .{ .moved = m }, .{ .pending = 2 }, .{}, .{} } };
    const right: State = .{ .dead = false, .flows = &.{ .{}, .{ .pending = 1 }, .{ .pending = 3 } } };
    const joined = try joinStates(a, a, left, right);
    // Moved on one path is moved; the outermost loop a value is pending from wins; a
    // local only one side knows of is dropped.
    try std.testing.expectEqual(3, joined.flows.len);
    try std.testing.expectEqual(4, joined.flows[0].moved.?.at);
    try std.testing.expectEqual(1, joined.flows[1].pending.?);
    try std.testing.expectEqual(3, joined.flows[2].pending.?);
    // A path that can't be reached adds nothing.
    const dead: State = .{ .dead = true, .flows = &.{} };
    try std.testing.expectEqual(4, (try joinStates(a, a, dead, left)).flows.len);
    try std.testing.expectEqual(4, (try joinStates(a, a, left, dead)).flows.len);
    try std.testing.expect((try joinStates(a, a, null, dead)).dead);
    // A `let` declared without a value has none after the join when one path has none,
    // and the join keeps an assignment from either path, for the error at a second one.
    const none: Flow = .{ .unset = .{ .why = .block, .at = 7 } };
    const set: Flow = .{ .set = 9 };
    const once = try joinStates(a, a, .{ .dead = false, .flows = &.{ set, set } }, .{ .dead = false, .flows = &.{ none, set } });
    try std.testing.expectEqual(7, once.flows[0].unset.?.at);
    try std.testing.expectEqual(9, once.flows[0].set.?);
    try std.testing.expectEqual(null, once.flows[1].unset);
    // A view whose owner changed on one path is gone after the join, each change once.
    const x: Change = .{ .at = 3, .place = "s", .how = "assigned", .owner = "s" };
    const y: Change = .{ .at = 8, .place = "s", .how = "assigned", .owner = "s" };
    const views = try joinStates(a, a, .{ .dead = false, .flows = &.{ .{ .changed = &.{x} }, .{} } }, .{ .dead = false, .flows = &.{ .{ .changed = &.{ x, y } }, .{ .changed = &.{y} } } });
    try std.testing.expectEqual(2, views.flows[0].changed.len);
    try std.testing.expectEqual(8, views.flows[1].changed[0].at);
    // The views a `let` declared without a value is given on either path, each once.
    const b1: Bound = .{ .at = 4, .views = &.{.static}, .owner_fix = "" };
    const b2: Bound = .{ .at = 6, .views = &.{.static}, .owner_fix = "" };
    const given = try joinStates(a, a, .{ .dead = false, .flows = &.{.{ .bound = &.{b1} }} }, .{ .dead = false, .flows = &.{.{ .bound = &.{ b1, b2 } }} });
    try std.testing.expectEqual(2, given.flows[0].bound.len);
    try std.testing.expectEqual(6, given.flows[0].bound[1].at);
    // A value is gone after the join only when it is gone on both paths.
    const ended = try joinStates(a, a, .{ .dead = false, .flows = &.{ .{ .gone = true }, .{ .gone = true } } }, .{ .dead = false, .flows = &.{ .{ .gone = true }, .{ .given = 5 } } });
    try std.testing.expect(ended.flows[0].gone);
    try std.testing.expect(!ended.flows[1].gone);
    try std.testing.expectEqual(5, ended.flows[1].given.?);
}

test "holdsNothing" {
    var null_: C.Expr = .{ .type = .err, .kind = .null };
    var writer: C.Expr = .{ .type = .err, .kind = .{ .local = 0 } };
    var some: C.Expr = .{ .type = .err, .kind = .{ .wrap = &writer } };
    try std.testing.expect(holdsNothing(&null_));
    try std.testing.expect(holdsNothing(&.{ .type = .err, .kind = .{ .fail = &writer } }));
    // A `?T!E` given null holds nothing, and one given a value or a call's result may.
    try std.testing.expect(holdsNothing(&.{ .type = .err, .kind = .{ .ok = &null_ } }));
    try std.testing.expect(!holdsNothing(&.{ .type = .err, .kind = .{ .ok = &some } }));
    try std.testing.expect(!holdsNothing(&some));
    try std.testing.expect(!holdsNothing(&writer));
}

/// The path `e` names, or for any other value, its text alone.
pub fn pathOf(c: *Checker, e: *const ast.Expr) !Path {
    // `x.*`, the whole value written through `x`, is `x`'s place.
    const inner = e.wholeWrite() orelse stripParens(e);
    const text_ = c.source(inner);
    var fields: std.ArrayList([]const u8) = .empty;
    var root = inner;
    while (root.kind == .field or root.kind == .index) {
        if (root.kind == .index) {
            // Any item of a list, which holds all of them (see `item_step`).
            try fields.append(c.arena, item_step);
            root = stripParens(root.kind.index.object);
            continue;
        }
        try fields.append(c.arena, root.kind.field.name.text);
        root = stripParens(root.kind.field.object);
    }
    // A place a call hands out, borrowed where it stands (see `places.standBorrowed`).
    const i = if (c.places.stood.get(root)) |h| h else if (root.kind != .name) return .{ .local = null, .text = text_ } else c.findLocal(root.kind.name) orelse return .{ .local = null, .text = text_ };
    std.mem.reverse([]const u8, fields.items);
    return .{ .local = i, .fields = try cPlaces(c, c.locals.items[i].type, fields.items), .text = text_ };
}

/// `names`, the steps of a path from a value of type `t`, with each field of a C struct
/// written as the place it is there (`c_structs.CField.place`): a field of a union marked,
/// one reached through a member with no name or a macro, by C's names.
pub fn cPlaces(c: *Checker, t: Type, names: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at = t;
    for (names) |name| {
        if (std.mem.eql(u8, name, item_step)) {
            try out.append(c.arena, name);
            at = c.table.list.indexed(at.base()) orelse .err;
            continue;
        }
        const info = if (at.base().namedIndex()) |s| c.table.typeAt(s).* else {
            try out.append(c.arena, name);
            at = .err;
            continue;
        };
        // A macro's field first, as C expands it first.
        var k: ?usize = null;
        for (info.fields, 0..) |f, j| if (std.mem.eql(u8, f.name, name) and (k == null or (f.c != null and f.c.?.macro != null))) {
            k = j;
        };
        const j = k orelse {
            try out.append(c.arena, name);
            at = .err;
            continue;
        };
        const f = info.fields[j];
        if (f.c) |x| try out.appendSlice(c.arena, x.place) else try out.append(c.arena, name);
        at = f.type;
    }
    return out.items;
}

/// The number of tests that narrow `p` here.
pub fn narrowings(c: *Checker, p: Path) u32 {
    return liveCount(c.flow.notes.items, p);
}

/// `v`, the value of `e`, read as what it holds once for each test that narrows `e`
/// here: a `??u8` tested once is a `?u8`.
pub fn narrow(c: *Checker, e: *const ast.Expr, v: *C.Expr) !*C.Expr {
    if (narrowed(v.type) == null or c.flow.notes.items.len == 0) return v;
    const p = try pathOf(c, e);
    if (p.local == null) return v;
    var out = v;
    for (0..narrowings(c, p)) |_| {
        out = try c.new(narrowed(out.type) orelse break, .{ .payload = out });
    }
    return out;
}

/// The type of the place `p`, of type `t`, once each test that narrows it is applied,
/// with a step added to `steps` for each.
pub fn narrowPlace(c: *Checker, p: Path, t: Type, steps: *std.ArrayList(C.Step)) !Type {
    var out = t;
    for (0..narrowings(c, p)) |_| {
        out = narrowed(out) orelse break;
        try steps.append(c.arena, .payload);
    }
    return out;
}

/// The last note that narrows `e` here, if one does.
pub fn narrowedBy(c: *Checker, e: *const ast.Expr) !?Note {
    if (c.flow.notes.items.len == 0) return null;
    const p = try pathOf(c, e);
    var i = c.flow.notes.items.len;
    while (i > 0) {
        i -= 1;
        const n = c.flow.notes.items[i];
        if (n.kind == .narrowed and n.ended == null and n.path.eql(p)) return n;
    }
    return null;
}

/// Why the narrowing `n` holds, for a message: "`a != null` on line 4 narrowed it", "the
/// assignment on line 4 gave it a value", or after an `if`, "the `if` on line 4 leaves
/// when it is null".
pub fn whyNarrowed(c: *Checker, n: Note) ![]const u8 {
    const line = lineOf(c, n.test_.start);
    const result = resultNote(n);
    if (pullHead(c, n)) |at| return c.print("the `for let` on line {d} ends where it is null", .{lineOf(c, at)});
    if (n.after) |a| {
        const word = a.word();
        if (a.kind == .loop) {
            if (n.by == .assigned) return c.print("every path out of the loop on line {d} leaves it with a value", .{lineOf(c, a.at)});
            return c.print("the loop on line {d} is left only where it {s}", .{ lineOf(c, a.at), if (result) "holds a value" else "isn't null" });
        }
        if (n.by == .assigned) return c.print("every path through the {s} on line {d} that reaches this line leaves it with a value", .{ word, lineOf(c, a.at) });
        return c.print("the {s} on line {d} leaves when it {s}", .{ word, lineOf(c, a.at), if (result) "holds an error" else "is null" });
    }
    return switch (n.by) {
        .tested => c.print("`{s}` on line {d} narrowed it", .{ c.source(n.test_), line }),
        .matched => if (result)
            c.print("the `null` arm of the `match` on line {d} takes it only where it holds no error", .{line})
        else
            c.print("this arm of the `match` on line {d} takes it only where it isn't null", .{line}),
        .assigned => c.print("the assignment on line {d} gave it a value", .{line}),
        .declared => c.print("it is declared with a value on line {d}", .{line}),
    };
}

/// Where the `for let` whose value `n` narrows is written, when the null test the loop
/// means, at the value's name (see `ast.For.pull`), narrows it.
fn pullHead(c: *Checker, n: Note) ?u32 {
    const a = n.after orelse return null;
    const i = n.path.local orelse return null;
    const l = c.locals.items[i];
    if (a.kind != .@"if" or n.path.fields.len != 0 or !l.pulled() or a.at != l.bound.?.decl.name.start) return null;
    return l.bound.?.decl.start;
}

/// The narrowing `n`, for a message: "the narrowing by `a != null` on line 4", or after an
/// `if`, "the narrowing after the `if` on line 4, which leaves when `a` is null".
pub fn narrowingText(c: *Checker, n: Note) ![]const u8 {
    const line = lineOf(c, n.test_.start);
    const result = resultNote(n);
    if (pullHead(c, n)) |at| return c.print("the narrowing by the `for let` on line {d}, which ends where `{s}` is null", .{ lineOf(c, at), n.path.text });
    if (n.after) |a| {
        const word = a.word();
        if (a.kind == .loop) {
            if (n.by == .assigned) return c.print("the narrowing after the loop on line {d}, which leaves `{s}` with a value on every path out of it", .{ lineOf(c, a.at), n.path.text });
            return c.print("the narrowing after the loop on line {d}, which is left only where `{s}` {s}", .{ lineOf(c, a.at), n.path.text, if (result) "holds a value" else "isn't null" });
        }
        if (n.by == .assigned) return c.print("the narrowing after the {s} on line {d}, which leaves `{s}` with a value on every path that reaches the code after", .{ word, lineOf(c, a.at), n.path.text });
        return c.print("the narrowing after the {s} on line {d}, which leaves when `{s}` {s}", .{ word, lineOf(c, a.at), n.path.text, if (result) "holds an error" else "is null" });
    }
    return switch (n.by) {
        .tested => c.print("the narrowing by `{s}` on line {d}", .{ c.source(n.test_), line }),
        .matched => c.print("the narrowing by the arm of the `match` on line {d}", .{line}),
        .assigned => c.print("the narrowing by the assignment on line {d}", .{line}),
        .declared => c.print("the narrowing by the value it is declared with on line {d}", .{line}),
    };
}

/// What ended a narrowing, for a message: "the assignment on line 4", or "borrowing `s`
/// with `mut` on line 4".
pub fn endText(c: *Checker, end: Note.End) ![]const u8 {
    if (end.yielded) return c.print("the writable `yield` on line {d}", .{lineOf(c, end.at)});
    const borrowed = end.borrowed orelse return c.print("the assignment on line {d}", .{lineOf(c, end.at)});
    // `let s = mut job.owner`, a writable `let`.
    const before = std.mem.trimEnd(u8, c.src.text[0..borrowed.span[0]], " ");
    if (std.mem.endsWith(u8, before, "mut") and std.mem.endsWith(u8, std.mem.trimEnd(u8, before[0 .. before.len - "mut".len], " "), "=")) return c.print("naming `{s}` with a writable `let` on line {d}", .{ c.src.text[borrowed.span[0]..borrowed.span[1]], lineOf(c, end.at) });
    return c.print("borrowing `{s}` with `{s}` on line {d}", .{ c.src.text[borrowed.span[0]..borrowed.span[1]], if (borrowed.arrow) "->" else "mut", lineOf(c, end.at) });
}

/// Ends every narrowing of `target`, and of what it holds, at `end`: an assignment to it.
/// What a test showed null is no longer known either (see `endBorrowed` for borrowing).
pub fn endNarrowing(c: *Checker, target: Path, end: Note.End) void {
    for (c.flow.notes.items) |*n| {
        if ((n.kind == .narrowed or n.kind == .null_here or n.kind == .variant) and n.ended == null and target.holds(n.path)) n.ended = end;
    }
}

/// Ends the narrowing of each value `e` assigns anywhere in it, before `e` is checked:
/// for code after `e` that is checked first (see `exprAt`).
pub fn endAssigned(c: *Checker, e: *const ast.Expr) !void {
    if (c.flow.notes.items.len == 0) return;
    var targets: std.ArrayList(*const ast.Expr) = .empty;
    try assignsInExpr(c.arena, e, &targets);
    for (targets.items) |t| endNarrowing(c, try pathOf(c, t), .{ .at = t.start });
}

/// The notes here, for code checked later than its place (see `exprAt`).
pub fn notesHere(c: *Checker) ![]const Note {
    return c.arena.dupe(Note, c.flow.notes.items);
}

/// Checks `e`, whose place is where `at` was taken by `notesHere`, though other code was
/// checked since: `e` sees what was narrowed and ended at its place, and nothing that
/// code ended. What `e` ends carries over to the first `kept` notes, which are the
/// same notes now as then. A value made of number literals is checked so, once it
/// knows its type.
pub fn exprAt(c: *Checker, at: []const Note, kept: usize, e: *const ast.Expr, want: ?Type) !*C.Expr {
    const now = c.flow.notes;
    defer c.flow.notes = now;
    c.flow.notes = .empty;
    try c.flow.notes.appendSlice(c.arena, at);
    const v = try c.expr(e, want);
    for (now.items[0..kept], c.flow.notes.items[0..kept]) |*n, m| {
        if (n.ended == null) n.ended = m.ended;
    }
    return v;
}

/// Adds the notes for the code where `t` holds (`holds`) or fails.
pub fn enter(c: *Checker, t: Tests, holds: bool) !void {
    const some = if (holds) t.some_true else t.some_false;
    const none = if (holds) t.none_true else t.none_false;
    const ended = if (holds) t.ended_true else t.ended_false;
    for (t.all) |x| {
        const kind: Note.Kind = if (x.path.local == null) .not_a_path else if (!hasPath(some, x.path) and !hasPath(none, x.path) and !hasPath(ended, x.path)) .maybe_null else continue;
        try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = kind, .by = x.by });
    }
    for (none) |x| if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = .null_here, .by = x.by });
    for (ended) |x| if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = .narrowed, .ended = x.ended, .by = x.by });
    for (some) |x| if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = .narrowed, .by = x.by });
}

/// The end of each note, to put back with `restoreEnds`.
fn ends(c: *Checker) ![]?Note.End {
    const out = try c.arena.alloc(?Note.End, c.flow.notes.items.len);
    for (out, c.flow.notes.items) |*o, n| o.* = n.ended;
    return out;
}

fn restoreEnds(c: *Checker, saved: []const ?Note.End) void {
    for (c.flow.notes.items[0..saved.len], saved) |*n, e| n.ended = e;
}

/// Starts the narrowing of an `if` or a `match`, `e`. Each block starts from what the
/// conditions before it show, as if the blocks before it hadn't run. After the whole, a
/// value is narrowed when it is narrowed at the end of every path that reaches the code
/// after: each block that doesn't leave, and with no `else`, the path where every
/// condition fails. What any of those paths ended is ended.
///
/// A loop is checked so too, with its paths out (see `exitLoop`) as the paths.
pub fn branches(c: *Checker, after: After) !Branches {
    const outer = c.flow.notes.items.len;
    return .{ .after = after, .outer = outer, .before = (try ends(c))[0..outer] };
}

/// Adds here, unless it can't be reached, as the path `way` out of the loop of `br`.
pub fn exitLoop(c: *Checker, br: *Branches, way: @FieldType(Exit, "way")) !void {
    if (!c.flow.dead) try br.paths.append(c.arena, .{ .notes = try notesHere(c), .exit = .{ .way = way } });
}

/// Adds the path out of the loop of `br` where its condition `cond`, which shows
/// `tests`, fails.
pub fn whereFails(c: *Checker, br: *Branches, cond: *const ast.Expr, tests: Tests) !void {
    const mark = c.flow.notes.items.len;
    try enter(c, tests, false);
    try exitLoop(c, br, .{ .cond = cond });
    c.flow.notes.shrinkRetainingCapacity(mark);
    try br.narrowed.appendSlice(c.arena, tests.some_true);
}

/// Starts a block, after its condition, which shows `tests`; the `else` and an arm of a
/// `match` have none.
pub fn blockStart(c: *Checker, br: *Branches, tests: ?Tests) !void {
    br.chain = try ends(c);
    try br.narrowed.appendSlice(c.arena, br.pending);
    br.pending = &.{};
    if (tests) |t| {
        try enter(c, t, true);
        try br.narrowed.appendSlice(c.arena, t.some_true);
    }
}

/// Ends a block, which `tests` guard, at its end: before the state from before it is
/// restored. What fails the tests holds for the blocks after.
pub fn blockEnd(c: *Checker, br: *Branches, tests: ?Tests) !void {
    if (!c.flow.dead) try br.paths.append(c.arena, .{ .notes = try notesHere(c) });
    c.flow.notes.shrinkRetainingCapacity(br.chain.len);
    restoreEnds(c, br.chain);
    if (tests) |t| {
        try enter(c, t, false);
        br.pending = t.some_false;
    }
}

/// Ends the narrowing of an `if`, a `match` or a loop, and leaves the notes for an error
/// at a use after it. `falls` is whether the path where every condition of an `if` fails
/// reaches the code after: the `if` has no `else`, and the conditions don't leave.
pub fn branchesEnd(c: *Checker, br: *Branches, falls: bool) !void {
    if (falls) try br.paths.append(c.arena, .{ .notes = try notesHere(c) });
    const paths = br.paths.items;
    const loop = br.after.kind == .loop;
    c.flow.notes.shrinkRetainingCapacity(br.outer);
    restoreEnds(c, br.before);
    for (c.flow.notes.items, 0..) |*n, i| for (paths) |p| {
        if (n.ended == null) n.ended = p.notes[i].ended;
    };
    for (br.narrowed.items) |x| {
        if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = if (loop) .after_loop else .after_block });
    }
    if (paths.len == 1 and (falls or loop)) {
        // The only path: what the failed conditions, or the code before the one way
        // out of the loop, show holds after.
        for (paths[0].notes[br.outer..]) |n| if (n.kind != .narrowed and n.kind != .variant) try c.flow.notes.append(c.arena, n);
    } else if (falls) for (br.pending) |x| {
        if (x.path.local != null) try c.flow.notes.append(c.arena, .{ .path = x.path, .test_ = x.test_, .kind = .maybe_null });
    };
    // Each value this `if` narrows somewhere, still in scope after it.
    var seen: std.ArrayList(Path) = .empty;
    for (paths) |p| for (p.notes[br.outer..]) |n| {
        if (n.kind != .narrowed) continue;
        const i = n.path.local orelse continue;
        if (c.locals.items[i].hidden) continue;
        for (seen.items) |s| {
            if (s.eql(n.path)) break;
        } else {
            try seen.append(c.arena, n.path);
            try narrowAfter(c, br, n.path);
        }
    };
}

/// Narrows `p` after the `if`, `match` or loop of `br` as far as every path narrows it; or
/// else leaves the note that says why it isn't. After a loop, that names the first path
/// out that doesn't, when another does.
fn narrowAfter(c: *Checker, br: *Branches, p: Path) !void {
    const have = narrowings(c, p);
    var least: u32 = std.math.maxInt(u32);
    // The last note of the `if` for `p` on any path. There is one: `p` is narrowed on one.
    var any: ?Note = null;
    // A narrowing that an assignment ended on a path that doesn't narrow `p`; whether a
    // path neither narrows `p` nor had a narrowing ended; whether a path narrowed it
    // inside a block.
    var ended: ?Note = null;
    var bare = false;
    var inside = false;
    // Whether an assignment narrows it on a path.
    var assigned = false;
    // Whether a path narrows it; the first that doesn't, and what ended it there.
    var some = false;
    var first: ?Exit = null;
    var first_end: ?Note.End = null;
    for (br.paths.items) |w| {
        var live: u32 = 0;
        var last: ?Note = null;
        var null_there = false;
        for (w.notes, 0..) |n, i| {
            if (!n.path.eql(p)) continue;
            if (n.kind == .null_here and n.ended == null) null_there = true;
            if (n.kind != .narrowed) continue;
            if (n.ended == null) live += 1;
            if (i >= br.outer) last = n;
        }
        least = @min(least, live);
        if (last) |l| {
            any = l;
            if (l.after != null or l.by != .tested) inside = true;
            if (l.by != .tested and l.by != .matched and l.ended == null) assigned = true;
        }
        if (live > have) {
            some = true;
            continue;
        }
        if (first == null) if (w.exit) |x| {
            first = x;
            first.?.null_there = null_there;
            if (last) |l| first_end = l.ended;
        };
        if (last != null and last.?.ended != null) ended = last else bare = true;
    }
    const by: Note.By = if (assigned) .assigned else .tested;
    if (least > have) {
        for (have..least) |_| try c.flow.notes.append(c.arena, .{ .path = p, .test_ = any.?.test_, .kind = .narrowed, .after = br.after, .by = by });
    } else if (some and first != null) {
        try c.flow.notes.append(c.arena, .{ .path = p, .test_ = any.?.test_, .kind = .loop_exit, .after = br.after, .by = by, .exit = first, .ended = first_end });
    } else if (!bare and ended != null) {
        try c.flow.notes.append(c.arena, ended.?);
    } else if (inside and br.after.kind != .loop) {
        try c.flow.notes.append(c.arena, .{ .path = p, .test_ = any.?.test_, .kind = .partial, .after = br.after, .by = by });
    }
}

pub fn lineOf(c: *Checker, offset: u32) u32 {
    return c.src.lineCol(offset).line;
}

/// A name for a fix to bind, free here: `y`, or `y2`, `y3`, … when it is taken.
pub fn freshName(c: *Checker) ![]const u8 {
    return freshNamed(c, "y");
}

/// `base`, or `base` and a number, whichever is free here (`nameFree`).
pub fn freshNamed(c: *Checker, base: []const u8) ![]const u8 {
    return freshAvoiding(c, base, &.{});
}

/// `freshNamed`, none of `taken` either: the names the same fix binds already.
pub fn freshAvoiding(c: *Checker, base: []const u8, taken: []const []const u8) ![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(c.arena, taken);
    for (c.locals.items) |l| if (!l.hidden) try all.append(c.arena, l.name);
    return c.file.freshName(c.arena, c.table, c.statement.text, all.items, base);
}

/// Whether a fix may bind `name` here, `taken` aside: no local in scope has it, and it
/// meets no name of the module nor any written in the body, on any line, in any block
/// (`FileScope.isFree`), so no local declared later, or in a nested block, clashes with it.
pub fn nameFree(c: *Checker, name: []const u8, taken: []const []const u8) bool {
    return c.findLocal(name) == null and c.file.isFree(c.table, c.statement.text, taken, name);
}

/// The place `e`, a value of type `t` a local is given, is read out of, as written,
/// when it is plain data, which the local holds a copy of, read through a field or an
/// item of a local the function can change: `entries[i]`, `c.entries[h]`, `p.at`.
/// Null for any other value (see `Local.copied_from`).
pub fn copiedPlace(c: *Checker, e: *const ast.Expr, t: Type) !?[]const u8 {
    if (t == .err or c.moves(t)) return null;
    const inner = stripParens(e);
    if (inner.kind != .field and inner.kind != .index) return null;
    const p = try pathOf(c, inner);
    const i = p.local orelse return null;
    const l = c.locals.items[i];
    if (!l.mutable or l.binding != null or l.loop.counter != null or l.loop.item != null) return null;
    // `Op.Add` is written as a field is.
    if (std.mem.indexOfScalar(u8, p.text, '\n') != null) return null;
    return p.text;
}

/// The place the view `e`, checked as `v`, is, as a fix writes it to read the view where
/// it lies: `xs[i]` for `xs.get(i)` on what can be indexed, which is null where `xs[i]`
/// panics, else `e` as written. Null for `try`, which would repeat a fallible call,
/// or for an optional or a `T!E`, which a test narrows only through a name.
pub fn viewPlace(c: *Checker, e: *const ast.Expr, v: *const C.Expr) !?[]const u8 {
    const inner = stripParens(e);
    if (inner.kind == .@"try") return null;
    if (inner.kind == .method_call and v.kind == .call) {
        const m = inner.kind.method_call;
        const args = v.kind.call.args;
        if (std.mem.eql(u8, m.name.text, "get") and m.args.len == 1 and !m.arrow and args.len == 2) if (c.table.list.indexed(args[0].type)) |item| {
            if (item.isOptional() or item.isUnion()) return null;
            return try c.print("{s}[{s}]", .{ c.source(m.object), c.source(m.args[0]) });
        };
    }
    if (v.type.isOptional() or v.type.isUnion()) return null;
    return c.source(inner);
}

/// The assignment of `value` to `target`, which starts with the name `name` of a copy of
/// the place `from`, rewritten to change the place, as `entries[i].val = 5`; the place
/// alone with `= …` when it takes more than a line.
pub fn inPlace(c: *Checker, from: []const u8, name: []const u8, target: *const ast.Expr, value: *const ast.Expr) ![]const u8 {
    const t = c.src.text;
    const out = try c.print("{s}{s}", .{ from, t[target.start + name.len .. value.end] });
    if (std.mem.indexOfScalar(u8, out, '\n') == null) return out;
    return c.print("{s}{s} = …", .{ from, t[target.start + name.len .. target.end] });
}

/// The value `p`, written `e`, of type `t`, as a fix binds it in `let y = …` to keep it
/// past a change to `p`: the function's own local taken, `own x`, and a copy, `.clone()`,
/// of a parameter, a field or a binding, which a `let` only views, or of a local in a loop,
/// which can't be taken in its every pass. Plain data is copied.
fn bindText(c: *Checker, p: Path, e: *const ast.Expr, t: Type, in_loop: bool) ![]const u8 {
    if (!c.moves(t)) return p.text;
    if (p.local) |i| {
        const l = c.locals.items[i];
        // The function's own local is taken: a view would end with the change.
        if (p.fields.len == 0 and !l.param and l.binding == null and !in_loop) return c.print("own {s}", .{p.text});
    } else if (isCall(stripParens(e))) return p.text;
    return try c.copyOf(p.text, t) orelse p.text;
}

/// `e`, a value nothing names, as a fix binds it, `let y = …`: each item of an array
/// literal and each field of a struct or variant literal in it, through the literals nested
/// in it, that is a place whose value moves, written as `bindText` gives it, `own s` or
/// `s.clone()`, a copy too for a local the body names after `e`, which `own` would leave
/// moved there. Where a call borrows a literal, its places are borrowed, but a `let` of
/// it takes them (`own-missing`, `move-parameter`). A call in it borrows its arguments,
/// and stays as written.
pub fn letText(c: *Checker, e: *const ast.Expr) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at = e.start;
    try ownItems(c, e, e.end, &out, &at);
    try out.appendSlice(c.arena, c.src.text[at..e.end]);
    return out.items;
}

/// `letText`'s walk: the text of `e` up to each place it rewrites goes to `out`, `at` the
/// offset written up to.
fn ownItems(c: *Checker, e: *const ast.Expr, end: u32, out: *std.ArrayList(u8), at: *u32) error{OutOfMemory}!void {
    switch (e.kind) {
        .paren => |p| try ownItems(c, p, end, out, at),
        .array_lit => |items| for (items) |x| try ownItem(c, x, "", end, out, at),
        // A field written by its name alone, `Named{ name }`, gets its name before the value.
        .struct_lit => |s| for (s.fields) |f| try ownItem(c, f.value, if (f.value.start == f.name.start) try c.print("{s}: ", .{f.name.text}) else "", end, out, at),
        else => {},
    }
}

fn ownItem(c: *Checker, x: *const ast.Expr, label: []const u8, end: u32, out: *std.ArrayList(u8), at: *u32) !void {
    const inner = stripParens(x);
    if (inner.kind == .array_lit or inner.kind == .struct_lit) return ownItems(c, inner, end, out, at);
    if (inner.kind != .name and inner.kind != .field) return;
    const p = try pathOf(c, inner);
    const t = c.pathType(p) orelse return;
    if (p.local == null or t == .err) return;
    const later = p.fields.len == 0 and try readAgain(c, p.local.?, inner, end);
    const text_ = try bindText(c, p, inner, t, later or c.loop.depth > 0);
    if (std.mem.eql(u8, text_, c.source(inner))) return;
    try out.appendSlice(c.arena, c.src.text[at.*..x.start]);
    try out.appendSlice(c.arena, label);
    try out.appendSlice(c.arena, text_);
    at.* = x.end;
}

/// Whether local `i`, written at `x` in a literal ending at `end` that a fix binds on the
/// line before its statement, is read from that line on, `x` aside: by its name, in the
/// statement before the literal too, as `pick(s.len(), [s])`, and past it, or by the name
/// of a local whose view lies in it, which `own` would end too. Read from the text, so a
/// later local of the name counts too.
fn readAgain(c: *Checker, i: u32, x: *const ast.Expr, end: u32) !bool {
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(c.arena, c.locals.items[i].name);
    for (c.locals.items, 0..) |l, j| {
        if (j == i or l.hidden) continue;
        for ([_][]const Within{ c.viewsHere(@intCast(j)), l.views.holds }) |ws| for (ws) |w| {
            if (w == .place and w.place.local == i) try names.append(c.arena, l.name);
        };
    }
    const Names = struct {
        names: []const []const u8,
        from: u32,
        skip: u32,
        found: bool = false,

        pub fn expr(n: *@This(), e: *const ast.Expr) void {
            if (n.found or e.end <= n.from) return;
            if (e.start >= n.from and e.start != n.skip and e.kind == .name) for (n.names) |name| {
                if (std.mem.eql(u8, e.kind.name, name)) n.found = true;
            };
            e.children(n);
        }
    };
    const from = if (c.statement.current) |s| @import("match.zig").stmtStart(s) else end;
    var n: Names = .{ .names = names.items, .from = from, .skip = x.start };
    ast.walk(c.statement.body, &n);
    return n.found;
}

/// Reports `e`, a `?T` of type `t` used where a `T` is needed, when a test for null
/// explains why it isn't narrowed here. Returns whether it did; if not, the caller
/// reports it as it would any optional. For a value or an error, `T!E`, the test is of
/// its error, and it may hold an error where an optional may be null.
pub fn notNarrowed(c: *Checker, e: *const ast.Expr, t: Type) !bool {
    const result = t.isUnion();
    if (c.flow.notes.items.len == 0 or !(t.isOptional() or result)) return false;
    const p = (try pathOf(c, e)).narrowable();
    var i = c.flow.notes.items.len;
    const note = while (i > 0) {
        i -= 1;
        const n = c.flow.notes.items[i];
        if (!n.path.eql(p)) continue;
        // Narrowed and still optional: an optional of an optional, tested once.
        if (n.kind == .narrowed and n.ended == null) return false;
        // Null no more: an assignment since gave it a value that may be null.
        if (n.kind == .null_here and n.ended != null) continue;
        break n;
    } else return false;
    const x = p.text;
    const ty = try c.tn(t);
    const test_ = c.source(note.test_);
    const line = lineOf(c, note.test_.start);
    const y = try freshName(c);
    const in_loop = c.loop.depth > 0;
    // What a fix binds while it is narrowed, before the change that ends it: what the
    // optional holds, or the value, taken or copied.
    const value = try bindText(c, p, e, if (result) t.unionValue() else t, in_loop);
    const w = try wordsFor(c, x, t);
    const elsewhere = if (result)
        try c.print("test it where it is used, as in `if {s}.error == null {{ … }}`, or leave first: `{s}`, then use `{s}`", .{ x, w.guard, x })
    else
        try c.print("test it where it is used, as in `if {s} != null {{ … }}`, or leave first: `{s}`, then use `{s}`", .{ x, w.guard, x });
    // Where an optional's test holds, it isn't null; a `T!E`'s, of its error, the reverse.
    const is_eq = (note.test_.kind == .binary and note.test_.kind.binary.op == .eq) != result;
    switch (note.kind) {
        .variant => unreachable,
        .narrowed => {
            const end = note.ended.?;
            const m = lineOf(c, end.at);
            if (end.loop) |l| if (e.start >= l.span[0] and e.start < l.span[1]) {
                try endedInLoop(c, e, note, l, w);
                return true;
            };
            const before = if (end.loop) |l| try c.print("the loop on line {d}", .{lineOf(c, l.span[0])}) else try c.print("line {d}", .{m});
            try c.report(e.start, "narrowing-ended", try c.print("`{s}` may {s} again here: {s} ended {s}", .{ x, w.may, try endText(c, end), try narrowingText(c, note) }), try c.print("test it here, as in `{s}`, then use `{s}`; or, to use its value from before {s}, bind it on an earlier line, while it is narrowed: `let {s} = {s}`", .{ w.guard, x, before, try @import("typed_locals.zig").typedName(c, y, if (result) t.unionValue() else t.item(), value, e.start), value }));
        },
        .partial => {
            const a = note.after.?;
            const word = a.word();
            const fix = if (note.by == .assigned)
                try c.print("test it here, as in `{s}`, then use `{s}`; or give it a value on every path through that {s} that doesn't leave", .{ w.guard, x, word })
            else
                try c.print("test it here, as in `{s}`, then use `{s}`; or make every path through that {s} that doesn't leave narrow it", .{ w.guard, x, word });
            try c.report(e.start, w.maybe, try c.print("`{s}` may {s} here: some paths through the {s} on line {d} narrow it, but not every path that reaches this line", .{ x, w.may, word, lineOf(c, a.at) }), fix);
        },
        .loop_exit => {
            const exit = note.exit.?;
            const loop = lineOf(c, note.after.?.at);
            const how = switch (exit.way) {
                .cond => |cond| try c.print("the loop on line {d} ends where `{s}` fails", .{ loop, c.source(cond) }),
                .@"break" => |at| try c.print("the `break` on line {d} leaves the loop on line {d}", .{ lineOf(c, at), loop }),
                .zero => try c.print("the loop on line {d} may run no passes", .{loop}),
                .last => |at| if (at) |k|
                    try c.print("the `continue` on line {d} ends the last pass of the loop on line {d}", .{ lineOf(c, k), loop })
                else
                    try c.print("the loop on line {d} ends after its last pass", .{loop}),
            };
            const there = if (exit.null_there)
                try c.print("`{s}` {s} there", .{ x, w.is })
            else if (note.ended) |end|
                try c.print("{s} ended its narrowing", .{try endText(c, end)})
            else switch (exit.way) {
                .zero => try c.print("`{s}` isn't narrowed before it", .{x}),
                .last => |at| if (at == null) try c.print("`{s}` isn't narrowed at the end of its body", .{x}) else try c.print("`{s}` isn't narrowed there", .{x}),
                else => try c.print("`{s}` isn't narrowed there", .{x}),
            };
            const other = if (exit.way == .zero) "narrow it before the loop too" else "make every path out of that loop narrow it";
            try c.report(e.start, w.maybe, try c.print("`{s}` may {s} here: {s}, and {s}", .{ x, w.may, how, there }), try c.print("test it here, as in `{s}`, then use `{s}`; or {s}", .{ w.guard, x, other }));
        },
        .after_block => try c.report(e.start, "narrowing-scope", try c.print("`{s}` is {f} here: `{s}` on line {d} narrows it only inside its `if`", .{ x, diag.an(ty), test_, line }), try c.print("use it inside that `if`, or test it here: `{s}`, then use `{s}`", .{ w.guard, x })),
        .after_operand => try c.report(e.start, "narrowing-scope", try c.print("`{s}` is {f} here: `{s}` on line {d} narrows it only to the right of its `{s}`", .{ x, diag.an(ty), test_, line, if (is_eq) "||" else "&&" }), elsewhere),
        .null_here => if (note.by == .matched and result)
            try c.report(e.start, "error-here", try c.print("`{s}` holds an error here: this arm of the `match` on line {d} takes `{s}.error` only where it isn't null", .{ x, line, x }), try c.print("use its value in the `null` arm, or where a test shows it holds one, as inside `if {s}.error == null {{ … }}`", .{x}))
        else if (note.by == .matched)
            try c.report(e.start, "null-here", try c.print("`{s}` is null here: this is the `null` arm of the `match` on line {d}", .{ x, line }), try c.print("use it in an arm that takes its values, or where a test shows it isn't null, as inside `if {s} != null {{ … }}`", .{x}))
        else if (result)
            try c.report(e.start, "error-here", try c.print("`{s}` holds an error here: this code runs only where `{s}` on line {d} {s}", .{ x, test_, line, if (is_eq) "holds" else "fails" }), try c.print("use its value where a test shows it holds one: inside `if {s}.error == null {{ … }}`, or in the `else` of `if {s}.error != null {{ … }}`", .{ x, x }))
        else
            try c.report(e.start, "null-here", try c.print("`{s}` is null here: this code runs only where `{s}` on line {d} {s}", .{ x, test_, line, if (is_eq) "holds" else "fails" }), try c.print("use it where a test shows it isn't null: inside `if {s} != null {{ … }}`, or to the right of `{s} != null &&`", .{ x, x })),
        .maybe_null => try c.report(e.start, w.maybe, try c.print("`{s}` may {s} here: this code also runs where `{s}` on line {d} {s}", .{ x, w.may, test_, line, if (is_eq) "holds" else "fails" }), elsewhere),
        .not_a_path => if (note.by == .matched)
            try c.report(e.start, "not-a-path", try c.print("`{s}` is matched on line {d}, but an arm narrows only a local, a parameter or a field reached from one, and `{s}` is worked out again here", .{ x, line, x }), try c.print("bind it first, as in `let {s} = {s}`, then write `match {s}{s} {{` and use `{s}`", .{ y, x, y, if (result) ".error" else "", y }))
        else if (result)
            try c.report(e.start, "not-a-path", try c.print("`{s}` is tested on line {d}, but a call has no name to narrow, so the test only asks, and `{s}` is called again here", .{ x, line, x }), try c.print("bind it first, as in `let {s} = {s}`, then test `{s}.error != null` and use `{s}`", .{ y, x, y, y }))
        else
            try c.report(e.start, "not-a-path", try c.print("`{s}` is tested on line {d}, but a test narrows only a local, a parameter or a field reached from one, and `{s}` is worked out again here", .{ x, line, x }), try c.print("bind it first, as in `let {s} = {s}`, then test `{s} != null` and use `{s}`", .{ y, x, y, y })),
        .after_loop => try c.report(e.start, "narrowing-scope", try c.print("`{s}` is {f} here: `{s}` on line {d} narrows it only inside its loop", .{ x, diag.an(ty), test_, line }), try c.print("test it here, as in `{s}`, then use `{s}`", .{ w.guard, x })),
    }
    return true;
}

/// How a message speaks of `x`, of type `t`, where it isn't narrowed: an optional may
/// be null, and a `T!E` may hold an error.
const Words = struct {
    /// As in "`x` may be null here".
    may: []const u8,
    /// As in "`x` is null there".
    is: []const u8,
    /// The test that leaves, as `if x == null { return }`.
    guard: []const u8,
    /// As in "give it a value that isn't null after line 4".
    other: []const u8,
    /// Whether `x` is a `T!E`.
    result: bool,
    /// The name of the error where some paths don't narrow it.
    maybe: []const u8,
};

fn wordsFor(c: *Checker, x: []const u8, t: Type) !Words {
    if (t.isUnion()) return .{
        .may = "hold an error",
        .is = "holds an error",
        .guard = try c.print("if {s}.error != null {{ {s} }}", .{ x, try resultLeave(c, x, t) }),
        .other = ", not an error,",
        .result = true,
        .maybe = "maybe-error",
    };
    return .{ .may = "be null", .is = "is null", .guard = try c.print("if {s} == null {{ {s} }}", .{ x, try c.guardLeave(x, .null_value) }), .other = " that isn't null", .result = false, .maybe = "maybe-null" };
}

/// A narrowing ended along a path back to the loop head.
fn endedInLoop(c: *Checker, e: *const ast.Expr, note: Note, l: Note.InLoop, w: Words) !void {
    const x = (try pathOf(c, e)).text;
    const m = lineOf(c, note.ended.?.at);
    const way = switch (l.via) {
        .end => "the end of its body",
        .@"continue" => |k| try c.print("the `continue` on line {d}", .{lineOf(c, k)}),
    };
    const loop = lineOf(c, l.span[0]);
    const gone = if (note.after != null)
        try c.print("{s},", .{try narrowingText(c, note)})
    else if (note.by != .tested)
        try narrowingText(c, note)
    else
        try c.print("`{s}` on line {d}", .{ c.source(note.test_), lineOf(c, note.test_.start) });
    const message = try c.print("`{s}` may {s} here: {s} reaches the next pass of the loop on line {d} through {s}, so on a later pass {s} no longer holds", .{ x, w.may, try endText(c, note.ended.?), loop, way, gone });
    const test_fix = try c.print("test it in the loop, before this use: `{s}`, then use `{s}`", .{ w.guard, x });
    const fix = switch (l.via) {
        .end => try c.print("{s}; or give it a value{s} after line {d}, before the next pass", .{ test_fix, w.other, m }),
        .@"continue" => try c.print("{s}; or give it a value{s} after line {d}, before {s}", .{ test_fix, w.other, m, way }),
    };
    try c.report(e.start, "narrowing-loop", message, fix);
}

/// How a fix leaves where `x`, a `T!E` of type `t`, holds an error: `return x.error` in
/// a non-test function that returns errors of its type, and otherwise as `guardLeave` says.
pub fn resultLeave(c: *Checker, x: []const u8, t: Type) ![]const u8 {
    if (!c.file.is_test_file) if (c.sig) |s| if (s.ret) |r| if (r.isUnion() and r.unionError() == t.unionError()) {
        return c.print("return {s}.error", .{x});
    };
    return c.guardLeave(x, .error_value);
}

const Narrowing = enum { cpu_until, cpu };

/// Capability narrowings are calls to std, with the original world borrowed even
/// when the receiver is itself a temporary narrowing.
pub fn narrowCall(c: *Checker, e: *const ast.Expr, receiver: *C.Expr, kind: Narrowing) !?Method {
    const call = e.kind.method_call;
    const name = call.name.text;
    const x = c.source(call.object);
    const example = switch (kind) {
        .cpu_until => try c.print("{s}.until(shutdown)", .{x}),
        .cpu => try c.print("{s}.cpu()", .{x}),
    };
    const count: usize = if (kind == .cpu) 0 else 1;
    if (call.args.len != count) {
        for (call.args) |a| try c.argAlone(a);
        const takes = switch (kind) {
            .cpu_until => "one argument, the `std::Stop` it stops at",
            .cpu => "no arguments",
        };
        try c.report(e.start, "argument-count", try c.print("`{s}.{s}` takes {s}, and is given {d}", .{ x, name, takes, call.args.len }), try c.print("write `{s}`", .{example}));
        return null;
    }
    if (call.arrow) {
        for (call.args) |a| try c.argAlone(a);
        const arg = if (count == 0) "" else c.source(call.args[0]);
        try c.report(call.name.start, "extra-arrow", try c.print("`{s}` is called with `.`: it changes nothing in `{s}`, and gives a new `{s}`", .{ name, x, "cpu" }), try c.print("write `{s}.{s}({s})`", .{ x, name, arg }));
        return null;
    }
    if (!c.src.in_std and kind == .cpu and c.cpu_initializer != e) {
        const local = try c.freshCpu();
        if (c.cpu_initializer) |root| if (root.kind == .method_call) {
            const outer = root.kind.method_call;
            if (outer.object.stripParens() == e and outer.args.len == 1 and std.mem.eql(u8, outer.name.text, "until")) {
                try c.report(e.start, "cpu-initializer", "`.cpu()` comes last in an `io` narrowing chain", try c.print("write `{s}.until({s}).cpu()`", .{ x, c.source(outer.args[0]) }));
                return null;
            }
        };
        try c.report(e.start, "cpu-initializer", "`.cpu()` must be the whole initializer of a `let`, and comes last in an `io` narrowing chain", try c.print("bind it first with `let {s} = {s}`, then pass `{s}`; to narrow by a stop first, write `let {s} = {s}.until(stop).cpu()`", .{ local, example, local, local, x }));
        return null;
    }
    const owner = c.table.stdType(if (kind == .cpu) "std::Io" else "std::Cpu").?;
    const i = c.table.findAttached(owner, name).?;
    const sig = c.table.sigAt(i).*;
    try c.calls.append(c.arena, i);
    const checked = try c.checkArgsOf(&sig, .{ .func = i }, e, receiver, null, call.args, &.{}) orelse return null;
    if (kind == .cpu) try c.noteComputeUse(call.object);
    try recordNarrowing(c, e, call.object);
    return .{ .call = checked };
}

const NarrowedCapability = struct {
    held: []const Within = &.{},
    unnamed_world: ?*const ast.Expr = null,
};

/// Narrowing retains the stop chain by reference, but borrows the world.
/// An intermediate narrowing is transparent: inherit both the borrow and any unnamed world
/// from it, rather than borrowing the temporary handle or any stop passed to the call.
pub fn recordNarrowing(c: *Checker, e: *const ast.Expr, receiver: *const ast.Expr) !void {
    const inner = stripParens(receiver);
    const origin = c.flow.narrowed_capability.get(inner) orelse from_receiver: {
        const held = narrowedOf(c, inner);
        if (held.len != 0) break :from_receiver NarrowedCapability{ .held = held };
        var places: std.ArrayList(Within) = .empty;
        var unnamed_world: ?*const ast.Expr = null;
        for (try c.withinOf(inner)) |w| switch (w) {
            .place => |p| if (p.local != null) try places.append(c.arena, w),
            .temp => unnamed_world = inner,
            else => {},
        };
        break :from_receiver NarrowedCapability{ .held = places.items, .unnamed_world = unnamed_world };
    };
    try c.flow.narrowed_capability.put(c.arena, e, origin);
}

/// The origin borrowed by a capability narrowing or by a local that holds one
/// (see `LocalDecl.views.narrowed`), else nothing.
pub fn narrowedOf(c: *Checker, e: *const ast.Expr) []const Within {
    const inner = stripParens(e);
    if (c.flow.narrowed_capability.get(inner)) |origin| return origin.held;
    if (inner.kind == .name) if (c.findLocal(inner.kind.name)) |i| if (c.locals.items[i].views.narrowed) return c.locals.items[i].views.holds;
    return &.{};
}

/// Records that local `i` is given `e`, bound by its `let` or `var` or `assigned`, when `e`
/// is a narrowed capability: it holds what `e` holds from here on, and a change before this to
/// what it held met a value now gone. Assigned in a block inside the one that declares
/// it, it would outlive an `io` declared there, as a view would (`bindView`), and it may
/// still hold what it held, on a path that skipped the block. A local cannot keep a
/// narrowed capability whose world is dropped at the end of this line.
pub fn bindNarrowed(c: *Checker, i: u32, e: *const ast.Expr, assigned: bool) !void {
    const l = &c.locals.items[i];
    if (!c.src.in_std) if (c.flow.narrowed_capability.get(stripParens(e))) |origin| if (origin.unnamed_world) |at| {
        const made = c.source(at);
        const io_x = try freshNamed(c, "io_x");
        if (c.flow.sim_root.contains(at)) {
            const world = c.source(at.kind.method_call.object);
            const sim = try freshNamed(c, "sim");
            return c.report(at.start, "capability-place", try c.print("`{s}` borrows the unnamed world `{s}`, which is dropped at the end of this statement, but `{s}` would still use it", .{ made, world, l.name }), try c.print("name the world first, `let {s} = {s}`, then bind `let {s}: std::Io = {s}.io()` and make `{s}` from `{s}`", .{ sim, world, io_x, sim, l.name, io_x }));
        }
        return c.report(at.start, "capability-place", try c.print("`{s}` is a capability that nothing names, dropped at the end of this line, and `{s}` is made from it: it would run on that capability's world once it is gone", .{ made, l.name }), try c.print("bind it on a line of its own first, `let {s} = {s}`, and make `{s}` from `{s}`", .{ io_x, made, l.name, io_x }));
    };
    const from = narrowedOf(c, e);
    if (from.len == 0) return;
    if (assigned) for (from) |w| {
        const o = c.locals.items[w.place.local.?];
        if (o.block_start <= l.block_start) continue;
        return c.report(e.start, "view-outlives", try c.print("`{s}` is narrowed from `{s}`, whose world it runs on, and `{s}`, declared on line {d}, would outlive `{s}`, declared on line {d} in a block inside it", .{ c.source(stripParens(e)), w.place.text, l.name, l.line, o.name, o.line }), try c.print("declare `{s}` in the block that declares `{s}`, before line {d}; or, if `{s}` is used only in the block that declares `{s}`, bind it there, `let {s} = {s}`, and remove its declaration on line {d}", .{ o.name, l.name, l.line, l.name, o.name, l.name, try c.givenText(stripParens(e), l.type), l.line }));
    };
    var held: std.ArrayList(Within) = .empty;
    if (!assigned or c.block_start != l.block_start) try held.appendSlice(c.arena, l.views.holds);
    for (from) |w| {
        for (held.items) |h| {
            if (sameWithin(h, w)) break;
        } else try held.append(c.arena, w);
    }
    l.views.holds = held.items;
    l.views.narrowed = true;
    l.flow.changed = &.{};
}

/// Where an `io` known to have no time limit on its chain comes from (design/http.md,
/// The client): `main`'s or a test's `io`, which start-up and the test runner
/// pass with none, or a root borrowed through `sim.io()`; `until`, through `.until(stop)`,
/// which adds a stop and no time.
pub const Unlimited = struct {
    from: enum { main, test_io, simulated },
    until: bool = false,
};

/// Whether `e`, an `io` as written, is one known to have no time limit (see `Unlimited`):
/// a local or parameter marked so, or one of them `.until(stop)`. Null for any other, as a
/// parameter of a function, whose caller may have narrowed it, or one through `within`.
fn unlimitedIo(c: *Checker, e: *const ast.Expr) ?Unlimited {
    const inner = stripParens(e);
    switch (inner.kind) {
        .name => |n| if (c.findLocal(n)) |i| return c.locals.items[i].unlimited,
        .method_call => |m| {
            if (c.flow.sim_root.contains(inner)) return .{ .from = .simulated };
            if (!m.arrow and m.args.len == 1 and std.mem.eql(u8, m.name.text, "until")) {
                if (unlimitedIo(c, m.object)) |u| return .{ .from = u.from, .until = true };
            }
        },
        else => {},
    }
    return null;
}

/// Whether `e`, a capability as written, stops at a time of its own, so a wait through it
/// ends: `x.within(d)`, a narrowing of one, as `x.within(d).until(stop)` or
/// `x.within(d).cpu()`, or a `let` of one. A parameter may have none: its caller narrowed it
/// or not.
pub fn timeLimited(c: *Checker, e: *const ast.Expr) bool {
    const inner = stripParens(e);
    switch (inner.kind) {
        .name => |n| {
            const l = c.locals.items[c.findLocal(n) orelse return false];
            if (l.mutable) return false;
            return timeLimited(c, (l.bound orelse return false).decl.value orelse return false);
        },
        .method_call => |m| {
            if (m.arrow or !c.flow.narrowed_capability.contains(inner)) return false;
            return std.mem.eql(u8, m.name.text, "within") or timeLimited(c, m.object);
        },
        else => return false,
    }
}

/// Records an immutable binding known to have no time limit. A `var` may change.
pub fn bindUnlimited(c: *Checker, i: u32, e: *const ast.Expr) void {
    c.locals.items[i].unlimited = unlimitedIo(c, e);
}

/// Reports each argument of the call `e` of `sig`, a function of `std`, for a parameter
/// `io_timed`, a client wait's, that is an `io` known to have no time limit: the wait would
/// panic every time it runs (design/http.md, The client; design/README.md, Principles). `args` are
/// those written, after the value it is called on.
pub fn untimedWait(c: *Checker, e: *const ast.Expr, sig: Signature, args: []const *ast.Expr) !void {
    if (!sig.src.in_std) return;
    for (sig.params[sig.params.len - args.len ..], args) |p, arg| {
        if (!std.mem.eql(u8, p.name, "io_timed")) continue;
        const u = unlimitedIo(c, arg) orelse continue;
        const call = switch (e.kind) {
            .method_call => |m| try c.print("{s}{s}{s}", .{ c.source(m.object), if (m.arrow) "->" else ".", m.name.text }),
            else => try c.named(sig),
        };
        const x = c.source(stripParens(arg));
        const from = switch (u.from) {
            .main => "`main`'s `io`, which start-up gives with none",
            .test_io => "the test's `io`, which the test runner gives with none",
            .simulated => "a `testing::World.io()` root, which has none",
        };
        const until = if (u.until) ", narrowed by a stop alone, which adds no time" else "";
        // A `spawn` line makes no narrowed `io` (`spawn-capability`): it is made above the
        // block, or in a function of the program's that the task runs.
        const spawned = if (c.spawn.at) |at| stripParens(at.spawn.kind.spawn).start == e.start else false;
        const fix = if (spawned)
            try c.print("narrow it above the block, `let io_request = {s}.within(30s)`, and pass `io_request`; or spawn a function of your own around `{s}` that narrows the `io` it is given, so the limit counts from the task's start", .{ x, call })
        else
            try c.print("narrow it on the line, `{s}`; or, where several calls share one limit, `let io_request = {s}.within(30s)` above them, and pass `io_request`", .{ try c.inCall(e, arg, try c.print("{s}.within(30s)", .{x})), x });
        try c.report(arg.start, "no-time-limit", try c.print("`{s}` waits for another machine, and `{s}` has no time limit: it is {s}{s}; a peer that never answers would hold the call for ever, so it panics each time it runs, before anything goes out", .{ call, x, from, until }), fix);
    }
}
