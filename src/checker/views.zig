//! Views and borrows: what borrows a value, for how long, and what meets it.

const std = @import("std");
const written_types = @import("written_types.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const iterators = @import("iterators.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const twins = @import("twins.zig");
const typed_locals = @import("typed_locals.zig");
const Binding = @import("../checker.zig").Checker.Binding;
const LocalDecl = @import("../checker.zig").Checker.LocalDecl;
const isRun = @import("../checker.zig").Checker.isRun;
const placeIn = @import("../checker.zig").Checker.placeIn;
const writable = @import("../checker.zig").Checker.writable;
const spawnOf = @import("concurrency.zig").spawnOf;
const Note = @import("flow.zig").Note;
const Path = @import("flow.zig").Path;
const item_step = @import("flow.zig").item_step;
const liveCount = @import("flow.zig").liveCount;
const fieldCopies = @import("helpers.zig").fieldCopies;
const isCall = @import("helpers.zig").isCall;
const meets = @import("helpers.zig").meets;
const narrowed = @import("helpers.zig").narrowed;
const needsContext = @import("helpers.zig").needsContext;
const stripParens = @import("helpers.zig").stripParens;
const ownMark = @import("helpers.zig").ownMark;
const pastOwn = @import("helpers.zig").pastOwn;
const viewCopiesIn = @import("helpers.zig").viewCopiesIn;
const Change = @import("moves.zig").Change;
const Move = @import("moves.zig").Move;
const Sink = @import("moves.zig").Sink;
const walkUp = @import("habits/paths.zig").walkUp;
const moveKey = @import("moves.zig").moveKey;
const convertVerb = @import("operators.zig").convertVerb;
const converts = @import("operators.zig").converts;
const Signature = @import("tables.zig").Signature;
const modeWord = @import("tables.zig").modeWord;
const Types = @import("types.zig").Types;

/// What `Checker` holds about views and borrows: `c.views`.
pub const CheckerState = struct {
    /// The changes a view has had its `borrowed` error at, by the view and the change (see
    /// `moveKey`), for `reportHeld`.
    reported_views: std.ArrayList(u64) = .empty,
    /// Every place borrowed with `mut` or `->`, in the order the body is checked, so a call
    /// can find an argument a later one changed (see `laterUse`).
    borrowed_log: std.ArrayList(BorrowedPlace) = .empty,
    /// The place being checked to be borrowed with `mut` or `->` (see `placeExpr`).
    borrowed_place: ?*const ast.Expr = null,
    /// The place `ptr::of` without `mut` is taking the address of: checked as a borrowed
    /// place, but only read, so a byte of a `String` may be one (see `indexRead`).
    read_address: ?*const ast.Expr = null,
    /// Destinations excluded while checking a direct append's interpolation argument.
    append_use: ?*const AppendUse = null,
    /// What the view each call marked `in` and slice gives lies in, by the
    /// expression, once it is checked (see `viewOf`).
    within: std.AutoArrayHashMapUnmanaged(*const ast.Expr, []const Within) = .empty,
    /// What the primitive each call marked `in` gives lies in, and its type, by the call, as
    /// `m.at(k)`: no view, as it is copied where it is bound, but read where it lies until
    /// its turn comes in a call or operator (see `turnPaths`), or borrowed as a slice or
    /// sliced, which views it there (see `liesIn`).
    turn_within: std.AutoArrayHashMapUnmanaged(*const ast.Expr, struct { lies: []const Within, type: Type }) = .empty,
    /// Each literal whose parts the call borrows (see `Checker.borrowedLiteral`), by the
    /// literal, without parentheses.
    borrowed: std.AutoArrayHashMapUnmanaged(*const ast.Expr, BorrowedLiteral) = .empty,
    /// Each place a `let` names, by the expression, without parentheses (see `namePlace`).
    named: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// Where the last read `heldRead` recorded starts, for `heldReadValue`.
    held_read: ?u32 = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .reported_views = .grown,
        .borrowed_log = .grown,
        .borrowed_place = .unchanged, // `placeExpr` restores it
        .read_address = .unchanged, // `addressOf` restores it
        .append_use = .unchanged, // `methodCall` restores it
        .within = .grown,
        .turn_within = .grown,
        .borrowed = .grown,
        .named = .grown,
        .held_read = .saved,
    };
};

pub const AppendUse = struct {
    outer: ?*const AppendUse,
    out: Path,
    argument: *const ast.Expr,
};

/// What a `Checker.LocalDecl` holds about what borrows a local and what the local holds: `l.views`.
pub const LocalState = struct {
    /// For a local whose value is a view, bound by `let` or assigned to a `let`
    /// declared without a value: what the view lies in, which can't be stored or moved.
    within: []const Within = &.{},
    /// A `let` declared without a value that is assigned an owner on some path, the
    /// line of the first: with a view on another, it lies in itself as well as in what
    /// the view lies in.
    owned_at: ?u32 = null,
    /// A local given a copy of a view of plain data, as `let p = pixels.get(0)`, with
    /// the place the view is, as a fix reads it in the local's place, `pixels[0]` for a
    /// `get`, where that read compiles (see `viewPlace`). A view of the copy lies in the
    /// local, not in what the view lay in.
    copied: ?struct { place: ?[]const u8 } = null,
    /// What it holds borrowed for as long as it is read (see `endViews`): what its view
    /// lies in, or for a writable `let`, what its place lies in and the place itself.
    holds: []const Within = &.{},
    /// A narrowed `io`, `io_sim.within(d)` or `io_sim.until(stop)`, or one moved into it:
    /// it runs on the world of the `io` it was made from, so it holds that `io` for as long
    /// as it is read (`holds`, see `narrowedOf`), though it is an owner, no view.
    narrowed: bool = false,
    /// For such a local, its binding as a fix writes it with an owner instead, as
    /// `let w = s.trim().clone()`; or when `tried`, bound to the value of a `try` or to
    /// a `T!E`, the line after it that makes the copy, as `let line_owned = line.clone()`.
    owner_fix: []const u8 = "",
    tried: bool = false,
    /// For a writable `let`: what its place lies in (see `withinOf`).
    lies: []const Within = &.{},
    /// For a name of a place in another value (see `placeIn`): the place it names, by
    /// its field path, which `separateFields` follows; `holds` may be coarser.
    origin: ?PlaceOrigin = null,
    /// For a `let` declared without a value, unused until it is assigned a view of a
    /// local of a block inside the one that declares it: the error, whose fix to declare
    /// it in that block holds only if nothing uses it after the block (see `outlivesFixes`).
    outlives: ?Outlives = null,
    /// For a `List<u8>` the function owns, given where an owned `String` goes: each error
    /// whose fix takes it over with `String.from`, which holds only if nothing uses
    /// it after (see `takeOverFixes`).
    taken_over: []const TakenOver = &.{},
    /// For a `let` of a literal whose one use could borrow it (see `Checker.letBorrow`):
    /// that use, and the errors of what the literal moves, whose fix writes it there.
    borrow: ?LetBorrow = null,
    /// For a `let` of a place (see `namePlace`): that place, which a fix gives away with
    /// `own` before it where it may be taken (see `namedTake`).
    named: ?*const ast.Expr = null,
};

pub const TakenOver = struct {
    /// The error, or with `warning` the warning, by its index in its list, and the local's
    /// uses there.
    diag: usize,
    warning: bool = false,
    uses: u32,
    /// Each local that held a view of it there, and its uses then: read after, it keeps
    /// the list borrowed.
    viewers: []const [2]u32 = &.{},
    /// The fix that copies, `String.over(list).clone()`, for a list used after.
    copy: Checker.Fix,
};

/// A literal whose parts the call borrows: its `parts`, checked, in the order written,
/// and `mark`, the length of `borrowed_log` before they were, from which a change one of its
/// later parts makes is found (see `laterUse`), as it is for the value called on, checked
/// before its call's arguments.
pub const BorrowedLiteral = struct { parts: []const *C.Expr, mark: usize };

/// A `let` of a literal, `literal`, read once, by `use`, where a call may borrow it: each
/// error in `diags`, by its index in the list, is fixed by writing the literal there and
/// removing `line`, the `let`'s.
pub const LetBorrow = struct {
    use: *const ast.Expr,
    literal: *const ast.Expr,
    diags: []const usize,
    line: diag.Piece,
};

const Outlives = struct {
    /// The error, by its index in the list, and its fix without that declaration.
    diag: usize,
    fix: []const u8,
    /// The local the view lies in, and the `let`'s uses when its block ended.
    owner: u32,
    uses: ?u32 = null,
};

/// What a view lies in: what the argument a call gives its parameter marked `in` names.
pub const Within = union(enum) {
    /// A local or a parameter, then fields: the owner, which the view holds borrowed.
    place: Path,
    /// The bytes of a literal, which are in the binary and outlive everything.
    static,
    /// A value that nothing names, as written, such as a call's result, which is dropped at
    /// the end of its statement.
    temp: []const u8,
    /// A place C put off its alignment, as written, `s.vals`: what is viewed is a copy of
    /// it that nothing names, dropped at the end of its statement (`c_structs.offAlign`).
    copy: []const u8,
};

/// The last name in `text`, a place as written, `vals` for `s.vals`, for a local named after it.
fn lastName(text: []const u8) []const u8 {
    const k = if (std.mem.lastIndexOfScalar(u8, text, '.')) |d| d + 1 else 0;
    const name = text[k..(std.mem.indexOfScalarPos(u8, text, k, '[') orelse text.len)];
    return if (name.len > 0) name else "copy";
}

/// Whether `a` and `b` are one place, both a literal, or one value that nothing names.
pub fn sameWithin(a: Within, b: Within) bool {
    return switch (a) {
        .place => |p| b == .place and p.eql(b.place),
        .static => b == .static,
        .temp => |t| b == .temp and std.mem.eql(u8, t, b.temp),
        .copy => |t| b == .copy and std.mem.eql(u8, t, b.copy),
    };
}

/// Whether a value of type `t` can be a view: one that isn't a primitive, or a `T!E`
/// whose value isn't. A primitive is copied where it is bound, so a view of one ends there.
/// Other plain data is a view where a loop gives it, and copied where a `let` binds it
/// (see `Checker.copiedView`).
pub fn viewTypeIn(ts: *const Types, t: Type) bool {
    if (t == .err) return false;
    const b = t.base();
    if (b.isUnion()) return !ts.primitive(b.unionValue());
    return !ts.primitive(t);
}

/// The field whose statement-local copy backs a view, if any.
pub fn copyOrigin(ws: []const Within) ?[]const u8 {
    for (ws) |w| if (w == .copy) return w.copy;
    return null;
}

/// `ws` with each value that nothing names replaced by `with`.
pub fn withoutTemps(arena: Allocator, ws: []const Within, with: Within) ![]const Within {
    const out = try arena.dupe(Within, ws);
    for (out) |*w| if (w.* == .temp) {
        w.* = with;
    };
    return out;
}

/// A place a `spawn`'s task borrows until the `}` of its block, which nothing
/// changes or moves until then; and with `mut`, which nothing reads either (see
/// `Checker.spawnStmt`). `at` is the `spawn`, and `arg` the argument as written: with
/// `slice`, a slice of the place, as `xs[0..<p]`. A place in the item or the run of the loop
/// at `item_loop` is borrowed for that loop's pass, and in the next pass the task borrows another. With
/// `through`, the list the `for x in mut xs` at that offset is over, borrowed through the item of one
/// pass: a change through the item of another pass meets it not.
/// With `write`, the place the `spawn` writes its task's result to at the `}`, which nothing
/// reads, changes or moves until then but another `spawn`'s write.
/// With `header`, the capability in the block's header, `arg`, borrowed from its `{` (`at`).
/// With `narrowed`, the `io` a narrowed `io`, `arg`, was made from, whose world it runs on.
pub const TaskBorrow = struct { path: Path, at: u32, task: []const u8, arg: []const u8, mut: bool, slice: bool = false, item_loop: ?usize = null, through: ?u32 = null, write: bool = false, header: bool = false, narrowed: bool = false, arg_site: ?struct { start: u32, repeated: bool } = null };

/// A view given to a `let` declared without a value: the offset of the value assigned, what
/// the view lies in, and the assignment as a fix writes it with an owner instead.
pub const Bound = struct { at: u32, views: []const Within, owner_fix: []const u8 };

/// A place a view holds that a change or a read meets, and with `through`, the place it
/// lies in where it meets only that, as written: `p` for a change to `w.a`, `let w = mut p`.
const ViewMeet = struct { q: Path, through: ?[]const u8 = null };

/// Where a change to `p`, or a read of it, meets `holds`, what a view holds, as
/// written; else where it meets one of `via`, the places `p` lies in when it is a part
/// of a name (`placeIn`), unless the two are different fields of one value, `p` and the
/// view's `origin` (or the place it holds) followed through their names (`separateFields`).
/// What a name lies in is held whole, so only the paths through the names part them.
fn viewMeets(c: *Checker, holds: []const Within, p: Path, via: []const Within, origin: ?PlaceOrigin) !?ViewMeet {
    for (holds) |w| if (w == .place and (w.place.holds(p) or p.holds(w.place))) return .{ .q = w.place };
    for (holds) |w| if (w == .place) for (via) |v| if (v == .place and (w.place.holds(v.place) or v.place.holds(w.place))) {
        if (try separateFields(c, if (origin) |o| o.path else w.place, p)) return null;
        return .{ .q = w.place, .through = v.place.text };
    };
    return null;
}

/// Whether local `root`, changed or read, is a place found through `name`, a name of a
/// place, or is `name`: following each name to the one it names (`LocalState.origin`)
/// reaches it. A change through a name is what that name and the names it is made from
/// are for, so it ends none of them.
fn changesThrough(c: *Checker, root: u32, name: u32) bool {
    var i = root;
    while (i > name) {
        const origin = c.locals.items[i].views.origin orelse return false;
        const parent = origin.path.local orelse return false;
        if (parent >= i) return false;
        i = parent;
    }
    return i == name;
}

/// A part of a local given a new value on every path to a point, inside `depth` loops.
/// Its value comes from the head only of a loop deeper than that.
pub const Fresh = struct { names: []const []const u8, depth: u32 };

/// The operand of `e` that is `inner` in parentheses, as `(p)` in `(p) != q`, or `inner`
/// itself: a fix that adds `.clone()` to it drops them, as a call binds tighter than any
/// operator.
fn parenAround(e: *const ast.Expr, inner: *const ast.Expr) *const ast.Expr {
    const args: []const *ast.Expr = switch (e.kind) {
        .binary => |b| {
            if (stripParens(b.lhs) == inner) return b.lhs;
            if (stripParens(b.rhs) == inner) return b.rhs;
            return inner;
        },
        .call => |x| x.args,
        .method_call => |m| if (stripParens(m.object) == inner) return m.object else m.args,
        else => return inner,
    };
    for (args) |o| if (stripParens(o) == inner) return o;
    return inner;
}

/// How a call holds one of its arguments while it runs: it reads it, changes it through
/// `mut` or `->`, or takes it with `own`. An argument whose mode has an error of its own,
/// as a missing `mut`, is held `none`, and takes no part in the checks of the call.
const Hold = enum { read, write, own, none };

/// An argument of a call, the value it is called on included: as written, at `at`, and
/// without `mut` in `expr`; its parameter; and how the call holds it.
/// `type` is its type once it is checked: until then a view in it is not known.
pub const Given = struct {
    expr: *const ast.Expr,
    at: u32,
    param: Signature.Param,
    hold: Hold,
    receiver: bool,
    type: ?Type = null,
    /// For the parameter `in` names: read where it lies, through the call, not copied
    /// when its turn comes, even a primitive (see `C.Local.read_only`).
    view: bool = false,
    /// Set by `givenTwice` where another argument meets it and only its copy at its
    /// turn, as a primitive's, lets the call go.
    copied_at_turn: bool = false,
    /// What `forText` says where the parameter has no name of the program's, as a C
    /// function's: "for its first value".
    label: ?[]const u8 = null,

    /// The parameter it is given for, for a message: "for `n`", or "as the value it is
    /// called on".
    fn forText(g: Given, c: *Checker) ![]const u8 {
        if (g.receiver) return "as the value it is called on";
        if (g.label) |l| return l;
        return c.print("for `{s}`", .{g.param.name});
    }

    /// `e`, of type `t`, an operand that an operator or an index only reads, as
    /// `laterUse` takes it, for no parameter.
    pub fn read(e: *const ast.Expr, t: Type) Given {
        return .{ .expr = stripParens(e), .at = e.start, .param = .{ .name = "", .type = t }, .hold = .read, .receiver = false, .type = t };
    }
};

/// The arguments of the call `e` of `sig`, `args`, with the value it is called on first
/// when `on_value` is set, and borrowed with `->` when `receiver_borrowed` is. There is one for
/// each parameter.
pub fn givenOf(c: *Checker, e: *const ast.Expr, sig: Signature, on_value: bool, receiver_borrowed: bool, args: []const *ast.Expr) ![]Given {
    const skip = @intFromBool(on_value);
    std.debug.assert(args.len + skip == sig.params.len);
    const out = try c.arena.alloc(Given, sig.params.len);
    for (out, sig.params, 0..) |*g, p, k| {
        const receiver = on_value and k == 0;
        const a = if (receiver) e.kind.method_call.object else args[k - skip];
        const borrowed = if (receiver) receiver_borrowed else a.kind == .borrow_mut;
        const hold: Hold = if (p.own)
            (if (borrowed) .none else .own)
        else if (p.mut)
            (if (borrowed) .write else .none)
        else if (borrowed) .none else .read;
        g.* = .{ .expr = switch (a.kind) {
            .borrow_mut => |x| x,
            else => a,
        }, .at = a.start, .param = p, .hold = hold, .receiver = receiver, .view = if (sig.view) |v| v == k else false };
        // A function value's or a pointer's parameter has no name: its place in the call.
        if (!receiver and std.mem.eql(u8, p.name, "_")) g.label = try c.print("for its {s} value", .{@import("c_borrow.zig").ordinal(k - skip)});
    }
    return out;
}

/// The places argument `g` keeps borrowed while its call runs: the place it names, or
/// once it is checked, each place a view lies in, as `s` for `s.trim()`, and `s` and `t`
/// for `Pair{ a: s.trim(), b: t.trim() }`. Any other argument holds nothing by then, one
/// path with no local: a call's result that is an owner ended the borrows that made it
/// when it returned, as in `f(mut a, g(a))`.
pub fn heldPaths(c: *Checker, g: Given) ![]const Path {
    const t = g.type orelse return pathsHeld(c, g, null);
    if (viewIn(c, g.expr, t)) |ws| return pathsHeld(c, g, ws);
    // A primitive a call marked `in` gives, borrowed as a slice, as `m.at(k) == b`.
    const turn = if (c.viewType(t)) c.views.turn_within.get(stripParens(g.expr)) else null;
    return pathsHeld(c, g, if (turn) |x| x.lies else null);
}

/// The places `g`, a primitive only read, lies in until it is copied at its turn: its
/// `heldPaths` as a view's, so the value a call hands out in a place, as `at(mut xs)`,
/// lies in `xs`.
fn turnPaths(c: *Checker, g: Given) ![]const Path {
    return pathsHeld(c, g, turnWithin(c, g.expr));
}

/// What `e`, a primitive, lies in where it is read through a view or a call marked `in`:
/// `at(mut xs)`, `m.at(k)`, or an item or a field of one, as `xs[1..][0]`. Null for a
/// value read at a path of its own, or none.
fn turnWithin(c: *Checker, e: *const ast.Expr) ?[]const Within {
    const inner = stripParens(e);
    if (liesIn(c, inner)) |ws| return ws;
    const root = rootOf(inner);
    return if (root != inner) liesIn(c, root) else null;
}

/// What `e` lies in when it is a view (`viewOf`) or a primitive a call marked `in` gives,
/// as `m.at(k)`, which is read where it lies until it is copied. Every lookup of what a
/// value or its root lies in asks this, so a slice or an item of such a primitive lies
/// in `m` too.
fn liesIn(c: *Checker, e: *const ast.Expr) ?[]const Within {
    if (viewOf(c, e)) |ws| return ws;
    return if (c.views.turn_within.get(stripParens(e))) |x| x.lies else null;
}

/// `heldPaths` of `g`, whose value lies in `view` where it is one.
fn pathsHeld(c: *Checker, g: Given, view: ?[]const Within) ![]const Path {
    if (view) |ws| {
        var out: std.ArrayList(Path) = .empty;
        for (ws) |w| if (w == .place) {
            var p = w.place;
            p.via = c.source(stripParens(g.expr));
            try out.append(c.arena, p);
        };
        if (out.items.len > 0) return out.items;
    }
    // A part of a place borrowed with `mut` or `->`, as `mut xs[1..]`, holds the place.
    var place = stripParens(g.expr);
    while (place.kind == .slice) place = stripParens(place.kind.slice.object);
    var p = try c.pathOf(place);
    if (place != stripParens(g.expr)) p.via = c.source(stripParens(g.expr));
    return c.arena.dupe(Path, &.{p});
}

// Views. A call of a function marked `in`, as `s.trim()`, and a slice give a view: a value
// that lies in what the argument for the parameter `in` names, and owns nothing. A
// view of a view lies in what that one lies in. A view is bound only by `let`, never
// stored or moved, and the local holds what it lies in borrowed for as long as it is
// read: that owner can't be assigned, borrowed with `mut` or `->`, or moved on a path where
// the view is read again. The rule is in `endViews`, `usePart` and `loopEnd`: a change
// marks each view of the place as gone, in the flow of the program, and a read of a view
// that is gone is the error at the change (see `reportHeld`).

/// What `e`, a value of type `t` a `let` is given, lies in when the `let` holds it as a
/// view: never of plain data, which is copied (see `copiedView`).
pub fn boundView(c: *Checker, e: *const ast.Expr, t: Type) ?[]const Within {
    if (copiedView(c, t)) return null;
    return viewIn(c, e, t);
}

/// Whether a view of type `t` is copied where it is bound, stored or given to `own`:
/// it is plain data, or a `T!E` whose value is, the only part that is a view, so the
/// borrow ends there (design/memory.md, Names for places). A loop's item
/// and a pattern's binding stay views, read in place.
pub fn copiedView(c: *Checker, t: Type) bool {
    return c.isPlain(if (t.isUnion()) t.unionValue() else t);
}

/// What `e`, a value of type `t`, lies in when it is a view (see `viewOf`). A
/// primitive is copied, so a view of one is not a view once it is bound.
pub fn viewIn(c: *Checker, e: *const ast.Expr, t: Type) ?[]const Within {
    if (!c.viewType(t)) return null;
    return viewOf(c, e);
}

/// What `e` lies in when it is a view: a call marked `in`, a `ptr::item` or a slice, checked;
/// a local or a binding that holds a view; or a field of one, or a `try` of one. Null
/// for any other value: an owner, a literal, or a parameter or a part of one, which
/// has the rules of a parameter.
fn viewOf(c: *Checker, e: *const ast.Expr) ?[]const Within {
    const inner = stripParens(e);
    // A whole list or array borrowed as a slice (see `wholeSlice`).
    if (c.views.within.get(inner)) |ws| return ws;
    switch (inner.kind) {
        .name => |n| {
            const i = c.findLocal(n) orelse return null;
            const ws = viewsHere(c, i);
            return if (ws.len > 0) ws else null;
        },
        // The error of a `T!E` is an owner.
        .field => |f| return if (std.mem.eql(u8, f.name.text, "error")) null else viewOf(c, f.object),
        .@"try" => |operand| return viewOf(c, operand),
        else => return null,
    }
}

/// `e` past its parentheses where it is a place a `let` names (design/memory.md, Names for
/// places): a local, a parameter, a binding or a loop's item, or a field path or an item
/// of one. Null for any other value, as a call's result or a field of one, which is new.
fn namedPlace(c: *Checker, e: *const ast.Expr) !?*const ast.Expr {
    const inner = stripParens(e);
    switch (inner.kind) {
        .name, .field, .index => {},
        else => return null,
    }
    return if ((try c.pathOf(inner)).local != null) inner else null;
}

/// Makes `e`, the value `v` of a `let` with its value on its line, a view of the place it
/// names, where it is one that isn't a view already: the `let` holds what the place lies
/// in until its last read, and nothing moves (design/memory.md, Names for places). False
/// for any other value; the caller uses the normal move rules.
pub fn namePlace(c: *Checker, e: *const ast.Expr, v: *const C.Expr, sink: Sink) !bool {
    if (v.type == .err or c.table.list.iface(v.type) != null) return false;
    if (viewIn(c, e, v.type) != null) return false;
    const inner = try namedPlace(c, e) orelse {
        // An item of a view, as `xs[a..<b][0]`, lies where the view does.
        const x = stripParens(e);
        if (viewOf(c, rootOf(x))) |ws| {
            try c.views.within.put(c.arena, x, ws);
            return true;
        }
        // An item of a constant lies in the program, as a literal does.
        if (throughItem(x) and c.constOf(x) != null) {
            try c.views.within.put(c.arena, x, &.{.static});
            return true;
        }
        return viewOfTemp(c, e, v, sink);
    };
    try c.views.within.put(c.arena, inner, try placeWithin(c, inner));
    try c.views.named.put(c.arena, inner, {});
    return true;
}

/// Checks `l`, a writable `let`, `let slot = mut m.slots[i]` (design/memory.md, Names for
/// places): its place is one the function may change, and the name is changed through,
/// read, never moved out, and while it is in use its place and whatever overlaps it
/// neither changed nor read.
/// Of a narrowed optional the name has the declared type, and the `let` ends the narrowing.
/// `let part = mut xs[a..<b]` is a `mut []T`.
pub fn writableLet(c: *Checker, l: ast.Local) !C.Stmt {
    const name = l.name.text;
    const lv = l.value.?;
    const place = lv.kind.borrow_mut;
    const inner = stripParens(place);
    const how: How = .{ .arrow = false, .let = name, .callee = try c.print("`let {s}`", .{name}), .param = "its place", .short = "", .want = .err, .type_at = if (l.type_name) |t| t.start else null };
    const declared: ?Type = if (l.type_name) |tn| try c.resolveType(tn) else null;
    try c.table.list.bindTypeSpelling(c.src, l.type_name, l.name.start);
    const written = try writablePlace(c, l, place, how, declared);
    if (written != null and lv.start == place.start) {
        const annotation = l.place.?;
        try c.reportFix(annotation.start, "mut-type", "`mut` in a `let`'s type needs `= mut` before its place", .{
            .text = try c.print("add `mut` before the place: write `{s}mut {s}`", .{ c.src.text[l.start..place.start], c.source(place) }),
            .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = place.start, .end = place.start, .text = "mut " }}),
        });
    }
    const i = try c.declare(l.name, if (written) |w| w.type else .err, true, .local);
    const x = &c.locals.items[i];
    // A part of a place a call hands out, or of a name bound to one, is that call's too:
    // it lies anywhere inside the call's `in` argument.
    const call = if (written) |w| w.call orelse handedCall(c, inner) else null;
    // With no place, the name is no view of one; its type `.err`, the lines that use it
    // raise nothing more: the `var` the fix writes is checked once it is written.
    if (written != null or (try c.pathOf(inner)).local != null) {
        var missing: std.ArrayList(u32) = .empty;
        for (c.locals.items[0..i], 0..) |y, k| if (!y.hidden and (y.flow.moved != null or y.flow.parts.len != 0)) try missing.append(c.arena, @intCast(k));
        x.binding = .{ .subject = c.source(inner), .match_at = l.start, .call = call, .maybe = if (written) |w| w.maybe else false, .missing = missing.items };
    }
    x.decl_end = lv.end;
    x.bound = .{ .decl = l, .value = if (written) |w| w.value else c.err_expr };
    if (written) |w| {
        x.views.lies = try withoutTemps(c.arena, w.lies, .{ .place = .{ .local = i, .text = name } });
        x.views.holds = w.holds;
        x.views.origin = w.origin;
    }
    return .{ .local = .{ .local = i, .value = if (written) |w| w.value else c.err_expr } };
}

/// A writable `let`'s place, checked: its address (or a slice of the items it holds), its
/// type, what it lies in, and what the name holds while it is in use.
pub const WritablePlace = struct {
    value: *C.Expr,
    type: Type,
    lies: []const Within,
    holds: []const Within,
    origin: ?PlaceOrigin,
    call: ?u32 = null,
    maybe: bool = false,
};

/// The place a name names, one step towards its owner. `exact`: the name is `path`
/// itself (`let w = mut p.a`, the item of `for x in mut xs`), so
/// `w.b` is `p.a.b`; else it lies somewhere inside `path` (a place a call hands out, a
/// slice, a run), so a field through it is only somewhere in `path`.
pub const PlaceOrigin = struct { path: Path, exact: bool };

/// A type annotation asked for a writable place, but the value is read-only or owned here.
fn removePlaceMode(c: *Checker, l: ast.Local, declared: ?Type, actual: Type) !void {
    const annotation = l.place.?;
    if (declared) |want| {
        if (want == .err) return;
        if (want != actual and (!want.isOptional() or want.item() != actual)) {
            return c.report(annotation.start, "mut-type", try c.print("this initializer gives `{s}`, not a writable place of the declared type `{s}`", .{ try c.tn(actual), try c.tn(want) }), "to keep the value instead of naming a writable place, remove `mut` and declare the type the initializer gives");
        }
    }
    const after = annotation.start + "mut".len;
    const spaces = std.mem.trimStart(u8, c.src.text[after..l.type_end], " \t");
    try c.reportFix(annotation.start, "mut-type", "`mut` in a `let`'s type needs a writable place after `= mut`", .{
        .text = if (annotation.maybe) "remove `mut` and keep the `?`" else "remove `mut` from the type",
        .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = annotation.start, .end = l.type_end - @as(u32, @intCast(spaces.len)), .text = "" }}),
    });
}

/// The place of a writable `let`, `l`, checked; null after an error.
fn writablePlace(c: *Checker, l: ast.Local, place: *const ast.Expr, how: How, declared: ?Type) !?WritablePlace {
    const name = l.name.text;
    const inner = stripParens(place);
    const is_slice = inner.kind == .slice;
    const whole = if (is_slice) inner.kind.slice.object else inner;
    // A part of a place a call hands out, `let xs = mut grid->row(3).cells`.
    if (whole != inner or (whole.kind == .field or whole.kind == .index)) if (!try c.standBorrowed(whole)) return null;
    // A value no name holds: the `var` that owns it is the name that changes it.
    const backing = (try c.pathOf(whole)).local;
    const missing_mut = l.value.?.start == place.start;
    if (backing) |i| {
        const local = c.locals.items[i];
        if (missing_mut and !local.mutable) {
            const v = try placeExpr(c, place);
            if (v.type != .err) try removePlaceMode(c, l, declared, v.type);
            return null;
        }
    }
    if (backing == null) {
        const x = c.source(inner);
        const what = if (isCall(inner) or inner.kind == .@"try") "the result of a call" else if (needsContext(inner) or inner.kind == .bool or inner.kind == .null or inner.kind == .string or inner.kind == .char or inner.kind == .struct_lit or inner.kind == .array_lit) "a literal" else "a value worked out here";
        const plain_message = try c.print("`mut` after a `let`'s `=` is followed by a place the function can change: a `var`, a `mut` parameter or a field or an item of one; `{s}` is {s}, which nothing else names", .{ x, what });
        // A number literal takes its type from the line, which has none to give: the
        // `var` that holds it is given one.
        const literal = needsContext(inner);
        if (literal and declared == null) {
            if (l.pull)
                try c.reportEdit(inner.start, "borrow-value", plain_message, .{ .start = l.value.?.start, .end = l.value.?.end, .text = x, .lead = "drop the `mut`: write " })
            else
                try c.report(inner.start, "borrow-value", plain_message, try c.print("hold it in a `var` of its type, which owns it and can change, as in `var {s}: {s} = {s}`", .{ name, @import("helpers.zig").exampleType(inner), x }));
            return null;
        }
        // A call that hands out `mut V!E` is a `T!E`, which `namedCall` takes past its error.
        // The sides of `??` are the `var`'s to take, which the fix copies: none is taken here.
        const v = if (isCall(inner))
            try c.exprAny(place, null)
        else if (isDefault(inner))
            try c.coalesce(inner, null, .{ .into = "", .span = .{ inner.start, inner.end }, .none = true })
        else
            try valueOfPlace(c, place, if (literal) declared else null);
        if (v.type == .err) return null;
        // A place a call hands out, `let row = mut grid->row(3)`.
        if (!is_slice and c.isPlaceCall(inner)) return c.namedCall(l, inner, v, declared);
        if (missing_mut) {
            try removePlaceMode(c, l, declared, v.type);
            return null;
        }
        if (v.type.isUnion()) {
            try c.resultUse(inner, v.type);
            return null;
        }
        // `mut` before a call names the place it hands out, `mut V in m`.
        const called: ?Signature = if (v.kind == .call and v.kind.call.through == null) c.table.sigAt(v.kind.call.func).* else null;
        const message = if (called) |s| if (s.view != null)
            try c.print("`mut` before a call names the place it hands out, and `{s}` returns a read-only view, `{s} in {s}`: a function hands out a place with `mut` on its result's type", .{ try c.named(s), try c.tn(s.ret.?), s.params[s.view.?].name })
        else
            try c.print("`mut` before a call names the place it hands out, and `{s}` returns a new value, which nothing else names", .{try c.named(s)}) else plain_message;
        // A view's copy is an owner, which a `var` holds: a slice's, a `List`.
        const value = if (viewIn(c, inner, v.type) != null) try c.copyOf(x, v.type) orelse x else try sidesCopied(c, inner, v.type);
        const held = if (value.ptr == x.ptr) v.type else if (c.table.list.sliceItem(v.type)) |item| try c.table.list.listOf_(item) else v.type;
        // The value of `for let`, a `let` each pass: the read-only name.
        if (l.pull) {
            try c.reportEdit(inner.start, "borrow-value", message, .{ .start = l.value.?.start, .end = l.value.?.end, .text = x, .lead = "drop the `mut`: write " });
            return null;
        }
        if (try twins.writeError(c, inner, v, inner.start, "borrow-value", message)) return null;
        // The line as written, `let` and `mut` aside: a type on the name stays.
        var edit = if (l.type_name) |t|
            Checker.Edit{ .start = l.start, .end = l.value.?.end, .text = try c.print("var {s}: {s} = {s}", .{ name, t.text, value }), .typed = true }
        else
            (try typed_locals.binding(c, "var", name, held, value, if (held == v.type) v else null, l.name.start)).edit(l.start, l.value.?.end);
        edit.lead = "hold it in a `var`, which owns it and can change: write ";
        try c.reportEdit(inner.start, "borrow-value", message, edit);
        return null;
    }
    if (is_slice) return writableSlice(c, l, place, how, declared);
    const v = try placeExpr(c, place);
    if (v.type == .err) return null;
    if (!try borrowable(c, place, how, v)) return null;
    // The name's type is the place's own, past the narrowings of the place itself:
    // `?Person` of a narrowed `job.owner`, as `f(mut job.owner)` borrows it for a
    // `?Person`. A type written on the name is that one: the narrowed `Person` is refused.
    // A `?mut V`'s optional is no storage: narrowed, the name is a second name of the `V`.
    var base = v;
    while (base.kind == .payload and maybePlace(c, base.kind.payload) == null) base = base.kind.payload;
    if (maybePlace(c, base)) |i| {
        try maybeWhole(c, inner, i, false, how);
        return null;
    }
    const want = base.type;
    if (want == .err) return null;
    if (!try checkWritableType(c, l, declared, base, false, if (base != v) "; this `let` ends the narrowing" else "")) return null;
    const borrow = try borrowedRef(c, place, v, want, how) orelse return null;
    // A field C put off its alignment is borrowed as a copy, written back at the end of the
    // statement: the name would change the copy.
    const cs = @import("c_structs.zig");
    if (try cs.offAlignOf(c, borrow.value)) |off| {
        const x = c.source(inner);
        // The copy takes the name the `let` gives: `vals[1]` of `s.vals[1]` is no name.
        const root = rootOf(inner);
        const fix = if (isCall(root))
            try c.print("name `{s}` with a writable `let` first; copy its field into a `var`, change that, and assign it back to the field", .{c.source(root)})
        else
            try c.print("copy it into a `var`, change that, and assign it back: `var {s} = {s}`, then `{s} = {s}`", .{ name, x, x, name });
        try c.report(inner.start, "off-alignment", try c.print("`{s}` is a field C put off its alignment: {s}, and {f} is aligned to {d}, so no name can change it where it lies", .{ x, try cs.lies(c, off), diag.an(try c.tn(want)), off.need }), fix);
        return null;
    }
    if (try c.borrowedNarrowed(place, place, &.{}, borrow.borrowing, .{ .let = name })) return null;
    const lies = try withinOf(c, place);
    if (copyOrigin(lies)) |field| {
        try offAlignmentBinding(c, inner, name, field);
        return null;
    }
    // The name may change the place where it stands, as `f(mut x)` does: a view of it
    // ends here, and so does a narrowing of what it holds.
    try changedPlace(c, borrow.borrowing.path, borrow.borrowing.end.at, "named by a writable `let`");
    endBorrowed(c, borrow.borrowing);
    return .{ .value = borrow.value, .type = want, .lies = lies, .holds = try c.withPlace(lies, borrow.borrowing.path), .origin = .{ .path = borrow.borrowing.path, .exact = true } };
}

/// A written annotation must match the place's type and distinguish a place holding an
/// optional (`mut ?T`) from a place that may be absent (`?mut T`).
pub fn checkWritableType(c: *Checker, l: ast.Local, declared: ?Type, value: *const C.Expr, maybe: bool, note: []const u8) !bool {
    const d = declared orelse return true;
    if (d == .err) return false;
    if (l.mutable) return true; // `view-var` writes the annotation together with `let`.
    if (d == value.type) if (l.place) |pl| if (pl.maybe == maybe) return true;
    const written = l.type_name.?;
    const at = if (l.place) |pl| @min(pl.start, written.start) else written.start;
    const s = try typed_locals.placeSpelling(c, value.type, value, at, maybe);
    const actual = if (s) |t| t.text else if (maybe)
        try c.print("?mut {s}", .{try c.tn(value.type.item())})
    else
        try c.print("mut {s}", .{try c.tn(value.type)});
    const place = l.value.?.kind.borrow_mut;
    const missing_mut = l.value.?.start == place.start;
    const message = try c.print("`{s}` names `{s}` with type `{s}`: a writable `let` writes its place's exact type{s}", .{ l.name.text, c.source(stripParens(place)), actual, note });
    if (s) |t| {
        try c.reportEdit(at, "type-mismatch", message, .{
            .start = at,
            .end = if (missing_mut) place.end else l.type_end,
            .text = if (missing_mut) try c.print("{s}{s}mut {s}", .{ t.text, c.src.text[l.type_end..place.start], c.source(place) }) else t.text,
            .lead = if (missing_mut) "write its type and put `mut` before the place: " else "write the place's type: ",
            .import = if (t.imports.len > 0) t.imports[0] else null,
            .import_also = if (t.imports.len > 1) t.imports[1] else null,
        });
    } else try c.report(at, "type-mismatch", message, if (missing_mut) "omit the type and add `mut` before the place to infer its type" else "omit the type to infer it from the place");
    return false;
}

/// Whether `e`, past its parentheses, is `a ?? b`.
fn isDefault(e: *const ast.Expr) bool {
    return e.kind == .binary and e.kind.binary.op == .default and !e.kind.binary.@"catch";
}

/// `e`, a value of type `t`, as written, with each side of a `??` in it that is a place
/// copied, as a `var` that holds it takes its sides: `xs[0].clone() ?? y.clone()`.
fn sidesCopied(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    const inner = stripParens(e);
    if (isDefault(inner)) {
        const b = inner.kind.binary;
        const text = c.src.text;
        return c.print("{s}{s}{s}{s}{s}", .{ text[e.start..b.lhs.start], try sidesCopied(c, b.lhs, t), text[b.lhs.end..b.rhs.start], try sidesCopied(c, b.rhs, t), text[b.rhs.end..e.end] });
    }
    if (ownMark(e) != null or (try c.pathOf(inner)).local == null) return c.source(e);
    return try c.copyOf(c.source(inner), t) orelse c.source(e);
}

/// The place of a writable `let` of a slice, `let part = mut xs[a..<b]`: a `mut []T` of
/// the items of `xs`, a list, an array or a slice the function may change, which the name
/// holds whole while it is in use, as `f(mut xs[a..<b])` does for its call.
fn writableSlice(c: *Checker, l: ast.Local, place: *const ast.Expr, how: How, declared: ?Type) !?WritablePlace {
    const inner = stripParens(place);
    const whole = inner.kind.slice.object;
    const mark = c.views.borrowed_log.items.len;
    if (!try borrowable(c, whole, how, null)) return null;
    const v = try placeExpr(c, whole);
    if (v.type == .err) return null;
    if (v.type == .string) {
        try c.report(place.start, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be named with `mut`", .{c.source(inner)}), try c.print("copy the bytes into a list, `var bytes = {s}`, and change those; `String.from(own bytes)` makes a string of them after", .{(try c.copyOf(try c.print("{s}.bytes()", .{c.source(whole)}), try c.table.list.slice(.u8))).?}));
        return null;
    }
    if (c.table.list.arrayOf(v.type) == null and c.table.list.listOf(v.type) == null) {
        try c.report(place.start, "type-mismatch", try c.print("`{s}` is {f}, which has no items to name a part of", .{ c.source(whole), diag.an(try c.tn(v.type)) }), "name a part of a `List`, an array or a slice, as `mut xs[a..<b]`");
        return null;
    }
    const borrow = try borrowedRef(c, whole, v, v.type, how) orelse return null;
    if (try @import("c_structs.zig").itemsOff(c, whole, borrow.value)) return null;
    const viewed = try c.sliceOf(inner, v, mark);
    if (viewed.type == .err) return null;
    if (!try checkWritableType(c, l, declared, viewed, false, "")) return null;
    const lies = try withinOf(c, whole);
    if (copyOrigin(lies)) |field| {
        try offAlignmentBinding(c, inner, l.name.text, field);
        return null;
    }
    try changedPlace(c, borrow.borrowing.path, borrow.borrowing.end.at, "named by a writable `let`");
    endBorrowed(c, borrow.borrowing);
    return .{ .value = try c.madeFor(borrow.value, try c.new(viewed.type, .{ .borrowed_slice = viewed })), .type = viewed.type, .lies = lies, .holds = try c.withPlace(lies, borrow.borrowing.path), .origin = .{ .path = borrow.borrowing.path, .exact = false } };
}

/// `e` past its fields and items, and parentheses: `make()` of `make()[0].name`. The error
/// of a `T!E`, an owner even where the value is a view, is a root of its own.
fn rootOf(e: *const ast.Expr) *const ast.Expr {
    var at = stripParens(e);
    while (true) at = stripParens(switch (at.kind) {
        .field => |f| if (std.mem.eql(u8, f.name.text, "error")) return at else f.object,
        .index => |x| x.object,
        else => return at,
    });
}

/// Reports `e`, the value `v` of a `let` (`sink`), where it is an item of a value that
/// nothing names, or a part of one, as `make()[0]`: no view of it outlives the statement,
/// and the item stays in the list. True where it reports; a field of a new value,
/// `make().name`, can still be moved out of the temporary.
fn viewOfTemp(c: *Checker, e: *const ast.Expr, v: *const C.Expr, sink: Sink) !bool {
    const inner = stripParens(e);
    const root = rootOf(inner);
    // A name with an error of its own (an item of a constant is viewed, see `namePlace`).
    if (!throughItem(inner) or root.kind == .name) return false;
    const x = c.source(inner);
    const t = c.source(root);
    const name = sink.local orelse return false;
    const y = try c.freshNamed(if (std.mem.eql(u8, name, "items")) "all" else "items");
    const copy = if (try c.withCopy(inner.start, inner.end, sink.span, v.type)) |o| try c.print("; or make an owner: `{s}`", .{o}) else "";
    // A `let` declared without a value, in a block outside this one: the value named here
    // would not outlive it.
    const outside = sink.once and if (c.findLocal(name)) |i| c.block_start > c.locals.items[i].block_start else false;
    const first = if (outside) try c.print("name the value beside `{s}`'s declaration", .{name}) else "name the value first";
    try c.report(inner.start, "view-temp", try c.print("`{s}` is a view of `{s}`, a value that nothing names, which is dropped at the end of this statement, so `{s}` can't hold it", .{ x, t, name }), try c.print("{s}, `let {s} = {s}`, then `{s}{s} = {s}{s}`{s}", .{ first, y, try c.letText(root), if (sink.once) "" else "let ", name, y, c.src.text[root.end..inner.end], copy }));
    return true;
}

/// The place local `e` names, written with `own` before it, where the function may take
/// it: `e` is a `let` of a place (`namePlace`) that is a local the function owns, or an
/// `own` parameter, or a field path of one; never an item, nor a view, a binding or a loop's
/// item. Null for any other value.
pub fn namedTake(c: *Checker, e: *const ast.Expr) !?[]const u8 {
    const inner = stripParens(e);
    if (inner.kind != .name) return null;
    const i = c.findLocal(inner.kind.name) orelse return null;
    const place = c.locals.items[i].views.named orelse return null;
    const p = try c.pathOf(place);
    for (p.fields) |f| if (std.mem.eql(u8, f, item_step)) return null;
    if (!takeable(c.locals.items[p.local orelse return null])) return null;
    return try c.print("own {s}", .{c.source(place)});
}

/// Whether `l` is a local the function may take with `own`: one it owns, or an `own`
/// parameter; never a view, a binding, a loop's item, nor a place it only borrows `mut`,
/// which `move` refuses: a `mut` parameter, or the data a `lock` keeps.
fn takeable(l: LocalDecl) bool {
    if (l.param or l.mut_param or l.binding != null or l.loop.item != null or l.loop.counter != null or l.anon.capture) return false;
    return l.views.within.len == 0 and l.views.lies.len == 0 and l.views.holds.len == 0;
}

/// What `inner`, a place a `let` names, lies in. A read-only view holds its
/// backing even when `inner` indexes it.
fn placeWithin(c: *Checker, inner: *const ast.Expr) ![]const Within {
    const i = (try c.pathOf(inner)).local.?;
    const l = c.locals.items[i];
    if (l.views.within.len > 0) {
        const ws = viewsHere(c, i);
        if (ws.len > 0) return ws;
    }
    return withinOf(c, inner);
}

/// What local `i` lies in here, when it holds a view. A `let` declared without a value
/// lies only in what the assignments on the paths here gave it (`Flow.bound`), and in
/// itself on every path once another path gives it an owner (`viewsOwnedToo`).
/// With no view on the paths here, only owners, and out of memory, it lies in every
/// view given it: over-strict, never unsound.
pub fn viewsHere(c: *Checker, i: u32) []const Within {
    const l = c.locals.items[i];
    if (!l.once or l.views.within.len == 0 or l.flow.bound.len == 0) return l.views.within;
    var out: std.ArrayList(Within) = .empty;
    for (l.views.within) |w| if (w == .place and w.place.local == i) out.append(c.arena, w) catch return l.views.within;
    for (l.flow.bound) |b| for (b.views) |w| {
        for (out.items) |o| {
            if (sameWithin(o, w)) break;
        } else out.append(c.arena, w) catch return l.views.within;
    };
    return out.items;
}

/// The checked projection can be off its alignment even where `e`'s root is
/// already a view, or has no local path (a call). The copy then backs any new view.
pub fn withinOfValue(c: *Checker, e: *const ast.Expr, v: *const C.Expr) ![]const Within {
    const base = try withinOf(c, e);
    if (copyOrigin(base) != null) return base;
    // Projecting from an existing view of a copy still borrows the same copy.
    const root = rootOf(e);
    if (root != stripParens(e)) if (liesIn(c, root)) |ws| {
        if (copyOrigin(ws) != null) return ws;
    };
    if (try @import("c_structs.zig").offAlignOf(c, v) != null)
        return c.arena.dupe(Within, &.{.{ .copy = c.source(stripParens(e)) }});
    return base;
}

/// What `e` lies in: what a view, or a primitive a call marked `in` gives, lies in, and so
/// a part of one (`liesIn`); what the value a pattern matched lies in,
/// for a name it binds; the place `e` names, and through a writable name, the field of
/// what the name lies in that `e` reaches, where its names say which (`fieldWithin`);
/// the bytes of a literal; or for any other value, the value itself, which nothing names.
pub fn withinOf(c: *Checker, e: *const ast.Expr) ![]const Within {
    const inner = stripParens(e);
    if (liesIn(c, inner)) |ws| return ws;
    switch (inner.kind) {
        .string, .null, .int, .float, .bool, .char => return &.{.static},
        // A constant is a literal, and so is `[]`, which has no items to lie anywhere.
        else => if (c.constOf(inner) != null or (inner.kind == .array_lit and inner.kind.array_lit.len == 0)) return &.{.static},
    }
    const p = try c.pathOf(inner);
    // An item or a field of a view lies in the view's backing, not in the view:
    // `view(owner)[0]`, or `found[0]` of a local view.
    const root = rootOf(inner);
    const viewed = if (root != inner) liesIn(c, root) else null;
    if (p.local) |i| {
        const lies = c.locals.items[i].views.lies;
        if (lies.len == 1 and lies[0] == .place) {
            if (try fieldWithin(c, p, lies[0].place)) |field|
                return c.arena.dupe(Within, &.{.{ .place = field }});
        }
        if (lies.len > 0) return lies;
        if (try @import("c_structs.zig").offAlignPath(c, p) != null) return c.arena.dupe(Within, &.{.{ .copy = c.source(inner) }});
        if (viewed) |ws| return ws;
        return c.arena.dupe(Within, &.{.{ .place = p }});
    }
    if (viewed) |ws| return ws;
    return c.arena.dupe(Within, &.{.{ .temp = c.source(inner) }});
}

/// What `ws` names, for a message: "`s`", "`a` or `b`", "a literal".
fn withinText(c: *Checker, ws: []const Within) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ws, 0..) |w, k| {
        if (k > 0) try out.appendSlice(c.arena, " or ");
        switch (w) {
            .place => |p| try out.print(c.arena, "`{s}`", .{p.text}),
            .static => try out.appendSlice(c.arena, "a literal"),
            .temp => |t| try out.print(c.arena, "`{s}`, a value that nothing names", .{t}),
            .copy => |t| try out.print(c.arena, "a copy of `{s}`, which C put off its alignment", .{t}),
        }
    }
    return out.items;
}

/// A write through a writable name also changes its backing. This does not
/// require a continuation using the name to capture the backing separately.
pub fn writeBacking(c: *Checker, local: u32) void {
    const l = c.locals.items[local];
    if (!placeIn(l)) return;
    // A place-returning call's held paths can name the ultimate backing
    // without naming the writable view used as the call's `in` argument.
    if (originLocal(l, local)) |i| writeOrigins(c, i);
    writeHeld(c, local, l.views.holds);
}

fn originLocal(l: Checker.LocalDecl, local: u32) ?u32 {
    const origin = l.views.origin orelse return null;
    const parent = origin.path.local orelse return null;
    return if (parent < local) parent else null;
}

fn writeOrigins(c: *Checker, local: u32) void {
    var i = local;
    while (true) {
        const l = &c.locals.items[i];
        l.indirect_writes += 1;
        i = originLocal(l.*, i) orelse return;
    }
}

fn writeHeld(c: *Checker, local: u32, held: []const Within) void {
    for (held) |w| if (w == .place) {
        if (w.place.local) |i| if (i != local) writeOrigins(c, i);
    };
}

/// A write the checker knows about that does not require a writable name,
/// e.g. to the data of a mutex shared through a read-only borrow.
pub fn noteIndirectWrite(c: *Checker, local: u32) void {
    const l = &c.locals.items[local];
    l.indirect_writes += 1;
    if (placeIn(l.*)) {
        writeBacking(c, local);
    } else {
        writeHeld(c, local, if (l.once) viewsHere(c, local) else l.views.holds);
    }
}

pub fn changedPlace(c: *Checker, p: Path, at: u32, how: []const u8) !void {
    if (p.local) |i| writeBacking(c, i);
    try endViews(c, p, at, how);
}

/// Records `how` done to the place `p`, at `at`, on each local in scope that holds a
/// view of it, of a value that holds it or of one inside it: that view is gone from
/// here on this path, and a read of it is the error at `at`.
pub fn endViews(c: *Checker, p: Path, at: u32, how: []const u8) !void {
    return endViewsWith(c, p, at, how, false);
}

pub fn endViewsWith(c: *Checker, p: Path, at: u32, how: []const u8, string_from: bool) !void {
    if (c.flow.dead) return;
    const root = p.local orelse return;
    if (try appendOverlap(c, p, at)) return;
    try c.spawn.change_log.append(c.arena, .{ .path = p, .at = at, .how = how, .write = c.atDest(p) });
    // A change to what a task borrows: through the item of a `for x in mut xs` or a writable
    // `let`, a change to what it lies in too.
    if (try c.borrowMet(p, at, how)) return;
    const d = c.locals.items[root];
    if (placeIn(d)) {
        const through: ?u32 = if (d.loop.each) |it| c.loop.flows.items[it.loop].at else null;
        for (d.views.holds) |w| if (w == .place) {
            // Record the field changed through the writable name when its backing field is known.
            const changed = try fieldWithin(c, p, w.place) orelse w.place;
            try c.spawn.change_log.append(c.arena, .{ .path = changed, .at = at, .how = how, .shown = p.text, .through = through, .write = c.atDest(w.place) });
            if (try c.borrowMetIn(w.place, p, at, how, through)) return;
        };
    }
    const via = if (placeIn(d)) d.views.holds else &.{};
    // A change to a list a loop is over, or to what holds it, while the loop runs.
    // Read-only runs hold the backing even against writes through a writable name
    // made before the loop; one made in the body had its error where it was made.
    for (c.loop.frozen.items) |fr| {
        const overlaps = if (fr.over == .literal or fr.capture != null)
            placesMeet(c, fr.path, p)
        else if (fr.read_only_list)
            try viewMeets(c, &.{.{ .place = fr.path }}, p, if (d.start < fr.at) via else &.{}, null) != null
        else
            fr.path.holds(p) or p.holds(fr.path);
        if (!overlaps) continue;
        if (fr.over == .mutex) {
            const message = if (fr.index)
                try c.print("`{s}` is {s} in the `lock` of `{s}` on line {d}, whose index it is, so it can't change or move: every mention of `{s}` in the block is the same data", .{ p.text, how, fr.list, c.lineOf(fr.at), fr.list })
            else
                try c.print("`{s}` is {s} in the `lock` of `{s}` on line {d}{s}, which the block borrows locked, so it can't change or move it", .{ p.text, how, fr.list, c.lineOf(fr.at), if (fr.held) try c.print(", which lies in `{s}`", .{fr.path.text}) else "" });
            const fix = if (fr.index)
                try c.print("copy the index into a `let` before the `lock`, and index with that; or change `{s}` after the block", .{p.text})
            else
                try c.print("change or move `{s}` after the block", .{p.text});
            try c.report(at, "lock-change", message, fix);
            return;
        }
        if (fr.over == .literal) {
            const part = fr.part.?;
            const outside = "make the change outside the loop";
            const copy = if (c.table.list.sliceItem(part.type) == null and stripParens(part.expr).kind != .@"try") try c.copyOf(c.source(part.expr), part.type) else null;
            const fix = if (copy) |text_| try c.print("use `{s}` instead of `{s}` in the array literal, or {s}", .{ text_, c.source(part.expr), outside }) else outside;
            try c.report(at, "loop-change", try c.print("`{s}` is {s} while the loop over `{s}` on line {d} borrows `{s}`", .{ p.text, how, fr.list, c.lineOf(fr.at), fr.path.text }), fix);
            return;
        }
        if (fr.capture) |i| {
            const name = c.locals.items[i].name;
            const backing = if (fr.path.local == i) "" else try c.print(", which lies in `{s}`", .{fr.path.text});
            try c.report(at, "loop-change", try c.print("`{s}` is {s} in the loop on line {d}, whose anonymous function argument reads `{s}`{s}", .{ p.text, how, c.lineOf(fr.at), name, backing }), "make the change after the loop, or have the anonymous function read a copy made before the loop");
            return;
        }
        const what = "items";
        const reads = if (fr.exclusive)
            (if (fr.held) try c.print("whose iterator holds a writable borrow of `{s}`", .{fr.path.text}) else "whose iterator holds it with `mut`")
        else if (fr.over == .iterated)
            (if (fr.held) try c.print("whose iterator reads what lies in `{s}`", .{fr.path.text}) else "whose iterator reads it")
        else if (fr.held) try c.print("whose {s} lie in `{s}`", .{ what, fr.path.text }) else try c.print("which reads its {s} in place", .{what});
        const message = try c.print("`{s}` is {s} in the loop over `{s}` on line {d}, {s}, so the loop can't change it", .{ p.text, how, fr.list, c.lineOf(fr.at), reads });
        // Counting the indices reads the items where they lie too, unless the list
        // is the place that changes.
        const fix = if (string_from and !fr.exclusive)
            try @import("operators.zig").stringOverAlternatives(c, p.text)
        else if (fr.over == .iterated)
            "make the change after the loop, keeping what it needs in a `var`"
        else if (fr.over != .list or fr.held)
            "keep the changes in a list, and make them after the loop"
        else
            try c.print("count the indices instead, `for i in 0..<{s}.len() {{`, which reads the length once; or keep the changes in another list, and make them after the loop", .{fr.list});
        try c.report(at, "loop-change", message, fix);
        // The views of the list's items are not reported again at their reads.
        return;
    }
    // A change through a name of a place (`placeIn`: the item of a `for x in mut xs` or a
    // writable `let`) changes what the name lies in where it lies, so
    // a view of that, or of anything that holds it, ends too. A different field reached
    // through the names is a place of its own (`viewMeets`); the names the change is made
    // through stay.
    for (c.locals.items, 0..) |*l, li| {
        if (l.hidden or l.views.holds.len == 0) continue;
        if (placeIn(l.*) and changesThrough(c, root, @intCast(li))) continue;
        const met = try viewMeets(c, l.views.holds, p, via, l.views.origin) orelse continue;
        const q = met.q;
        // A `let` declared without a value views only what the assignments on the paths
        // here gave it, not every view given it, except itself, which it lies in on every
        // path once another path gives it an owner (`viewsOwnedToo`).
        var bound: std.ArrayList(u32) = .empty;
        var owners: std.ArrayList([]const u8) = .empty;
        var owner_fix: ?[]const u8 = null;
        if (l.once) for (l.flow.bound) |b| for (b.views) |w| {
            if (w == .place and try viewMeets(c, &.{w}, p, via, l.views.origin) != null) {
                const line = c.lineOf(b.at);
                if (owner_fix == null) owner_fix = b.owner_fix;
                if (std.mem.indexOfScalar(u32, bound.items, line) == null) try bound.append(c.arena, line);
                for (owners.items) |o| {
                    if (std.mem.eql(u8, o, w.place.text)) break;
                } else try owners.append(c.arena, w.place.text);
                break;
            }
        };
        if (l.once and bound.items.len == 0 and q.local != @as(u32, @intCast(li))) continue;
        std.mem.sort(u32, bound.items, {}, std.sort.asc(u32));
        // What the views on these paths lie in, not what one on another path does.
        const owner = if (owners.items.len == 0) q.text else try std.mem.join(c.arena, "` or `", owners.items);
        const change: Change = .{ .at = at, .place = p.text, .through = met.through, .how = how, .root = root, .owner = owner, .bound = bound.items, .owner_fix = owner_fix, .replaceable = l.reads == 0 and c.block_start == l.block_start, .string_from = string_from };
        // A place read, then changed where it is read, as a value moved, is reported as
        // changed.
        const read = for (l.flow.changed, 0..) |ch, k| {
            if (ch.read and ch.at == at) break k;
        } else null;
        if (read) |k| {
            const changed = try c.arena.dupe(Change, l.flow.changed);
            changed[k] = change;
            l.flow.changed = changed;
        } else {
            l.flow.changed = try std.mem.concat(c.arena, Change, &.{ l.flow.changed, &.{change} });
        }
    }
}

/// Records a read, at `at`, of the part `names` of local `i`, on each writable
/// `let` in scope that holds it: such a name is written where it lies, so what it
/// lies in is not read while it is in use, and a use of the binding is the error at the
/// read (see `reportHeld`).
pub fn heldRead(c: *Checker, i: u32, at: u32, names: []const []const u8) !void {
    if (c.flow.dead) return;
    var text_: std.ArrayList(u8) = .empty;
    try text_.appendSlice(c.arena, c.locals.items[i].name);
    for (names) |n| if (std.mem.eql(u8, n, item_step)) try text_.appendSlice(c.arena, "[…]") else try text_.print(c.arena, ".{s}", .{n});
    const p: Path = .{ .local = i, .fields = names, .text = text_.items };
    if (try appendOverlap(c, p, at)) return;
    for (c.loop.frozen.items) |fr| if (fr.exclusive and (fr.path.holds(p) or p.holds(fr.path))) {
        try c.report(at, "loop-borrow", try c.print("`{s}` is read while the loop over `{s}` on line {d} holds `{s}` with `mut` until the loop ends", .{ p.text, fr.list, c.lineOf(fr.at), fr.path.text }), "use the item the loop hands out, or read the receiver before or after the loop");
        return;
    };
    // A read through a writable name reads what the name lies in too (see `endViews`).
    const via = if (placeIn(c.locals.items[i])) c.locals.items[i].views.holds else &.{};
    for (c.locals.items, 0..) |*l, li| {
        if (l.hidden or !writable(l.*) or changesThrough(c, i, @intCast(li))) continue;
        const met = try viewMeets(c, l.views.holds, p, via, l.views.origin) orelse continue;
        const change: Change = .{ .at = at, .place = p.text, .through = met.through, .how = "read", .root = i, .owner = met.q.text, .read = true };
        l.flow.changed = try std.mem.concat(c.arena, Change, &.{ l.flow.changed, &.{change} });
        c.views.held_read = at;
    }
}

/// Records `e`, of type `t`, where it is plain data, on the reads `heldRead` recorded at
/// its start, where `e` is what they read: their local, or a field, an item or a call's
/// result of it, as `m["j"]` or `m.len()` of `m`. Each check of a wider one records
/// again, so the widest, the value the read gives, is the last.
pub fn heldReadValue(c: *Checker, e: *const ast.Expr, t: Type) !void {
    const at = c.views.held_read orelse return;
    var root = stripParens(e);
    while (true) root = stripParens(switch (root.kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        .method_call => |m| if (m.arrow) return else m.object,
        else => break,
    });
    if (root.start != at or root.kind != .name) return;
    const value: ?[]const u8 = if (t != .err and c.isPlain(t)) c.source(e) else null;
    for (c.locals.items) |*l| for (l.flow.changed, 0..) |ch, k| if (ch.read and ch.at == at) {
        // Read before the name is bound, each local `e` names is one declared above it.
        const binder = if (l.binding) |b| b.match_at else 0;
        const plain = if (value != null and declaredBefore(c, e, binder)) value else null;
        // `changed` may be shared with a saved state: a copy holds the new value.
        const changed = try c.arena.dupe(Change, l.flow.changed);
        changed[k].plain = plain;
        l.flow.changed = changed;
        break;
    };
}

/// Whether each local `e` names is declared before offset `at`: `entries[k]` can't be
/// read above the line that declares `k`.
fn declaredBefore(c: *Checker, e: *const ast.Expr, at: u32) bool {
    const Names = struct {
        c: *Checker,
        at: u32,
        before: bool = true,

        pub fn expr(w: *@This(), x: *const ast.Expr) void {
            if (x.kind == .name) if (w.c.findLocal(x.kind.name)) |i| if (w.c.locals.items[i].start >= w.at) {
                w.before = false;
            };
            x.children(w);
        }
    };
    var w: Names = .{ .c = c, .at = at };
    ast.walk(e, &w);
    return w.before;
}

/// Reports change `ch` to what local `i` lies in, now that `i` is read at `at`, after
/// it on a path: in this pass of a loop, or for `next_pass`, in the next. Each change
/// is reported once, at the change, with the read that the view was still needed for.
pub fn reportHeld(c: *Checker, i: u32, at: u32, ch: Change, next_pass: bool) !void {
    // A change through a name of a place, or to a part of it, once the line that named
    // the place had the error for this view, is that error's.
    // So is one through a name, `a`, while the name `i` is in use, where the line that
    // named `i`'s place had the error for `a`: `let b = mut nodes[j]` beside `a`, then `a.next = j`.
    if (ch.root) |r| if (reportedAtNaming(c, i, c.locals.items[r]) or reportedAtNaming(c, r, c.locals.items[i])) return;
    const errors = c.diags.items.items.len;
    try reportHeldOnce(c, i, at, ch, next_pass);
    if (c.diags.items.items.len > errors) try c.views.reported_views.append(c.arena, moveKey(i, ch.at));
    try c.callNoteSince(i, errors);
}

/// Where the line that names `x`'s place changed it, for a name of a place (`placeIn`): the
/// place after a writable `let`'s `mut`, the list of `for x in mut xs`.
fn namedAt(c: *Checker, x: LocalDecl) ?u32 {
    if (writable(x)) {
        const b = x.binding.?;
        return b.match_at + @as(u32, @intCast(std.mem.indexOf(u8, c.src.text[b.match_at..], b.subject) orelse 0));
    }
    if (x.loop.each) |it| if (it.mut) return it.at;
    return null;
}

/// Whether view `i` had the error for a change made where `x`'s place is named (`namedAt`):
/// at the place, or inside the call that hands it out, `let t = mut slot(mut w.a)`.
fn reportedAtNaming(c: *Checker, i: u32, x: LocalDecl) bool {
    const n = namedAt(c, x) orelse return false;
    const len: u32 = if (writable(x)) @intCast(@max(x.binding.?.subject.len, 1)) else 1;
    for (c.views.reported_views.items) |k| if (k >= moveKey(i, n) and k < moveKey(i, n + len)) return true;
    return false;
}

fn reportHeldOnce(c: *Checker, i: u32, at: u32, ch: Change, next_pass: bool) !void {
    const key = moveKey(std.math.maxInt(u32), ch.at);
    for (c.ownership.reported_moves.items) |r| if (r == key) return;
    try c.ownership.reported_moves.append(c.arena, key);
    const l = c.locals.items[i];
    const line = c.lineOf(at);
    const same_line = !next_pass and line == c.lineOf(ch.at);
    const changed = if (ch.through) |p| try c.print("`{s}`, a place in `{s}`,", .{ ch.place, p }) else try c.print("`{s}`", .{ch.place});
    const read = if (next_pass)
        try c.print("is read on line {d} in the next pass of the loop", .{line})
    else if (same_line)
        "is read after it on this line"
    else
        try c.print("is read on line {d}", .{line});
    if (writable(l)) {
        // A writable `let` is the place itself, so no copy stands in for it.
        const b = l.binding.?;
        const what = if (ch.read) "read" else "change";
        const fix = if (next_pass)
            try c.print("make the {s} after the loop", .{what})
        else if (b.stands)
            try c.print("make the {s} on a line before, bind what it gives with `let`, and use that here: the place is found before its indices and the arguments after it are worked out", .{what})
        else if (same_line and ch.through != null and !ch.read and b.call != null)
            try c.print("make the change before {s} on line {d}, bind what it gives with `let`, and use that here", .{ b.binderLine(), c.lineOf(b.match_at) })
        else if (same_line)
            try c.print("make the {s} on a line after the last use of `{s}`", .{ what, l.name })
        else
            try c.print("move the {s} below the last use of `{s}`, on line {d} or later", .{ what, l.name, line });
        // A read of a local is of a copy made before the writable `let`, as an argument of
        // the call that borrows the name can't wait for a later line; a local moved, or
        // partly moved, there has no copy and can't be read there either.
        const read_local: ?u32 = if (!ch.read) null else if (ch.root) |r| if (std.mem.eql(u8, c.locals.items[r].name, ch.place)) r else null else null;
        // A read that gives plain data is copied by a `let` before the name, not the whole
        // of what it reads.
        const before = if (!ch.read or b.stands)
            ""
        else if (ch.plain) |x|
            try c.print("; or read `{s}` into a `let` before {s} on line {d}, and use that here", .{ x, b.binderLine(), c.lineOf(b.match_at) })
        else if (read_local) |r| if (std.mem.indexOfScalar(u32, b.missing, r) != null)
            ""
        else if (try c.copyOf(c.locals.items[r].name, c.locals.items[r].type)) |copy|
            try c.print("; or read a copy made before {s} on line {d}, `let {s}_copy = {s}`, in its place", .{ b.binderLine(), c.lineOf(b.match_at), c.locals.items[r].name, copy })
        else
            try c.print("; or read it before {s} on line {d}", .{ b.binderLine(), c.lineOf(b.match_at) }) else try c.print("; or read it before {s} on line {d}", .{ b.binderLine(), c.lineOf(b.match_at) });
        // A second writable `let` into one list: the items are named one at
        // a time, or changed through their indices, or swapped.
        const list = itemsOf(ch.place, ch.owner);
        if (!ch.read and !next_pass and list != null and std.mem.eql(u8, ch.how, "named by a writable `let`")) {
            const use = if (same_line) "is used after it on this line" else try c.print("is used on line {d}", .{line});
            return c.report(ch.at, "borrowed", try c.print("{s} is borrowed while `{s}` is in use, so it can't be {s}: `{s}`, {s}, is a place in `{s}` and {s}; a list has one writable name into it at a time, as two indices may name one item", .{ changed, l.name, ch.how, l.name, try boundBy(c, l), ch.owner, use }), try c.print("{s}; or change both items where they lie, through their indices, `{s}` and `{s}`; or exchange them, `{s}->swap(…)`", .{ fix, ch.owner, ch.place, list.? }));
        }
        const use = if (next_pass)
            try c.print("is used on line {d} in the next pass of the loop", .{line})
        else if (same_line)
            "is used after it on this line"
        else
            try c.print("is used on line {d}", .{line});
        return c.report(ch.at, "borrowed", try c.print("{s} is borrowed while `{s}` is in use, so it can't be {s}: `{s}`, {s}, is a place in `{s}` and {s}", .{ changed, l.name, ch.how, l.name, try boundBy(c, l), ch.owner, use }), try c.print("{s}{s}", .{ fix, before }));
    }
    // A narrowed `io` is an owner, so no copy stands in for it: what it runs on stays.
    if (l.views.narrowed) {
        const fix = if (next_pass)
            "make the change after the loop"
        else if (same_line)
            try c.print("make the change on a line after the last read of `{s}`", .{l.name})
        else
            try c.print("move the change below the last read of `{s}`, on line {d} or later", .{ l.name, line });
        return c.report(ch.at, "borrowed", try c.print("{s} is borrowed while `{s}` is in use, so it can't be {s}: `{s}`, {s} on line {d}, is narrowed from `{s}`, whose world it runs on, and {s}", .{ changed, l.name, ch.how, l.name, if (l.var_start != null) "declared" else "bound", l.line, ch.owner, read }), fix);
    }
    // A `let` declared without a value is bound where it is assigned.
    var bound: std.ArrayList(u8) = .empty;
    if (ch.bound.len == 0) try bound.print(c.arena, "{s} on line {d}", .{ if (l.once) "declared" else "bound", l.line }) else try bound.appendSlice(c.arena, if (ch.bound.len == 1) "bound on line " else "bound on lines ");
    for (ch.bound, 0..) |n, k| try bound.print(c.arena, "{s}{d}", .{ if (k == 0) "" else if (k + 1 == ch.bound.len) " and " else ", ", n });
    const message = try c.print("{s} is borrowed while `{s}` is in use, so it can't be {s}: `{s}`, {s}, is a view of `{s}` and {s}", .{ changed, l.name, ch.how, l.name, bound.items, ch.owner, read });
    if (ch.string_from) return c.report(ch.at, "borrowed", message, try @import("operators.zig").stringOverAlternatives(c, ch.place));
    const owner_fix = ch.owner_fix orelse l.views.owner_fix;
    const owner = if (l.binding != null) if (try c.copyOf(l.name, l.type)) |copy|
        try c.print("read a copy made before the {s}: `let {s}_owned = {s}`", .{ if (next_pass) "loop" else "change", l.name, copy })
    else
        null else if (owner_fix.len == 0)
        null
    else if (l.views.tried and l.type.isUnion())
        try c.print("read a copy made once the error of `{s}` is tested: `{s}`", .{ l.name, l.views.owner_fix })
    else if (l.views.tried)
        try c.print("read a copy made on the line after `{s}` is bound: `{s}`", .{ l.name, l.views.owner_fix })
    else if (try ownerDecl(c, l, owner_fix)) |d|
        d
    else if (ch.bound.len > 1)
        try c.print("make `{s}` an owner where it is {s}, as `{s}`", .{ l.name, bound.items, owner_fix })
    else
        try c.print("make `{s}` an owner where it is bound: `{s}`", .{ l.name, owner_fix });
    // A value with no copy has no owner to make: the change moves.
    const or_owner = if (owner) |o| try c.print("; or {s}", .{o}) else "";
    if (!next_pass and !same_line) if (try replaceFix(c, l, ch)) |r| {
        return c.report(ch.at, "borrowed", message, try c.print("{s}; or move the change below the last read of `{s}`, on line {d} or later{s}", .{ r, l.name, line, or_owner }));
    };
    const fix = if (next_pass)
        try c.print("make the change after the loop{s}", .{or_owner})
    else if (same_line)
        owner orelse try c.print("make the change on a line after the last read of `{s}`", .{l.name})
    else
        try c.print("move the change below the last read of `{s}`, on line {d} or later{s}", .{ l.name, line, or_owner });
    try c.report(ch.at, "borrowed", message, fix);
}

/// The list two places as written are items of, `xs` of `xs[i]` and `xs[j].next`; null
/// where they aren't items of one.
fn itemsOf(a: []const u8, b: []const u8) ?[]const u8 {
    const i = std.mem.indexOfScalar(u8, a, '[') orelse return null;
    const j = std.mem.indexOfScalar(u8, b, '[') orelse return null;
    if (i == 0 or !std.mem.eql(u8, a[0..i], b[0..j])) return null;
    return a[0..i];
}

/// For `l`, a `let` of a place (`namePlace`), and `ch`, a plain `=` to that place on a line
/// of its own, the fix that keeps the old value as the new one goes in: "to keep the value
/// it replaces, write `let old = mem::replace(mut cfg.name, v)` here, in place of the `let`
/// on line 3". Null for any other change.
fn replaceFix(c: *Checker, l: LocalDecl, ch: Change) !?[]const u8 {
    const place = l.views.named orelse return null;
    // Moved down to the change, the `let` must name the same place there and be read
    // nowhere above it: an item's index is a literal, and the change is in its block.
    if (!ch.replaceable or !literalItems(place)) return null;
    // A narrowed optional's place gives back the optional, not what `l` holds.
    if (c.pathType(try c.pathOf(place))) |t| if (t != l.type) return null;
    if (!std.mem.eql(u8, ch.how, "assigned") or !std.mem.eql(u8, c.source(place), ch.place)) return null;
    const text = c.src.text;
    const end = std.mem.indexOfScalarPos(u8, text, ch.at, '\n') orelse text.len;
    const rest = text[ch.at..end];
    if (!std.mem.startsWith(u8, rest, ch.place)) return null;
    const after = std.mem.trimStart(u8, rest[ch.place.len..], " ");
    if (!std.mem.startsWith(u8, after, "= ")) return null;
    const value = std.mem.trim(u8, after[2..], " \t\r");
    if (value.len == 0) return null;
    return try c.print("to keep the value it replaces, write `let {s} = mem::replace(mut {s}, {s})` here, in place of the `let` on line {d}", .{ l.name, ch.place, value, l.line });
}

/// Whether every item on the way to place `e` has a literal index, `rows[0].tags`, so
/// the place it names doesn't change with a local.
fn literalItems(e: *const ast.Expr) bool {
    var at = stripParens(e);
    while (true) at = stripParens(switch (at.kind) {
        .field => |f| f.object,
        .index => |x| switch (stripParens(x.index).kind) {
            .int, .string => x.object,
            else => return false,
        },
        else => return true,
    });
}

/// For `l`, a `let` that holds a view, the fix that declares it a `var` instead, which
/// owns its value: "declare it with `var` and make it an owner, on line 3: `var t =
/// s.trim().clone()`". Null for any other local.
pub fn ownedVar(c: *Checker, l: LocalDecl) !?[]const u8 {
    if (l.views.within.len == 0 or l.views.tried or l.once or !std.mem.startsWith(u8, l.views.owner_fix, "let ")) return null;
    return try c.print("declare it with `var` and make it an owner, on line {d}: `var {s}`", .{ l.line, l.views.owner_fix["let ".len..] });
}

/// `t`, a slice's type or one that holds a slice, as `?[]u32`, with the list `.clone()`
/// of the slice gives in the slice's place: the type of a local that owns what the
/// slice views. Null for a type that holds no slice, which holds an owner as it is.
pub fn ownerType(c: *Checker, t: Type) !?[]const u8 {
    const of = c.table.list.sliceIn(t) orelse return null;
    return try std.mem.replaceOwned(u8, c.arena, try c.tn(t), try c.tn(try c.table.list.slice(of)), try c.print("List<{s}>", .{try c.tn(of)}));
}

/// For `l`, a `let` of a slice's type declared without a value, the fix that makes it
/// an owner, with `assign` an assignment of one: the list `.clone()` gives can't be
/// assigned to a slice, so the declaration changes too. Null for any other local.
fn ownerDecl(c: *Checker, l: LocalDecl, assign: []const u8) !?[]const u8 {
    if (!l.once) return null;
    const t = try ownerType(c, l.type) orelse return null;
    return try c.print("make `{s}` an owner: declare it `let {s}: {s}` on line {d}, and assign it owners, as `{s}`", .{ l.name, l.name, t, l.line, assign });
}

/// Reports `e`, a view of `ws` of type `t`, checked as `v`, in a place that moves it,
/// `sink`, unless that is a `let`, which binds it as a view, or a field of a struct
/// literal, which it makes a view.
pub fn viewMoved(c: *Checker, e: *const ast.Expr, v: *const C.Expr, ws: []const Within, sink: Sink) !void {
    const t = v.type;
    const x = c.source(stripParens(e));
    const of = try withinText(c, ws);
    if (sink.string_from and t == try c.byteList()) {
        const message = try c.print("`{s}` is a view of {s}; `String.from` takes an owned `List<u8>`", .{ x, of });
        return c.report(e.start, "view-store", message, try @import("operators.zig").stringOverAlternatives(c, x));
    }
    // Null for a value with no copy, which no owner can stand in for: a fix moves what
    // it is a view of instead. A struct literal of views written here is made an owner
    // by copying its views.
    const owner = if (try litOwner(c, e, v)) |o|
        try c.print("{s}{s}{s}", .{ c.src.text[sink.span[0]..stripParens(e).start], o, c.src.text[stripParens(e).end..sink.span[1]] })
    else
        try c.withCopy(e.start, e.end, sink.span, t);
    const no_copy = if (owner == null) try c.print("{s}, so no copy stands in for it: move what it is a view of instead", .{(try c.noCopy(t)).?}) else "";
    // A `let` of a place the function may take: the place itself given away, first. The
    // line with the place given in the view's stead, and the place.
    const given: ?[2][]const u8 = if (try namedTake(c, e)) |g| g: {
        const taken = if (sink.receiver) try c.print("({s})", .{g}) else g;
        const line = try @import("moves.zig").around(c, sink.span, stripParens(e).start, stripParens(e).end, taken);
        break :g .{ if (std.mem.indexOfScalar(u8, line, '\n') == null) line else taken, g["own ".len..] };
    } else null;
    const give = if (given) |g| try c.print("give the place itself, which gives it up: `{s}`; or ", .{g[0]}) else "";
    switch (sink.to) {
        .let => {},
        .@"var" => {
            const decl = c.src.text[sink.span[0]..sink.span[1]];
            // `var w = own n` of a view: a `let` names it with no word, as a view is never taken.
            const at = stripParens(e).start - sink.span[0];
            const as_let = if (at <= decl.len and std.mem.endsWith(u8, decl[0..at], "own "))
                try c.print("let{s}{s}", .{ decl["var".len .. at - "own ".len], decl[at..] })
            else
                try c.print("let{s}", .{decl["var".len..]});
            const or_owner = if (owner) |o| if (given) |g|
                try c.print("; or, for a `var` that owns its value: `{s}`, which gives up `{s}`, or a copy, `{s}`", .{ g[0], g[1], o })
            else
                try c.print("; or, for a `var` that owns its value: `{s}`", .{o}) else "";
            const or_walk = if (try walkUp(c, e, sink)) |w| try c.print("; {s}", .{w}) else "";
            try c.report(e.start, "view-var", try c.print("`{s}` is a view of {s}, and a `var` can't hold a view: a view is bound with `let`", .{ x, of }), try c.print("bind it with `let`: `{s}`{s}{s}", .{ as_let, or_owner, or_walk }));
        },
        .ret => {
            const sig = c.sig.?;
            const said = iterators.said(c);
            const borrow = for (ws) |w| {
                if (w == .place and w.place.local.? < sig.params.len and c.locals.items[w.place.local.?].param) break c.locals.items[w.place.local.?].name;
            } else null;
            // A call that gives a `T!E`, returned with no `try`, has its `return-try`
            // error too: the copy is of the value `try` leaves.
            const union_call = t.isUnion() and std.mem.endsWith(u8, x, ")") and c.moves(t);
            const y = if (union_call) try c.freshName() else "";
            const tried = if (union_call) try c.copyOf(y, t.unionValue()) else null;
            const copy = if (tried) |cy|
                try c.print("{s} an owner: `let {s} = try {s}`, then `{s} {s}`", .{ said.word, y, x, said.word, cy })
            else if (owner) |o| try c.print("{s} an owner: `{s}`", .{ said.word, o }) else no_copy;
            // A `return` takes the place it hands back with no word.
            const handed = if (given) |g| try c.print("{s} the place itself, which gives it up: `{s} {s}`; or ", .{ said.word, said.word, g[1] }) else "";
            // A literal beside it, as `find(s) ?? ""` has, lies in no parameter.
            var places: usize = 0;
            for (ws) |w| places += @intFromBool(w != .static);
            const fix = if (places == 1 and borrow != null) try viewFirst(c, try c.print("{s}: `{s}`", .{ said.views, try viewHeader(c, sig.*, borrow.?) }), copy, c.isPlain(t)) else try c.print("{s}{s}", .{ handed, copy });
            try c.report(e.start, "view-return", try c.print("`{s}` {s} an owner, and `{s}` is a view of {s}", .{ try c.named(sig), said.gives, x, of }), fix);
        },
        .field => {},
        // Beside a view on the left, `??` gives a view (`defaultView`): here the left is an owner.
        .default => try c.report(e.start, "view-store", try c.print("`{s}` is a view of {s}, and the left side of `??` is an owner, which it moves, so its value is an owner too: a view can't stand in for one", .{ x, of }), if (owner) |o| try c.print("move an owner: `{s}`", .{o}) else no_copy),
        .owner => {
            // An item of an `own []T`, as a loop over it gives: moving one out is deferred.
            const own_items = for (ws) |w| {
                if (w == .place) if (w.place.local) |i| if (c.locals.items[i].own_param) if (c.table.list.sliceItem(c.locals.items[i].type)) |item| break .{ c.locals.items[i].name, item };
            } else null;
            if (own_items) |o| {
                const take = try c.print("move them all into a list, `var ys = List<{s}>.from({s})`, and take one out of that: `ys->pop()` gives the last item", .{ try c.tn(o[1]), o[0] });
                const fix = if (owner) |w| try c.print("move an owner: `{s}`; or {s}", .{ w, take }) else take;
                return c.report(e.start, "view-store", try c.print("`{s}` is a view of {s}, so it can't be moved {s}: moving the items `{s}` takes with `own` out one by one is not built yet", .{ x, of, sink.into, try c.named(c.sig.?) }), fix);
            }
            // An item of a list is taken out of it, as `pop` does, where it has no copy.
            const list = for (ws) |w| {
                if (w == .place) if (w.place.local) |i| if (c.table.list.listOf(c.locals.items[i].type) != null and !c.table.list.isSlice(c.locals.items[i].type)) break w.place.text;
            } else null;
            const fix = if (owner) |o|
                try c.print("{s}move an owner: `{s}`", .{ give, o })
            else if (list) |l|
                try c.print("{s}, so no copy stands in for it: take the item out of `{s}`, as `{s}->pop()` takes the last, and move that", .{ (try c.noCopy(t)).?, l, l })
            else
                no_copy;
            const walk = if (try walkUp(c, e, sink)) |w| try c.print("{s}; or {s}", .{ w, fix }) else fix;
            try c.report(e.start, "view-store", try c.print("`{s}` is a view of {s}, so it can't be moved {s}: only an owner can", .{ x, of, sink.into }), walk);
        },
    }
}

/// What `a`, the left side of `a ?? b`, checked as `o`, lies in where it is a view of
/// something that isn't plain data: the `??` gives a view then, and moves neither side
/// (`defaultView`). `own` before such a view has its error here. Null for any other value,
/// which `??` moves, or copies.
pub fn leftView(c: *Checker, a: *const ast.Expr, o: *const C.Expr) !?[]const Within {
    if (o.type == .err or copiedView(c, o.type.item())) return null;
    const ws = viewIn(c, pastOwn(a), o.type) orelse return null;
    if (ownMark(a)) |g| try c.ownNothing(g, .view);
    return ws;
}

/// Makes `e`, `a ?? b` checked as `made` and coerced to `result` (wrapped where an
/// optional is wanted), `a` a view of `left` (`leftView`), a view of what either side
/// lies in: `b` is a view, a literal or a place, never a new value, which nothing would
/// drop on the path that made it (design/memory.md, Returning a view). The value then
/// goes to `sink` as any view does.
pub fn defaultView(c: *Checker, e: *const ast.Expr, left: []const Within, made: *const C.Expr, result: *C.Expr, sink: ?Sink) !*C.Expr {
    const b = e.kind.binary;
    const alt = made.kind.default.alt;
    const a = c.source(stripParens(pastOwn(b.lhs)));
    const rhs = pastOwn(b.rhs);
    const x = c.source(stripParens(rhs));
    const of = try withinText(c, left);
    if (ownMark(b.rhs)) |g| {
        try c.judge(g);
        try c.reportEdit(g.start, "view-owner", try c.print("`{s}` is a view of {s}, so `??` gives a view, which nothing drops: `own` would give up `{s}` to it", .{ a, of, x }), .{ .start = g.start, .end = g.end, .text = c.source(rhs), .lead = "remove `own`, and the value is a view of both: " });
        return c.err_expr;
    }
    const right = viewIn(c, rhs, alt.type) orelse right: {
        if (literalOfLiterals(c, alt) != null) break :right &[_]Within{.static};
        const ws = try withinOf(c, rhs);
        // A new value, which only the path that made it would drop.
        if (ws.len == 1 and ws[0] == .temp and std.mem.eql(u8, ws[0].temp, x)) {
            const y = try c.freshNamed("fallback");
            // `b` keeps its parentheses beside the `??`: a `??` in it needs them.
            const copy = if (try c.copyOf(a, made.kind.default.optional.type)) |o| try c.print("; or make the value an owner: `{s} ?? {s}`", .{ o, c.source(rhs) }) else "";
            try c.report(rhs.start, "view-owner", try c.print("`{s}` is a view of {s}, so `??` gives a view, and `{s}` is a new value, which nothing would drop", .{ a, of, x }), try c.print("name it first, `let {s} = {s}`, then `{s} ?? {s}`, a view of both{s}", .{ y, try c.letText(stripParens(rhs)), a, y, copy }));
            return c.err_expr;
        }
        break :right ws;
    };
    var ws: std.ArrayList(Within) = .empty;
    for ([_][]const Within{ left, right }) |side| for (side) |w| {
        for (ws.items) |o| {
            if (sameWithin(o, w)) break;
        } else try ws.append(c.arena, w);
    };
    try c.views.within.put(c.arena, stripParens(e), ws.items);
    // Lowering drops a value made where it stands unless it is marked a view here: a
    // `??` checked as an argument or a literal's part never passes through `Checker.expr`.
    // Wrapped where an optional is wanted, the `??` inside is the view too.
    if (c.table.export_facts) {
        var v = result;
        while (true) {
            try @import("facts.zig").note(c, v, e);
            v = if (v.kind == .wrap) v.kind.wrap else break;
        }
    }
    // A `return` of a function that returns a view checks what it lies in (`viewReturn`);
    // a value only read takes nothing.
    if (sink) |s| if (!s.sides and !(s.to == .ret and c.sig.?.view != null)) try c.moveOut(e, result, s);
    return result;
}

/// `rest`, a fix, with `view`, the fix that returns a view, before it, or after it for
/// plain data, whose copy is free.
pub fn viewFirst(c: *Checker, view: ?[]const u8, rest: []const u8, plain: bool) ![]const u8 {
    const v = view orelse return rest;
    if (plain) return c.print("{s}; or {s}", .{ rest, v });
    return c.print("{s}; or {s}", .{ v, rest });
}

/// For a part of local `i`, a parameter, moved into `sink`, the fix that returns a view
/// into it instead, when `sink` is the result of a function that returns an owner:
/// "return a view: `fn first(u: User) String in u`".
pub fn inFix(c: *Checker, i: u32, sink: Sink) !?[]const u8 {
    if (sink.to != .ret) return null;
    const sig = c.sig orelse return null;
    const ret = sig.ret orelse return null;
    if (ret == .err or sig.view != null) return null;
    return try c.print("{s}: `{s}`", .{ iterators.said(c).views, try viewHeader(c, sig.*, c.locals.items[i].name) });
}

/// The header of `sig` with its result marked `in view`, or with no `in`, as a fix
/// writes it: `fn first(…) String in s`. With no `in`, a slice it returns is
/// the list `.clone()` gives, as `List<u8>` for `[]u8`.
fn viewHeader(c: *Checker, sig: Signature, view: ?[]const u8) ![]const u8 {
    const start = try c.table.head(c.arena, sig);
    const params = if (sig.params.len > @intFromBool(sig.on_value)) "…" else "";
    const ret = try c.tn(sig.ret.?);
    if (view) |v| return c.print("{s}({s}) {s} in {s}", .{ start, params, ret, v });
    const owner = if (c.table.list.sliceIn(sig.ret.?)) |of|
        try std.mem.replaceOwned(u8, c.arena, ret, try c.tn(try c.table.list.slice(of)), try c.print("List<{s}>", .{try c.tn(of)}))
    else
        ret;
    return c.print("{s}({s}) {s}", .{ start, params, owner });
}

/// The expression in `e` whose text is `t`, a slice of the source, as a `Within.temp`
/// holds it; null for none.
fn exprOfText(c: *Checker, e: *const ast.Expr, t: []const u8) ?*const ast.Expr {
    const base = @intFromPtr(c.src.text.ptr);
    const at = @intFromPtr(t.ptr);
    if (at < base or at + t.len > base + c.src.text.len) return null;
    var find: FindSpan = .{ .start = @intCast(at - base), .end = @intCast(at - base + t.len) };
    find.expr(e);
    return find.found;
}

const FindSpan = struct {
    start: u32,
    end: u32,
    found: ?*const ast.Expr = null,

    pub fn expr(f: *FindSpan, x: *const ast.Expr) void {
        if (f.found != null or x.start > f.start or x.end < f.end) return;
        if (x.start == f.start and x.end == f.end) {
            f.found = x;
            return;
        }
        x.children(f);
    }
};

/// Keep a literal's diagnostic subject on one short line, without cutting an item in half.
fn arraySubject(c: *Checker, e: *const ast.Expr) ![]const u8 {
    const text = c.source(e);
    if (text.len <= 40 and std.mem.indexOfScalar(u8, text, '\n') == null) return text;
    var preview: std.ArrayList(u8) = .empty;
    try preview.append(c.arena, '[');
    for (e.kind.array_lit) |item| {
        const written = c.source(item);
        if (preview.items.len + written.len + ", …]".len > 40 or std.mem.indexOfScalar(u8, written, '\n') != null) break;
        try preview.print(c.arena, "{s}, ", .{written});
    }
    try preview.appendSlice(c.arena, "…]");
    return preview.items;
}

/// Makes local `i` a view of `ws`, the value `e`, checked as `v`: bound by its `let`, or
/// `assigned` to it, a `let` declared without a value. A view of a value that nothing
/// names would outlive it, and so would one assigned to a `let` declared outside the
/// block that declares its owner.
pub fn bindView(c: *Checker, i: u32, e: *const ast.Expr, v: *const C.Expr, ws: []const Within, assigned: bool) !void {
    const l = c.locals.items[i];
    const x = c.source(stripParens(e));
    for (ws) |w| switch (w) {
        .temp => |t| {
            // A whole list or array that nothing names, borrowed as a slice: the `let`
            // holds the value itself.
            if (std.mem.eql(u8, t, x)) {
                const inner = stripParens(e);
                const subject = if (inner.kind == .array_lit) try arraySubject(c, inner) else x;
                const message = if (inner.kind == .array_lit)
                    try c.print("`{s}` is borrowed as a slice, but the array is dropped at the end of this statement, so `{s}` can't hold a view of it", .{ subject, l.name })
                else
                    try c.print("`{s}` is a value that nothing names, borrowed as a slice, which is dropped at the end of this statement, so `{s}` can't hold a view of it", .{ subject, l.name });
                if (!assigned and inner.kind == .array_lit) if (l.bound) |b| if (b.decl.type_name) |tn_| {
                    if (std.mem.startsWith(u8, tn_.text, "[]") and std.mem.startsWith(u8, c.src.text[tn_.start..], "[]")) {
                        try c.reportEdit(e.start, "view-temp", message, .{
                            .start = tn_.start,
                            .end = b.decl.type_end,
                            .text = try c.print("[_]{s}", .{c.src.text[tn_.start + 2 .. b.decl.type_end]}),
                            .note = try c.print(" for `{s}`, so `{s}` holds the array itself", .{ tn_.text, l.name }),
                        });
                        return;
                    }
                };
                if (inner.kind == .array_lit and !std.mem.eql(u8, subject, c.source(inner))) {
                    const fix = if (assigned)
                        try c.print("to keep an owned value in `{s}`, declare it as a list and convert the array with the list's `.from` constructor", .{l.name})
                    else
                        try c.print("bind the array first in a separate `let` with an inferred-length array type (`[_]` followed by the item type), then use that name as the initializer for `{s}`", .{l.name});
                    return c.report(e.start, "view-temp", message, fix);
                }
                // Assigned to a `let` declared without a value, it is held by declaring
                // that `let` of a list, as other fixes do, so that a list and an array
                // assigned on two paths both fit.
                const borrowed = if (v.kind == .wrap) v.kind.wrap else v;
                const whole: ?Type = switch (borrowed.kind) {
                    .as_slice, .array_slice => |o| o.type,
                    else => null,
                };
                const held = if (!assigned or whole == null)
                    null
                else if (c.table.list.arrayOf(whole.?)) |a|
                    try ownerDecl(c, l, try c.print("{s} = List<{s}>.from({s})", .{ l.name, try c.tn(a.item), x }))
                else
                    try ownerDecl(c, l, try c.print("{s} = {s}", .{ l.name, try c.letText(stripParens(e)) }));
                const fix = held orelse
                    try c.print("hold the value itself, without the type: `let {s} = {s}`", .{ l.name, try c.letText(stripParens(e)) });
                try c.report(e.start, "view-temp", message, fix);
                return;
            }
            const y = try c.freshName();
            // The value named in a block inside the one that declares the `let` would
            // not outlive it either.
            const named = if (exprOfText(c, e, t)) |root| try c.letText(root) else t;
            const name_first = if (assigned and c.block_start > l.block_start) "" else try c.print("name the value first, as in `let {s} = {s}`, and take the view of `{s}`; or ", .{ y, named, y });
            if (c.flow.sim_root.contains(stripParens(e))) {
                const fix = if (assigned and c.block_start > l.block_start)
                    try c.print("bind the world beside `{s}`'s declaration and take its view there", .{l.name})
                else
                    try c.print("name the world first, `let {s} = {s}`, then bind the view: `let {s}: std::Io = {s}.io()`", .{ y, named, l.name, y });
                try c.report(e.start, "view-temp", try c.print("`{s}` borrows the unnamed world `{s}`, which is dropped at the end of this statement", .{ x, t }), fix);
                return;
            }
            // The list `.clone()` of a slice gives can't be held as the slice's type.
            const clone = (try c.copyOf(x, try c.table.list.slice(c.table.list.sliceItem(v.type) orelse .u8))) orelse x;
            const owner = if (assigned)
                try ownerDecl(c, l, try c.print("{s} = {s}", .{ l.name, clone }))
            else if (c.table.list.sliceIn(l.type) != null)
                try c.print("make an owner: `let {s} = {s}`", .{ l.name, clone })
            else
                null;
            try c.report(e.start, "view-temp", try c.print("`{s}` is a view of `{s}`, a value that nothing names, which is dropped at the end of this statement, so `{s}` can't hold it", .{ x, t, l.name }), try c.print("{s}{s}", .{ name_first, owner orelse try c.print("make an owner: `{s}`", .{clone}) }));
            return;
        },
        .copy => |t| {
            const y = try c.freshNamed(lastName(t));
            const where = if (assigned and c.block_start > l.block_start) try c.print(" beside `{s}`'s declaration", .{l.name}) else "";
            try c.report(e.start, "view-temp", try c.print("`{s}` is a view of a copy of `{s}`, which C put off its alignment, and the copy is dropped at the end of this statement, so `{s}` can't hold it", .{ x, t, l.name }), try c.print("copy it into a `let` of its own{s}, `let {s} = {s}`, and take the view of `{s}`", .{ where, y, t, y }));
            return;
        },
        .place => |q| if (assigned and c.locals.items[q.local.?].block_start > l.block_start) {
            const owner = c.locals.items[q.local.?];
            const assign = try c.copyInto(try c.print("{s} = ", .{l.name}), e, l.type);
            const copy = if (assign) |a| (try ownerDecl(c, l, a)) orelse try c.print("assign an owner: `{s}`", .{a}) else try c.print("{s}: declare `{s}` in the block of `{s}`", .{ (try c.noCopy(l.type)).?, l.name, owner.name });
            // The local named whole, which the function owns and the `let` can hold as it
            // is: `s = o` names it, and `s = own o` takes it, which outlives its block.
            // Not the data a `lock` keeps, nor a list given where a slice is.
            const whole = stripParens(e).kind == .name and c.findLocal(stripParens(e).kind.name) == q.local.? and takeable(owner) and owner.type == l.type;
            const fix = if (whole) try c.print("move it in: `{s} = own {s}`; or {s}", .{ l.name, x, copy }) else copy;
            // A place named, as `s = o` or `s = m[0]`, is what the view lies in.
            const message = if (std.mem.eql(u8, x, owner.name))
                try c.print("`{s}`, declared on line {d}, would be a view of `{s}` and outlive it: `{s}` is declared on line {d}, in a block inside it", .{ l.name, l.line, x, x, owner.line })
            else if (std.mem.eql(u8, x, q.text))
                try c.print("`{s}`, declared on line {d}, would be a view of `{s}` and outlive `{s}`, declared on line {d} in a block inside it", .{ l.name, l.line, x, owner.name, owner.line })
            else
                try c.print("`{s}` is a view of `{s}`, and `{s}`, declared on line {d}, would outlive `{s}`, declared on line {d} in a block inside it", .{ x, q.text, l.name, l.line, owner.name, owner.line });
            // Declaring the `let` in the owner's block fits only if every use of it is in
            // that block: none so far, and none after the block, known at the end of the
            // body (`outlivesFixes`).
            if (l.uses() > 0) return c.report(e.start, "view-outlives", message, fix);
            // Assigned in the owner's block itself, the `let` is bound where it is assigned.
            const inside = if (c.block_start == owner.block_start)
                try c.print("bind it here, `let {s}: {s} = {s}`, and remove its declaration on line {d}", .{ l.name, try c.tn(l.type), x, l.line })
            else
                try c.print("declare `{s}` inside the block that declares `{s}`", .{ l.name, owner.name });
            c.locals.items[i].views.outlives = .{ .diag = c.diags.items.items.len, .fix = fix, .owner = q.local.? };
            try c.report(e.start, "view-outlives", message, try c.print("{s}; or, as `{s}` is used only in that block, {s}", .{ fix, l.name, inside }));
            return;
        },
        .static => {},
    };
    // Such a `let` that may also be assigned an owner would need to know, when it is
    // dropped, which it holds, and a `T!E` view owns its error.
    if (assigned and l.type.isUnion()) {
        // A result the function owns, named whole (`s = r`), is taken instead.
        const inner = stripParens(e);
        const owner = if (inner.kind == .name and c.views.named.contains(inner)) c.findLocal(inner.kind.name) else null;
        const owned = if (owner) |k| takeable(c.locals.items[k]) else false;
        const take = if (owned) try c.print("move it in: `{s} = own {s}`; or ", .{ l.name, x }) else "";
        try c.report(e.start, "not-built", try c.print("`{s}` is declared without a value, and a view that may hold an error, `{s}`, can't be assigned to one yet", .{ l.name, x }), try c.print("{s}bind it where it is declared, as in `let {s} = {s}`, or pass the error up with `try`", .{ take, l.name, x }));
        return;
    }
    const local = &c.locals.items[i];
    local.views.within = try std.mem.concat(c.arena, Within, &.{ local.views.within, ws });
    local.views.holds = local.views.within;
    // The value of a `try` is copied on a line of its own: `.clone()` after the call
    // would be the copy of a `T!E`. So is a `T!E` bound with no `try`, which has a
    // value to copy once its error is tested.
    const tried = !assigned and (stripParens(e).kind == .@"try" or l.type.isUnion());
    if (tried) local.views.tried = true;
    // Empty for a value with no copy.
    const owner_fix = if (tried)
        if (try c.copyOf(l.name, l.type)) |copy| try c.print("let {s}_owned = {s}", .{ l.name, copy }) else ""
    else if (try litOwner(c, e, v)) |o|
        try c.print("{s}{s} = {s}", .{ if (assigned) "" else "let ", l.name, o })
    else
        try c.copyInto(try c.print("{s}{s} = ", .{ if (assigned) "" else "let ", l.name }), e, l.type) orelse "";
    if (assigned) local.flow.bound = try std.mem.concat(c.arena, Bound, &.{ local.flow.bound, &.{.{ .at = e.start, .views = ws, .owner_fix = owner_fix }} });
    try viewsOwnedToo(c, i);
    if (local.views.owner_fix.len == 0) local.views.owner_fix = owner_fix;
}

/// For `e`, a struct literal of type `ty` whose fields were checked to `values`, records
/// what it lies in when a field is given a view: it is then a view of each value its views
/// lie in, and owns nothing (design/memory.md, Returning a view). Nothing drops it, so a field given an owner beside a view is an error; and
/// its type is one a copy views as well (see `viewCopiesIn`), as nothing holds it where
/// an address would point. `erred` is set when its fields had an error: no other is
/// added. Returns whether it is a view.
pub fn literalView(c: *Checker, e: *const ast.Expr, ty: Type, values: []const *C.Expr, erred: bool) !bool {
    const lit = e.kind.struct_lit;
    var ws: std.ArrayList(Within) = .empty;
    const r = c.table.typeAt(ty.namedIndex().?).record();
    var first: ?ast.FieldInit = null;
    for (lit.fields, 0..) |f, k| {
        const v = if (lit.rest == null) values[k] else values[r.field(f.name.text).?];
        if (v.type == .err or copiedView(c, v.type)) continue;
        const fw = viewIn(c, f.value, v.type) orelse continue;
        if (first == null) first = f;
        for (fw) |w| {
            for (ws.items) |o| {
                if (sameWithin(o, w)) break;
            } else try ws.append(c.arena, w);
        }
    }
    const view = first orelse return false;
    try c.views.within.put(c.arena, e, ws.items);
    if (erred) return true;
    const view_type = r.fields[r.field(view.name.text).?].type;
    // A view of a struct that holds something in place is its address in C, and a new
    // value has none that outlives it.
    if (!viewCopiesIn(c.table.types(), ty)) {
        const why = try notCopied(c, ty);
        const fix = if (try c.withCopy(view.value.start, view.value.end, .{ view.name.start, view.value.end }, view_type)) |o| try c.print("give it an owner: `{s}`", .{o}) else (try c.noCopy(view_type)).?;
        try c.report(view.value.start, "view-store", try c.print("`{s}` is a view of {s}, so it can't be moved into `{s}.{s}`: a struct literal holds a view only where its type's fields are numbers, `bool`s, `String`s, optionals of them, or such structs or enums, and {s}", .{ c.source(view.value), try withinText(c, ws.items), try c.named(r), view.name.text, why }), fix);
        return true;
    }
    // An owner beside a view would never be dropped.
    for (lit.fields, 0..) |f, k| {
        const v = if (lit.rest == null) values[k] else values[r.field(f.name.text).?];
        if (v.type == .err or !c.moves(v.type) or ownsNothing(v) or (!copiedView(c, v.type) and viewIn(c, f.value, v.type) != null)) continue;
        const message = try c.print("`{s}` is given a view, `{s}`, so the literal is a view of {s}, which is never dropped, and `{s}` is given an owner, `{s}`, which nothing would drop", .{ view.name.text, c.source(view.value), try withinText(c, ws.items), f.name.text, c.source(f.value) });
        if (try ownedLiteral(c, e, ty, values)) |o|
            try c.reportEdit(f.value.start, "view-owner", message, .{ .start = e.start, .end = e.end, .text = o, .lead = "make the literal an owner: " })
        else
            try c.report(f.value.start, "view-owner", message, try c.print("give `{s}` a view or a literal, or give each field an owner", .{f.name.text}));
        return true;
    }
    return true;
}

/// Why `ty`, a struct, isn't `viewCopiesIn`, for a message: "`T.f` is a `[4]u8`".
fn notCopied(c: *Checker, ty: Type) ![]const u8 {
    const r = c.table.typeAt(ty.namedIndex().?).record();
    return for (r.fields) |f| {
        if (!fieldCopies(c.table.types(), f)) break try c.print("`{s}.{s}` is {f}", .{ try c.named(r), f.name, diag.an(try c.tn(f.type)) });
    } else if (c.table.typeAt(ty.namedIndex().?).drops)
        try c.print("`{s}` has a `cleanup`", .{try c.named(r)})
    else
        try c.print("`{s}` is not one", .{try c.named(r)});
}

/// `v` unwrapped where it is a struct's literal whose every field is plain data, copied,
/// owns nothing (see `ownsNothing`) or is such a literal itself: it holds nothing a drop
/// would free, so it is a literal, as `""` is. Null for any other value.
fn literalOfLiterals(c: *Checker, v: *const C.Expr) ?*const C.Expr {
    var lit = v;
    while (lit.kind == .wrap) lit = lit.kind.wrap;
    if (lit.kind != .struct_lit) return null;
    for (lit.kind.struct_lit.fields) |f| if (f.type == .err or (c.moves(f.type) and !ownsNothing(f) and literalOfLiterals(c, f) == null)) return null;
    return lit;
}

/// Whether `v` is made of literals alone, which own nothing a drop would free: a string
/// literal, `null`, a variant or a struct's literal of those.
fn ownsNothing(v: *const C.Expr) bool {
    return switch (v.kind) {
        .string, .null, .int, .float, .bool => true,
        .wrap => |inner| ownsNothing(inner),
        .variant => |x| for (x.fields) |f| {
            if (!ownsNothing(f)) break false;
        } else true,
        .struct_lit => |x| for (x.fields) |f| {
            if (!ownsNothing(f)) break false;
        } else true,
        else => false,
    };
}

/// `e`, checked as `v`, as an owner where it is a struct literal that holds a view (see
/// `ownedLiteral`); null for any other value.
fn litOwner(c: *Checker, e: *const ast.Expr, v: *const C.Expr) !?[]const u8 {
    var lit = v;
    while (lit.kind == .wrap) lit = lit.kind.wrap;
    if (stripParens(e).kind != .struct_lit or lit.kind != .struct_lit or !lit.kind.struct_lit.view) return null;
    return ownedLiteral(c, stripParens(e), lit.type, lit.kind.struct_lit.fields);
}

/// `e`, a struct literal that holds a view, whose fields were checked to `values`, as an
/// owner: each view in it copied, as `Pair{ a: s.trim().clone(), b: 1 }`. Null where one
/// has no copy, or the literal spans lines.
fn ownedLiteral(c: *Checker, e: *const ast.Expr, ty: Type, values: []const *C.Expr) !?[]const u8 {
    const lit = stripParens(e).kind.struct_lit;
    var out: std.ArrayList(u8) = .empty;
    var at = e.start;
    const r = c.table.typeAt(ty.namedIndex().?).record();
    for (lit.fields, 0..) |f, k| {
        const v = if (lit.rest == null) values[k] else values[r.field(f.name.text).?];
        if (v.type == .err or copiedView(c, v.type) or viewIn(c, f.value, v.type) == null) continue;
        const inner = stripParens(f.value);
        // A literal of views inside it is made an owner the same way.
        const copy = if (inner.kind == .struct_lit and v.kind == .struct_lit)
            try ownedLiteral(c, inner, v.type, v.kind.struct_lit.fields) orelse return null
        else
            try c.copyOf(c.source(f.value), v.type) orelse return null;
        try out.appendSlice(c.arena, c.src.text[at..f.value.start]);
        try out.appendSlice(c.arena, copy);
        at = f.value.end;
    }
    try out.appendSlice(c.arena, c.src.text[at..e.end]);
    if (std.mem.indexOfScalar(u8, out.items, '\n') != null) return null;
    return out.items;
}

/// For local `i`, a `let` declared without a value that is assigned a view on one path
/// and an owner on another: it lies in itself too, which holds the owner.
pub fn viewsOwnedToo(c: *Checker, i: u32) !void {
    const local = &c.locals.items[i];
    if (local.views.owned_at == null or local.views.within.len == 0) return;
    for (local.views.within) |w| if (w == .place and w.place.local == i) return;
    local.views.within = try std.mem.concat(c.arena, Within, &.{ local.views.within, &.{.{ .place = .{ .local = i, .text = local.name } }} });
    local.views.holds = local.views.within;
}

/// A writable name would keep a place in the copy after the copy is gone.
pub fn offAlignmentBinding(c: *Checker, e: *const ast.Expr, binding: []const u8, field: []const u8) !void {
    const name = try c.freshNamed(lastName(field));
    try c.report(e.start, "off-alignment", try c.print("`{s}` names a place in a temporary copy of `{s}`, which C put off its alignment; `{s}` cannot hold that place past this statement", .{ c.source(e), field, binding }), try c.print("copy the field into a `var`, `var {s} = {s}`, and borrow that instead; after the last change, assign it back: `{s} = {s}`", .{ name, field, field, name }));
}

/// A call at `e` handing out a place in such a copy, which is written back as the call
/// returns: no use of the place would reach the field.
pub fn offAlignmentCall(c: *Checker, e: *const ast.Expr, callee: []const u8, field: []const u8) !void {
    const name = try c.freshNamed(lastName(field));
    try c.report(e.start, "off-alignment", try c.print("`{s}` hands out a place in a temporary copy of `{s}`, which C put off its alignment: the copy is written back as the call returns, so the place it hands out can't be used", .{ callee, field }), try c.print("copy the field into a `var`, `var {s} = {s}`, call `{s}` with `mut {s}`, and after the last change assign it back: `{s} = {s}`", .{ name, field, callee, name, field, name }));
}

/// A view backed by an off-alignment copy cannot cross the function boundary.
pub fn offAlignmentReturn(c: *Checker, e: *const ast.Expr, field: []const u8) !*C.Expr {
    const sig = c.sig.?;
    const said = iterators.said(c);
    const fix = if (sig.iterator and sig.place != .none)
        try c.print("yield an aligned field or item of `{s}`, or use a read-only iterator that yields copies", .{c.locals.items[sig.view.?].name})
    else
        try c.print("{s} the value by copy instead of giving out a view: use `{s}`", .{ said.word, try viewHeader(c, sig.*, null) });
    try c.report(e.start, "off-alignment", try c.print("this {s}s a view of a temporary copy of `{s}`, which C put off its alignment; the copy cannot outlive this statement", .{ said.word, field }), fix);
    return c.err_expr;
}

/// Checks `e`, the value of the `return` `r`, in a function whose result is a view
/// into the parameter `k`, as `in` names it: it lies in that parameter, or is a
/// literal or `null`. An error of a `T!E` is an owner, and so is moved as any value
/// returned is; and a primitive is copied by the caller, so it may come from anywhere,
/// an off-alignment C field included.
pub fn viewReturn(c: *Checker, r: ast.Return, e: *const ast.Expr, ret: Type, k: u32) !*C.Expr {
    const said = iterators.said(c);
    const sink: Sink = .{ .into = said.into, .span = .{ r.start, e.end }, .to = .ret };
    const inner = stripParens(e);
    const default = inner.kind == .binary and inner.kind.binary.op == .default;
    if (ast.Choice.of(inner) != null) return c.moveResult(e, ret, sink);
    const errors = c.diags.items.items.len;
    const v = if (default) try c.moveResult(e, ret, sink) else try c.wholeSlice(e, try c.exprAny(pastOwn(e), ret), ret);
    // Whether the value may be returned depends on the result type, so one that had an
    // error has no other.
    if (v.type == .err or ret == .err) return v;
    // The conversion picks the arm: a narrowed `?E` given for `?E!E` is a view returned
    // as the value, not an error.
    const coerced = try c.coerce(v, ret);
    if ((coerced != v and coerced.kind == .fail) or !c.viewType(v.type)) {
        if (!default) try c.moveOut(e, v, sink);
        return coerced;
    }
    const ws = try withinOfValue(c, e, v);
    const copy_origin = copyOrigin(ws);
    // A value of another type, as a `?T` where a `T` is given, has that error, from the
    // caller: the type is the mistake, and the value that fixes it may lie elsewhere.
    if (coerced.type != ret) return if (default) v else coerced;
    // Array and slice returns go through the view-origin check below.
    const result = if (ret.isUnion()) ret.unionValue() else ret;
    if (copy_origin) |field| if (c.table.list.sliceIn(result) == null and c.table.list.arrayOf(result.base()) == null)
        return offAlignmentReturn(c, e, field);
    const sig = c.sig.?;
    const p = c.locals.items[k].name;
    const x = c.source(inner);
    // A whole list or array borrowed as the slice returned, or a string as its bytes: an
    // owner of its own type. `s.bytes()` written is a view, whose copy is a list.
    const whole: ?Type = switch (v.kind) {
        .as_slice, .array_slice => |o| o.type,
        .str_bytes => |o| if (inner.kind == .method_call and std.mem.eql(u8, inner.kind.method_call.name.text, "bytes")) null else o.type,
        else => null,
    };
    const owner = if (whole) |t|
        try std.mem.replaceOwned(u8, c.arena, try viewHeader(c, sig.*, null), try c.print("List<{s}>", .{try c.tn(c.table.list.itemsOf(t) orelse .u8)}), try c.tn(t))
    else
        try viewHeader(c, sig.*, null);
    for (ws) |w| switch (w) {
        .static => {},
        .place => |q| if (q.local.? != k) {
            const l = c.locals.items[q.local.?];
            const is_view = viewOf(c, e) != null and !(whole != null and std.mem.eql(u8, x, q.text));
            const ct = whole orelse v.type;
            const copy = try c.print("`{s}`", .{if (try litOwner(c, e, v)) |o| o else if (is_view or l.param) try c.copyOf(x, ct) orelse x else x});
            if (q.local.? < sig.params.len and l.param) {
                const message = if (std.mem.eql(u8, x, q.text))
                    try c.print("`{s}` {s} a view into `{s}`, and `{s}` is the parameter `{s}`", .{ try c.named(sig), said.gives, p, x, l.name })
                else
                    try c.print("`{s}` {s} a view into `{s}`, and `{s}` lies in the parameter `{s}`", .{ try c.named(sig), said.gives, p, x, l.name });
                // A view that lies in `p` and this parameter too, as `a ?? b` or a literal of
                // both parameters' views gives: `in` names one, so no `in` fits it.
                const both = for (ws) |o| {
                    if (o == .place and o.place.local.? == k) break true;
                } else false;
                if (both and default)
                    try c.report(e.start, "view-lies", try c.print("`{s}` {s} a view into `{s}`, and `{s}` may lie in the parameter `{s}` instead: a view {s}ed lies in one parameter", .{ try c.named(sig), said.gives, p, x, l.name, said.word }), try c.print("{s} an owner, {s}, from `{s}`; or give a default that lies in `{s}`, or a literal", .{ said.word, copy, owner, p }))
                else if (both)
                    try c.report(e.start, "view-lies", try c.print("`{s}` {s} a view into `{s}`, and `{s}` lies in the parameter `{s}` too: a view {s}ed lies in one parameter", .{ try c.named(sig), said.gives, p, x, l.name, said.word }), try c.print("{s} an owner, {s}, from `{s}`", .{ said.word, copy, owner }))
                else
                    try c.report(e.start, "view-lies", message, try c.print("name the parameter it lies in: `{s}`; or {s} an owner, {s}, from `{s}`", .{ try viewHeader(c, sig.*, l.name), said.word, copy, owner }));
            } else {
                // A `let` given a view on one path and an owner on another owns it on
                // that path only.
                const owns = if (l.views.owned_at) |n|
                    try c.print("which is given an owner on line {d}: on that path {s} drops it as it {s}", .{ n, said.body, said.ends })
                else if (l.tasks.locked != null)
                    "which is the data the mutex keeps, borrowed by this `lock`'s block alone"
                else
                    try c.print("which {s} owns and drops as it {s}", .{ said.body, said.ends });
                // A copy of a view of plain data: the view, read where it lies, would do.
                if (l.views.copied) |cv| if (std.mem.startsWith(u8, x, l.name) and (x.len == l.name.len or x[l.name.len] == '.' or x[l.name.len] == '[')) {
                    const own_fix = try c.print("{s} an owner, {s}, from `{s}`, without `in {s}`", .{ said.word, copy, owner, p });
                    const fix = if (cv.place) |place| fix: {
                        const read = try c.print("{s}{s}", .{ place, x[l.name.len..] });
                        const test_first = if (std.mem.endsWith(u8, place, "]")) try c.print(", once a test shows `{s}` is there", .{place}) else "";
                        break :fix try c.print("read it where it lies, in place of `{s}`: `{s} {s}`{s}; or {s}", .{ l.name, said.word, read, test_first, own_fix });
                    } else own_fix;
                    const lies = if (x.len == l.name.len) try c.print("`{s}` holds a copy", .{x}) else try c.print("`{s}` lies in `{s}`, which holds a copy", .{ x, l.name });
                    try c.report(e.start, "view-lies", try c.print("`{s}` {s} a view into `{s}`, and {s}: a `let` given a view of plain data copies it, and {s} drops the copy as it {s}", .{ try c.named(sig), said.gives, p, lies, said.body, said.ends }), fix);
                    return c.err_expr;
                };
                const message = if (std.mem.eql(u8, x, q.text) and (l.views.owned_at != null or l.tasks.locked != null))
                    try c.print("`{s}` {s} a view into `{s}`, and `{s}` {s}", .{ try c.named(sig), said.gives, p, x, owns["which ".len..] })
                else if (std.mem.eql(u8, x, q.text))
                    try c.print("`{s}` {s} a view into `{s}`, and `{s}` is a value {s} owns, which it drops as it {s}", .{ try c.named(sig), said.gives, p, x, said.body, said.ends })
                else
                    try c.print("`{s}` {s} a view into `{s}`, and `{s}` lies in `{s}`, {s}", .{ try c.named(sig), said.gives, p, x, q.text, owns });
                try c.report(e.start, "view-lies", message, try c.print("{s} an owner, {s}, from `{s}`, without `in {s}`", .{ said.word, copy, owner, p }));
            }
            return c.err_expr;
        },
        .temp => |t| {
            // A new value with an error inside, as a struct literal whose view had its
            // error, has that one.
            if (std.mem.eql(u8, t, x) and c.erredSince(errors)) return c.err_expr;
            // A struct literal of plain data and literals is a literal, where its type
            // is one a copy views (see `viewCopiesIn`): a view of any other is its
            // address in C, and a new value has none that outlives the call.
            if (std.mem.eql(u8, t, x)) if (literalOfLiterals(c, v)) |lit| {
                if (viewCopiesIn(c.table.types(), lit.type)) continue;
                try c.report(e.start, "view-lies", try c.print("`{s}` {s} a view into `{s}`, and `{s}` is a new value: a struct literal that owns nothing is returned as a view only where its type's fields are numbers, `bool`s, `String`s, optionals of them, or such structs or enums, and {s}", .{ try c.named(sig), said.gives, p, x, try notCopied(c, lit.type) }), try c.print("{s} from `{s}`, without `in {s}`", .{ said.owners, owner, p }));
                return c.err_expr;
            };
            const message = if (std.mem.eql(u8, t, x))
                try c.print("`{s}` {s} a view into `{s}`, and `{s}` is a new value, which {s} would never drop", .{ try c.named(sig), said.gives, p, x, said.dropper })
            else
                try c.print("`{s}` {s} a view into `{s}`, and `{s}` lies in `{s}`, a value that nothing names, which is dropped as this line ends", .{ try c.named(sig), said.gives, p, x, t });
            try c.report(e.start, "view-lies", message, try c.print("{s} from `{s}`, without `in {s}`", .{ said.owners, owner, p }));
            return c.err_expr;
        },
        .copy => |t| {
            const copy = if (whole == null) try c.copyOf(x, v.type) else null;
            try c.report(e.start, "view-lies", try c.print("`{s}` {s} a view into `{s}`, and `{s}` lies in a copy of `{s}`, which C put off its alignment, and the copy is dropped as this line ends", .{ try c.named(sig), said.gives, p, x, t }), if (copy) |text_| try c.print("use `{s}` without `in {s}` and {s} a copy: `{s} {s}`", .{ owner, p, said.word, said.word, text_ }) else try c.print("{s} from `{s}`, without `in {s}`", .{ said.owners, owner, p }));
            return c.err_expr;
        },
    };
    return if (default) v else coerced;
}

/// Reports the call `e` of `sig`, with the arguments `given`, if it passes one value
/// twice where that can't work. A value given away with `own` and passed again would be
/// read or changed after the callee may have dropped it. A place borrowed with `mut` or `->`
/// and passed again would be read while the call changes it, or changed through two
/// names. Two places overlap when one holds the other, as `a` and `a.x`, and two
/// fields of one value don't. A primitive that is only read is copied before the
/// call, and meets nothing, unless `in` names its parameter; so is plain data given
/// with `own`, a parameter `in` can't name. Returns whether it reported one.
pub fn givenTwice(c: *Checker, e: *const ast.Expr, sig: Signature, given: []Given) !bool {
    for ([_]Hold{ .own, .write }) |first| for (given, 0..) |a, ka| {
        if (a.hold != first) continue;
        const paths_a = try heldPaths(c, a);
        for (paths_a) |path_a| if (path_a.local != null) for (given, 0..) |b, kb| {
            if (kb == ka or b.hold == .none or (first == .write and b.hold == .own)) continue;
            const paths_b = try heldPaths(c, b);
            const path_b = for (paths_b) |p| {
                if (placesMeet(c, path_a, p)) break p;
            } else {
                // A primitive a call hands out in a place, as `at(mut xs)`, is read
                // there at its turn, and copied.
                if (b.hold == .read and !b.view) if (b.type) |t| if (c.primitive(t) and turnWithin(c, b.expr) != null) {
                    for (try turnPaths(c, b)) |p| if (placesMeet(c, path_a, p)) {
                        given[kb].copied_at_turn = true;
                    };
                };
                continue;
            };
            if (b.hold == .read and !b.view) if (pathType(c, path_b)) |t| if (c.primitive(t)) {
                given[kb].copied_at_turn = true;
                continue;
            };
            // A raw pointer `ptr::call` gives C where it lies is copied at its turn, as C
            // receives it: `ptr::call(r.on_full, mut r, r.ctx)` (design/c-abi.md, Calling C).
            if (b.hold == .read and !b.view and std.mem.indexOfScalar(*const ast.Expr, c.pointers.in_place.items, stripParens(b.expr)) != null) continue;
            // Plain data given with `own`, as an item of a `List<Point>` is to
            // `push`, is copied at its turn, and holds nothing.
            if (a.hold == .own) if (pathType(c, path_a)) |t| if (!c.moves(t)) continue;
            try reportTwice(c, e, sig, a, path_a, b, path_b, kb < ka);
            return true;
        };
    };
    return false;
}

/// Whether the places `a` and `b` overlap: one holds the other, or one is a writable
/// `let` or the item of a `for x in mut xs`, or a part of one, and the other overlaps
/// the place it lies in (see `placeIn`).
fn placesMeet(c: *Checker, a: Path, b: Path) bool {
    if (a.holds(b) or b.holds(a)) return true;
    for ([_][2]Path{ .{ a, b }, .{ b, a } }) |pair| {
        const i = pair[0].local orelse continue;
        const l = c.locals.items[i];
        if (!placeIn(l)) continue;
        for (l.views.holds) |w| if (w == .place and (w.place.holds(pair[1]) or pair[1].holds(w.place))) return true;
    }
    return false;
}

/// Unlike an ordinary call, a direct append excludes even reads that finish before
/// the write, such as `out.len()`. A view can read the destination without naming it.
fn appendOverlap(c: *Checker, p: Path, at: u32) !bool {
    var use = c.views.append_use;
    while (use) |a| : (use = a.outer) {
        if (at < a.argument.start or at >= a.argument.end) continue;
        if (try separateFields(c, a.out, p)) continue;
        const root = p.local.?;
        const l = c.locals.items[root];
        const via = if (placeIn(l)) l.views.holds else viewsHere(c, root);
        const named = placesMeet(c, a.out, p);
        const overlap = named or for (via) |w| {
            if (w == .place and placesMeet(c, a.out, w.place) and !try separateFields(c, a.out, w.place)) break true;
        } else false;
        if (!overlap) continue;
        const what = if (named) try c.print("`{s}`", .{p.text}) else try c.print("`{s}`, a view of `{s}`", .{ p.text, a.out.text });
        try c.report(at, "same-value", try c.print("`append` writes straight into `{s}`, so its interpolation can't read or borrow {s}", .{ a.out.text, what }), "compute the `${…}` value in a `let` before `append`, then interpolate that local; if it's a view of the destination, make an owned copy first");
        return true;
    }
    return false;
}

/// Whether `a` and `b` meet only as two fields of one C union, neither holding the other
/// by name.
fn unionMeet(a: Path, b: Path) bool {
    const n = @min(a.fields.len, b.fields.len);
    for (a.fields[0..n], b.fields[0..n]) |x, y| if (!std.mem.eql(u8, x, y)) return true;
    return false;
}

/// Reports one value passed twice to the call `e` of `sig`: `a`, given away with
/// `own` or borrowed, which names `path_a`, and `b`, which names `path_b`, and comes
/// first when `b_first` is set (see `givenTwice`).
fn reportTwice(c: *Checker, e: *const ast.Expr, sig: Signature, a: Given, path_a: Path, b: Given, path_b: Path, b_first: bool) !void {
    const at = @max(a.at, b.at);
    // A writable `let` and the value it lies in: read before the name,
    // the value has its `borrowed` error as an argument (see `heldRead`), which says why.
    // The list of a `for x in mut xs` may be read in the loop, so its item's gets this error.
    const a_in = c.placeHeld(path_a, path_b);
    const b_in = c.placeHeld(path_b, path_a);
    if (b_first and b.hold == .read and a_in != null and writable(c.locals.items[path_a.local.?])) return;
    const for_a = try a.forText(c);
    const for_b = try b.forText(c);
    // The copy goes where the value is only read, or to the later of two `own`s; a
    // place borrowed with `mut` or `->` stays, and the value given away is copied instead.
    const copied, const copied_path = if (b.hold == .write or (b.hold == .own and b_first)) .{ a, path_a } else .{ b, path_b };
    // Of a literal whose parts the call borrows, the fix copies the part that lies in the place.
    const borrowed_part = try borrowedPart(c, copied.expr, copied_path);
    // A view is copied as what it is, not as the place it lies in.
    const copied_type = if (borrowed_part) |l| l.type else if (copied_path.via != null) copied.type else pathType(c, copied_path);
    const operand = if (borrowed_part) |l| l.expr else parenAround(e, copied.expr);
    // The call with a copy in place of the value, null where it has none.
    const fixed = if (try c.copyOf(c.source(if (borrowed_part) |l| l.expr else copied.expr), copied_type)) |x| try c.print("{s}{s}{s}", .{ c.src.text[e.start..operand.start], x, c.src.text[operand.end..e.end] }) else null;
    const no_copy = if (fixed == null) try c.print("{s}: the call is given another value, or none, there", .{(try c.noCopy(copied_type.?)).?}) else "";
    // Plain data is copied without a word, so its copy is bound on a line before.
    const plain = if (copied_type) |t| !c.moves(t) else false;
    const view_fix = if (copied.view or plain) try copyFirst(c, e, copied.expr, copied_type, if (copied.receiver) "call it on that" else "pass that") else null;
    // A view that holds a place it lies in is named as itself.
    const b_text = if (path_b.via) |v| try c.print("`{s}`, a view of `{s}`,", .{ v, path_b.text }) else if (b_in) |w| try c.print("`{s}`, a place in `{s}`,", .{ path_b.text, w }) else try c.print("`{s}`", .{path_b.text});
    const a_text = if (a_in) |w| try c.print("`{s}`, a place in `{s}`,", .{ path_a.text, w }) else try c.print("`{s}`", .{path_a.text});
    if (a.hold == .own) {
        const passes = switch (b.hold) {
            .own => try c.print("takes `{s}` {s} too: a value is given away once", .{ path_b.text, for_b }),
            .write => if (b.receiver)
                try c.print("borrows `{s}` with `->` in the same call: the call would change a value it had given away", .{path_b.text})
            else
                try c.print("borrows `{s}` with `mut` {s} in the same call: the call would change a value it had given away", .{ path_b.text, for_b }),
            .read => try c.print("borrows {s} read-only {s}, in the same call: the call would read a value it had given away", .{ b_text, for_b }),
            .none => unreachable,
        };
        try c.report(at, "same-value", try c.print("`{s}` takes `{s}` with `own` {s}, and {s}", .{ try c.named(sig), path_a.text, for_a, passes }), view_fix orelse if (fixed) |f| try c.print("pass a copy to one of them: `{s}`", .{f}) else no_copy);
        return;
    }
    const borrows = if (a.receiver) try c.print("borrows {s} with `->`", .{a_text}) else try c.print("borrows {s} with `mut` {s}", .{ a_text, for_a });
    if (b.hold == .write) {
        // Two items of one list are one place to the checker: the indexes may be equal.
        const ia = stripParens(a.expr);
        const ib = stripParens(b.expr);
        if (ia.kind == .index and ib.kind == .index and std.mem.eql(u8, c.source(ia.kind.index.object), c.source(ib.kind.index.object)) and !std.mem.eql(u8, c.source(ia), c.source(ib))) {
            const list = c.source(stripParens(ia.kind.index.object));
            const message = try c.print("`{s}` {s}, and borrows `{s}` with `mut` {s} in the same call: two items of `{s}`, which may be one item", .{ try c.named(sig), borrows, c.source(ib), for_b, list });
            // A list, an array and a slice each borrow as a slice, which has `swap`.
            const holder = holderAt(c, path_a);
            // A key in brackets, as `m[k]` of a map, has had its error (`key-index`).
            if (holder != null and c.table.list.indexed(holder.?) == null) return;
            if (holder == null or c.table.list.itemsOf(holder.?) != null) {
                try c.report(at, "same-place", message, try c.print("change one item per call; to exchange two items, write `{s}->swap({s}, {s})`", .{ list, c.source(ia.kind.index.index), c.source(ib.kind.index.index) }));
                return;
            }
            const left = if (c.table.list.indexed(holder.?)) |item| try c.leaveValue(item) orelse "…" else "…";
            try c.report(at, "same-place", message, try c.print("change one item per call; to exchange two items, take one out and put it back: `let x = mem::replace(mut {s}, {s})`, then `{s} = mem::replace(mut {s}, x)`", .{ c.source(ia), left, c.source(ia), c.source(ib) }));
            return;
        }
        // Two places one lookup hands out, `m->at(h)` and `m->at(g)`: the keys may be one.
        if (ia.kind == .method_call and ib.kind == .method_call and std.mem.eql(u8, ia.kind.method_call.name.text, ib.kind.method_call.name.text) and std.mem.eql(u8, c.source(ia.kind.method_call.object), c.source(ib.kind.method_call.object)) and !std.mem.eql(u8, c.source(ia), c.source(ib))) {
            const m = c.source(stripParens(ia.kind.method_call.object));
            const left = if (c.places.checked.get(ia)) |v| try c.leaveValue(v.type) orelse "…" else "…";
            try c.report(at, "same-place", try c.print("`{s}` borrows `{s}` with `mut` {s}, and `{s}` with `mut` {s} in the same call: two places in `{s}`, which may be one", .{ try c.named(sig), c.source(ia), for_a, c.source(ib), for_b, m }), try c.print("change one value per call; to exchange two values, take one out and put it back: `let x = mem::replace(mut {s}, {s})`, then `{s}.* = mem::replace(mut {s}, x)`", .{ c.source(ia), left, c.source(ia), c.source(ib) }));
            return;
        }
        const outer = if (path_a.holds(path_b)) path_a else path_b;
        if (unionMeet(path_a, path_b)) {
            try c.report(at, "same-place", try c.print("`{s}` {s}, and borrows `{s}` with `mut` {s} in the same call: they are fields of one C union, which share their bytes, so the call would change one place through two names", .{ try c.named(sig), borrows, path_b.text, for_b }), try c.print("pass one field of the union per call, and another place {s}", .{for_b}));
            return;
        }
        try c.report(at, "same-place", try c.print("`{s}` {s}, and borrows `{s}` with `mut` {s} in the same call: the call would change one place through two names", .{ try c.named(sig), borrows, path_b.text, for_b }), try c.print("pass `{s}` once, and another place {s}", .{ outer.text, for_b }));
        return;
    }
    const fix = if (try copyBeforeBlock(c, e, b, path_b)) |f|
        f
    else if (view_fix) |f|
        f
    else if (fixed == null)
        no_copy
    else if (b.receiver)
        try c.print("call it on a copy, which it only reads: `{s}`", .{fixed.?})
    else
        try c.print("pass a copy {s}, which only reads it: `{s}`", .{ for_b, fixed.? });
    try c.report(at, "same-value", try c.print("`{s}` {s}, and borrows {s} read-only {s}, in the same call: the call would read a value while it changes it", .{ try c.named(sig), borrows, b_text, for_b }), fix);
}

/// What comes after `g`, an operand, at `at`: `later`, or, inside `g`, a literal whose
/// parts the call borrows, a later part of it, as "a later part of `[s, take(s)]`".
fn laterIn(c: *Checker, g: *const ast.Expr, at: u32, later: []const u8) ![]const u8 {
    if (at >= g.end) return later;
    return c.print("a later part of `{s}`", .{c.source(stripParens(g))});
}

/// The part of `x`, a literal whose parts the call borrows (see `Checker.borrowedLiteral`),
/// or of a literal that is a part of it, that lies in `p`, a place the literal holds,
/// and its type, for a fix that copies it in place. Null for any other value.
fn borrowedPart(c: *Checker, x: *const ast.Expr, p: Path) !?struct { expr: *const ast.Expr, type: Type } {
    const lit = stripParens(x);
    const values = (c.views.borrowed.get(lit) orelse return null).parts;
    const parts: []const *ast.Expr = switch (lit.kind) {
        .array_lit => |items| items,
        .struct_lit => |s| parts: {
            const out = try c.arena.alloc(*ast.Expr, s.fields.len);
            for (s.fields, out) |f, *o| o.* = f.value;
            break :parts out;
        },
        else => return null,
    };
    for (parts, values) |part, v| {
        if (try borrowedPart(c, part, p)) |found| return found;
        if (c.views.borrowed.contains(stripParens(part))) continue;
        for (try withinOf(c, part)) |w| {
            if (w == .place and w.place.eql(p)) return .{ .expr = part, .type = v.type };
        }
    }
    return null;
}

/// For `e`, the call of a `spawn`, given `b`, only read, which names `path_b`, declared
/// above the block: the fix that copies it before the block, where no task runs. A copy
/// made in the block is no fix: it reads `b` as the task runs, while in a loop a task of
/// an earlier pass borrows a place in it. Null for any other call.
fn copyBeforeBlock(c: *Checker, e: *const ast.Expr, b: Given, path_b: Path) !?[]const u8 {
    const s = c.spawn.at orelse return null;
    const call = stripParens(spawnOf(s.e).?.kind.spawn);
    if (call.start != e.start or call.end != e.end) return null;
    const gi = c.innerBlock() orelse return null;
    const i = path_b.local orelse return null;
    if (i > gi) return null;
    const arg = stripParens(b.expr);
    const value = try c.copyOf(c.source(arg), if (path_b.via != null) b.type else pathType(c, path_b)) orelse return null;
    const name = try c.freshNamed(if (arg.kind == .name) try c.print("{s}_copy", .{arg.kind.name}) else "copy");
    return try c.print("bind a copy before {s}, where no task runs, `let {s} = {s}`, and {s}: `spawn {s}`", .{ try c.blockName(gi), name, value, if (b.receiver) "call it on that" else "pass that", try inCall(c, e, arg, name) });
}

/// What reads or borrows a value only once the operands after it have been evaluated, for
/// the words of `laterUse`: a call, which borrows its arguments; an operator, which
/// reads both sides; or an index or a slice, which reads the value indexed.
pub const Reader = union(enum) {
    call,
    op: ast.BinOp,
    index: struct {
        /// What is evaluated after the value indexed, as "the index" or "a bound".
        later: []const u8,
        /// Why the value is read late.
        why: []const u8,
        /// The index, or the bounds of a slice, written.
        operands: []const *const ast.Expr,
    },
    /// A string literal, which reads its values: the values written in it, in order.
    interp: []const *const ast.Expr,
};

/// Reports `g`, an operand of `e` that `e` reads or borrows, as `by` says, if a later
/// operand moved it or a part of it, as `keep(a)` does in `f(mut a, keep(a))`, or, for
/// a value only read, borrowed it to change it, as in `f(a, grow(mut a))`,
/// `s == swap_out(mut s)` and `xs[grow(mut xs)]`: a call borrows its arguments, an
/// operator reads its operands, and an index reads its value only once all of them have
/// been evaluated, and what was found before then may have been freed since. Or, for a
/// place the call borrows through an item of a list or a value of a map or a handle map, if a
/// later argument borrowed what holds that item, which may move or remove it after it is
/// found, as `grow(mut xs)` in `xs[0]->push(grow(mut xs))`. An earlier operand that did
/// either got its error, or its change is what `g` reads. `mark` is the length of
/// `borrowed_log` before the operands were evaluated. Returns whether it reported one.
pub fn laterUse(c: *Checker, e: *const ast.Expr, g: Given, mark: usize, by: Reader) !bool {
    if (c.flow.dead) return false;
    for (try heldPaths(c, g)) |p| if (try laterUseOf(c, e, g, p, mark, by, true)) return true;
    return false;
}

/// Whether `laterUse` would find a later operand that moves or changes what `g`, an
/// operand only read, reads, without reporting it: where `g` is a primitive, copied at
/// its turn, the call or operator reads that copy, and a read-only formal that would
/// read where it lies takes the copy (`C.Expr.Intent.copied_at_turn`).
pub fn laterChanges(c: *Checker, e: *const ast.Expr, g: Given, mark: usize) !bool {
    std.debug.assert(g.hold == .read);
    if (c.flow.dead) return false;
    for (try turnPaths(c, g)) |p| if (try laterUseOf(c, e, g, p, mark, .call, false)) return true;
    return false;
}

/// Follows one writable name to the place it names, or to the whole place its
/// result may lie in. Origins point only to earlier locals.
fn throughOrigin(c: *Checker, p: Path) !?Path {
    const i = p.local orelse return null;
    const origin = c.locals.items[i].views.origin orelse return null;
    const parent = origin.path.local orelse return null;
    if (parent >= i) return null;
    var path = origin.path;
    if (origin.exact and p.fields.len != 0)
        path.fields = try std.mem.concat(c.arena, []const u8, &.{ path.fields, p.fields });
    return path;
}

fn ordinaryField(step: []const u8) bool {
    return !std.mem.eql(u8, step, item_step) and !std.mem.startsWith(u8, step, @import("c_structs.zig").union_mark);
}

/// Tightens a single backing path to the fields known through the name.
/// Stop at an item or union member: it doesn't partition storage.
fn fieldWithin(c: *Checker, p: Path, backing: Path) !?Path {
    const owner = backing.local orelse return null;
    var path = p;
    while ((path.local orelse return null) > owner) path = try throughOrigin(c, path) orelse return null;
    if (path.local != owner or path.fields.len <= backing.fields.len) return null;
    const len = for (path.fields, 0..) |f, k| {
        if (!ordinaryField(f)) break k;
        if (k < backing.fields.len and !std.mem.eql(u8, f, backing.fields[k])) return null;
    } else path.fields.len;
    if (len <= backing.fields.len) return null;
    var field = backing;
    field.fields = path.fields[0..len];
    return field;
}

/// Whether `found`, the place an argument is found in, and `borrowed`, a place a later
/// argument borrows, are two different fields of one value, each followed through the
/// names it is reached by (`LocalState.origin`) to a local both reach: `w.a` and `w.b` of
/// `let w = mut p`, `items` and `more` of one narrowed variant. Never two items, two
/// variants or two fields of a C union, which may be one place. `holds` decides what the
/// checks compare; this only clears a pair that meets there through a name.
fn separateFields(c: *Checker, found: Path, borrowed: Path) !bool {
    var a = found;
    var b = borrowed;
    while (true) {
        const i = a.local orelse return false;
        const j = b.local orelse return false;
        if (i == j) {
            const n = @min(a.fields.len, b.fields.len);
            for (a.fields[0..n], b.fields[0..n]) |x, y| {
                if (std.mem.eql(u8, x, y)) continue;
                // Every item is one step, `item_step`; a variant is marked as a field of
                // a C union is.
                return ordinaryField(x) and ordinaryField(y);
            }
            return false;
        }
        // A name names a place in a local declared before it: follow the later one.
        const path = if (i > j) &a else &b;
        path.* = try throughOrigin(c, path.*) orelse return false;
    }
}

/// `laterUse` for `p`, one place `g` holds.
fn laterUseOf(c: *Checker, e: *const ast.Expr, g: Given, p: Path, mark: usize, by: Reader, report: bool) !bool {
    const i = p.local orelse return false;
    const l = c.locals.items[i];
    // Where a place borrowed with `mut` is found, for `separateFields`: a place a call
    // hands out lies anywhere in its `in` argument, a named place is its own path, and a
    // part of a list's items (`p.via`) is no path.
    const found_path = if (g.hold == .write) @import("places.zig").callPlace(c, g.expr) orelse
        (if (p.via == null) p else Path{ .local = null, .text = p.text }) else p;
    // A view is named as itself, and as a view of the place it lies in.
    const whole = if (!report) "" else if (p.via) |v| try c.print("`{s}`, a view of `{s}`", .{ v, p.text }) else try c.print("`{s}`", .{p.text});
    // A literal whose parts the call borrows holds `p` from the part that lies in it on,
    // as the call holds a name from its argument on: a later part of the literal that
    // changes it or takes it is a later argument, as in `f([s, take(s)])`.
    const borrowed_part = try borrowedPart(c, g.expr, p);
    const held_from = if (borrowed_part) |lp| lp.expr else g.expr;
    const from = if (borrowed_part != null) @min(mark, c.views.borrowed.get(stripParens(g.expr)).?.mark) else mark;
    const later = struct {
        fn within(at: u32, x: *const ast.Expr, call: *const ast.Expr) bool {
            return at >= x.end and at < call.end;
        }
    };
    const words: struct { later: []const u8, who: []const u8, read: []const u8, why: []const u8 } = switch (by) {
        .call => .{ .later = "a later argument", .who = "the call", .read = "borrow", .why = "a call borrows its arguments only once all of them have been evaluated" },
        .op => |op| .{ .later = try c.print("the right side of `{s}`", .{op.symbol()}), .who = try c.print("`{s}`", .{op.symbol()}), .read = "read", .why = "an operator reads its operands only once both have been evaluated" },
        .index => |x| .{ .later = x.later, .who = try c.print("`{s}[…]`", .{c.source(g.expr)}), .read = "read", .why = x.why },
        .interp => .{ .later = "a later `${…}`", .who = "the string", .read = "read", .why = "a string doesn't promise to read a value before it works out the values after it" },
    };
    // `of`: for a name that lies in what it names, what it is of `text`, "a view into".
    const Found = struct { move: Move, text: []const u8, type: Type, of: ?[]const u8 = null };
    const found: Found = found: {
        if (l.flow.moved) |m| if (later.within(m.at, held_from, e)) break :found .{ .move = m, .text = try c.print("`{s}`", .{l.name}), .type = l.type };
        for (l.flow.parts) |part| if (meets(part.names, p.fields, false) and later.within(part.move.at, held_from, e)) {
            break :found .{ .move = part.move, .text = part.text, .type = part.type };
        };
        // A name for a place in another value lies in what it names (its `holds`): a
        // `for` loop's `mut` item, a writable `let`, and the hidden local of a place a call hands
        // out, as `m->at(5)`, which lies anywhere inside its `in` argument. A later argument
        // that moves that, or a part of it or what holds it, takes the place with it, as
        // `consume(own m)` in `add(mut m->at(5), consume(own m))`. A view's `heldPaths` are
        // what it lies in already. A move of a list a loop is over has its own error (see
        // `endViews`).
        const of: ?[]const u8 = if (placeIn(l)) "a place in" else null;
        if (of != null) for (l.views.holds) |w| if (w == .place) if (w.place.local) |j| if (j != i) {
            if (frozenMeets(c, w.place)) continue;
            const h = c.locals.items[j];
            if (h.flow.moved) |m| if (later.within(m.at, held_from, e)) break :found .{ .move = m, .text = try c.print("`{s}`", .{h.name}), .type = h.type, .of = of };
            for (h.flow.parts) |part| if (meets(part.names, w.place.fields, false) and later.within(part.move.at, held_from, e)) {
                break :found .{ .move = part.move, .text = part.text, .type = part.type, .of = of };
            };
        };
        // A place a call hands out lies anywhere inside its `in` argument, so a later
        // argument that changes a part of that argument may move it too.
        const handed = l.binding != null and l.binding.?.call != null;
        // A writable `let` or the item of a `for x in mut xs` is found where it lies too,
        // and any change to what holds that place may put another variant there, or move it.
        // A change to a list a loop is over, or a `lock`'s data, has its own error (see
        // `endViews`), whose fix this one's would break.
        if (g.hold == .write and placeIn(l)) for (c.views.borrowed_log.items[from..]) |x| {
            if (!later.within(x.at, held_from, e) or x.path.local == i) continue;
            if (frozenMeets(c, x.path)) continue;
            for (l.views.holds) |w| if (w == .place and (x.path.holds(w.place) or (handed and w.place.holds(x.path)))) {
                if (try separateFields(c, found_path, x.written)) break;
                try c.report(g.at, "same-value", try c.print("`{s}` is a place in `{s}`, found as it is passed, and `{s}`, in a later argument, borrows {s} with {s} and may replace what `{s}` lies in before the call borrows it with {s}", .{ l.name, w.place.text, x.callee, try x.named(c), if (x.arrow) "`->`" else "`mut`", l.name, if (g.receiver) "`->`" else "`mut`" }), if (l.binding) |b|
                    // On a line before, inside the arm, it would change what the binding lies in while it lives.
                    try c.print("make the change before {s} on line {d}, while nothing is bound in `{s}`: bind what `{s}` gives with `let` there, and pass that", .{ b.binderLine(), c.lineOf(b.match_at), w.place.text, x.callee })
                else
                    try c.print("make the change on a line before the call: bind what `{s}` gives with `let`, and pass that", .{x.callee}));
                return true;
            };
        };
        // A place reached through an item of a list, or a value of a map or a handle map, is
        // found as its argument is evaluated, so a later argument that changes what holds
        // it may move or remove it first, as `grow(mut m)` in `m[h].tags->push(grow(mut m))`.
        // So are the items of a `List`'s part borrowed, `mut xs[0..<2]`, and of a `List` C
        // borrows (`g.view`), which a later `grow(mut xs)` may move. A C function, borrowing
        // the list, writes its items in place: it can't push or remove one.
        if (g.hold == .write) for (c.views.borrowed_log.items[from..]) |x| {
            if (!later.within(x.at, held_from, e) or std.mem.startsWith(u8, x.callee, "c::")) continue;
            if (!x.path.holds(p) and (p.via == null or !p.holds(x.path) or !handedOut(c, g.expr))) continue;
            if (try separateFields(c, found_path, x.written)) continue;
            if (!x.path.holds(p)) {
                try c.report(g.at, "same-value", try c.print("`{s}` is a place in `{s}`, found as it is passed, and `{s}`, in a later argument, borrows {s} with {s} and may move what `{s}` lies in before the call borrows it with {s}", .{ p.via.?, p.text, x.callee, try x.named(c), if (x.arrow) "`->`" else "`mut`", p.via.?, if (g.receiver) "`->`" else "`mut`" }), try c.print("make the change on a line before the call: bind what `{s}` gives with `let`, and pass that", .{x.callee}));
                return true;
            }
            const through_item = for (p.fields[x.path.fields.len..]) |f| {
                if (std.mem.eql(u8, f, item_step)) break true;
            } else false;
            if (!through_item) {
                if (p.via == null and !g.view) continue;
                // An array's items, or a slice's, never move.
                const t = pathType(c, p) orelse continue;
                if (c.table.list.arrayOf(t) != null or c.table.list.isSlice(t)) continue;
            }
            const found = if (through_item) try c.print("{s} is found as it is passed", .{whole}) else try c.print("the items of `{s}` are found as `{s}` is passed", .{ p.text, c.source(stripParens(g.expr)) });
            const may = if (through_item) "may move or remove it before the call borrows it" else "may move them, as a push does, before the call borrows them";
            try c.report(g.at, "same-value", try c.print("{s}, and `{s}`, in a later argument, borrows {s} with {s} and {s} with {s}", .{ found, x.callee, try x.named(c), if (x.arrow) "`->`" else "`mut`", may, if (g.receiver) "`->`" else "`mut`" }), try c.print("make the change on a line before the call: bind what `{s}` gives with `let`, and pass that", .{x.callee}));
            return true;
        };
        if (g.hold != .read) return false;
        for (c.views.borrowed_log.items[from..]) |x| {
            if (!later.within(x.at, held_from, e)) continue;
            if (!placesMeet(c, p, x.path)) continue;
            if (try separateFields(c, p, x.written)) continue;
            if (!report) return true;
            const changed = try c.print("`{s}`", .{x.written.text});
            const it = if (std.mem.eql(u8, whole, changed)) "it" else whole;
            // Of a literal whose parts the call borrows, the fix copies the part that lies in `p`.
            // A primitive a call marked `in` gives is copied as itself, not as the slice it is borrowed as.
            const copied_type = if (borrowed_part) |lp| lp.type else if (c.views.turn_within.get(stripParens(g.expr))) |tw| tw.type else if (p.via != null) g.type else pathType(c, p);
            // Plain data is copied without a word, so its copy is bound on a line before.
            const plain = if (copied_type) |t| !c.moves(t) else false;
            const outer = if (borrowed_part) |lp| lp.expr else parenAround(e, g.expr);
            const copy = try c.copyOf(c.source(if (borrowed_part) |lp| lp.expr else g.expr), copied_type);
            const fixed = if (copy) |y| try c.print("{s}{s}{s}", .{ c.src.text[e.start..outer.start], y, c.src.text[outer.end..e.end] }) else "";
            // A value with no copy is read as it was only before the change.
            const fix = if (copy == null and (by == .call or by == .op)) try c.print("make the change on a line before{s}, or after", .{if (by == .call) " the call" else ""}) else switch (by) {
                .call => try c.print("to read it as it was, {s}; to read it changed, make the change on a line before the call", .{if ((g.view and borrowed_part == null) or plain) (try copyFirst(c, e, g.expr, copied_type, if (g.receiver) "call it on that" else "pass that")).? else try c.print("pass a copy: `{s}`", .{fixed})}),
                .op => try c.print("to read it as it was, {s}; to read it changed, make the change on a line before: {s}", .{ if (plain) (try copyFirst(c, e, g.expr, copied_type, "then")).? else try c.print("copy it: `{s}`", .{fixed}), try lineBefore(c, e, e.kind.binary.rhs) }),
                .index => |y| fix: {
                    // The index, or the bound, that changes it is worked out first.
                    const k = for (y.operands) |k| {
                        if (x.at >= k.start and x.at < k.end) break k;
                    } else y.operands[0];
                    break :fix try c.print("make the change on a line before: {s}", .{try lineBefore(c, e, k)});
                },
                .interp => |values| fix: {
                    // An owner is read as it was by writing it first, which costs no
                    // copy of it; plain data is copied for nothing.
                    const as_was = if (plain) (try copyFirst(c, e, g.expr, copied_type, "then")).? else as_was: {
                        const name = try c.freshNamed("before");
                        break :as_was try c.print("write it first: `let {s} = \"${{{s}}}\"`, then `{s}`", .{ name, c.source(g.expr), try inCall(c, e, g.expr, name) });
                    };
                    // The value that changes it, worked out on a line before.
                    const k = for (values) |k| {
                        if (x.at >= k.start and x.at < k.end) break k;
                    } else break :fix try c.print("to read it as it was, {s}", .{as_was});
                    break :fix try c.print("to read it as it was, {s}; to read it changed, make the change on a line before: {s}", .{ as_was, try lineBefore(c, e, k) });
                },
            };
            try c.report(g.at, "same-value", try c.print("{s} is borrowed with {s} by `{s}` in {s}, so {s} can't {s} {s}: {s}", .{ changed, if (x.arrow) "`->`" else "`mut`", x.callee, try laterIn(c, g.expr, x.at, words.later), words.who, words.read, it, words.why }), fix);
            return true;
        }
        return false;
    };
    if (!report) return true;
    const m = found.move;
    const reported = c.diags.items.items.len;
    defer c.causedBy(reported, m);
    try c.ownership.reported_moves.append(c.arena, moveKey(i, m.at));
    const it = if (std.mem.eql(u8, whole, found.text)) "it" else if (found.of) |of| try c.print("{s}, {s} {s}", .{ whole, of, found.text }) else whole;
    const verb = switch (g.hold) {
        .write => try c.print("borrow {s} with {s}", .{ it, if (g.receiver) "`->`" else "`mut`" }),
        else => try c.print("{s} {s}", .{ words.read, it }),
    };
    try c.report(g.at, "moved", try c.print("{s} is moved {s} by {s}, so {s} can't {s}: {s}", .{ found.text, m.into, try laterIn(c, g.expr, m.at, words.later), words.who, verb, words.why }), try c.keepCopyFix(found.text, found.text, null, m, found.type));
    return true;
}

/// Whether `p` holds, or lies in, a list a loop is over or a `lock`'s data.
fn frozenMeets(c: *Checker, p: Path) bool {
    for (c.loop.frozen.items) |fr| if (fr.path.holds(p) or p.holds(fr.path)) return true;
    return false;
}

/// How local `l`, a binding, was bound, for a message: "bound on line 4 by a writable
/// `let`", or for the place a call hands out, standing where it is written, "the place
/// `Tree.at` hands out on line 4".
fn boundBy(c: *Checker, l: LocalDecl) ![]const u8 {
    const b = l.binding.?;
    if (b.stands) return c.print("the place `{s}` hands out on line {d}", .{ try c.named(c.table.sigAt(b.call.?).*), l.line });
    return c.print("bound on line {d} by {s}", .{ l.line, b.binder() });
}

/// Whether `e` is, or is a part of, a place a call hands out (`mut V in m`), or of a name
/// bound to one: it lies anywhere inside the call's `in` argument, not at a path of it.
fn handedOut(c: *Checker, e: *const ast.Expr) bool {
    return c.isPlaceCall(partRoot(e)) or handedCall(c, e) != null;
}

/// The function that hands out the place `e` is a part of, through a hidden local a place
/// to borrow stands in (`places.standBorrowed`) or a name bound to one; null for any other.
pub fn handedCall(c: *Checker, e: *const ast.Expr) ?u32 {
    const root = partRoot(e);
    const i = if (root.kind == .name) c.findLocal(root.kind.name) orelse return null else c.places.stood.get(root) orelse return null;
    const b = c.locals.items[i].binding orelse return null;
    return b.call;
}

/// `e` past its fields, items and slices, and parentheses.
pub fn partRoot(e: *const ast.Expr) *const ast.Expr {
    var root = stripParens(e);
    while (true) root = switch (root.kind) {
        .field => |f| stripParens(f.object),
        .index => |x| stripParens(x.object),
        .slice => |x| stripParens(x.object),
        else => return root,
    };
}

/// The type of what holds the last item `p` names, a list, an array, a map or a handle map;
/// null when `p` names no item, or a place `pathType` can't follow.
fn holderAt(c: *Checker, p: Path) ?Type {
    const k = for (0..p.fields.len) |j| {
        const i = p.fields.len - 1 - j;
        if (std.mem.eql(u8, p.fields[i], item_step)) break i;
    } else return null;
    return pathType(c, .{ .local = p.local, .fields = p.fields[0..k], .text = p.text });
}

/// The type of the place `p` names, following field and index steps; null if its type
/// can't be recovered from the path.
pub fn pathType(c: *Checker, p: Path) ?Type {
    var t = c.locals.items[p.local orelse return null].type;
    for (p.fields, 0..) |name, j| {
        if (std.mem.eql(u8, name, item_step)) {
            t = if (t.base() == .string) .u8 else c.table.list.indexed(t) orelse return null;
            continue;
        }
        // A field of a narrowed optional is a field of what it holds; of a C union, marked.
        // Of an enum, a field of the variant its arm names, as the place was found there,
        // whether or not a later change ended the narrowing (a same-call check asks after it).
        const s = t.base().namedIndex() orelse return null;
        const info = c.table.typeAt(s).*;
        const r = if (info.isEnum()) r: {
            const subject: Path = .{ .local = p.local, .fields = p.fields[0..j], .text = p.text };
            const note = @import("flow.zig").lastVariant(c.flow.notes.items, subject) orelse return null;
            break :r info.variantRecord(note.variant.?.index);
        } else info.record();
        t = r.fields[r.field(std.mem.trimStart(u8, name, @import("c_structs.zig").union_mark)) orelse return null].type;
    }
    return t;
}

/// `operand`, a part of `e`, worked out first, for a fix: "`let y = operand`, then
/// `e`" with `y` in its place.
fn lineBefore(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr) ![]const u8 {
    const name = try c.freshName();
    return c.print("`let {s} = {s}`, then `{s}`", .{ name, c.source(operand), try inCall(c, e, operand, name) });
}

/// The fix that copies `arg`, of type `t`, a part of `e`, into a local on a line before:
/// "bind a copy on a line before, `let y = p`, and pass that: `f(y)`", with `then` the
/// words before `e` as it is then. Plain data is copied by the `let` alone, and any other
/// value with `.clone()`, as where `t` isn't known. Null for a value with no copy.
fn copyFirst(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, t: ?Type, then: []const u8) !?[]const u8 {
    const value = try c.copyOf(c.source(arg), t) orelse return null;
    const name = try c.freshName();
    const before = if (isCall(e)) " the call" else "";
    if (std.mem.eql(u8, then, "then")) return try c.print("bind a copy on a line before{s}, `let {s} = {s}`, then `{s}`", .{ before, name, value, try inCall(c, e, arg, name) });
    return try c.print("bind a copy on a line before{s}, `let {s} = {s}`, and {s}: `{s}`", .{ before, name, value, then, try inCall(c, e, arg, name) });
}

/// The call `e` as written, with `with` in place of its argument `arg`, for a fix; or
/// `with` alone when the call takes more than a line.
pub fn inCall(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, with: []const u8) ![]const u8 {
    const all = c.src.text;
    const out = try c.print("{s}{s}{s}", .{ all[e.start..arg.start], with, all[arg.end..e.end] });
    return if (std.mem.indexOfScalar(u8, out, '\n') == null) out else with;
}

/// Reports `arg`, of type `t`, given to `callee` for its parameter `param` of the
/// generic type `want`, whose shape `t` doesn't have, so the call can't work out its
/// type parameters: a `u8` for a `T!E`, or a `u32` for a `Cell<T>`.
pub fn shapeMismatch(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, v: *const C.Expr, want: Type, wanted: written_types.TypeText, callee: []const u8, param: []const u8) !void {
    const x = try c.text(arg);
    const t = v.type;
    if (try returnsOther(c, arg, t, want, wanted, callee, param)) return;
    const given = (try written_types.valueType(c, v)).withArticle();
    if (!want.isUnion()) {
        // A `[]T` takes no `String`, whose `T` would come from the type of the place: its
        // bytes are a `[]u8` (design/strings.md, What a `String` does).
        const fix = if (t == .string and c.table.list.sliceItem(want) != null)
            try c.print("pass its bytes: `{s}`", .{try c.inCall(e, arg, try c.print("{s}.bytes()", .{x}))})
        else if (c.table.list.pointee(if (t.isOptional()) t.item() else t) == .void and c.table.list.pointee(if (want.isOptional()) want.item() else want) != null)
            // An `AnyPtr` for a `Ptr<T>`: only a cast says what `T` is.
            try c.print("cast it to the pointer it is on a typed binding first, as `let typed: {s}Ptr<u8> = ptr::cast({s})`, and pass that", .{ if (t.isOptional()) "?" else "", x })
        else
            try shapeFix(c, want, t);
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but this is {f}", .{ callee, wanted.withArticle(), param, given }), fix);
        return;
    }
    // A `T!E` narrowed by a test of its error holds no error where it is passed.
    const p = try c.pathOf(arg);
    if (p.local) |i| if (p.fields.len == 0 and c.locals.items[i].type.base().isUnion()) if (try c.narrowedBy(arg)) |n| {
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes a value or an error, {f}, for {s}, and `{s}` is {f} here: {s}, so it holds no error", .{ callee, wanted, param, x, given, try c.whyNarrowed(n) }), try c.print("move this call before that test, while `{s}` may hold an error", .{x}));
        return;
    };
    try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes a value or an error, {f}, for {s}, and `{s}` is {f}", .{ callee, wanted, param, x, given }), try mayFail(c, e, arg));
}

/// The fix for an argument without the shape of `want`, a generic type, as a `u32`, of
/// type `t`, or a literal, for a `Wrap<T>`: "pass a `Wrap<T>`, whatever `T` is".
pub fn shapeFix(c: *Checker, want: Type, t: ?Type) ![]const u8 {
    var params: std.ArrayList(Type) = .empty;
    try c.table.list.paramsIn(c.arena, want, &params);
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "pass {f}", .{diag.an(try c.tn(want))});
    for (params.items, 0..) |q, k| try out.print(c.arena, "{s}`{s}`", .{ if (k == 0) ", whatever " else if (k + 1 == params.items.len) " and " else ", ", try c.tn(q) });
    if (params.items.len > 0) try out.appendSlice(c.arena, if (params.items.len == 1) " is" else " are");
    if (t) |u| try out.print(c.arena, "; there is no conversion from `{s}`", .{try c.tn(u)});
    return out.items;
}

/// The fix for an argument that holds no error, given for a `T!E` of the call `e`.
pub fn mayFail(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr) ![]const u8 {
    return c.print("pass the result of a call that may fail, as in `{s}`", .{try inCall(c, e, arg, "parse(text)")});
}

/// Reports `arg`, a function value of type `t`, given for `param` of `callee`, a function
/// type `want` that returns another type or nothing; false when the two return the same.
fn returnsOther(c: *Checker, arg: *const ast.Expr, t: Type, want: Type, wanted: written_types.TypeText, callee: []const u8, param: []const u8) !bool {
    const wf = c.table.list.funcOf(want) orelse return false;
    const tf = c.table.list.funcOf(t) orelse return false;
    if (std.meta.eql(wf.ret, tf.ret)) return false;
    // Taking other values too, it differs in more than what it returns.
    if (!(std.mem.eql(Type, wf.params, tf.params) and std.mem.eql(C.Mode, wf.modes, tf.modes))) return false;
    const x = try c.text(arg);
    const gives = if (tf.ret) |r| try c.print("returns {f}", .{diag.an(try c.tn(r))}) else "returns nothing";
    const wants = if (wf.ret) |r| try c.print("returns {f}", .{diag.an(try c.tn(r))}) else "returns nothing";
    const message = try c.print("`{s}` takes {f} for {s}, which {s}, and `{s}` {s}", .{ callee, wanted.withArticle(), param, wants, x, gives });
    // The callee reads the result: only a function that returns one fits.
    const r = tf.ret orelse {
        try c.report(arg.start, "type-mismatch", message, try c.print("pass a function that {s}", .{wants}));
        return true;
    };
    // Or the callee could take the type given: the one wanted, with its result.
    const want_text = try c.tn(want);
    const params_text = if (wf.ret) |w| want_text[0 .. want_text.len - (try c.tn(w)).len - 1] else want_text;
    const retyped = try c.print("have `{s}` take `{s} {s}` for {s}", .{ callee, params_text, try c.tn(r), param });
    // A result dropped is a call on a line of its own, in a function declared to call
    // the one given, by its name.
    const f = c.findFn(x);
    const fix = if (wf.ret == null and f != null and c.findLocal(x) == null) blk: {
        const sig = c.table.sigAt(f.?).*;
        var decl: std.ArrayList(u8) = .empty;
        var args: std.ArrayList(u8) = .empty;
        for (tf.params, tf.modes, sig.params, 0..) |pt, m, p, k| {
            const sep = if (k > 0) ", " else "";
            try decl.print(c.arena, "{s}{s}: {s}{s}", .{ sep, p.name, modeWord(m), try c.tn(pt) });
            try args.print(c.arena, "{s}{s}{s}", .{ sep, if (m == .mut) "mut " else "", p.name });
        }
        break :blk try c.print("declare a function that calls it and drops its result, `fn {s}_dropped({s}) {{ {s}({s}) }}`, and pass that; or {s}", .{ x, decl.items, x, args.items, retyped });
    } else try c.print("pass a function that {s}; or {s}", .{ wants, retyped });
    try c.report(arg.start, "type-mismatch", message, fix);
    return true;
}

/// Checks `arg`, an argument of the call `e` of `sig` for its parameter `p`, named
/// `param` in a message, where `p` is `mut` or `arg` is borrowed with `mut`: both must be.
/// Returns its address and what borrowing it ends, or null after an error.
/// `bound`, when it is given, holds the type arguments of a generic function so far,
/// which `p.type` needs more of: the place borrowed gives them.
pub fn borrowArg(c: *Checker, e: *const ast.Expr, sig: Signature, arg: *const ast.Expr, p: Signature.Param, param: []const u8, bound: ?[]?Type) !Borrowed {
    if (arg.kind != .borrow_mut) {
        // Checked as it is written, for its own errors first; `own x` has this error alone,
        // whose fix writes `mut x` in place of the word.
        const v = try c.expr(pastOwn(arg), p.type);
        if (v.type == .err or p.type == .err) return .failed;
        const fix: Checker.Fix = if ((try c.pathOf(arg)).local) |root|
            try mutArgFix(c, arg, root, try fixedCall(c, e, sig))
        else
            .{ .text = try c.print("with `mut`, the call borrows a place: hold the value in a `var` first, as in `var {s}: {s} = {s}`, and pass `mut {s}`", .{ try c.freshName(), try c.tn(p.type), c.source(arg), try c.freshName() }) };
        try c.reportFix(arg.start, "missing-mut", try c.print("`{s}` takes {s} as `mut`, so it may change it, and the call says so: the value is borrowed with `mut`", .{ try c.named(sig), param }), fix);
        return .failed;
    }
    const place = arg.kind.borrow_mut;
    if (!p.mut) {
        const v = try c.expr(place, p.type);
        if (v.type == .err or p.type == .err) return .failed;
        const message = if (p.own)
            try c.print("`{s}` takes {s} with `own`, so it is passed without `mut`: the value moves to the function, which with `mut` would only borrow it", .{ try c.named(sig), param })
        else
            try c.print("`{s}` takes {s} read-only, so it is passed without `mut`: `mut` marks a value the call may change", .{ try c.named(sig), param });
        // A list whose items move leaves nothing behind, unless another takes its place.
        const fix = if (p.own and c.table.list.isSlice(p.type) and c.table.list.listOf(v.type) != null and !c.table.list.isSlice(v.type))
            try c.print("write `{s}`, which consumes `{s}`; to keep `{s}`, empty: `{s}`", .{ try fixedCall(c, e, sig), c.source(place), c.source(place), try inCall(c, e, arg, try c.print("mem::replace(mut {s}, {s}.new())", .{ c.source(place), try c.tn(v.type) })) })
        else
            try c.print("write `{s}`", .{try fixedCall(c, e, sig)});
        try c.report(arg.start, "extra-mut", message, fix);
        return .failed;
    }
    var how: How = .{ .arrow = false, .callee = try c.named(sig), .param = param, .short = sig.short, .want = p.type, .type_at = p.start, .type_src = sig.src };
    if (c.table.list.isSlice(p.type)) return borrowSlice(c, sig, place, p, how, bound);
    // A handle's pointer borrowed by `std`, as `mem::replace(mut h.p, null)`, is used in place;
    // to a function of the program's, it would be a copy (design/c-abi.md, A C handle).
    if (sig.src.in_std) try c.enterInPlace(place);
    defer if (sig.src.in_std) c.leaveInPlace();
    if (!try borrowable(c, place, how, null)) return .failed;
    const v = try placeExpr(c, place);
    if (bound) |b| {
        // A narrowed optional borrowed for a type parameter alone can be borrowed as what it
        // holds or as the optional: the other arguments choose.
        if (v.type != .err and std.mem.indexOfScalar(Type, sig.type_params, p.type) != null) {
            const levels = try c.placeLevels(v);
            if (levels.len > 1) return .{ .narrowed = .{ .place = place, .value = v, .levels = levels, .how = how } };
        }
        c.unify(sig.type_params, b, p.type, v.type);
        how.want = try c.applied(sig.type_params, b, p.type) orelse .err;
    }
    const borrow = try borrowedRef(c, place, v, how.want, how) orelse return .failed;
    return .{ .borrow = borrow };
}

/// `place` borrowed with `mut` for `p`, a slice, as `how` says: a slice, passed on; or a list
/// or a slice of a place, whose items a slice of them, held for the call, lets the
/// callee change.
fn borrowSlice(c: *Checker, sig: Signature, place: *const ast.Expr, p: Signature.Param, how_: How, bound: ?[]?Type) !Borrowed {
    var how = how_;
    const inner = stripParens(place);
    const whole = if (inner.kind == .slice) inner.kind.slice.object else inner;
    const mark = c.views.borrowed_log.items.len;
    if (!try borrowable(c, whole, how, null)) return .failed;
    const v = try placeExpr(c, whole);
    if (v.type == .err) return .failed;
    if (v.type == .string) {
        const x = c.source(whole);
        try c.report(place.start, "string-bytes", try c.print("the bytes of a `String` can't change, so `{s}` can't be borrowed with `mut`", .{c.source(inner)}), try c.print("copy the bytes into a list, `var bytes = {s}`, and pass `mut bytes`; `String.from(own bytes)` makes a string of them after", .{(try c.copyOf(try c.print("{s}.bytes()", .{x}), try c.table.list.slice(.u8))).?}));
        return .failed;
    }
    const array = c.table.list.arrayOf(v.type);
    const l = (if (array) |a| Types.ListOf{ .item = a.item, .items = 0, .count = 0 } else c.table.list.listOf(v.type)) orelse {
        try c.report(place.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but `{s}` is {f}", .{ try c.named(sig), (try written_types.typeAt(c, p.type, sig.src, p.start)).withArticle(), how.param, c.source(whole), (try written_types.valueType(c, v)).withArticle() }), try c.print("pass a `List<{s}>` or an array of them, or a part of one, as `mut xs[a..<b]`", .{try c.tn(c.table.list.sliceItem(p.type).?)}));
        return .failed;
    };
    // A whole slice taken with `mut` is passed on as it is.
    if (inner.kind != .slice and c.table.list.isSlice(v.type)) {
        if (bound) |b| {
            c.unify(sig.type_params, b, p.type, v.type);
            how.want = try c.applied(sig.type_params, b, p.type) orelse .err;
        }
        return .{ .borrow = try borrowedRef(c, whole, v, how.want, how) orelse return .failed };
    }
    const borrow = try borrowedRef(c, whole, v, v.type, how) orelse return .failed;
    if (try @import("c_structs.zig").itemsOff(c, whole, borrow.value)) return .failed;
    const viewed = if (inner.kind == .slice) try c.sliceOf(inner, v, mark) else if (array != null) try c.arraySlice(v) else try c.new(try c.table.list.slice(l.item), .{ .as_slice = v });
    if (viewed.type == .err) return .failed;
    if (bound) |b| {
        c.unify(sig.type_params, b, p.type, viewed.type);
        how.want = try c.applied(sig.type_params, b, p.type) orelse .err;
    }
    if (how.want == .err) return .failed;
    if (viewed.type != how.want) {
        try c.report(place.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but `{s}` is {f}", .{ try c.named(sig), (try written_types.typeAt(c, how.want, sig.src, p.start)).withArticle(), how.param, c.source(inner), diag.an(try c.tn(if (inner.kind == .slice) viewed.type else v.type)) }), try c.print("pass a list or a slice of `{s}`: a place borrowed with `mut` is never converted, as the callee writes it", .{try c.tn(c.table.list.listOf(how.want).?.item)}));
        return .failed;
    }
    return .{ .borrow = .{ .value = try c.madeFor(borrow.value, try c.new(how.want, .{ .borrowed_slice = viewed })), .borrowing = borrow.borrowing } };
}

/// What `borrowArg` gives: a place borrowed, or a narrowed optional borrowed for a type parameter
/// that the call's other arguments choose the type of, or nothing after an error.
const Borrowed = union(enum) { failed, borrow: Borrow, narrowed: Narrowed };

/// A narrowed optional `place`, checked as `value`, borrowed as `how` says for a type
/// parameter: it can be borrowed as each of `levels` (see `placeLevels`).
const Narrowed = struct { place: *const ast.Expr, value: *C.Expr, levels: []const Type, how: How };

/// A narrowed optional borrowed for type parameter `param`, which waits for the other
/// arguments of its call, and the argument it gives once they have chosen.
pub const Waiting = struct { borrowed: Narrowed, param: Type, out: **C.Expr };

/// Reports `n`, a narrowed optional borrowed for a type parameter that another argument of
/// the call `e` of `sig` made `b`, which `n` can't be borrowed as: the mistake may be on
/// either side, so the error names both.
pub fn narrowedMismatch(c: *Checker, e: *const ast.Expr, sig: Signature, params: []const Signature.Param, args: []const *ast.Expr, n: Waiting, b: Type) !void {
    const place = stripParens(n.borrowed.place);
    const x = c.source(place);
    const tp = try c.tn(n.param);
    const levels = n.borrowed.levels;
    var can: std.ArrayList(u8) = .empty;
    for (levels, 0..) |l, k| try can.print(c.arena, "{s}{f}", .{ if (k == 0) "" else if (k + 1 == levels.len) " or " else ", ", diag.an(try c.tn(l)) });
    // The first other argument for the type parameter, which gave it its type.
    const j = for (params, args, 0..) |p, a, k| {
        const self = a.kind == .borrow_mut and stripParens(a.kind.borrow_mut) == place;
        if (!self and c.table.list.mentions(p.type, n.param)) break k;
    } else unreachable;
    const other = args[j];
    const pname = try c.print("`{s}`", .{params[j].name});
    const want = levels[0];
    const pass = if (params[j].type != n.param)
        try c.print("pass a value for {s} whose `{s}` is {f}", .{ pname, tp, diag.an(try c.tn(want)) })
    else if (params[j].mut)
        try c.print("pass a place of {f} for {s}", .{ diag.an(try c.tn(want)), pname })
    else if (converts(b, want))
        try c.print("{s}, as in `{s}`", .{ convertVerb(other, "it"), try inCall(c, e, other, try c.converted(want, other)) })
    else
        try c.print("pass {f} for {s}", .{ diag.an(try c.tn(want)), pname });
    try c.report(place.start, "type-mismatch", try c.print("`{s}` takes one `{s}` for {s} and {s}, and `{s}` makes it {f}, but `{s}` can be borrowed only as {s}: a place borrowed with `mut` is never converted", .{ try c.named(sig), tp, n.borrowed.how.param, pname, c.source(stripParens(if (other.kind == .borrow_mut) other.kind.borrow_mut else other)), diag.an(try c.tn(b)), x, can.items }), try c.print("{s}; or pass a place that holds {f} for {s}", .{ pass, diag.an(try c.tn(b)), n.borrowed.how.param }));
}

/// The type a narrowed optional, which can be borrowed as each of `levels`, is borrowed as for
/// type parameter `param`, which no other argument of a call with `params` and `args`
/// has fixed: the narrowest that takes `null`, if an argument for `param` is `null`;
/// else the narrowest that each other narrowed optional of `waiting` borrowed for `param`
/// can be borrowed as too, as the two of `mem::swap` are.
pub fn narrowestFit(levels: []const Type, param: Type, params: []const Signature.Param, args: []const *ast.Expr, waiting: []const Waiting) Type {
    for (params, args) |p, a| if (p.type == param and stripParens(a).kind == .null) {
        for (levels) |l| if (l.isOptional()) return l;
    };
    return for (levels) |l| {
        const shared = for (waiting) |w| {
            if (w.param == param and std.mem.indexOfScalar(Type, w.borrowed.levels, l) == null) break false;
        } else true;
        if (shared) break l;
    } else levels[0];
}

/// The call `e` of the function `sig` as it should be written: with `->` before its name
/// when it is declared on a `mut` value, `mut` before each argument for a `mut`
/// parameter and before no other, and `own` before a place an `own` parameter takes
/// unless it holds plain data (see `ownedPlace`).
pub fn fixedCall(c: *Checker, e: *const ast.Expr, sig: Signature) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var params = sig.params;
    const args = switch (e.kind) {
        .call => |call| blk: {
            try out.appendSlice(c.arena, call.callee.text);
            break :blk call.args;
        },
        // A function of a module, by the module's last name, as `mem::swap`.
        .path_call => |call| blk: {
            try out.appendSlice(c.arena, try c.named(sig));
            break :blk call.args;
        },
        .method_call => |call| blk: {
            const object = stripParens(call.object);
            const on_type = object.kind == .name and c.findLocal(object.kind.name) == null and c.namesType(object.kind.name);
            if (on_type) {
                try out.print(c.arena, "{s}.{s}", .{ object.kind.name, call.name.text });
            } else {
                // A value the function takes with `own` is marked, `(own p).keep()`.
                const own = try ownedPlace(c, params[0], call.object);
                const object_text = if (own) try c.print("(own {s})", .{c.source(call.object)}) else c.source(call.object);
                try out.print(c.arena, "{s}{s}{s}", .{ object_text, if (sig.arrow()) "->" else ".", call.name.text });
                params = params[1..];
            }
            break :blk call.args;
        },
        else => unreachable,
    };
    if (@import("type_args.zig").ofCall(e)) |w| try out.appendSlice(c.arena, w.text);
    try out.append(c.arena, '(');
    for (args, 0..) |a, k| {
        const inner = if (a.kind == .borrow_mut) a.kind.borrow_mut else a;
        const with_mut = k < params.len and params[k].mut;
        // A place an `own` parameter takes is marked: `take(own s)` (design/memory.md, Names
        // for places).
        const with_own = k < params.len and try ownedPlace(c, params[k], inner);
        try out.print(c.arena, "{s}{s}{s}", .{ if (k > 0) ", " else "", if (with_mut) "mut " else if (with_own) "own " else "", c.source(if (with_mut) pastOwn(inner) else inner) });
    }
    try out.append(c.arena, ')');
    return out.items;
}

/// Whether `arg`, passed for `param` with no mark, is a place of a local that the fix
/// marks `own`: `param` is `own`, and the place's value isn't plain data, which is copied
/// with no word. The place's own type decides, as a parameter of a generic function, `T`,
/// doesn't say whether a `u32` or a `List<u8>` stands for it; a place of no known type
/// leaves it to `param`.
fn ownedPlace(c: *Checker, param: Signature.Param, arg: *const ast.Expr) !bool {
    if (!param.own or ownMark(arg) != null) return false;
    const path = try c.pathOf(arg);
    if (path.local == null) return false;
    const t = pathType(c, path) orelse .err;
    return !c.isPlain(if (t == .err) param.type else t);
}

/// The fix for `arg`, a place of local `i` passed without `mut` where it is borrowed with
/// it: "write `call`", the call as it should be, and what `borrowFirst` adds; an edit where
/// the local is a `var`, or a `let` it declares with `var`.
pub fn mutArgFix(c: *Checker, arg: *const ast.Expr, i: u32, call: []const u8) !Checker.Fix {
    const words = try c.print("write `{s}`{s}", .{ call, try borrowFirst(c, i) });
    const l = c.locals.items[i];
    // `mut ` before the place, in place of an `own ` there.
    var pieces: std.ArrayList(diag.Piece) = .empty;
    try pieces.append(c.arena, .{ .start = arg.start, .end = pastOwn(arg).start, .text = "mut " });
    if (!l.mutable) {
        // A read-only parameter is taken `mut`, which its callers then pass: words. So is a
        // binding or a loop's counter, which `borrowFirst` copies.
        const text = c.src.text;
        if (l.param or l.binding != null or l.loop.counter != null or l.start < 4 or !std.mem.eql(u8, text[l.start - 4 .. l.start], "let ")) return .{ .text = words };
        try pieces.append(c.arena, .{ .start = l.start - 4, .end = l.start - 1, .text = "var" });
    }
    return .{ .text = words, .edit = pieces.items };
}

/// What a fix that passes a place of local `i` adds when `i` can't be borrowed as it is
/// declared: as in ", and declare `n` with `var` on line 3".
pub fn borrowFirst(c: *Checker, i: u32) ![]const u8 {
    const l = c.locals.items[i];
    if (l.loop.counter != null) {
        const copy = try c.copyOf(l.name, l.type) orelse return c.print("; `{s}` is read-only, and {s}", .{ l.name, (try c.noCopy(l.type)).? });
        return c.print("; `{s}` is read-only, so copy it into a `var` first, as in `var {s}_copy = {s}`, and pass that", .{ l.name, l.name, copy });
    }
    if (l.param and !l.mutable) return c.print(", and take `{s}` as `mut`: `{s}: mut {s}`", .{ l.name, l.name, try c.tn(l.type) });
    if (!l.mutable) return c.print(", and declare `{s}` with `var` on line {d}", .{ l.name, l.line });
    return "";
}

/// How a place is borrowed, for the messages about it: with `mut` to the parameter `param`
/// of `callee`, or with `->` as the value `callee`, named `short`, is called on.
/// `each` is set for the list of a `for x in mut xs`, to the item's name, as `x` in
/// `for x in mut xs`: the loop changes its items. `let` is set for the place of a writable
/// `let`, to its name, as `slot` in `let slot = mut m.slots[i]`.
/// `change`: what the place can't do, after "it can't", where it isn't borrowed, as "be changed:
/// `c::memset` takes …" of a handle C may change (see `pointers.changes`).
pub const How = struct { type_at: ?u32 = null, type_src: ?*const diag.Source = null, arrow: bool, match: bool = false, each: ?[]const u8 = null, let: ?[]const u8 = null, callee: []const u8, param: []const u8, short: []const u8, want: Type, change: ?[]const u8 = null };

/// A place borrowed in a call: the narrowings of what it holds end once every argument
/// is evaluated, and of its own all but the first `keep`, the ones its parameter's type
/// takes off (see `endBorrowed`). `steps` reach the place from its local, through the
/// narrowings it is borrowed through, which must still hold when it is borrowed (see `borrowedNarrowed`).
pub const Borrowing = struct { path: Path, keep: u32, end: Note.End, steps: []const C.Step };

/// A place `callee` borrows with `mut` or `->`, at `at` (see `logBorrow`).
const BorrowedPlace = struct {
    path: Path,
    /// The original path, even for the extra entries through writable names.
    written: Path,
    at: u32,
    callee: []const u8,
    arrow: bool,

    /// The place as written, for a message, with the place it lies in where the borrow
    /// was through a writable name: "`w`, a place in `xs`,".
    fn named(x: BorrowedPlace, c: *Checker) ![]const u8 {
        if (std.mem.eql(u8, x.written.text, x.path.text)) return c.print("`{s}`", .{x.written.text});
        return c.print("`{s}`, a place in `{s}`,", .{ x.written.text, x.path.text });
    }
};

/// Logs `how`'s borrow of `path` at `at`; for a name of a place in another value (see
/// `placeIn`), as `w` of `let w = mut xs`, a borrow of each place it lies in too (its `holds`,
/// which take in what an outer name lies in), shown as written: a change through the name
/// changes them, as `grow(mut w)` moves the items `slot(mut w)` found in
/// `put(mut slot(mut w), grow(mut w))`.
fn logBorrow(c: *Checker, path: Path, at: u32, how: How) !void {
    var entry: BorrowedPlace = .{ .path = path, .written = path, .at = at, .callee = how.callee, .arrow = how.arrow };
    try c.views.borrowed_log.append(c.arena, entry);
    const l = c.locals.items[path.local orelse return];
    if (!placeIn(l)) return;
    for (l.views.holds) |w| if (w == .place and w.place.local != path.local) {
        entry.path = w.place;
        try c.views.borrowed_log.append(c.arena, entry);
    };
}

/// A place borrowed: its address, of the parameter's type, and what borrowing it ends.
const Borrow = struct { value: *C.Expr, borrowing: Borrowing };

/// Checks `place`, which is borrowed with `mut` or `->`: an item of a list, or a value of a
/// map or a handle map, that it reaches is found where it is borrowed, once its index has been
/// evaluated, so the index may change the list (see `indexRead`). What the place is found in,
/// its local, a name of a place or the place a call hands out, is read where the place is
/// borrowed too, after its indices and bounds: one that moved it or changed what it lies in,
/// as `take(own xs)` in `f(mut xs[take(own xs)])` or `c->reset()` in
/// `f(mut slot(mut c.items)[c->reset()])`, has its error at that read, as an assignment's
/// does (`checkAssign`).
pub fn placeExpr(c: *Checker, place: *const ast.Expr) !*C.Expr {
    if (!try c.standBorrowed(stripParens(place))) return c.err_expr;
    const outer = c.views.borrowed_place;
    defer c.views.borrowed_place = outer;
    c.views.borrowed_place = place;
    const v = try c.expr(place, null);
    if (v.type != .err) try foundAtBorrow(c, place);
    return v;
}

/// Reads the local `place` is found in where `place` is borrowed (see `placeExpr`), when an
/// index or a bound is worked out after that local is: a place of fields alone is found at once.
fn foundAtBorrow(c: *Checker, place: *const ast.Expr) !void {
    var whole = stripParens(place);
    while (whole.kind == .slice) whole = stripParens(whole.kind.slice.object);
    var later = whole != stripParens(place);
    var root = whole;
    while (true) root = stripParens(switch (root.kind) {
        .field => |f| f.object,
        .index => |x| blk: {
            later = true;
            break :blk x.object;
        },
        else => break,
    });
    if (!later) return;
    const p = try c.pathOf(whole);
    const i = p.local orelse return;
    try c.usePart(i, root.start, p.fields, false);
}

/// Whether `e` is an item of a list, or a value of a map or a handle map, or a field of one,
/// at any depth.
pub fn throughItem(e: *const ast.Expr) bool {
    var at = stripParens(e);
    while (true) at = stripParens(switch (at.kind) {
        .field => |f| f.object,
        .index => return true,
        else => return false,
    });
}

/// The value of `place`, borrowed with `mut` but held by no name, checked as the place it
/// is borrowed as, as `argAloneValue` checks one: the habits of a read, as `s.bytes()[i]`
/// for `s[i]`, would give a fix that is no place either. A call is checked as it is.
fn valueOfPlace(c: *Checker, place: *const ast.Expr, want: ?Type) !*C.Expr {
    const outer = c.views.borrowed_place;
    defer c.views.borrowed_place = outer;
    const inner = stripParens(place);
    if (!isCall(inner) and inner.kind != .@"try") c.views.borrowed_place = place;
    return c.expr(place, want);
}

/// Whether `e` is the place being borrowed (see `placeExpr`), or the value one of its
/// fields or items is reached through.
pub fn inBorrowedPlace(c: *Checker, e: *const ast.Expr) bool {
    var at = stripParens(c.views.borrowed_place orelse return false);
    while (true) {
        if (at == e) return true;
        at = stripParens(switch (at.kind) {
            .field => |f| f.object,
            .index => |x| x.object,
            else => return false,
        });
    }
}

/// Whether `place`, borrowed as `how` says, is a place the caller can name and change: a
/// `var` or a `mut` parameter, or a field of one. Reports it if not. `checked` is the
/// value of `place` if it is checked already; if not, and it is not a place, it is
/// checked here, for its own errors first.
pub fn borrowable(c: *Checker, place: *const ast.Expr, how: How, checked: ?*C.Expr) !bool {
    const inner = stripParens(place);
    if (!try c.standBorrowed(inner)) return false;
    const p = try c.pathOf(inner);
    const x = c.source(inner);
    const word = if (how.arrow) "`->`" else "`mut`";
    // What can't be done to it, after "it can't": "be borrowed with `mut`".
    const borrowed_with = if (how.change) |w| w else if (how.each != null) "be changed by a loop's `mut`" else if (how.let != null) "be changed through a writable `let`" else try c.print("be borrowed with {s}", .{word});
    // What a fix writes before a place to pass it.
    const lead = if (how.arrow) "" else if (how.each) |n| try c.print("for {s} in mut ", .{n}) else if (how.let) |n| try c.print("let {s} = mut ", .{n}) else "mut ";
    // What a fix does to a copy of it.
    const use = if (how.each != null) "loop over" else if (how.let != null) "change" else "pass";
    const i = p.local orelse {
        const v = checked orelse try valueOfPlace(c, place, if (needsContext(place)) how.want else null);
        if (v.type == .err) return false;
        const what = if (isCall(inner) or inner.kind == .@"try")
            "the result of a call"
        else if (needsContext(inner) or inner.kind == .bool or inner.kind == .null or inner.kind == .struct_lit)
            "a literal"
        else
            "a value worked out here";
        const y = try c.freshName();
        // A `var` holds an owner, which a view's copy is.
        const hold = if (viewIn(c, inner, v.type) != null)
            try c.print("var {s} = {s}", .{ y, try c.copyOf(x, v.type) orelse x })
        else
            try c.print("var {s}{s}{s} = {s}", .{ y, if (isCall(inner)) "" else ": ", if (isCall(inner)) "" else try c.tn(v.type), x });
        const message = if (how.arrow)
            try c.print("with `->`, the call borrows the value it is called on to change it, which must be a place the caller can name: a `var`, a `mut` parameter or a field of one; `{s}` is {s}, so a change to it would be lost", .{ x, what })
        else if (how.each != null)
            try c.print("`mut` after a loop's `in` is followed by a place the function can change: a `var`, a `mut` parameter or a field of one; `{s}` is {s}, so a change to it would be lost", .{ x, what })
        else
            try c.print("`mut` is followed by a place the caller can name: a `var`, a `mut` parameter or a field of one; `{s}` is {s}, so a change to it would be lost", .{ x, what });
        // Through `.f` of a pair: its twin, `->f`, hands out the place.
        if (try twins.placeError(c, inner, message)) return false;
        const then = if (how.arrow) try c.print("write `{s}->{s}(…)`", .{ y, how.short }) else if (how.each) |n| try c.print("write `for {s} in mut {s} {{`", .{ n, y }) else try c.print("pass `mut {s}`", .{y});
        try c.report(inner.start, "borrow-value", message, try c.print("hold it in a `var` first, as in `{s}`, then {s}", .{ hold, then }));
        return false;
    };
    const l = c.locals.items[i];
    const t = try c.tn(l.type);
    if (l.own_param) if (c.table.list.sliceItem(l.type)) |item| {
        try c.report(inner.start, "own-items", try c.print("`{s}` holds the items `{s}` takes with `own`, which a body reads and passes on, so it can't {s}", .{ l.name, try c.named(c.sig.?), borrowed_with }), try c.print("move them into a list and pass that: `var ys = List<{s}>.from({s})`, then `{s}ys{s}`", .{ try c.tn(item), l.name, lead, x[l.name.len..] }));
        return false;
    };
    if (l.loop.item) |list| if (l.loop.each == null or !l.loop.each.?.mut) {
        switch (l.loop.role) {
            .item => {},
            .yielded => {
                try c.report(inner.start, "borrow-item", try c.print("`{s}` is an item `{s}` gives, which the loop holds for its pass, so it can't {s}", .{ l.name, list, borrowed_with }), try c.print("copy it into a `var` and pass that: `var {s}_copy = {s}`", .{ l.name, try c.copyOf(l.name, l.type) orelse l.name }));
                return false;
            },
            .index => {
                try c.report(inner.start, "borrow-item", try c.print("`{s}` is the index of an item of `{s}`, which the loop gives each pass, so it can't {s}", .{ l.name, list, borrowed_with }), try c.print("copy it into a `var` and pass that: `var {s}_copy = {s}`", .{ l.name, try c.copyOf(l.name, l.type) orelse l.name }));
                return false;
            },
        }
        const fix = if (l.loop.literal_item) try @import("loops.zig").literalItemChangeFix(c, l, false) else try c.print("write `for {s} in mut {s} {{`, which makes each {s} a place the body can change", .{ try c.loopNamesOf(l), list, if (isRun(l)) "run" else "item" });
        try c.report(inner.start, "borrow-item", try c.print("`{s}` is {s} of `{s}`, which `for {s} in {s}` reads in place, so it can't {s}", .{ l.name, if (isRun(l)) "a run" else "an item", list, try c.loopNamesOf(l), list, borrowed_with }), fix);
        return false;
    };
    if (l.loop.counter != null) {
        try c.report(inner.start, "borrow-counter", try c.print("`{s}` is the counter of a range loop, which counts up by one, so it can't {s}", .{ l.name, borrowed_with }), try c.print("copy it into a `var` and pass that: `var {s}_copy = {s}`", .{ l.name, l.name }));
        return false;
    }
    if (l.anon.capture) {
        try c.captureChange(inner.start, l.name, borrowed_with);
        return false;
    }
    if (l.tasks.locked) |k| if (k.mut == null) {
        try c.lockRead(inner.start, l, borrowed_with);
        return false;
    };
    if (l.param and !l.mutable) {
        const message = try c.print("`{s}` is a parameter taken read-only, so it can't {s}", .{ l.name, borrowed_with });
        const sig = c.sig orelse {
            try c.report(inner.start, "borrow-parameter", message, "leave the test parameter unchanged; for a writable world, create a local `var` with `testing::World.new(seed)`");
            return false;
        };
        const copy = try c.copyOf(l.name, l.type);
        const copy_type = try c.copyType(l.type);
        const take = if (i == 0 and sig.on_value)
            try c.print("{s}, so its callers call it with `->` too", .{try c.mutValue(sig.short, l.name, l.type)})
        else
            try c.print("take it as `mut`{s}, so its callers pass it with `mut` too", .{if (l.type == .err) "" else try c.print(", `{s}: mut {s}`", .{ l.name, t })});
        // An interface value is a borrow, which no local holds; a copy of a generator
        // would draw again the numbers the caller's draws next.
        const fix = if (c.table.list.iface(l.type) != null or c.isGenerator(l.type) or copy == null) take else try c.print("{s}; or copy it into a `var` and {s} that: `var {s} = {s}`", .{ take, use, try c.typed(try c.print("{s}_copy", .{l.name}), l.type, copy_type), copy.? });
        try c.report(inner.start, "borrow-parameter", message, fix);
        return false;
    }
    if (l.pulled() and !writable(l)) {
        try c.report(inner.start, "borrow-let", try c.print("`{s}` is the value of `for let`, a `let` new each pass, so it can't {s}", .{ l.name, borrowed_with }), try c.print("change a copy, declared in the body: `var {s}_copy = {s}`", .{ l.name, l.name }));
        return false;
    }
    if (try c.readOnlyPlace(inner.start, i, "borrow-let", borrowed_with, null, null)) return false;
    if (!l.mutable) {
        // A `var` can't hold a slice: it owns the list instead.
        const var_type = try ownerType(c, l.type) orelse t;
        const fix = if (try ownedVar(c, l)) |v|
            v
        else if (l.once)
            try c.print("declare it with `var` and a starting value: `var {s} = …`", .{try c.typed(l.name, l.type, var_type)})
        else
            try c.print("declare it with `var` on line {d}: `var {s} = …`", .{ l.line, try c.typed(l.name, l.type, var_type) });
        // A `let` with no value here had its `unassigned` error at this read: that
        // error takes this fix, which gives it a value too.
        if (l.once) if (l.unset_error) |k| {
            const d = &c.diags.items.items[k];
            const at = c.src.lineCol(inner.start);
            if (d.line == at.line and d.col == at.col) {
                d.fix = fix;
                c.locals.items[i].unset_borrowed = true;
                return false;
            }
        };
        // A view of an item the function may change: the change lands there, by its
        // index; a copy, second, changes nothing the function had.
        // A part of it, `row.tags`, is that part of the place: `rows[0].tags`.
        // Or the name made writable where it is bound, which changes the place through it:
        // not of a `get`, whose null the index would make a panic.
        const of_get = if (l.bound) |b| if (b.decl.value) |v| stripParens(v).kind == .method_call else false else false;
        const where = if (try letPlace(c, l)) |at| try c.print("change it where it lies, in `{s}`: `{s}`; {s}or, to change a copy and leave `{s}` as it is, {s}", .{ at.list, try borrowAt(c, inner, try c.print("{s}{s}", .{ at.place, if (std.mem.startsWith(u8, x, l.name)) x[l.name.len..] else "" }), how), if (how.let == null and !of_get) try c.print("or name it writable on line {d}, `let {s} = mut {s}`, and change it through `{s}`; ", .{ l.line, l.name, at.place, l.name }) else "", at.list, fix }) else fix;
        try c.report(inner.start, "borrow-let", try c.print("`{s}` is declared with `let`, so it can't {s}: `let` is deeply immutable", .{ l.name, borrowed_with }), where);
        return false;
    }
    return true;
}

/// The item `l`, a `let`, views, as `rows[0]` for `let row = rows.get(0)` or
/// `let row = rows[0]`, where the function may change `rows`, a list, written `list`, or
/// `m->at(k)` for `let v = m.get(k)` or `m.at(k)` of a type that declares `at`; or the place a `let` names, `cfg.tags`, where the function may change `cfg`;
/// null for any other `let`.
fn letPlace(c: *Checker, l: LocalDecl) !?struct { place: []const u8, list: []const u8 } {
    // A `let` of a place the function may change: that place, in its local.
    if (l.views.named) |named| if ((try c.pathOf(named)).local) |i| {
        const owner = c.locals.items[i];
        if (owner.mutable and !owner.hidden) return .{ .place = c.source(named), .list = owner.name };
    };
    const b = l.bound orelse return null;
    const value = stripParens(b.decl.value orelse return null);
    const object, const key = switch (value.kind) {
        .method_call => |m| if (!m.arrow and m.args.len == 1 and (std.mem.eql(u8, m.name.text, "get") or std.mem.eql(u8, m.name.text, "at"))) .{ m.object, m.args[0] } else return null,
        .index => |x| .{ x.object, x.index },
        else => return null,
    };
    const p = try c.pathOf(object);
    const i = p.local orelse return null;
    if (!c.locals.items[i].mutable or c.locals.items[i].hidden) return null;
    const t = pathType(c, p) orelse return null;
    if (c.table.list.listOf(t) != null) {
        // `xs[i]` and `xs.get(i)` of a list, not a slice, which the function can't change.
        if (c.table.list.isSlice(t) or (value.kind == .method_call and !std.mem.eql(u8, value.kind.method_call.name.text, "get"))) return null;
        return .{ .place = try c.print("{s}[{s}]", .{ c.source(object), c.source(key) }), .list = c.source(object) };
    }
    const s = t.namedIndex() orelse return null;
    if (value.kind == .index or c.table.findAttached(s, "at") == null) return null;
    return .{ .place = try c.print("{s}->at({s})", .{ c.source(object), c.source(key) }), .list = c.source(object) };
}

/// `inner`, a name borrowed as `how` says, written as `place` instead: the rest of its
/// line where the line starts with it, as `rows[0]->push(1)`; else the borrow alone.
fn borrowAt(c: *Checker, inner: *const ast.Expr, place: []const u8, how: How) ![]const u8 {
    const text = c.src.text;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..inner.start], '\n')) |k| k + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, text, inner.end, '\n') orelse text.len;
    if (how.arrow and std.mem.trim(u8, text[line_start..inner.start], " \t").len == 0) return c.print("{s}{s}", .{ place, std.mem.trimEnd(u8, text[inner.end..line_end], " \t\r") });
    if (how.let) |n| return c.print("let {s} = mut {s}", .{ n, place });
    return if (how.arrow) c.print("{s}->{s}(…)", .{ place, how.short }) else c.print("mut {s}", .{place});
}

/// `v`, the value of `place`, which `borrowable` accepted, borrowed by a parameter of type
/// `want`: its address, and what borrowing it ends. A narrowed place is borrowed as what it
/// holds, or as the optional it is, whichever `want` is. Null after an error.
pub fn borrowedRef(c: *Checker, place: *const ast.Expr, v: *C.Expr, want: Type, how: How) !?Borrow {
    if (v.type == .err or want == .err) return null;
    const inner = stripParens(place);
    const x = c.source(inner);
    if (try @import("c_structs.zig").borrowedBool(c, inner, v)) return null;
    // The steps from the local, outermost last, and the narrowings of the place itself.
    var steps: std.ArrayList(C.Step) = .empty;
    var base = v;
    var trailing: u32 = 0;
    var outer = true;
    while (true) switch (base.kind) {
        .payload => |object| {
            try steps.append(c.arena, .payload);
            if (outer) trailing += 1;
            base = object;
        },
        .field => |f| {
            try steps.append(c.arena, f.step());
            outer = false;
            base = f.object;
        },
        .list_index => |li| {
            try steps.append(c.arena, .{ .index = li.at });
            outer = false;
            base = li.object;
        },
        .local => break,
        // `x.error` is read, never written: a `T!E` holds an error or a value.
        else => {
            try c.report(inner.start, "borrow-value", try c.print("`{s}` is the error of a value or an error, which can't be borrowed: a `T!E` is changed as a whole", .{x}), try c.print("pass the whole value, or copy the error into a `var` and pass that: `var {s}: {s} = {s}`", .{ try c.freshName(), try c.tn(v.type), x }));
            return null;
        },
    };
    std.mem.reverse(C.Step, steps.items);
    // Borrowed as the optional it is, a narrowed place loses its narrowings one level at a
    // time, as many as `want` puts back. Borrowed as an interface, it is borrowed as it is.
    var keep = trailing;
    var t = v.type;
    const as_iface = c.borrowedAs(v.type, want);
    while (as_iface == null and t != want and keep > 0) {
        keep -= 1;
        t = unnarrowed(c, steps.items, base.kind.local, steps.items.len - (trailing - keep));
    }
    if (as_iface == null and t != want) {
        const given = try written_types.placeType(c, base.kind.local, steps.items[0 .. steps.items.len - (trailing - keep)], t);
        try borrowMismatch(c, place, v.type, want, how, given);
        return null;
    }
    const local = base.kind.local;
    if (steps.items.len - (trailing - keep) == 0 and maybePlace(c, base) != null) {
        try maybeWhole(c, inner, local, trailing > 0, how);
        return null;
    }
    const path = try c.pathOf(inner);
    c.locals.items[local].writes += 1;
    try logBorrow(c, path, inner.start, how);
    const borrowed_steps = steps.items[0 .. steps.items.len - (trailing - keep)];
    const plain_ref = try c.new(if (as_iface != null) v.type else want, .{ .ref = .{ .local = local, .path = borrowed_steps, .copied = @import("c_structs.zig").offAlign(c, local, borrowed_steps) != null } });
    // A place a call hands out: the call is made where the place is borrowed.
    const ref = try c.madeAt(local, plain_ref);
    const value = if (as_iface) |a| try c.new(want, switch (a) {
        .dyn => .{ .dyn = .{ .operand = ref, .borrowed = true } },
        .upcast => .{ .upcast = .{ .operand = ref, .borrowed = true } },
    }) else ref;
    return .{ .value = value, .borrowing = .{ .path = path, .keep = keep, .end = .{ .at = inner.start, .borrowed = .{ .span = .{ inner.start, inner.end }, .arrow = how.arrow } }, .steps = borrowed_steps } };
}

/// The local `e` reads where it is a `?mut V`, a name of a place a call hands out that may
/// be absent; null for any other value.
pub fn maybePlace(c: *Checker, e: *const C.Expr) ?u32 {
    if (e.kind != .local) return null;
    const b = c.locals.items[e.kind.local].binding orelse return null;
    return if (b.maybe) e.kind.local else null;
}

/// Reports `inner`, the name of local `i`, a `?mut V`, borrowed whole as how says, as a
/// place of its optional (design/memory.md, Names for places): the optional is no storage
/// of its own, only whether the place is there, so a change through such a borrow would
/// change the name, never the place. The `V` is named where a test shows it is there
/// (`held`: one did, and the borrow wants the optional).
fn maybeWhole(c: *Checker, inner: *const ast.Expr, i: u32, held: bool, how: How) !void {
    const l = c.locals.items[i];
    const item = try c.tn(l.type.item());
    const what = try c.print("`{s}` is a `?mut {s}`, a place that may be absent, not a place that holds a `?{s}`", .{ l.name, item, item });
    if (how.let) |n| {
        try c.report(inner.start, "maybe-place", try c.print("{s}, so a writable `let` names its place only where a test shows it isn't null", .{what}), try c.guardFix(inner, .{ try c.print("write `let {s} = mut ", .{n}), try c.print("`, which names the `mut {s}` it holds", .{item}) }));
        return;
    }
    const message = try c.print("{s}, so it can't be borrowed as the `mut ?{s}` that `{s}` takes for {s}", .{ what, item, how.callee, how.param });
    const fix = if (held)
        try c.print("here `{s}` is its present place, a `mut {s}`: pass `mut {s}` to a `mut {s}` parameter", .{ l.name, item, l.name, item })
    else
        try c.guardFix(inner, .{ "pass `mut ", try c.print("` to a `mut {s}` parameter", .{item}) });
    try c.report(inner.start, "maybe-place", message, fix);
}

/// The type of the place local `i` and the first `n` of `steps` reach.
pub fn unnarrowed(c: *Checker, steps: []const C.Step, i: u32, n: usize) Type {
    var t = c.locals.items[i].type;
    for (steps[0..n]) |step| t = switch (step) {
        .field => |k| c.table.typeAt(t.namedIndex().?).fields[k].type,
        .variant_field => |f| c.table.typeAt(t.namedIndex().?).variantRecord(f.arm.index).fields[f.index].type,
        .payload => narrowed(t).?,
        .index => c.table.list.indexed(t).?,
        .error_of => unreachable,
    };
    return t;
}

/// Reports `place`, of type `t`, narrowed to `narrowest`, borrowed as `how` says by a
/// parameter of the type `want`, which neither is. A place borrowed with `mut` is never
/// wrapped or converted, since the callee writes it as the parameter's type.
fn borrowMismatch(c: *Checker, place: *const ast.Expr, narrowest: Type, want: Type, how: How, given: written_types.TypeText) !void {
    const inner = stripParens(place);
    const x = c.source(inner);
    const wanted = try written_types.typeAt(c, want, how.type_src orelse c.src, how.type_at);
    if (narrowest.isOptional() and narrowest.item() == want) {
        if (try c.notNarrowed(inner, narrowest)) return;
        try c.report(inner.start, "optional-value", try c.print("`{s}` is {f}, which may be null, so it can't be borrowed as the `{s}` that `{s}` takes for {s}", .{ x, diag.an(try c.tn(narrowest)), try c.tn(want), how.callee, how.param }), try c.guardFix(inner, .{ "pass `mut ", "`" }));
        return;
    }
    if (want.isOptional() and want.item() == narrowest) {
        const p = try c.pathOf(inner);
        const fix = if (p.fields.len == 0)
            try c.print("declare `{s}` as the optional: `var {s}: {s} = …`", .{ x, x, try c.tn(want) })
        else
            try c.print("make the field `{s}` {f}, or pass a `var` of that type", .{ x, diag.an(try c.tn(want)) });
        try c.report(inner.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, and `{s}` is {f}: a place borrowed with `mut` isn't wrapped, as the callee may store null in it", .{ how.callee, wanted.withArticle(), how.param, x, given.withArticle() }), fix);
        return;
    }
    const fix = if (try c.implementFix(narrowest, want)) |f| f else try c.print("pass {f}: a place borrowed with `mut` is never converted, as the callee writes it", .{diag.an(try c.tn(want))});
    try c.report(inner.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but `{s}` is {f}", .{ how.callee, wanted.withArticle(), how.param, x, given.withArticle() }), fix);
}

/// Records the change borrowing `l` makes to its place, for each view of it, once every
/// argument of its call is evaluated (see `endViews`).
pub fn borrowedChange(c: *Checker, l: Borrowing) !void {
    try changedPlace(c, l.path, l.end.at, if (l.end.borrowed.?.arrow) "borrowed with `->`" else "borrowed with `mut`");
}

/// Ends what borrowing `l` ends, once every argument of its call is evaluated: the
/// narrowings of what the place holds, which the callee may write, and those of the
/// place itself past the first `keep`. Borrowed as what a narrowed optional holds, it stays
/// narrowed: the callee can't make the optional null through it. What a test showed
/// null is no longer known when it is borrowed as the optional.
pub fn endBorrowed(c: *Checker, l: Borrowing) void {
    // A local that may hold a buffered writer, borrowed as what may hold one: the callee
    // may have given it a writer, as an assignment may.
    if (l.path.fields.len == 0 and !c.flow.dead) if (l.path.local) |i| {
        const x = &c.locals.items[i];
        if (x.unfinished.wraps > l.keep and x.flow.gone and x.flow.moved == null and x.flow.unset == null) {
            x.flow.gone = false;
            x.flow.gone_if = null;
            x.flow.given = l.end.at;
        }
    };
    var own = liveCount(c.flow.notes.items, l.path);
    var k = c.flow.notes.items.len;
    while (k > 0) {
        k -= 1;
        const n = &c.flow.notes.items[k];
        if (n.ended != null or !l.path.holds(n.path)) continue;
        if (n.kind == .variant) {
            n.ended = l.end;
        } else if (!n.path.eql(l.path)) {
            if (n.kind == .narrowed or n.kind == .null_here) n.ended = l.end;
        } else if (n.kind == .narrowed and own > l.keep) {
            n.ended = l.end;
            own -= 1;
        } else if (n.kind == .null_here and l.keep == 0) {
            n.ended = l.end;
        }
    }
}
