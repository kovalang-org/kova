//! Conditions and match: conditions, `if` chains, `match` and its patterns, coverage.

const std = @import("std");
const handedCall = @import("views.zig").handedCall;
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Matched = @import("../checker.zig").Checker.Matched;
const After = @import("flow.zig").After;
const Cond = @import("flow.zig").Cond;
const State = @import("flow.zig").State;
const Tested = @import("flow.zig").Tested;
const Tests = @import("flow.zig").Tests;
const TestRoot = @import("flow.zig").CheckerState.TestRoot;
const Unset = @import("flow.zig").Unset;
const guardJoin = @import("flow.zig").guardJoin;
const guardOf = @import("flow.zig").guardOf;
const assignsInExpr = @import("flow.zig").assignsInExpr;
const signalNamed = @import("habits/time.zig").signalNamed;
const exampleType = @import("helpers.zig").exampleType;
const needsContext = @import("helpers.zig").needsContext;
const Nearest = @import("helpers.zig").Nearest;
const stripParens = @import("helpers.zig").stripParens;
const callFree = @import("helpers.zig").callFree;
const isOneOf = @import("helpers.zig").isOneOf;
const handlePointer = @import("helpers.zig").handlePointer;
const holdsPointer = @import("helpers.zig").holdsPointer;
const literalValue = @import("loops.zig").literalValue;
const reach = @import("moves.zig").reach;
const Record = @import("tables.zig").Record;
const writtenIn = @import("tables.zig").writtenIn;
const TypeInfo = @import("types.zig").TypeInfo;
const typeArgsText = @import("types.zig").typeArgsText;
const How = @import("views.zig").How;
const Within = @import("views.zig").Within;
const withoutTemps = @import("views.zig").withoutTemps;
const seesType = @import("written_types.zig").seesType;
const writeNames = @import("written_types.zig").writeNames;

/// What `Checker` holds about the `match` being checked: `c.match`.
pub const CheckerState = struct {
    in_arm: bool = false,
    /// The arms of a `match` that can never match, by the offset of their pattern. They
    /// don't count towards whether every path returns or leaves (see `leaves`).
    dead_arms: std.ArrayList(u32) = .empty,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .in_arm = .unchanged, // each arm restores it (`branches`)
        .dead_arms = .grown,
    };
};

/// The values the arms of a `match` cover so far: disjoint spans in increasing order, each
/// with the line of the arm that covers it first.
const Coverage = struct {
    pieces: std.ArrayList(Piece) = .empty,

    pub const Piece = struct { values: C.Values, line: u32 };

    /// What `add` finds of an arm's values: those no earlier arm covers, and those
    /// earlier arms cover, each with the line of the arm that covers it. Both are in
    /// increasing order, and `new` is the fewest spans.
    const Added = struct {
        new: []C.Values,
        shared: []Piece,

        /// The lines of the arms in `shared`, each once, in increasing order.
        fn lines(a: Added, arena: Allocator) ![]u32 {
            var out: std.ArrayList(u32) = .empty;
            for (a.shared) |p| if (std.mem.indexOfScalar(u32, out.items, p.line) == null) try out.append(arena, p.line);
            std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
            return out.items;
        }
    };

    /// Adds the values of `v` that no earlier arm covers, for the arm on `line`.
    pub fn add(cov: *Coverage, arena: Allocator, v: C.Values, line: u32) !Added {
        var gaps: std.ArrayList(C.Values) = .empty;
        var shared: std.ArrayList(Piece) = .empty;
        var next = v.min;
        for (cov.pieces.items) |p| {
            if (next > v.max or p.values.min > v.max) break;
            if (p.values.max < next) continue;
            if (p.values.min > next) try gaps.append(arena, .{ .min = next, .max = p.values.min - 1 });
            try shared.append(arena, .{ .values = .{ .min = @max(next, p.values.min), .max = @min(v.max, p.values.max) }, .line = p.line });
            next = p.values.max + 1;
        }
        if (next <= v.max) try gaps.append(arena, .{ .min = next, .max = v.max });
        for (gaps.items) |g| try cov.pieces.append(arena, .{ .values = g, .line = line });
        std.mem.sort(Piece, cov.pieces.items, {}, struct {
            pub fn lessThan(_: void, a: Piece, b: Piece) bool {
                return a.values.min < b.values.min;
            }
        }.lessThan);
        return .{ .new = gaps.items, .shared = shared.items };
    }

    /// The values of `all` that no arm covers, as the fewest spans, in increasing order.
    fn missing(cov: Coverage, arena: Allocator, all: C.Values) ![]C.Values {
        var out: std.ArrayList(C.Values) = .empty;
        var next = all.min;
        for (cov.pieces.items) |p| {
            if (p.values.min > next) try out.append(arena, .{ .min = next, .max = p.values.min - 1 });
            next = p.values.max + 1;
        }
        if (next <= all.max) try out.append(arena, .{ .min = next, .max = all.max });
        return out.items;
    }
};

test "coverage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cov: Coverage = .{};
    try std.testing.expectEqual(0, (try cov.add(a, .{ .min = 10, .max = 20 }, 1)).shared.len);
    try std.testing.expectEqual(0, (try cov.add(a, .{ .min = 30, .max = 30 }, 2)).shared.len);
    // Partly covered: the new values are added, and the shared ones given.
    const part = try cov.add(a, .{ .min = 15, .max = 25 }, 3);
    try std.testing.expectEqualSlices(C.Values, &.{.{ .min = 21, .max = 25 }}, part.new);
    try std.testing.expectEqual(1, part.shared.len);
    try std.testing.expectEqual(Coverage.Piece{ .values = .{ .min = 15, .max = 20 }, .line = 1 }, part.shared[0]);
    const inside = try cov.add(a, .{ .min = 12, .max = 14 }, 4);
    try std.testing.expectEqual(0, inside.new.len);
    try std.testing.expectEqualSlices(u32, &.{1}, try inside.lines(a));
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, try (try cov.add(a, .{ .min = 18, .max = 22 }, 5)).lines(a));
    // A range around a covered value: the values on each side are new.
    const around = try cov.add(a, .{ .min = 28, .max = 32 }, 6);
    try std.testing.expectEqualSlices(C.Values, &.{ .{ .min = 28, .max = 29 }, .{ .min = 31, .max = 32 } }, around.new);
    const gaps = try cov.missing(a, .{ .min = 0, .max = 255 });
    try std.testing.expectEqual(3, gaps.len);
    try std.testing.expectEqual(C.Values{ .min = 0, .max = 9 }, gaps[0]);
    try std.testing.expectEqual(C.Values{ .min = 26, .max = 27 }, gaps[1]);
    try std.testing.expectEqual(C.Values{ .min = 33, .max = 255 }, gaps[2]);
}

const FallOff = struct {
    at: u32,
    kind: enum {
        /// The `}` at `at` ends a block.
        block_end,
        /// The arm of a `match` whose pattern is at `at` ends.
        arm_end,
        /// No condition of the `if` at `at` holds.
        no_else,
        /// The loop at `at` ends when its condition or range does.
        loop_ends,
        /// A `break` leaves the endless loop at `at`.
        loop_breaks,
    },
};

/// Where a path through a block reaches its end without a `return`: the `}` at `end`, the
/// `}` of an inner block, an `if` with no `else`, or a loop that can end. Null if every path
/// leaves: when a statement of the block always leaves (see `leaves`). The code after such a
/// statement can't be reached, and has a warning of its own. An arm of a `match` whose
/// pattern is in `dead_arms` never matches, and doesn't count.
pub fn fallOff(dead_arms: []const u32, stmts: []const ast.Stmt, end: u32) ?FallOff {
    for (stmts) |s| if (leaves(dead_arms, s) != null) return null;
    if (stmts.len > 0) switch (stmts[stmts.len - 1]) {
        // A line the parser couldn't read may have been a `return`.
        .expr => |e| if (e.kind == .bad) {
            return null;
        } else if (ast.Choice.of(e)) |choice| {
            if (!choice.complete()) return .{ .at = e.start, .kind = .no_else };
            for (0..choice.len()) |k| {
                if (!armLive(dead_arms, choice, k)) continue;
                const b = choice.block(k);
                const f = fallOff(dead_arms, b.stmts, b.end) orelse continue;
                // An arm is reported at its pattern: one not in braces has no `}`.
                if (choice == .match and f.kind == .block_end and f.at == b.end) return .{ .at = choice.match.arms[k].patterns[0].start, .kind = .arm_end };
                return f;
            }
        },
        .@"for" => |f| return .{ .at = f.start, .kind = if (f.header == .endless and f.pull() == null) .loop_breaks else .loop_ends },
        .unsafe => |u| return fallOff(dead_arms, u.body.stmts, u.body.end),
        .taskgroup => |g| return fallOff(dead_arms, g.body.stmts, g.body.end),
        .lock => |l| return fallOff(dead_arms, l.body.stmts, l.body.end),
        .hold => |h| return fallOff(dead_arms, h.body.stmts, h.body.end),
        else => {},
    };
    return .{ .at = end, .kind = .block_end };
}

/// A statement after which nothing in its block runs.
pub const Leave = struct {
    at: u32,
    kind: enum { @"return", @"break", @"continue", panic, loop, @"if", match },
};

/// Whether `s` always leaves its block: a `return`, `break`, `continue` or `panic`, a `for { }` that
/// no `break` of its own leaves, or an `if` with an `else` or a `match` whose every block
/// that can run has a statement that leaves. `dead_arms` is as for `fallOff`.
pub fn leaves(dead_arms: []const u32, s: ast.Stmt) ?Leave {
    switch (s) {
        .ret => |r| return .{ .at = r.start, .kind = .@"return" },
        .@"break" => |at| return .{ .at = at, .kind = .@"break" },
        .@"continue" => |at| return .{ .at = at, .kind = .@"continue" },
        .panic => |p| return .{ .at = p.start, .kind = .panic },
        .@"for" => |f| if (f.header == .endless and f.pull() == null and !f.has_break) return .{ .at = f.start, .kind = .loop },
        .expr => |e| if (ast.Choice.of(e)) |choice| {
            if (!choice.complete() or choice.len() == 0) return null;
            for (0..choice.len()) |k| {
                if (!armLive(dead_arms, choice, k)) continue;
                for (choice.block(k).stmts) |inner| {
                    if (leaves(dead_arms, inner) != null) break;
                } else return null;
            }
            return .{ .at = e.start, .kind = if (choice == .@"if") .@"if" else .match };
        },
        .unsafe => |u| for (u.body.stmts) |inner| if (leaves(dead_arms, inner)) |l| return l,
        .taskgroup => |g| for (g.body.stmts) |inner| if (leaves(dead_arms, inner)) |l| return l,
        .lock => |k| for (k.body.stmts) |inner| if (leaves(dead_arms, inner)) |l| return l,
        .hold => |h| for (h.body.stmts) |inner| if (leaves(dead_arms, inner)) |l| return l,
        .local, .assign, .debug_print, .yield => {},
    }
    return null;
}

/// Whether block `k` of `choice` can run: any block of an `if`, and an arm of a `match`
/// whose pattern is not in `dead_arms`.
fn armLive(dead_arms: []const u32, choice: ast.Choice, k: usize) bool {
    if (choice != .match) return true;
    return std.mem.indexOfScalar(u32, dead_arms, choice.match.arms[k].patterns[0].start) == null;
}

/// The offset where a statement starts.
pub fn stmtStart(s: ast.Stmt) u32 {
    return switch (s) {
        .local => |l| l.start,
        .assign => |a| a.target.start,
        .ret => |r| r.start,
        .yield => |y| y.start,
        .expr => |e| e.start,
        .@"for" => |f| f.start,
        .@"break", .@"continue" => |at| at,
        .panic => |p| p.start,
        .debug_print => |d| d.start,
        .unsafe => |u| u.start,
        .taskgroup => |g| g.start,
        .lock => |l| l.start,
        .hold => |h| h.start,
    };
}

/// Checks the condition of an `if`, an `else if`, or a `for cond`.
pub fn condition(c: *Checker, cond: *const ast.Expr, of: TestRoot.Head) !Cond {
    const kind: enum { @"if", @"for" } = switch (of) {
        .value => unreachable,
        .@"if" => .@"if",
        .loop => .@"for",
    };
    var checked = try c.testOf(cond, of);
    const v = checked.value;
    checked.tests.guard = guardOf(c, v);
    if (v.type == .err or v.type == .bool) return checked;
    if (v.type.isMask()) {
        try c.lanesNotBool(cond, v.type, switch (kind) {
            .@"if" => "an `if` condition is a `bool`",
            .@"for" => "a `for` condition is a `bool`",
        }, switch (kind) {
            .@"if" => .{ "if ", " {" },
            .@"for" => .{ "for ", " {" },
        });
        return .{ .value = c.err_expr, .tests = checked.tests };
    }
    const t = try c.tn(v.type);
    const x = try c.boolOf(cond, v.type);
    // Python's `if s:` and JavaScript's `if (s)` of text or a list: whether it isn't empty.
    if (try c.emptyTest(cond, v.type, false)) |test_| {
        try c.reportEdit(cond.start, "condition-type", switch (kind) {
            .@"if" => try c.print("an `if` condition is a `bool`, not {f}: {f} is tested for empty by its length", .{ diag.an(t), diag.an(t) }),
            .@"for" => try c.print("a `for` condition is a `bool`, not {f}: {f} is tested for empty by its length", .{ diag.an(t), diag.an(t) }),
        }, .of(cond, test_));
        return .{ .value = c.err_expr, .tests = checked.tests };
    }
    try c.report(cond.start, "condition-type", switch (kind) {
        .@"if" => try c.print("an `if` condition is a `bool`, not {f}", .{diag.an(t)}),
        .@"for" => try c.print("a `for` condition is a `bool`, not {f}", .{diag.an(t)}),
    }, switch (kind) {
        .@"if" => try c.print("compare it, as in `if {s} {{`", .{x}),
        .@"for" => try c.print("compare it, as in `for {s} {{`", .{x}),
    });
    return .{ .value = c.err_expr, .tests = checked.tests };
}

/// What an `if` or a `match` checks besides its blocks: the conditions of an `if`, each
/// before its block, or the value a `match` is on and its patterns, before any block.
const Head = union(enum) {
    @"if": []*C.Expr,
    match: MatchParts,

    /// Whether block `k` can run: an arm of a `match` that never matches can't.
    fn live(h: Head, k: usize) bool {
        if (h != .match) return true;
        return if (k < h.match.reachable.len) h.match.reachable[k] else true;
    }
};

/// The value and the patterns of a `match`, checked.
const MatchParts = struct {
    /// Null after an error in the value or a pattern: the blocks are still checked,
    /// and the `match` is not built.
    checked: ?MatchHead,
    reachable: []const bool = &.{},
    habit: bool = false,
    /// On an optional, what each arm shows of it: null in a `null` arm, not null in an arm
    /// of its values; null for an arm that groups both.
    tests: []const ?Tests = &.{},
    /// On an enum, the variant each arm narrows its subject to: that of its sole pattern,
    /// whatever the other arms' patterns, else null.
    narrows: []const ?u32 = &.{},
};

const MatchHead = struct {
    subject: *C.Expr,
    alternatives: []const []const Arm,
    /// In a `match` on a `String`, the bytes of string `i`, which value `i` stands for.
    strings: []const []const u8,
    /// On an optional, the value matched, of which `subject` is what it holds.
    optional: ?*C.Expr = null,

    /// What an arm matches: a span of values, a variant being its number, a string
    /// being its place in `strings`, anything but null, for `_`, or null. An arm that can
    /// never match is `dead`, and has had its warning.
    const Arm = union(enum) { values: C.Values, wildcard, null, dead };
};

/// Check the conditions or patterns of a selection statement.
fn head(c: *Checker, e: *const ast.Expr) !Head {
    return switch (e.kind) {
        .@"if" => |i| .{ .@"if" = try c.arena.alloc(*C.Expr, i.branches.len) },
        .match => .{ .match = try matchHead(c, e) },
        else => unreachable,
    };
}

/// Checks what runs before block `k` of `e`, after the conditions before it: the
/// condition of an `if` or `else if`. Returns what it shows.
fn beforeBlock(c: *Checker, e: *const ast.Expr, h: Head, k: usize) !?Tests {
    if (h != .@"if" or k >= h.@"if".len) return null;
    const cond = try condition(c, e.kind.@"if".branches[k].cond, .{ .@"if" = .{ .e = e, .k = k } });
    h.@"if"[k] = cond.value;
    return cond.tests;
}

fn startBlock(c: *Checker, h: Head, k: usize) bool {
    const was_unreachable = c.unreachable_code;
    if (!h.live(k)) {
        c.flow.dead = true;
        c.unreachable_code = true;
    }
    return was_unreachable;
}

/// Checks an `if` or a `match` on a line of its own. Its blocks give no value. Returns
/// null after an error in a `match`.
pub fn choiceStmt(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    const choice = ast.Choice.of(e).?;
    const h = try head(c, e);
    if (h == .match and h.match.habit) return null;
    const blocks = try c.arena.alloc(C.Block, choice.len());
    // Each block starts from the state after its condition, and the code after the
    // `if` or `match` from any block's end, or from the last condition when there is no
    // `else`.
    const start = try c.save();
    const block_ends = try c.arena.alloc(State, choice.len());
    var br = try c.branches(After.of(e));
    var first: ?Tests = null;
    for (blocks, block_ends, 0..) |*b, *end, k| {
        const tests = try beforeBlock(c, e, h, k);
        if (k == 0) first = tests;
        const before = try c.save();
        const was_unreachable = startBlock(c, h, k);
        try c.blockStart(&br, tests);
        if (tests) |t| c.holdsNone(t, true, null);
        const scope = c.locals.items.len;
        const outer = c.block_start;
        c.block_start = scope;
        if (h == .match and k < h.match.tests.len) if (h.match.tests[k]) |t| try c.enter(t, true);
        if (h == .match) try narrowArm(c, e, h.match, k);
        if (h == .match) try refusedBindings(c, e.kind.match.arms[k]);
        var out: std.ArrayList(C.Stmt) = .empty;
        const in_match_arm = c.match.in_arm;
        c.match.in_arm = in_match_arm or h == .match;
        _ = try c.statements(choice.block(k).stmts, &out);
        c.match.in_arm = in_match_arm;
        b.* = .{ .stmts = out.items, .end = c.loc(choice.block(k).end) };
        try c.unfinished(scope, choice.block(k).end, .end);
        c.closeScope(scope);
        c.block_start = outer;
        end.* = try c.save();
        try c.blockEnd(&br, tests);
        c.restore(before);
        if (tests) |t| c.holdsNone(t, false, null);
        c.unreachable_code = was_unreachable;
    }
    const falls = !choice.complete() and !c.flow.dead;
    try choiceEnd(c, e, h, start, block_ends, first);
    try c.branchesEnd(&br, falls);
    return switch (h) {
        .@"if" => |conds| .{ .@"if" = .{ .conds = conds, .blocks = blocks } },
        .match => |m| .{ .match = try matchOf(c, m.checked orelse return null, blocks) },
    };
}

/// Declares the names the arm's patterns would bind in another language, as `w` and `h`
/// of Rust's `Shape.Rect(w, h)` or Rust's catch-all `n`: no pattern binds a name, so the
/// pattern has had its error, and each is a local with an error type, whose uses in the
/// arm add none. Any other name in the arm is checked as ever. A name declared before,
/// or a constant, keeps its meaning.
fn refusedBindings(c: *Checker, arm: ast.Match.Arm) !void {
    for (arm.patterns) |p| if (p.kind == .value) try wouldBind(c, p.kind.value);
}

fn wouldBind(c: *Checker, e: *const ast.Expr) !void {
    const x = stripParens(e);
    switch (x.kind) {
        // A path, as `c::EAGAIN`, names what a module declares.
        .name => |n| if (!std.mem.eql(u8, n, "_") and std.mem.indexOf(u8, n, "::") == null and !ast.isTypeShaped(n) and c.findLocal(n) == null and c.findConst(n) == null) {
            try c.appendLocal(.{ .name = n, .type = .err, .start = x.start, .line = c.lineOf(x.start), .mutable = true, .param = false, .discard = true, .block_start = c.block_start });
        },
        .call => |call| for (call.args) |a| try wouldBind(c, a),
        .method_call => |call| for (call.args) |a| try wouldBind(c, a),
        .struct_lit => |lit| for (lit.fields) |f| try wouldBind(c, f.value),
        .tuple, .array_lit => |xs| for (xs) |a| try wouldBind(c, a),
        else => {},
    }
}

/// Notes that arm `k` of the match `e` narrows its subject to one variant, when it does.
fn narrowArm(c: *Checker, e: *const ast.Expr, parts: MatchParts, k: usize) !void {
    if (k >= parts.narrows.len) return;
    const index = parts.narrows[k] orelse return;
    const path = (try c.pathOf(e.kind.match.subject)).narrowable();
    const arm = try c.arena.create(C.VariantArm);
    arm.* = .{ .index = index };
    try c.flow.notes.append(c.arena, .{ .kind = .variant, .variant = arm, .path = path, .test_ = e, .by = .matched });
}

/// `first` is what the first condition of an `if` shows.
fn choiceEnd(c: *Checker, e: *const ast.Expr, h: Head, start: State, block_ends: []const State, first: ?Tests) !void {
    const choice = ast.Choice.of(e).?;
    var after: ?State = null;
    const fails = try c.save();
    for (block_ends, 0..) |end, k| {
        if (!h.live(k)) continue;
        const why: Unset = switch (choice) {
            .@"if" => .{ .why = .block, .at = choice.block(k).start },
            .match => |m| blk: {
                const ps = m.arms[k].patterns;
                break :blk .{ .why = .arm, .at = ps[0].start, .span = .{ ps[0].start, ps[ps.len - 1].end } };
            },
        };
        after = try c.arrive(after, start, end, why);
    }
    if (!choice.complete()) after = try c.arrive(after, start, fails, .{ .why = .no_else, .at = e.start, .conds = e.kind.@"if".branches.len });
    const a = after orelse return;
    const settled = try c.settle(start, a);
    // A guard's one block against the path where it fails (see `flow.guardJoin`).
    const one = h == .@"if" and h.@"if".len == 1;
    c.restore(if (one and first != null) try guardJoin(c, first.?, block_ends[0], if (choice.complete()) block_ends[1] else fails, settled) else settled);
}

/// The checked `match` of a head without errors: the arms that can match, with the last
/// of them as the one that runs when no other does.
fn matchOf(c: *Checker, h: MatchHead, blocks: []C.Block) !C.Match {
    var values: std.ArrayList(C.Values) = .empty;
    var arms: std.ArrayList(u32) = .empty;
    var live: std.ArrayList(C.Block) = .empty;
    var null_block: ?C.Block = null;
    for (h.alternatives, blocks) |alternatives, arm_block| {
        // An arm's block appears once, however many of its values can match.
        var index: ?u32 = null;
        for (alternatives) |a| {
            if (a == .dead) continue;
            if (a == .null) {
                null_block = arm_block;
                continue;
            }
            if (index == null) {
                index = @intCast(live.items.len);
                try live.append(c.arena, arm_block);
            }
            if (a == .values) {
                try values.append(c.arena, a.values);
                try arms.append(c.arena, index.?);
            }
        }
    }
    return .{ .subject = h.optional orelse h.subject, .values = values.items, .arms = arms.items, .blocks = live.items, .strings = h.strings, .null_block = null_block };
}

/// Checks the value a `match` is on and the patterns of its arms, and that the arms
/// cover every value, and that no two arms share a value. Warns about an arm that can
/// never match: one after `_`, or a `_` once every value is covered. Gives no checked
/// head after an error, which it has reported. A range with a bound left out is
/// reported even when the arms are not checked.
///
/// A `match` is on a number, an enum, whose variant `i` is the number `i`, or a
/// `String`, whose `i`th distinct string in the patterns is the number `i`, so the arms
/// of each choose among a span of numbers, and one check covers all three.
fn matchHead(c: *Checker, e: *const ast.Expr) !MatchParts {
    const m = e.kind.match;
    for (m.arms) |arm| for (arm.patterns) |pat| try rejectPatternOwn(c, pat);
    return matchArms(c, e);
}

/// The body walk skips patterns. Check each pattern's expressions here, before stripping
/// wrappers or deciding whether the subject can be matched. One fix removes all its `own`s.
fn rejectPatternOwn(c: *Checker, pat: ast.Pattern) !void {
    const Owns = struct {
        c: *Checker,
        cuts: std.ArrayList(diag.Piece) = .empty,

        pub fn expr(w: *@This(), x: *const ast.Expr) error{OutOfMemory}!void {
            const file = w.c.src.text;
            // Recovery can also read `move` and `consume` arguments as `.give`.
            if (x.kind == .give and std.mem.startsWith(u8, file[x.start..], "own")) {
                var end = x.start + @as(u32, "own".len);
                // Leave comments and line breaks between the word and its operand alone.
                while (end < x.kind.give.start and (file[end] == ' ' or file[end] == '\t')) end += 1;
                try w.cuts.append(w.c.arena, .{ .start = x.start, .end = end, .text = "" });
            }
            try x.children(w);
        }
    };
    var owns: Owns = .{ .c = c };
    try ast.walk(pat.kind, &owns);
    const cuts = owns.cuts.items;
    if (cuts.len == 0) return;
    const first = cuts[0];
    var fix = try c.fixOf(.{ .start = first.start, .end = first.end, .text = "", .also = cuts[1..] });
    fix.text = if (cuts.len == 1) "remove `own` from the pattern" else "remove every `own` from the pattern";
    try c.reportFix(first.start, "own-pattern", "`own` is not a pattern word: a pattern matches a value, but doesn't take it", fix);
}

/// The offset of the start of the line `at` is on.
fn lineStart(file: []const u8, at: u32) u32 {
    return if (std.mem.lastIndexOfScalar(u8, file[0..at], '\n')) |i| @intCast(i + 1) else 0;
}

fn bracedArm(file: []const u8, body: ast.Block) bool {
    return body.start < file.len and file[body.start] == '{';
}

fn armBodyEnd(file: []const u8, body: ast.Block) u32 {
    // An unterminated block ends at EOF, with no closing token to include.
    return body.end + @as(u32, @intFromBool(bracedArm(file, body) and body.end < file.len));
}

/// Whether `e`, the `match` on `x`, an optional of type `t`, is one that is built: on an
/// optional of what a `match` works on. Reports it if not.
fn optionalSubject(c: *Checker, e: *const ast.Expr, t: Type, x: []const u8) !bool {
    const m = e.kind.match;
    const ty = try c.tn(t);
    if (t.item().isOptional()) {
        // Its `null` arm couldn't say which level it takes.
        try c.report(e.start, "not-built", try c.print("`{s}` is {f}, and a `match` on an optional of an optional is not built: its `null` arm couldn't say which null it takes", .{ x, diag.an(ty) }), try c.guardFix(m.subject, .{ "write `match ", " {`, whose `null` arm takes the inner null" }));
        return false;
    }
    if (!matchable(c, t.item())) {
        try c.report(e.start, "match-type", try c.print("`{s}` is {f}, and a `match` works on an enum, an integer or a `String`, or an optional of one", .{ x, diag.an(ty) }), try c.print("compare it with `if`, as in `if {s} == null {{` … `}} else if …`", .{x}));
        return false;
    }
    return true;
}

/// `x` when `e` is `x.error`, the error of a `T!E`.
pub fn errorOf(e: *const ast.Expr) ?*const ast.Expr {
    const s = stripParens(e);
    return if (s.kind == .field and std.mem.eql(u8, s.kind.field.name.text, "error")) s.kind.field.object else null;
}

/// The fix of `e`, a `match` whose subject is always null here: the body of its `null`
/// arm in its place, at the `match`'s depth, or nothing for an empty arm.
pub fn nullArmInPlace(c: *Checker, e: *const ast.Expr) !Checker.Fix {
    const words: Checker.Fix = .{ .text = "write the `null` arm's body in place of the `match`" };
    const file = c.src.text;
    const arm = nullArm(e.kind.match) orelse return words;
    const at = spanLines(file, e.start, e.end) orelse return words;
    if (arm.guard != null) return words;
    const body = arm.body;
    if (bracedArm(file, body)) {
        if (blank(file[body.start + 1 .. body.end])) return .{ .text = "remove the `match`", .edit = try linesGone(c, at.from, at.to) orelse &.{} };
        return blockInPlace(c, words.text, e, body);
    }
    const arm_line = spanLines(file, arm.patterns[0].start, body.end) orelse return words;
    const end = if (leaving(c, body) != null) blockRest(file, at.to, indentOf(file[at.from..])) else at.to;
    const indent = file[at.from..e.start];
    const note = if (at.note) |n| try c.print("{s}{s}", .{ indent, file[n..at.to] }) else "";
    const replacement = try c.print("{s}{s}{s}", .{ indent, file[body.start..arm_line.to], note });
    return .{ .text = words.text, .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = at.from, .end = end, .text = replacement }}) };
}

/// The fix of a whole condition, the one `of` says, that is always `holds`: the `if` or
/// the loop removed, or the block that always runs in its place; in words where that is no
/// sure edit. Its pieces only remove code or move lines out, so what lies in a piece is what
/// the edit removes.
pub fn constantCondition(c: *Checker, of: TestRoot.Head, holds: bool) !Checker.Fix {
    const file = c.src.text;
    switch (of) {
        .value => unreachable,
        .loop => |f| {
            if (holds) return .{ .text = "this condition never ends the loop: test what the loop changes, or, if a `break` or a `return` ends it, write `for {`" };
            const words = "remove the loop, which never runs a pass";
            return .{ .text = words, .edit = try statementGone(c, f.start, f.body.end + 1) orelse &.{} };
        },
        .@"if" => |at| {
            const i = at.e.kind.@"if";
            const k = at.k;
            const later = k + 1 < i.branches.len or i.else_block != null;
            if (k > 0) {
                const block = i.branches[k].block;
                if (!holds) return .{ .text = "remove this `else if` and its block", .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = i.branches[k - 1].block.end + 1, .end = block.end + 1, .text = "" }}) };
                // `else if cond {` becomes `else {`, and what follows its block goes.
                var pieces: std.ArrayList(diag.Piece) = .empty;
                try pieces.append(c.arena, .{ .start = ifKeyword(file, i.branches[k].cond), .end = block.start, .text = "" });
                if (later) try pieces.append(c.arena, .{ .start = block.end + 1, .end = at.e.end, .text = "" });
                const words = try c.print("write `else` in place of `else if {s}`{s}", .{ try c.text(i.branches[k].cond), if (later) ", and remove the blocks after it, which never run" else "" });
                // Where every block left leaves, so does the `if`, and the code after it can't run.
                for (i.branches[0 .. k + 1]) |br| if (leaving(c, br.block) == null) return .{ .text = words, .edit = pieces.items };
                const lines = spanLines(file, at.e.start, at.e.end) orelse return .{ .text = words, .edit = pieces.items };
                const end = blockRest(file, lines.to, indentOf(file[lines.from..]));
                if (end == lines.to) return .{ .text = words, .edit = pieces.items };
                try pieces.append(c.arena, .{ .start = lines.to, .end = end, .text = "" });
                return .{ .text = try c.print("{s}, and remove the code after the `if`, which can't run once every block leaves", .{words}), .edit = pieces.items };
            }
            if (!holds and i.branches.len > 1)
                return .{ .text = "remove the `if` and its block, so that the `else if` after it is the `if`", .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = at.e.start, .end = ifKeyword(file, i.branches[1].cond), .text = "" }}) };
            // The block that always runs in place of the `if`, or the `if` removed.
            const runs = if (holds) i.branches[0].block else i.else_block orelse return .{ .text = "remove the `if`", .edit = try statementGone(c, at.e.start, at.e.end) orelse &.{} };
            if (std.mem.trim(u8, file[runs.start + 1 .. runs.end], " \n").len == 0) return .{ .text = "remove the `if`", .edit = try statementGone(c, at.e.start, at.e.end) orelse &.{} };
            const words = if (!holds) "write the `else` block's body in place of the `if`" else if (later) "write the `if` block's body in place of the whole `if`" else "write the `if` block's body in place of the `if`";
            return blockInPlace(c, words, at.e, runs);
        },
    }
}

/// The `if` or `else if` keyword's `if` before `cond`.
fn ifKeyword(file: []const u8, cond: *const ast.Expr) u32 {
    return @intCast(std.mem.lastIndexOf(u8, file[0..cond.start], "if").?);
}

/// The lines of a statement from `start` to `end`: from the start of its line to the end of
/// its last, and a comment after it there. Null where it doesn't start its line or code
/// follows it.
fn spanLines(file: []const u8, start: u32, end: u32) ?struct { from: u32, to: u32, note: ?u32 } {
    const from = lineStart(file, start);
    if (!blank(file[from..start])) return null;
    const to = lineEnd(file, end);
    const rest = std.mem.trim(u8, file[end..to], " \n");
    if (rest.len != 0 and !std.mem.startsWith(u8, rest, "//")) return null;
    return .{ .from = from, .to = to, .note = if (rest.len != 0) @intCast(std.mem.indexOfPos(u8, file, end, "//").?) else null };
}

/// The edit that removes the statement from `start` to `end`, a comment after it on its
/// line included (see `linesGone`).
fn statementGone(c: *Checker, start: u32, end: u32) !?[]const diag.Piece {
    const at = spanLines(c.src.text, start, end) orelse return null;
    return linesGone(c, at.from, at.to);
}

/// The edit that removes the statement on the lines [from, to), as the formatter would
/// leave it: a block it leaves empty as `{}`, and one blank
/// line where it stood between two. Null where it is alone in a block that isn't between
/// `{` and `}` on lines of their own.
fn linesGone(c: *Checker, from: u32, to: u32) !?[]const diag.Piece {
    const file = c.src.text;
    const depth = indentOf(file[from..]);
    const before = codeLine(file, from, .back);
    const after = codeLine(file, to, .forward);
    if (indentOf(before) < depth and indentOf(after) < depth) {
        const opener = std.mem.trimEnd(u8, before, " ");
        if (!std.mem.endsWith(u8, opener, "{") or !std.mem.startsWith(u8, std.mem.trimStart(u8, after, " "), "}")) return null;
        const open: u32 = @intCast(@intFromPtr(opener.ptr) - @intFromPtr(file.ptr) + opener.len);
        const close: u32 = @intCast(@intFromPtr(after.ptr) - @intFromPtr(file.ptr) + indentOf(after));
        if (blank(file[open..from]) and blank(file[to..close])) return try c.arena.dupe(diag.Piece, &.{.{ .start = open, .end = close, .text = "" }});
    }
    // The blank lines on either side go too, but for one between two lines of code.
    var a = from;
    var b = to;
    while (a > 0 and blank(file[lineStart(file, a - 1)..a])) a = lineStart(file, a - 1);
    while (b < file.len and blank(file[b..lineEnd(file, b)])) b = lineEnd(file, b);
    const above = if (a == 0) "" else std.mem.trim(u8, file[lineStart(file, a - 1)..a], " \n");
    const below = std.mem.trim(u8, file[b..lineEnd(file, b)], " \n");
    const one = (a != from or b != to) and !std.mem.endsWith(u8, above, "{") and !std.mem.endsWith(u8, above, "=>") and !std.mem.startsWith(u8, below, "}");
    return try c.arena.dupe(diag.Piece, &.{.{ .start = a, .end = b, .text = if (one) "\n" else "" }});
}

/// `words`, and the edit that writes the body of `block` in place of `e`, the statement it is
/// a block of (see `inPlace`).
fn blockInPlace(c: *Checker, words: []const u8, e: *const ast.Expr, block: ast.Block) !Checker.Fix {
    const file = c.src.text;
    const at = spanLines(file, e.start, e.end) orelse return .{ .text = words };
    const open_end = lineEnd(file, block.start);
    const after_open = std.mem.trim(u8, file[block.start + 1 .. open_end], " \n");
    if (after_open.len != 0 and !std.mem.startsWith(u8, after_open, "//")) return .{ .text = words };
    const note: ?u32 = if (after_open.len != 0) @intCast(std.mem.indexOfPos(u8, file, block.start, "//").?) else null;
    const close = lineStart(file, block.end);
    if (!blank(file[close..block.end])) return .{ .text = words };
    return inPlace(c, words, block, .{ .from = at.from, .head_note = note, .body_from = open_end, .body_to = close, .tail_note = at.note, .to = at.to });
}

/// Where the lines of a block are, in a statement, for `inPlace`.
const Lines = struct {
    /// The statement's lines.
    from: u32,
    to: u32,
    /// The lines of the block's body.
    body_from: u32,
    body_to: u32,
    /// A comment that ends the line before the body, or the statement's last line.
    head_note: ?u32 = null,
    tail_note: ?u32 = null,
};

/// `words`, and the edit that writes the body of `block`, on the lines `at` says, in place
/// of its statement, each line moved out to the statement's depth: the rest of the statement
/// goes, but for its notes, each kept on a line of its own, before and after the body. A
/// body that ends by leaving, as with `return`, takes what follows the statement in its
/// block with it, which can't be reached then. In words where the body isn't indented under
/// the statement (on its line, or in tabs, which has its own error), or declares a name
/// written elsewhere in the function, which would then meet it, or that code after the
/// statement would run within, which would drop its value later.
fn inPlace(c: *Checker, words: []const u8, block: ast.Block, at: Lines) !Checker.Fix {
    const file = c.src.text;
    const depth = indentOf(file[at.from..]);
    const lead = indentOf(file[at.body_from..at.body_to]);
    if (lead <= depth) return .{ .text = words };
    const exit = leaving(c, block);
    const end = blockRest(file, at.to, depth);
    // A name the body declares would meet the same name written elsewhere in the function,
    // and its value, dropped at the block's `}`, would be dropped after the code that
    // follows the statement, as a `std::Cleanup` type's `cleanup` shows.
    const text = c.statement.text;
    for (block.stmts) |st| if (st == .local) {
        if (exit == null and end != at.to) return .{ .text = words };
        if (text.len == 0) continue;
        const base = @intFromPtr(text.ptr) - @intFromPtr(file.ptr);
        const name = st.local.name.text;
        if (writtenIn(text[0 .. at.body_from - base], name) or writtenIn(text[at.body_to - base ..], name)) return .{ .text = words };
    };
    const indent = file[at.from..][0..depth];
    var pieces: std.ArrayList(diag.Piece) = .empty;
    try pieces.append(c.arena, .{ .start = at.from, .end = at.head_note orelse at.body_from, .text = if (at.head_note != null) indent else "" });
    var k = at.body_from;
    while (k < at.body_to) : (k = lineEnd(file, k)) {
        const line = file[k..lineEnd(file, k)];
        const cut = if (blank(line)) indentOf(line) else @min(indentOf(line), lead - depth);
        if (cut > 0) try pieces.append(c.arena, .{ .start = k, .end = @intCast(k + cut), .text = "" });
    }
    try pieces.append(c.arena, .{ .start = at.body_to, .end = at.tail_note orelse at.to, .text = if (at.tail_note != null) indent else "" });
    const l = exit orelse return .{ .text = words, .edit = pieces.items };
    if (end == at.to) return .{ .text = words, .edit = pieces.items };
    try pieces.append(c.arena, .{ .start = at.to, .end = end, .text = "" });
    const how = switch (l.kind) {
        .@"return", .@"break", .@"continue", .panic => try c.print("after its `{s}`", .{@tagName(l.kind)}),
        .loop => "after its loop, which no `break` leaves",
        .@"if" => "once every block of its `if` leaves",
        .match => "once every arm of its `match` leaves",
    };
    return .{ .text = try c.print("{s} and of the code after it, which can't run {s}", .{ words, how }), .edit = pieces.items };
}

/// The end of what follows a statement at `depth`, whose lines end at `to`, in its block: up
/// to the block's `}`, or the next arm.
fn blockRest(file: []const u8, to: u32, depth: usize) u32 {
    var end = to;
    while (end < file.len) : (end = lineEnd(file, end)) {
        const line = file[end..lineEnd(file, end)];
        if (!blank(line) and indentOf(line) < depth) break;
    }
    return end;
}

/// The statement that ends `block` by leaving it, as `return`, or an `if` whose every
/// block leaves (see `leaves`).
fn leaving(c: *Checker, block: ast.Block) ?Leave {
    for (block.stmts) |st| if (leaves(c.match.dead_arms.items, st)) |l| return l;
    return null;
}

/// The end of the line `at` is on, past its newline.
fn lineEnd(file: []const u8, at: u32) u32 {
    return if (std.mem.indexOfScalarPos(u8, file, at, '\n')) |i| @intCast(i + 1) else @intCast(file.len);
}

fn blank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \n").len == 0;
}

/// The nearest line before the line starting at `at`, or from `at` on, that holds code,
/// not only blanks or a comment; empty at either end of the file.
fn codeLine(file: []const u8, at: u32, way: enum { back, forward }) []const u8 {
    var k = at;
    while (true) {
        if (way == .back and k == 0 or way == .forward and k >= file.len) return "";
        const start = if (way == .back) lineStart(file, k - 1) else k;
        const end = std.mem.indexOfScalarPos(u8, file, start, '\n') orelse file.len;
        const code = std.mem.trim(u8, file[start..end], " ");
        if (code.len != 0 and !std.mem.startsWith(u8, code, "//")) return file[start..end];
        k = if (way == .back) start else @intCast(@min(end + 1, file.len));
    }
}

fn indentOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " ").len;
}

fn nullArm(m: ast.Match) ?ast.Match.Arm {
    for (m.arms) |a| for (a.patterns) |p| if (isNullPattern(p)) return a;
    return null;
}

/// Whether `m` has two arms of one pattern each, one of them `null` or another word
/// for it, as Rust's `None`, or Rust's `Some(v)` and then `_`, whose `_` is its `None`.
fn nullPair(m: ast.Match) bool {
    if (m.arms.len != 2) return false;
    for (m.arms) |arm| if (arm.patterns.len != 1 or arm.patterns[0].kind != .value) return false;
    const first = stripParens(m.arms[0].patterns[0].kind.value);
    const second = stripParens(m.arms[1].patterns[0].kind.value);
    if (first.kind == .call and std.mem.eql(u8, first.kind.call.callee.text, "Some") and second.kind == .name and std.mem.eql(u8, second.kind.name, "_")) return true;
    for ([_]*const ast.Expr{ first, second }) |p| {
        if (p.kind == .null) return true;
        if (p.kind == .name and isOneOf(p.kind.name, &null_words)) return true;
    }
    return false;
}

/// Other languages' words for `null`, as patterns.
const null_words = [_][]const u8{ "None", "nil", "nullptr" };

fn isNullPattern(p: ast.Pattern) bool {
    return p.kind == .value and stripParens(p.kind.value).kind == .null;
}

/// Checks alternative `n` of `arm` in the `match` `m`, the pattern `null`, on a value
/// that is an `optional`, else of type `t`, which is never null: that is an error, whose
/// fix takes the alternative out.
fn nullPattern(c: *Checker, m: ast.Match, arm: ast.Match.Arm, n: usize, optional: bool, t: Type) !Pattern {
    if (optional) return .null;
    const pat = arm.patterns[n];
    const file = c.src.text;
    const x = try c.text(m.subject);
    const ty = try c.tn(t);
    const message = if (try c.narrowedBy(m.subject)) |note|
        try c.print("`null` is not a pattern of this `match`: `{s}` is {f} here, never null: {s}", .{ x, diag.an(ty), try c.whyNarrowed(note) })
    else
        try c.print("`null` is not a pattern of this `match`: `{s}` is {f}, which is never null", .{ x, diag.an(ty) });
    const span: [2]u32 = if (arm.patterns.len > 1)
        (if (n + 1 < arm.patterns.len) .{ pat.start, arm.patterns[n + 1].start } else .{ arm.patterns[n - 1].end, pat.end })
    else if (m.arms.len > 1) blk: {
        const end = armBodyEnd(file, arm.body);
        if (spanLines(file, pat.start, end)) |lines| break :blk .{ lines.from, lines.to };
        break :blk .{ pat.start, end };
    } else {
        try c.report(pat.start, "type-mismatch", message, "remove the `null` arm");
        return .bad;
    };
    const what = if (arm.patterns.len > 1) "the alternative" else "the arm";
    try c.reportFix(pat.start, "type-mismatch", message, .{ .text = try c.print("remove {s}", .{what}), .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = span[0], .end = span[1], .text = "" }}) });
    return .bad;
}

/// Reports `e`, a `match` on `x`, an optional of type `t`, whose arms cover what it holds
/// but not null. With a `_`, `wildcard`, the fix groups `null` with it.
fn missingNull(c: *Checker, e: *const ast.Expr, wildcard: ?ast.Pattern, arm: ast.Match.Arm, x: []const u8, t: Type) !void {
    const ty = try c.tn(t);
    const w = wildcard orelse return c.report(e.start, "incomplete-match", try c.print("this `match` doesn't cover `null`: `{s}` is {f}, and a `match` on an optional has a `null` arm", .{ x, diag.an(ty) }), "add a `null =>` arm; write `null => {}` if null needs nothing");
    const message = try c.print("this `match` doesn't cover `null`: `{s}` is {f}, and `_` takes every value but null", .{ x, diag.an(ty) });
    const words = "add `null =>` before `_`, or write `null, _ =>` if both can run the same body";
    // Grouping an arbitrary `_` body loses its non-null information, including
    // after the match if the body falls through. Don't guess what null should do.
    if (arm.patterns.len != 1 or arm.body.stmts.len != 1 or !leavesWithLiteral(arm.body.stmts[0]) or
        c.src.lineCol(armBodyEnd(c.src.text, arm.body)).col + "null, ".len > @import("../format.zig").width)
        return c.report(e.start, "incomplete-match", message, words);
    try c.reportFix(e.start, "incomplete-match", message, .{
        .text = words,
        .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = w.start, .end = w.start, .text = "null, " }}),
    });
}

fn leavesWithLiteral(st: ast.Stmt) bool {
    return switch (st) {
        .@"break", .@"continue" => true,
        .ret => |r| if (r.value) |v| switch (v.stripParens().kind) {
            .int, .float, .bool, .char, .span, .string => true,
            else => false,
        } else true,
        else => false,
    };
}

/// Arms after the wildcard are moved together, in their original order. Keep comments
/// between those arms with them, and an end-of-line note with the arm it follows.
fn wildcardLast(c: *Checker, arms: []const ast.Match.Arm) !void {
    const file = c.src.text;
    const first = arms[0].patterns[0].start;
    const next = arms[1].patterns[0].start;
    const last = arms[arms.len - 1];
    const end = armBodyEnd(file, last.body);
    const message = try c.print("`_` must be in the last arm, but the arm on line {d} follows it", .{c.src.lineCol(next).line});
    const words = "move the following arms before the arm with `_`";
    const wildcard_end = armBodyEnd(file, arms[0].body);
    const from = spanLines(file, first, wildcard_end);
    const tail = spanLines(file, next, end);
    const edits: []const diag.Piece = if (from != null and tail != null and from.?.to <= tail.?.from)
        try c.arena.dupe(diag.Piece, &.{.{ .start = from.?.from, .end = tail.?.to, .text = try c.print("{s}{s}", .{ file[from.?.to..tail.?.to], file[from.?.from..from.?.to] }) }})
    else
        try c.arena.dupe(diag.Piece, &.{.{ .start = first, .end = end, .text = try c.print("{s}\n{s}", .{ file[next..end], file[first..wildcard_end] }) }});
    try c.reportFix(next, "wildcard-last", message, .{ .text = words, .edit = edits });
}

fn matchNull(c: *Checker, e: *const ast.Expr) !void {
    const m = e.kind.match;
    const yes = m.arms[0].body;
    const raw_subject = c.source(m.subject);
    const subject = if (m.subject.kind == .binary and m.subject.kind.binary.op == .default)
        try c.print("({s})", .{raw_subject})
    else
        raw_subject;
    const file = c.src.text;
    const yes_empty = std.mem.eql(u8, file[yes.start..armBodyEnd(file, yes)], "{}");
    const words = if (yes_empty)
        try c.print("write `if {s} != null {{ … }}`", .{subject})
    else
        try c.print("write `if {s} == null {{ … }} else {{ … }}`", .{subject});
    const message = "a `match` with only `null` and `_` tests for null, not for any value";
    const text = try armsAsIf(c, e, try c.print("{s} == null", .{subject}), try c.print("{s} != null", .{subject}), &.{}) orelse
        return c.report(e.start, "match-null", message, words);
    try c.reportFix(e.start, "match-null", message, .{ .text = words, .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = e.start, .end = e.end, .text = text }}) });
}

/// `e`, a `match` of two arms, written as an `if` on `test_` with the first arm's body in
/// its block and the second's in its `else`, or, where the first is `{}`, as an `if` on
/// `negated` with the second's alone. Each body is as written, after the `edits` in it,
/// whose offsets are the file's. Null where the `if` can't be laid out.
fn armsAsIf(c: *Checker, e: *const ast.Expr, test_: []const u8, negated: []const u8, edits: []const diag.Piece) !?[]const u8 {
    const m = e.kind.match;
    const yes = m.arms[0].body;
    const no = m.arms[1].body;
    const file = c.src.text;
    const yes_end = armBodyEnd(file, yes);
    const no_end = armBodyEnd(file, no);
    const yes_empty = std.mem.eql(u8, file[yes.start..yes_end], "{}");
    // Reuse the bodies verbatim and leave the new `if`'s layout to the formatter.
    // Comments on the match header or around the arms go inside the new blocks,
    // without changing their order or dropping an end-of-line note.
    const yes_notes = try armNotes(c, &.{ file[e.start..m.subject.start], file[m.subject.end..yes.start] });
    const no_notes = try armNotes(c, &.{file[yes_end..no.start]});
    const end_notes = try armNotes(c, &.{file[no_end..e.end]});
    const yes_body = try editedSpan(c, if (bracedArm(file, yes)) yes.start + 1 else yes.start, if (bracedArm(file, yes)) yes.end else yes_end, edits);
    const no_body = try editedSpan(c, if (bracedArm(file, no)) no.start + 1 else no.start, if (bracedArm(file, no)) no.end else no_end, edits);
    const replacement = if (yes_empty)
        try c.print("if {s} {{\n{s}{s}{s}\n{s}}}", .{ negated, yes_notes, no_notes, no_body, end_notes })
    else
        try c.print("if {s} {{\n{s}{s}\n}} else {{\n{s}{s}\n{s}}}", .{ test_, yes_notes, yes_body, no_notes, no_body, end_notes });
    const indent = indentOf(file[lineStart(file, e.start)..]);
    return @import("../format.zig").replacementStmt(c.arena, replacement, @intCast(indent), c.src.in_std);
}

/// The file's text from `start` to `end`, after the `edits` that fall in it.
fn editedSpan(c: *Checker, start: u32, end: u32, edits: []const diag.Piece) ![]const u8 {
    var inside: std.ArrayList(diag.Piece) = .empty;
    for (edits) |p| if (p.start >= start and p.end <= end) try inside.append(c.arena, .{ .start = p.start - start, .end = p.end - start, .text = p.text });
    return diag.applyEdit(c.arena, c.src.text[start..end], inside.items);
}

/// Comments in the gaps around the match subject and arms. Only keywords and
/// the literal patterns `null` and `_` are in these gaps; no strings to skip.
fn armNotes(c: *Checker, gaps: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (gaps) |gap| {
        var lines = std.mem.splitScalar(u8, gap, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "//")) |at| {
                try out.appendSlice(c.arena, line[at..]);
                try out.append(c.arena, '\n');
            }
        }
    }
    return out.items;
}

/// A braced pattern can be translated only when its fields bind distinct, unambiguous names.
fn variantBindings(c: *Checker, fields: []const ast.FieldInit) struct { sure: bool, binds: bool } {
    var sure = true;
    var binds = false;
    for (fields, 0..) |f, i| {
        const v = stripParens(f.value);
        if (v.kind != .name) {
            sure = false;
            continue;
        }
        const discard = std.mem.eql(u8, v.kind.name, "_");
        if (!discard) {
            binds = true;
            if (c.findLocal(v.kind.name) != null) sure = false;
            if (c.findConst(v.kind.name)) |k| if (c.constVisible(k)) {
                sure = false;
            };
        }
        for (fields[0..i]) |before| {
            const b = stripParens(before.value);
            if (std.mem.eql(u8, before.name.text, f.name.text) or
                (!discard and b.kind == .name and std.mem.eql(u8, b.kind.name, v.kind.name))) sure = false;
        }
    }
    return .{ .sure = sure, .binds = binds };
}

fn bindingField(fields: []const ast.FieldInit, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "_")) return null;
    for (fields) |f| {
        const value = stripParens(f.value);
        if (value.kind == .name and std.mem.eql(u8, name, value.kind.name)) return f.name.text;
    }
    return null;
}

/// Recovery for old variant bindings. The arm never gets binding locals: this walker
/// only translates unambiguous references in a fix. The rewritten arm is checked fresh.
const ArmReferences = struct {
    c: *Checker,
    subject: []const u8,
    fields: []const ast.FieldInit,
    edits: *std.ArrayList(diag.Piece),
    sure: bool = true,
    /// The arm changes the subject, or what holds it.
    changed: bool = false,
    /// The one name Rust's `Ok(v)` or `Err(e)` binds, and what the fix reads for it, in
    /// place of `fields`.
    bound: ?struct { name: []const u8, as: []const u8 } = null,

    fn field(w: ArmReferences, name: []const u8) ?[]const u8 {
        return bindingField(w.fields, name);
    }

    /// What the fix reads for the name `name` the pattern binds; null for any other name.
    fn read(w: ArmReferences, name: []const u8) !?[]const u8 {
        if (w.bound) |b| return if (std.mem.eql(u8, name, b.name)) b.as else null;
        const part = w.field(name) orelse return null;
        return try w.c.print("{s}.{s}", .{ w.subject, part });
    }

    /// A change to the subject, or to what holds it, ends the narrowing the rewritten
    /// reads rely on, where the old binding was read before it: no sure edit.
    fn changes(w: *@This(), place: *const ast.Expr) void {
        const text = w.c.source(place.wholeWrite() orelse stripParens(place));
        if (std.mem.startsWith(u8, w.subject, text) and (w.subject.len == text.len or w.subject[text.len] == '.')) w.changed = true;
    }

    pub fn assign(w: *@This(), a: ast.Assign) error{OutOfMemory}!void {
        w.changes(a.target);
        try w.expr(a.target);
        try w.expr(a.value);
    }

    pub fn expr(w: *@This(), e: *const ast.Expr) error{OutOfMemory}!void {
        switch (e.kind) {
            .borrow_mut => |inner| w.changes(inner),
            .method_call => |call| if (call.arrow) w.changes(call.object),
            else => {},
        }
        if (e.wholeWrite()) |inner| {
            if (inner.kind == .name) if (try w.read(inner.kind.name)) |text| {
                return w.edits.append(w.c.arena, .{ .start = e.start, .end = e.end, .text = text });
            };
        }
        switch (e.kind) {
            .name => |name| if (try w.read(name)) |text| return w.edits.append(w.c.arena, .{ .start = e.start, .end = e.end, .text = text }),
            .call => |call| if (try w.read(call.callee.text) != null) {
                w.sure = false;
            },
            // Binding scope and captures can change the meaning of a substitution.
            .anon => {
                w.sure = false;
                return;
            },
            else => {},
        }
        try e.children(w);
    }
};

/// What `removedHabits` found: none, or a form it reported, after which the arms are
/// checked, or not.
const Removed = enum { none, check_arms, skip_arms };

/// Reports `match mut` and destructuring patterns. The arms of a destructuring match are
/// still checked, with its patterns as their variants, unless a pattern compares a field:
/// that arm is rewritten with the arms beside it, as an `if` in one arm of its variant.
fn removedHabits(c: *Checker, e: *const ast.Expr, m: ast.Match, t: Type, old_mut: ?u32) !Removed {
    var destructuring = false;
    var needs_payload = false;
    // The first field a pattern compares with a value, as `unit: "kg"`.
    var tested: ?ast.FieldInit = null;
    var at = old_mut orelse e.start;
    for (m.arms) |arm| for (arm.patterns) |pat| {
        if (pat.kind != .value) continue;
        const p = stripParens(pat.kind.value);
        if (p.kind != .struct_lit or p.kind.struct_lit.variant == null) continue;
        if (!destructuring and old_mut == null) at = p.kind.struct_lit.open;
        destructuring = true;
        for (p.kind.struct_lit.fields) |f| {
            const v = stripParens(f.value);
            if (v.kind != .name or !std.mem.eql(u8, v.kind.name, "_")) needs_payload = true;
            // A constant compares too, as Rust's does.
            const compares = v.kind != .name or ast.isTypeShaped(v.kind.name) or c.findConst(v.kind.name) != null;
            if (compares and tested == null) tested = f;
        }
    };
    if (old_mut == null and !destructuring) return .none;
    const source = c.source(stripParens(m.subject));
    const path = (try c.pathOf(m.subject)).narrowable();
    const name_first = path.local == null and (needs_payload or old_mut != null);
    const root_writable = if (path.local) |i| c.locals.items[i].mutable or c.locals.items[i].mut_param or c.locals.items[i].own_param or Checker.writable(c.locals.items[i]) else false;
    const new_name = if (name_first) try c.freshNamed(if (old_mut != null) "slot" else "matched") else source;
    const file = c.src.text;
    var edits: std.ArrayList(diag.Piece) = .empty;
    var sure = t != .err and !m.skipped;
    var changed = false;
    if (name_first) {
        const indent = file[lineStart(file, e.start)..e.start];
        if (std.mem.trim(u8, indent, " \t").len != 0) sure = false;
        // Match a result's error through the full named result, not a detached error.
        if (errorOf(m.subject) != null) sure = false;
        const bind = if (old_mut != null)
            try c.print("let {s}: mut {s} = mut {s}", .{ new_name, try c.tn(t), source })
        else
            try c.print("let {s} = {s}", .{ try @import("typed_locals.zig").typedName(c, new_name, t, source, e.start), source });
        try edits.append(c.arena, .{ .start = e.start, .end = m.subject.end, .text = try c.print("{s}\n{s}match {s}", .{ bind, indent, new_name }) });
    } else if (old_mut) |start| {
        if (!root_writable and needs_payload) sure = false;
        try edits.append(c.arena, .{ .start = start, .end = m.subject.start, .text = "" });
    }
    for (m.arms) |arm| for (arm.patterns) |pat| {
        if (pat.kind != .value) continue;
        const p = stripParens(pat.kind.value);
        if (p.kind != .struct_lit) continue;
        const lit = p.kind.struct_lit;
        const variant = lit.variant orelse continue;
        const bindings = variantBindings(c, lit.fields);
        sure = sure and bindings.sure;
        if (std.mem.indexOf(u8, file[lit.open..p.end], "//") != null) sure = false;
        try edits.append(c.arena, .{ .start = variant.start + @as(u32, @intCast(variant.text.len)), .end = p.end, .text = "" });
        if (bindings.binds and arm.patterns.len == 1) {
            var refs: ArmReferences = .{ .c = c, .subject = new_name, .fields = lit.fields, .edits = &edits };
            try ast.walk(arm.body.stmts, &refs);
            sure = sure and refs.sure and !refs.changed;
            changed = changed or refs.changed;
        } else if (bindings.binds) sure = false;
    };
    const code = if (old_mut != null) "match-mut" else "pattern-destructure";
    const message = if (old_mut != null) "`match mut` is not a match form: a single-variant arm reads or changes fields through the subject" else "a match pattern names the variant alone and binds no fields";
    const instruction = if (name_first)
        (if (old_mut != null) "bind a writable `let slot: mut T = mut …` first, then write `match slot` and use `slot.field` in its variant arm" else "name the subject in a `let` first, then match that name and use its fields in the variant arm")
    else if (old_mut != null) "write `match` without `mut` and use the writable subject's fields in the variant arm" else "remove the pattern's braces and read the fields through the subject inside its single-variant arm";
    // Dropping the comparison with the braces would widen the arm to the whole variant.
    if (tested) |f| {
        try c.report(at, code, message, try c.print("{s}; a comparison of a field moves into the arm as an `if`, as `if {s}.{s} == {s} {{`, and the arms of one variant become one", .{ instruction, new_name, f.name.text, c.source(stripParens(f.value)) }));
        return .skip_arms;
    }
    const removed: Removed = if (old_mut != null) .skip_arms else .check_arms;
    if (changed) {
        try c.report(at, code, message, try c.print("{s}; the arm changes `{s}`, so read each field it needs after that into a `let` before the change", .{ instruction, new_name }));
    } else if (sure and edits.items.len > 0) {
        const first = edits.items[0];
        var fix = try c.fixOf(.{ .start = first.start, .end = first.end, .text = first.text, .also = edits.items[1..] });
        fix.text = instruction;
        try c.reportFix(at, code, message, fix);
    } else try c.report(at, code, message, instruction);
    return removed;
}

/// Complete the parser's advice for recovery nodes whose source and bindings permit an edit.
pub fn applyIfLetEdits(units: []const @import("../checker.zig").Unit, diags: []diag.Diagnostic) void {
    for (units) |unit| for (unit.file.if_lets) |r| {
        if (r.edit.len == 0) continue;
        const lc = unit.src.lineCol(r.at);
        for (diags) |*d| {
            if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.name, "if-let") and std.mem.eql(u8, d.file, unit.src.name)) d.edit = r.edit;
        }
    };
}

fn soleReturn(body: ast.Block) ?*const ast.Expr {
    if (body.stmts.len != 1 or body.stmts[0] != .ret) return null;
    return body.stmts[0].ret.value;
}

/// Only straight-line arithmetic on fields of the return type: no intervening effect,
/// nested scope, or conversions that require checking the rewritten arm.
fn scalarReads(refs: *ArmReferences, record: @import("tables.zig").Record, want: Type, e: *const ast.Expr) error{OutOfMemory}!bool {
    const x = stripParens(e);
    switch (x.kind) {
        .name => |name| {
            const part = refs.field(name) orelse return false;
            if (record.fields[record.field(part).?].type != want) return false;
            try refs.expr(x);
            return true;
        },
        .binary => |b| return want.isNumber() and (b.op == .add or b.op == .sub or b.op == .mul) and
            try scalarReads(refs, record, want, b.lhs) and try scalarReads(refs, record, want, b.rhs),
        else => return false,
    }
}

/// The other arm has no pattern bindings. Copy an empty block or a scalar return
/// whose type and name resolution are known without checking the recovered body.
fn scalarElse(c: *Checker, body: ast.Block, want: Type) bool {
    if (body.stmts.len == 0) return true;
    const v = soleReturn(body) orelse return false;
    return switch (stripParens(v).kind) {
        .bool => want == .bool,
        .int => |n| want.isInt() and n.c == null and
            (if (n.negative) -@as(i128, n.magnitude) >= want.min() else n.magnitude <= want.max()),
        .name => |name| if (c.findLocal(name)) |i| blk: {
            const local = c.locals.items[i];
            break :blk local.param and !local.mut_param and local.type == want;
        } else false,
        else => false,
    };
}

/// Build the complete replacement from the checked subject, declared fields and source
/// references. The recovery arms aren't checked as a match: their bindings don't exist.
fn ifLetEdit(c: *Checker, e: *const ast.Expr, m: ast.Match, t: Type, indent: u32) ![]const diag.Piece {
    const subject = stripParens(m.subject);
    if (subject.kind != .name) return &.{};
    const local = c.locals.items[c.findLocal(subject.kind.name) orelse return &.{}];
    // A named enum can be narrowed for the new arm. Do not detach a payload from an
    // optional, a borrow or a subject that must be evaluated again to read its fields.
    if (local.type != t or Checker.placeIn(local) or local.mut_param or !c.isPlain(t)) return &.{};
    const s = t.namedIndex() orelse return &.{};
    const info = c.table.typeAt(s).*;
    if ((info.variants orelse return &.{}).len < 2) return &.{};
    const arm = m.arms[0];
    const pat = arm.patterns[0];
    const p = stripParens(pat.kind.value);
    const lit = p.kind.struct_lit;
    const variant = lit.variant.?;
    if (lit.rest != null or c.findLocal(lit.type_name.text) != null or
        c.table.findType(c.file, lit.type_name.text) != s or !seesType(c.src, info)) return &.{};
    for (@import("written_types.zig").typeScope(c)) |param| {
        if (std.mem.eql(u8, param.name, lit.type_name.text)) return &.{};
    }
    const file = c.src.text;
    if (std.mem.indexOf(u8, file[pat.start..pat.end], "//") != null) return &.{};
    const record = info.variantRecord(info.variant(variant.text) orelse return &.{});
    const bindings = variantBindings(c, lit.fields);
    if (!bindings.sure or !bindings.binds) return &.{};
    for (lit.fields) |f| {
        const name = stripParens(f.value).kind.name;
        if (std.ascii.isUpper(name[0])) return &.{};
        const field = record.fields[record.field(f.name.text) orelse return &.{}];
        if (field.indirect or !(field.type.isNumber() or field.type == .bool)) return &.{};
    }

    const sig = c.sig orelse return &.{};
    const want = sig.ret orelse return &.{};
    if (sig.view != null or sig.view_error or !(want.isNumber() or want == .bool)) return &.{};
    const body = arm.body;
    const result = soleReturn(body) orelse return &.{};
    const no = m.arms[1].body;
    if (!scalarElse(c, no, want)) return &.{};
    var edits: std.ArrayList(diag.Piece) = .empty;
    var refs: ArmReferences = .{ .c = c, .subject = subject.kind.name, .fields = lit.fields, .edits = &edits };
    if (!try scalarReads(&refs, record, want, result)) return &.{};
    for (edits.items) |*piece| {
        piece.start -= body.start;
        piece.end -= body.start;
    }
    const yes = try diag.applyEdit(c.arena, file[body.start .. body.end + 1], edits.items);
    const otherwise = if (no.start == body.end) "{}" else file[no.start..e.end];
    const pattern_text = file[p.start .. variant.start + variant.text.len];
    const replacement = try c.print("match {s} {{\n{s} => {s}\n_ => {s}\n}}", .{ c.source(m.subject), pattern_text, yes, otherwise });
    const text = try @import("../format.zig").replacementStmt(c.arena, replacement, indent, c.src.in_std) orelse return &.{};
    return c.arena.dupe(diag.Piece, &.{.{ .start = e.start, .end = e.end, .text = text }});
}

/// Check the subject and coverage, independently of each arm body.
fn matchArms(c: *Checker, e: *const ast.Expr) !MatchParts {
    const none: MatchParts = .{ .checked = null };
    var m = e.kind.match;
    const old_mut = if (m.subject.kind == .borrow_mut) m.subject.start else null;
    if (old_mut != null) m.subject = m.subject.kind.borrow_mut;
    if (needsContext(m.subject)) {
        if (m.if_let != null) return .{ .checked = null, .habit = true };
        // An `if` or a `match` as the value has had the parser's error.
        if (ast.Choice.of(stripParens(m.subject)) == null) {
            const lit = try c.text(m.subject);
            try c.untyped(m.subject, try c.print("write the type, as in `match {s}({s}) {{`", .{ exampleType(m.subject), lit }));
        }
        try openRanges(c, m);
        return none;
    }
    const reader = c.flow.error_reader;
    c.flow.error_reader = .{ .at = e, .side = m.subject };
    const before = c.diags.items.items.len;
    // Rust's `Ok(v)` and `Err(e)` arms match a `T!E` whole, which Kova matches by its error.
    const ok_err = m.if_let == null and old_mut == null and okErrArms(c, m);
    var subject = if (ok_err) try c.exprAny(m.subject, null) else try c.expr(m.subject, null);
    c.flow.error_reader = reader;
    if (ok_err and subject.type.isUnion()) {
        try resultArms(c, e, m, subject.type);
        try openRanges(c, m);
        return none;
    }
    if (m.if_let) |habit| {
        if (habit.indent) |indent| {
            if (old_mut == null and subject.type != .err and !c.erredSince(before)) habit.edit = try ifLetEdit(c, e, m, subject.type, indent);
        }
        return .{ .checked = null, .habit = true };
    }
    if (try removedHabits(c, e, m, subject.type, old_mut) == .skip_arms) return .{ .checked = null, .habit = true };
    var t = subject.type;
    if (t == .err) {
        try openRanges(c, m);
        return none;
    }
    const text_ = try c.text(m.subject);
    if (t == .bool) {
        try c.report(e.start, "match-type", try c.print("`{s}` is a `bool`, and a choice on a `bool` is an `if`, not a `match`", .{text_}), try c.print("write `if {s} {{` … `}} else {{` … `}}`", .{text_}));
        try openRanges(c, m);
        return none;
    }
    // On an optional, the arms match what it holds, and a `null` arm its null.
    var optional: ?*C.Expr = null;
    if (t.isOptional()) {
        if (!try optionalSubject(c, e, t, text_)) {
            try openRanges(c, m);
            return none;
        }
        optional = subject;
        t = t.item();
        subject = try c.new(t, .{ .payload = subject });
    }
    if (t.isFloat()) {
        try c.report(e.start, "match-type", try c.print("`{s}` is {f}, and a `match` works on an enum, an integer or a `String`, not a float", .{ text_, diag.an(try c.tn(t)) }), try c.print("compare it with `if`, as in `if {s} < 0 {{` … `}} else if {s} == 0 {{` … `}} else {{` … `}}`", .{ text_, text_ }));
        try openRanges(c, m);
        return none;
    }
    // Every value of the type: its range for a number, the numbers of its variants for
    // an enum. A string is numbered by where the arms first write it, and no arms
    // write every one: a `match` on a `String` has a `_`.
    var all: C.Values = undefined;
    var domain: Domain = .number;
    var strings: std.ArrayList(MatchString) = .empty;
    if (t.isInt()) {
        all = .{ .min = t.min(), .max = t.max() };
    } else if (t == .string) {
        all = .{ .min = 0, .max = std.math.maxInt(i128) };
        domain = .{ .strings = &strings };
    } else {
        const s = c.table.typeAt(t.namedIndex().?).*;
        if (s.param) {
            try c.report(e.start, "type-parameter", try c.print("`{s}` is {f}, a type parameter, which may be any type, and a `match` works on an enum, an integer or a `String`", .{ text_, diag.an(try c.named(s)) }), "match on the value where its type is known, in the caller, and pass the result in");
            try openRanges(c, m);
            return none;
        }
        if (s.iface != null) {
            try c.report(e.start, "match-type", try c.print("`{s}` is {f}, an interface, which has only its functions, and a `match` works on an enum, an integer or a `String`", .{ text_, diag.an(try c.named(s)) }), if (s.iface.?.functions() == 0) "match on the value where its type is known, in the caller, and pass the result in" else try c.print("match on what a function of `{s}` gives, or on the value where its type is known, in the caller", .{try c.named(s)}));
            try openRanges(c, m);
            return none;
        }
        const variants = s.variants orelse {
            // The fields of a type of `std` are `std`'s, so its functions are what to test.
            const fix = if (c.isStdType(t, "std::Duration"))
                try c.print("compare it in an `if`, as in `if {s} < 5s {{`, or match on its count in a unit, `match {s} / 1ms {{`", .{ text_, text_ })
            else if (c.isPoint(t))
                try c.print("compare it with another point in an `if`, as in `if {s} < deadline {{`, or the span since one, `if {s} - start < 5s {{`", .{ text_, text_ })
            else if (c.hidden(t.namedIndex().?))
                try c.print("test what its functions give with `if`: {s}", .{try c.attachedList(t.namedIndex().?, "", false)})
            else if (s.fields.len > 0)
                try c.print("compare its fields with `if`, as in `if {s}.{s} == … {{`", .{ text_, s.fields[0].name })
            else
                try c.print("compare it with `if`, as in `if {s} == … {{`", .{text_});
            try c.report(e.start, "match-type", try c.print("`{s}` is {f}, a struct, and a `match` works on an enum, an integer or a `String`", .{ text_, diag.an(try c.named(s)) }), fix);
            try openRanges(c, m);
            return none;
        };
        domain = .{ .variants = s };
        all = .{ .min = 0, .max = @as(i128, @intCast(variants.len)) - 1 };
    }

    const reachable = try c.arena.alloc(bool, m.arms.len);
    const alternatives = try c.arena.alloc([]const MatchHead.Arm, m.arms.len);
    var covered: Coverage = .{};
    var explicit: Coverage = .{};
    // The line of the first `_`, and the pattern.
    var wildcard: ?u32 = null;
    var wildcard_at: ?ast.Pattern = null;
    var wildcard_arm: usize = 0;
    // On an optional, the line of its `null`, and what each arm shows of it.
    var null_line: ?u32 = null;
    const tests = try c.arena.alloc(?Tests, if (optional != null) m.arms.len else 0);
    const tested: []const Tested = if (optional != null) try c.arena.dupe(Tested, &.{.{ .path = (try c.pathOf(m.subject)).narrowable(), .test_ = e, .by = .matched }}) else &.{};
    // On `x.error`, the error of a `T!E`, as for `x.error == null`: where it is null `x`
    // is the value, and where it isn't, `x` holds an error.
    const result: []const Tested = if (optional != null and errorOf(m.subject) != null) try c.arena.dupe(Tested, &.{.{ .path = (try c.pathOf(errorOf(m.subject).?)).narrowable(), .test_ = e, .by = .matched }}) else &.{};
    const both = try std.mem.concat(c.arena, Tested, &.{ tested, result });
    // Whether a pattern has an error that leaves its values unknown.
    var bad = false;
    // Whether a pattern has an error after which its values still count, so that the
    // check that every value is covered gives no error of its own.
    var reported = false;
    // On an optional, whether the `match` is one arm for null and one for the rest, which
    // is an `if`, and whether a pattern's fix has said so, which leaves no `null` to add.
    const pair = optional != null and nullPair(m);
    var to_if = false;
    // On an enum, the variant each arm narrows its subject to: that of its sole pattern,
    // whatever the other arms' patterns, or where the arm stands among them.
    const narrows = try c.arena.alloc(?u32, if (domain == .variants) m.arms.len else 0);
    @memset(narrows, null);
    for (m.arms, reachable, alternatives, 0..) |arm, *arm_live, *alts, k| {
        var takes_null = false;
        var takes_values = false;
        const states = try c.arena.alloc(MatchHead.Arm, arm.patterns.len);
        alts.* = states;
        arm_live.* = false;
        // A guard has had the parser's error, and plays no part in what the arm matches.
        if (arm.guard) |g| {
            const scope = c.locals.items.len;
            try refusedBindings(c, arm);
            _ = try c.expr(g, .bool);
            c.closeScope(scope);
        }
        // Check every alternative for coverage.
        for (arm.patterns, 0..) |pat, n| {
            const line = c.src.lineCol(pat.start).line;
            const errors = c.diags.items.items.len;
            const p = if (isNullPattern(pat)) try nullPattern(c, m, arm, n, optional != null, t) else try pattern(c, pat, t, if (optional) |o| .{ .type = o.type, .last = k + 1 == m.arms.len, .alone = pair } else null, m.subject, &strings);
            if (p == .null) takes_null = true else if (p != .bad) takes_values = true;
            // Another language's pattern that matches what it means, as Rust's `None`.
            const habit = p != .bad and c.erredSince(errors);
            if (habit) reported = true;
            if (habit and pair and p == .wildcard) to_if = true;
            if (narrows.len > 0 and arm.patterns.len == 1 and p == .values and p.values.min == p.values.max) narrows[k] = @intCast(p.values.min);
            if (p == .values and pat.kind == .range and p.values.min == p.values.max) {
                const one = try c.text(pat.kind.range.start.?);
                try c.reportEdit(pat.start, "one-value-range", try c.print("`{s}` holds one value: a range in a pattern has more than one", .{c.src.text[pat.start..pat.end]}), .{ .start = pat.start, .end = pat.end, .text = one });
                reported = true;
            }
            if (p == .values) {
                const added = try explicit.add(c.arena, p.values, line);
                if (added.shared.len > 0) {
                    if (!try twoNames(c, m, pat)) try overlap(c, pat.start, added, domain);
                    reported = true;
                }
            }
            var state: MatchHead.Arm = .dead;
            if (p == .bad) {
                bad = true;
                arm_live.* = true;
            } else if (p == .null) {
                if (null_line) |first| {
                    try c.report(pat.start, "overlapping-arms", try c.print("this arm shares `null` with the arm on line {d}: two explicit patterns of a `match` never share a value", .{first}), "remove it");
                    reported = true;
                } else null_line = line;
                state = .null;
            } else if (wildcard) |w| {
                if (wildcard_arm == k) try c.warn(pat.start, "unreachable-arm", try c.print("this {s} never matches: the `_` on line {d} matches every value first", .{ if (arm.patterns.len > 1) "alternative" else "arm", w }), try c.print("remove it, or move it before the `_` on line {d}", .{w}));
            } else {
                const values = if (p == .values) p.values else all;
                const added = try covered.add(c.arena, values, line);
                if (p == .values and added.shared.len > 0) {
                    // No two arms share a value, so the arm keeps its values, and the
                    // error gives what is left of them.
                    state = .{ .values = values };
                } else if (added.new.len == 0) {
                    const what = if (domain == .variants) try c.print("list every variant of `{s}`", .{try c.named(domain.variants)}) else try c.print("cover every value of `{s}`", .{try c.tn(t)});
                    try c.warn(pat.start, "unreachable-arm", try c.print("this `_` never matches: the arms before it {s}", .{what}), "remove it");
                } else {
                    state = if (p == .wildcard) .wildcard else .{ .values = values };
                }
            }
            // Rust's `Some(v)` before its `None` is a `_` written out of place: it has had its error.
            if (p == .wildcard and wildcard == null and !habit) {
                wildcard = line;
                wildcard_at = pat;
                wildcard_arm = k;
            }
            states[n] = state;
            if (state != .dead) arm_live.* = true;
        }
        if (optional != null) tests[k] = if (takes_null == takes_values) null else if (takes_null) .{ .none_true = tested, .some_true = result, .all = both } else .{ .some_true = tested, .none_true = result, .all = both };
    }
    for (m.arms, reachable) |arm, live| if (!live) try c.match.dead_arms.append(c.arena, arm.patterns[0].start);
    const failed: MatchParts = .{ .checked = null, .reachable = reachable, .tests = tests, .narrows = narrows };
    if (!m.skipped and wildcard != null and wildcard_arm + 1 < m.arms.len) {
        try wildcardLast(c, m.arms[wildcard_arm..]);
        return failed;
    }
    if (bad or m.skipped) return failed;
    // `_` never takes null: a `match` on an optional names it.
    const null_missing = optional != null and null_line == null and !to_if;
    if (wildcard == null) {
        const gaps = try covered.missing(c.arena, all);
        if (gaps.len > 0) {
            try incomplete(c, e, domain, gaps, null_missing);
            return failed;
        }
    }
    if (null_missing) {
        try missingNull(c, e, wildcard_at, m.arms[wildcard_arm], text_, optional.?.type);
        return failed;
    }
    if (reported) return failed;
    if (optional != null and wildcard != null and m.arms.len == 2 and wildcard_arm == 1 and m.arms[0].patterns.len == 1 and
        m.arms[1].patterns.len == 1 and isNullPattern(m.arms[0].patterns[0]))
    {
        try matchNull(c, e);
        return failed;
    }
    const bytes = try c.arena.alloc([]const u8, strings.items.len);
    for (strings.items, bytes) |s, *b| b.* = s.bytes;
    return .{ .checked = .{ .subject = subject, .alternatives = alternatives, .strings = bytes, .optional = optional }, .reachable = reachable, .tests = tests, .narrows = narrows };
}

/// Whether a `match` works on a value of type `t`: an integer, a `String` or an enum.
fn matchable(c: *Checker, t: Type) bool {
    if (t.isInt() or t == .string) return true;
    const i = t.namedIndex() orelse return false;
    const s = c.table.typeAt(i).*;
    return !s.param and s.iface == null and s.variants != null;
}

/// What the values of a `match` stand for, in a message: numbers, the variants of an
/// enum, or strings, value `i` being `strings.items[i]`.
const Domain = union(enum) { number, variants: TypeInfo, strings: *const std.ArrayList(MatchString) };

/// A string a pattern of a `match` matches: its bytes, and the pattern that first
/// wrote it, as `"GET"` or a constant's name, for a message.
const MatchString = struct { bytes: []const u8, written: []const u8 };

/// Reports the pattern at `at`, which shares values with earlier arms as `added` finds,
/// in a `match` on `domain`. The fix is the pattern with the shared values taken out.
fn overlap(c: *Checker, at: u32, added: Coverage.Added, domain: Domain) !void {
    var shared: std.ArrayList(C.Values) = .empty;
    for (added.shared) |p| {
        const last = if (shared.items.len > 0) &shared.items[shared.items.len - 1] else null;
        if (last != null and last.?.max + 1 == p.values.min) {
            last.?.max = p.values.max;
        } else {
            try shared.append(c.arena, p.values);
        }
    }
    const lines = try armLines(c, try added.lines(c.arena));
    const fix = switch (added.new.len) {
        0 => "remove it",
        1 => try c.print("write {s}", .{try spans(c, added.new, domain)}),
        else => |n| try c.print("write it as {s} arms, {s}", .{ try countWord(c, n), try spans(c, added.new, domain) }),
    };
    try c.report(at, "overlapping-arms", try c.print("this arm shares {s} with {s}: two explicit patterns of a `match` never share a value", .{ try spans(c, shared.items, domain), lines }), fix);
}

/// Reports `pat` where it is a number of `c.h` an earlier pattern of `m` names another way, as
/// `c::EWOULDBLOCK` after `c::EAGAIN` (design/control-flow.md, `match` and patterns): the
/// two differ on other targets, so the fix keeps both, tested before the `match`. Whether it
/// did.
fn twoNames(c: *Checker, m: ast.Match, pat: ast.Pattern) !bool {
    if (pat.kind != .value) return false;
    const x = stripParens(pat.kind.value);
    if (x.kind != .int) return false;
    const k = x.kind.int.c orelse return false;
    for (m.arms) |arm| for (arm.patterns) |q| {
        if (q.start >= pat.start) return false;
        if (q.kind != .value) continue;
        const y = stripParens(q.kind.value);
        if (y.kind != .int) continue;
        const j = y.kind.int.c orelse continue;
        if (std.mem.eql(u8, j.name, k.name) or y.kind.int.magnitude != x.kind.int.magnitude or y.kind.int.negative != x.kind.int.negative) continue;
        // The constants are of `c.h`, so the file imports it.
        const target = c.file.c.?.table.?.target;
        const subject = try c.text(m.subject);
        try c.report(pat.start, "overlapping-arms", try c.print("`c::{s}` and `c::{s}` are both {s}{d} on {s}-{s}, so this arm shares its value with the arm on line {d}: two explicit patterns of a `match` never share a value", .{ j.name, k.name, if (x.kind.int.negative) "-" else "", x.kind.int.magnitude, @tagName(target.arch), @tagName(target.os), c.src.lineCol(q.start).line }), try c.print("test before the `match`, `if {s} == c::{s} || {s} == c::{s} {{`; keep both names, they differ on other targets", .{ subject, j.name, subject, k.name }));
        return true;
    };
    return false;
}

/// A count of two or more for a message, as a word up to ten: `three`, `12`.
fn countWord(c: *Checker, n: usize) ![]const u8 {
    const words = [_][]const u8{ "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten" };
    return if (n - 2 < words.len) words[n - 2] else c.print("{d}", .{n});
}

/// Spans of values for a message, each as a pattern: `7`, or `1..=9` and `20`, or a
/// variant of an enum, as `Op.Add`, or a string, as `"GET"`, where each span is one.
fn spans(c: *Checker, list: []const C.Values, domain: Domain) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |v, k| {
        try out.appendSlice(c.arena, if (k == 0) "" else if (k + 1 == list.len) " and " else ", ");
        switch (domain) {
            .variants => |e| try out.print(c.arena, "`{s}`", .{try c.named(e.variantRecord(@intCast(v.min)))}),
            .strings => |s| try out.print(c.arena, "`{s}`", .{s.items[@intCast(v.min)].written}),
            .number => if (v.min == v.max) try out.print(c.arena, "`{d}`", .{v.min}) else try out.print(c.arena, "`{d}..={d}`", .{ v.min, v.max }),
        }
    }
    return out.items;
}

/// The earlier arms that cover an arm, for a message: `the arm on line 4`, or `the arms
/// on lines 4 and 6`.
fn armLines(c: *Checker, lines: []const u32) ![]const u8 {
    if (lines.len == 1) return c.print("the arm on line {d}", .{lines[0]});
    var list: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, k| try list.print(c.arena, "{s}{d}", .{ if (k == 0) "" else if (k + 1 == lines.len) " and " else ", ", l });
    return c.print("the arms on lines {s}", .{list.items});
}

/// Reports a `match` on `domain` that doesn't cover `gaps`, with an arm to add for each:
/// a variant of an enum, or a value or a range of a number type. Past three ranges, a
/// `match` on a number lists the first three and counts the rest. A `match` on a
/// `String` lacks a `_`, the one arm that covers what the others don't. With
/// `null_missing`, the `match` is on an optional and lacks its `null` arm too.
fn incomplete(c: *Checker, e: *const ast.Expr, domain: Domain, gaps: []const C.Values, null_missing: bool) !void {
    if (domain == .strings) {
        if (null_missing) return c.diags.addDetail(c.src, e.start, "incomplete-match", "this `match` doesn't cover `null` or every other `String`: a `match` on an optional has a `null` arm, and no list of strings holds them all, so one on a `String` has a `_`", "add `null =>` and `_ =>`, or use `null, _ =>` if they share a body:", "    null => { … }\n    _ => { … }\n");
        return c.diags.addDetail(c.src, e.start, "incomplete-match", "this `match` doesn't cover every `String`: no list of strings holds them all, so a `match` on a `String` has a `_`", "add a `_` arm for the other strings; write `_ => {}` if they need nothing:", "    _ => { … }\n");
    }
    const info: ?TypeInfo = if (domain == .variants) domain.variants else null;
    var names: std.ArrayList([]const u8) = .empty;
    // The pattern of each arm to add, as a bare variant name.
    var patterns: std.ArrayList([]const u8) = .empty;
    for (gaps) |g| {
        if (info) |s| {
            var v = g.min;
            while (v <= g.max) : (v += 1) {
                const full = try c.named(s.variantRecord(@intCast(v)));
                try names.append(c.arena, full);
                try patterns.append(c.arena, full);
            }
        } else if (g.min == g.max) {
            try names.append(c.arena, try c.print("{d}", .{g.min}));
        } else {
            try names.append(c.arena, try c.print("{d}..={d}", .{ g.min, g.max }));
        }
    }
    if (null_missing) {
        try names.insert(c.arena, 0, "null");
        if (info != null) try patterns.insert(c.arena, 0, "null");
    }
    if (info == null) patterns = names;
    const count = names.items.len;
    const shown = if (info == null) @min(count, 3) else count;
    var missing: std.ArrayList(u8) = .empty;
    var detail: std.ArrayList(u8) = .empty;
    for (names.items[0..shown], patterns.items[0..shown], 0..) |name, pattern_, k| {
        const sep = if (k == 0) "" else if (k + 1 == count) " and " else ", ";
        try missing.print(c.arena, "{s}`{s}`", .{ sep, name });
        try detail.print(c.arena, "    {s} => {{ … }}\n", .{pattern_});
    }
    if (shown < count) {
        try missing.print(c.arena, " and {d} more", .{count - shown});
        try detail.print(c.arena, "    // and {d} more\n", .{count - shown});
    }
    const rule = if (info == null) "a `match` on a number covers every value of its type or has a `_`" else "a `match` on an enum lists every variant or has a `_`";
    const optional = if (null_missing) ", and one on an optional has a `null` arm" else "";
    const rest = if (null_missing) "a `null` arm and a `_` arm" else "a `_` arm";
    try c.diags.addDetail(c.src, e.start, "incomplete-match", try c.print("this `match` doesn't cover {s}: {s}{s}", .{ missing.items, rule, optional }), try c.print("add {s}, or {s} for the rest, using `{{}}` for a body that does nothing:", .{ if (count == 1) "its arm" else "an arm for each", rest }), detail.items);
}

const Pattern = union(enum) { values: C.Values, wildcard, null, bad };

/// The pattern that matches variant `v` of an enum.
fn onePattern(v: u32) Pattern {
    return .{ .values = .{ .min = v, .max = v } };
}

/// Checks a pattern of a `match` on a value of type `t`, an enum, a number or a
/// `String`, which an optional holds when the `match` is on one, as `optional` says.
/// `subject` is the value matched, for a fix. Record strings in `strings`.
fn pattern(c: *Checker, p: ast.Pattern, t: Type, optional: ?OptionalArm, subject: *const ast.Expr, strings: *std.ArrayList(MatchString)) !Pattern {
    // C's `Color->Red`, `u32->MAX`: a pattern's field is read by no `fieldRead`.
    switch (p.kind) {
        .range => |r| for ([_]?*const ast.Expr{ r.start, r.end }) |bound| if (bound) |b| if (stripParens(b).kind == .field) try c.arrowField(stripParens(b)),
        .value => |v| if (stripParens(v).kind == .field) try c.arrowField(stripParens(v)),
    }
    switch (p.kind) {
        .range => |r| return rangeIn(c, p, r, t, subject),
        .value => |v| {
            const e = stripParens(v);
            if (optional) |o| if (try optionalHabit(c, e, t, o, subject, strings)) |habit| return habit;
            return valuePattern(c, e, t, subject, strings);
        },
    }
}

/// Checks `p`, the range `r`, as a pattern of a `match` on `subject`, of type `t`.
fn rangeIn(c: *Checker, p: ast.Pattern, r: ast.Pattern.Range, t: Type, subject: *const ast.Expr) !Pattern {
    if (t == .string) return stringRange(c, p, r, subject);
    if (r.start == null or r.end == null) return openRange(c, p, r, if (t.isInt()) t else null);
    return if (t.isInt()) rangePattern(c, p, r, t, subject) else notAPattern(c, p.start, c.src.text[p.start..p.end], t);
}

fn valuePattern(c: *Checker, e: *const ast.Expr, t: Type, subject: *const ast.Expr, strings: *std.ArrayList(MatchString)) !Pattern {
    // The parser has reported it.
    if (e.kind == .bad) return .bad;
    if (e.kind == .name and std.mem.eql(u8, e.kind.name, "_")) return .wildcard;
    if (t == .string) return stringPattern(c, e, subject, strings);
    return if (t.isInt()) numberPattern(c, e, t, subject) else variantPattern(c, e, t.namedIndex().?, subject);
}

/// A pattern's arm of a `match` on an optional: the optional's type, whether the arm is
/// the last, and whether the `match` is this arm and one for null, which is an `if`.
const OptionalArm = struct { type: Type, last: bool, alone: bool };

/// Reports `e`, a pattern of a `match` on `subject`, an optional that holds a `t`, in
/// `arm`, where it is another language's way to match one: Rust's `Some(v)` or `None`,
/// or another word for `null`. It matches what it means, so the other arms are checked
/// as ever: `Some(v)` is `_`, though Rust's is often before its `None`. Null for any
/// other pattern.
fn optionalHabit(c: *Checker, e: *const ast.Expr, t: Type, arm: OptionalArm, subject: *const ast.Expr, strings: *std.ArrayList(MatchString)) !?Pattern {
    const own = if (t.namedIndex()) |s| c.table.typeAt(s).* else null;
    switch (e.kind) {
        .name => |n| for (null_words) |word| {
            if (!std.mem.eql(u8, n, word) or c.findConst(n) != null) continue;
            if (own) |info| if (info.variant(n) != null) return null;
            try @import("exprs.zig").nullWord(c, e, n, arm.type);
            return .null;
        },
        .call => |call| if (std.mem.eql(u8, call.callee.text, "Some") and call.args.len == 1 and @import("exprs.zig").findFn(c, "Some") == null) {
            if (own) |info| if (info.variant("Some") != null) return null;
            const message = try c.print("there is no `Some`: a pattern of a `match` on {f} matches the value it holds as it is", .{diag.an(try c.tn(arm.type))});
            const inner = stripParens(call.args[0]);
            if (binding(c, inner) == null) {
                // `Some(7)` is `7`, once `7` is a pattern of a `t`, and `Some(1..=5)` is
                // `1..=5`, which the parser read as a value, and reported, in place of
                // which this error stands.
                const range = if (inner.kind == .bad) for (c.file.range_draws) |*r| {
                    if (r.at == inner.start) break r;
                } else null else null;
                const p = if (range) |r| blk: {
                    r.claimed = true;
                    const bounds: ast.Pattern.Range = .{ .start = r.lo, .end = r.hi, .inclusive = r.inclusive, .bare = false };
                    break :blk try rangeIn(c, .{ .start = inner.start, .end = inner.end, .kind = .{ .range = bounds } }, bounds, t, subject);
                } else try valuePattern(c, inner, t, subject, strings);
                if (p != .bad) try c.reportEdit(call.callee.start, "some", message, .of(e, c.source(inner)));
                return p;
            }
            const n = inner.kind.name;
            if (std.mem.eql(u8, n, "_") and arm.last and !arm.alone) {
                try c.reportEdit(call.callee.start, "some", message, .of(e, "_"));
                return .wildcard;
            }
            const local = (try c.pathOf(subject)).narrowable().local != null;
            const name = if (local) c.source(stripParens(subject)) else try c.freshNamed("matched");
            const first = if (local) "write " else try c.print("name the subject first, `let {s} = {s}`, then write ", .{ name, c.source(subject) });
            const form = if (arm.alone)
                try c.print("`if {s} == null {{ … }} else {{ … }}` in place of the `match`, with the other arm's body in the `if` and this arm's in the `else`", .{name})
            else
                try c.print("{s}`_`, which matches every value but `null`{s}", .{ if (local) "" else try c.print("`match {s}` and ", .{name}), if (arm.last) "" else ", in the last arm" });
            const outer = if (c.findLocal(n) != null) try c.print("; the arm's `{s}` is the `{s}` declared before the match, not the value", .{ n, n }) else "";
            const read = if (std.mem.eql(u8, n, "_")) "" else try c.print(", and read `{s}` for `{s}` {s}, where it is {f}{s}", .{ name, n, if (arm.alone) "there" else "in the arm", diag.an(try c.tn(t)), outer });
            try c.report(call.callee.start, "some", message, try c.print("{s}{s}{s}", .{ first, form, read }));
            return .wildcard;
        },
        else => {},
    }
    return null;
}

/// The name `e` binds as the argument of another language's pattern, as `v` in Rust's
/// `Some(v)`: a name that is no type's or constant's, or `_`. Null for a value to compare.
fn binding(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    const x = stripParens(e);
    if (x.kind != .name or ast.isTypeShaped(x.kind.name) or c.findConst(x.kind.name) != null) return null;
    return x.kind.name;
}

const OkErr = enum { ok, err };

/// Which of Rust's `Ok(…)` and `Err(…)` the pattern `e` is, where this module has no
/// function of that name.
fn okErr(c: *Checker, e: *const ast.Expr) ?OkErr {
    const x = stripParens(e);
    if (x.kind != .call or x.kind.call.args.len != 1) return null;
    const name = x.kind.call.callee.text;
    const side: OkErr = if (std.mem.eql(u8, name, "Ok")) .ok else if (std.mem.eql(u8, name, "Err")) .err else return null;
    return if (@import("exprs.zig").findFn(c, name) == null) side else null;
}

/// Whether a pattern of `m` is Rust's `Ok(…)` or `Err(…)`.
fn okErrArms(c: *Checker, m: ast.Match) bool {
    for (m.arms) |arm| for (arm.patterns) |p| if (p.kind == .value and okErr(c, p.kind.value) != null) return true;
    return false;
}

/// The side of a `T!E` arm `k` of `m` takes when the `match` is Rust's `Ok(v)` or `Err(e)`
/// arm and one other: Rust's `_` in the second is the side the first leaves. Null for
/// any other arm.
fn pairSide(c: *Checker, m: ast.Match, k: usize) ?OkErr {
    if (m.arms.len != 2 or m.arms[0].patterns.len != 1 or m.arms[1].patterns.len != 1) return null;
    const p = m.arms[k].patterns[0];
    if (p.kind != .value) return null;
    const x = stripParens(p.kind.value);
    if (k == 1 and x.kind == .name and std.mem.eql(u8, x.kind.name, "_")) {
        const other = pairSide(c, m, 0) orelse return null;
        return if (other == .ok) .err else .ok;
    }
    const side = okErr(c, x) orelse return null;
    return if (binding(c, x.kind.call.args[0]) != null) side else null;
}

/// Reports the `match` `m` on a `T!E` of type `t` whose arms are Rust's `Ok(v)` and
/// `Err(e)`. Kova's is on its error, null where it holds a value, so the fix writes
/// `match y.error {`, with `null` for `Ok(v)` and the error's own patterns for `Err(…)`,
/// `y` read for `v` and `y.error` for `e`. A `match` of an `Ok` arm and an `Err` arm alone
/// would be one of `null` and `_`, which is an `if` (`matchNull`). The fix is an edit
/// where the arms' reads of what they bind are sure (`boundReads`), but for an `Ok` arm
/// that compares a value.
fn resultArms(c: *Checker, e: *const ast.Expr, m: ast.Match, t: Type) !void {
    const subject = m.subject;
    const file = c.src.text;
    const local = (try c.pathOf(subject)).narrowable().local != null;
    const y = if (local) c.source(stripParens(subject)) else try c.freshNamed("matched");
    const first = if (local) "write " else try c.print("name the subject first, `let {s} = {s}`, then write ", .{ y, c.source(subject) });
    // The edit: the arms' reads, then the subject named on the match's own line where it
    // is no local, then what the arms become.
    var edits: std.ArrayList(diag.Piece) = .empty;
    const indent = file[lineStart(file, e.start)..e.start];
    var sure = try boundReads(c, m, y, &edits) and (local or std.mem.trim(u8, indent, " \t").len == 0);
    const bind = if (local) "" else try c.print("let {s} = {s}\n{s}", .{ try @import("typed_locals.zig").typedName(c, y, t, c.source(subject), e.start), c.source(subject), indent });
    const message = try c.print("there is no `Ok` or `Err`: a `match` on {f} is on its error, which is null where it holds a value", .{diag.an(try c.tn(t))});
    // What each arm's name stands for in the fix, and what the arms compare.
    var reads: std.ArrayList(u8) = .empty;
    var oks: usize = 0;
    var compares = false;
    var named: usize = 0;
    for (m.arms) |arm| for (arm.patterns) |p| {
        if (p.kind != .value) continue;
        const side = okErr(c, p.kind.value) orelse continue;
        if (side == .ok) oks += 1;
        const n = binding(c, stripParens(p.kind.value).kind.call.args[0]) orelse {
            if (side == .ok) compares = true else named += 1;
            continue;
        };
        if (std.mem.eql(u8, n, "_")) continue;
        const read = if (side == .ok) y else try c.print("{s}.error", .{y});
        const ty = if (side == .ok) t.unionValue() else t.unionError();
        try reads.print(c.arena, "{s}`{s}` for `{s}`, where it is {f}", .{ if (reads.items.len == 0) "; read " else ", and ", read, n, diag.an(try c.tn(ty)) });
    };
    if (pairSide(c, m, 0)) |side| if (pairSide(c, m, 1) != null) {
        const word = [2][]const u8{ armWord(c, m.arms[0]), armWord(c, m.arms[1]) };
        const ops = if (side == .ok) [2][]const u8{ "==", "!=" } else .{ "!=", "==" };
        const form = try c.print("`if {s}.error {s} null {{ … }} else {{ … }}` in place of the `match`, with the {s} arm's body in the `if` and the {s} arm's in the `else`", .{ y, ops[0], word[0], word[1] });
        const words = try c.print("{s}{s}{s}", .{ first, form, reads.items });
        const text = if (sure) try armsAsIf(c, e, try c.print("{s}.error {s} null", .{ y, ops[0] }), try c.print("{s}.error {s} null", .{ y, ops[1] }), edits.items) else null;
        const whole = (text orelse return c.report(subject.start, "ok-err", message, words));
        return c.reportFix(subject.start, "ok-err", message, .{ .text = words, .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = e.start, .end = e.end, .text = try c.print("{s}{s}", .{ bind, whole }) }}) });
    };
    // `Ok(0)`, or two `Ok` arms: the value is compared in the one `null` arm.
    if (compares or oks > 1) {
        const form = if (named == 0)
            try c.print("`if {s}.error == null {{ … }} else {{ … }}` in place of the `match`, with the `Ok` arms in the `if`, as an `if` on `{s}` for each value they compare, and the other arm's body in the `else`", .{ y, y })
        else
            try c.print("`match {s}.error {{`, with the `Ok` arms in its `null` arm, as an `if` on `{s}` for each value they compare, and for each `Err` arm the error it names, or `_`", .{ y, y });
        return c.report(subject.start, "ok-err", message, try c.print("{s}{s}{s}", .{ first, form, reads.items }));
    }
    // Whether the `Err` arms name every error, so that a `_` takes only the value.
    const listed = if (t.unionError().namedIndex()) |s| if (c.table.typeAt(s).variants) |vs| named >= vs.len else false else false;
    // Each pattern written another way: `null` for `Ok(v)`, `_` for `Err(e)`, the error
    // itself for `Err(Bad.Empty)`.
    var with: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (m.arms, 0..) |arm, k| for (arm.patterns) |p| {
        if (p.kind != .value) continue;
        const x = stripParens(p.kind.value);
        const as, const last = if (okErr(c, x)) |side| blk: {
            const inner = x.kind.call.args[0];
            const every = binding(c, inner) != null;
            if (side == .ok) break :blk .{ "null", "" };
            break :blk .{ if (every) "_" else c.source(stripParens(inner)), if (every and k + 1 < m.arms.len) ", in the last arm" else "" };
        } else if (oks == 0 and x.kind == .name and std.mem.eql(u8, x.kind.name, "_"))
            // Rust's `_` takes what the other arms leave: the value, and any error unnamed.
            .{ if (listed) "null" else "null, _", "" }
        else
            continue;
        count += 1;
        try with.print(c.arena, "{s}`{s}` for `{s}`{s}", .{ if (count == 1) ", with " else ", ", as, c.source(x), last });
        // An arm the fix moves is no edit's.
        if (last.len > 0) sure = false;
        try edits.append(c.arena, .{ .start = p.start, .end = p.end, .text = as });
    };
    const words = try c.print("{s}`match {s}.error {{`{s}{s}", .{ first, y, with.items, reads.items });
    if (!sure) return c.report(subject.start, "ok-err", message, words);
    try edits.append(c.arena, if (local)
        .{ .start = subject.end, .end = subject.end, .text = ".error" }
    else
        .{ .start = e.start, .end = subject.end, .text = try c.print("{s}match {s}.error", .{ bind, y }) });
    try c.reportFix(subject.start, "ok-err", message, .{ .text = words, .edit = edits.items });
}

/// Adds to `edits` each read, in an arm of `m`, of the name its Rust pattern binds, as
/// `y` for `Ok(v)` and `y.error` for `Err(e)`. Whether the reads are sure: the arm has
/// that one pattern, every other place its text names the name is a read the walk found
/// (no `let` of the name of its own, no field or string that spells it), and the arm
/// neither changes `y` nor holds a function literal.
fn boundReads(c: *Checker, m: ast.Match, y: []const u8, edits: *std.ArrayList(diag.Piece)) !bool {
    const file = c.src.text;
    for (m.arms) |arm| for (arm.patterns) |p| {
        if (p.kind != .value) continue;
        const side = okErr(c, p.kind.value) orelse continue;
        const n = binding(c, stripParens(p.kind.value).kind.call.args[0]) orelse continue;
        if (std.mem.eql(u8, n, "_")) continue;
        if (arm.patterns.len != 1) return false;
        const as = if (side == .ok) y else try c.print("{s}.error", .{y});
        const before = edits.items.len;
        var refs: ArmReferences = .{ .c = c, .subject = y, .fields = &.{}, .edits = edits, .bound = .{ .name = n, .as = as } };
        try ast.walk(arm.body.stmts, &refs);
        if (!refs.sure or refs.changed) return false;
        var words = std.mem.tokenizeAny(u8, file[arm.body.start..armBodyEnd(file, arm.body)], " \t\n()[]{}<>,.:;!?=+-*/%&|^~\"'@");
        var named: usize = 0;
        while (words.next()) |w| named += @intFromBool(std.mem.eql(u8, w, n));
        if (named != edits.items.len - before) return false;
    };
    return true;
}

/// How an arm of Rust's is named in a fix: by its `Ok` or `Err`, or its `_`.
fn armWord(c: *Checker, arm: ast.Match.Arm) []const u8 {
    return switch (okErr(c, arm.patterns[0].kind.value) orelse return "`_`") {
        .ok => "`Ok`",
        .err => "`Err`",
    };
}

/// Checks a pattern of a `match` on `subject`, a `String`: a string literal with no
/// `${}`, or a constant of type `String`. Its value is the place of its bytes in
/// `strings`, where bytes no earlier pattern wrote are added.
fn stringPattern(c: *Checker, e: *const ast.Expr, subject: *const ast.Expr, strings: *std.ArrayList(MatchString)) !Pattern {
    const x = c.source(e);
    const bytes = switch (e.kind) {
        .string => |b| b,
        .interp => {
            try c.report(e.start, "pattern-interpolation", try c.print("`{s}` is not a pattern: a string in a pattern is a literal, and `${{}}` computes it when the line runs", .{x}), try c.print("compare it with `if`, as in `if {s} == {s} {{`, before the `match` or inside its `_` arm; for fixed text, write it without `${{}}`, or a constant of type `String`", .{ try c.text(subject), x }));
            return .bad;
        },
        .char => {
            // The character between double quotes: `'\''` is `"'"`, and `'"'` is `"\""`.
            const inner = x[1 .. x.len - 1];
            const in_string = if (std.mem.eql(u8, inner, "\\'")) "'" else if (std.mem.eql(u8, inner, "\"")) "\\\"" else inner;
            try c.report(e.start, "type-mismatch", try c.print("`{s}` is a `u8`, and the value matched is a `String`", .{x}), try c.print("a string is written in double quotes: `\"{s}\" =>`", .{in_string}));
            return .bad;
        },
        .int => {
            try c.report(e.start, "type-mismatch", try c.print("`{s}` is an integer, and the value matched is a `String`", .{x}), try c.print("a string is written in double quotes: `\"{s}\" =>`", .{x}));
            return .bad;
        },
        .name => |n| blk: {
            // A variant of an enum, which no match on a `String` takes.
            if (ast.isTypeShaped(n) and c.findConst(n) == null and try variantFix(c, n, null) != null) return notAPattern(c, e.start, n, .string);
            const k = c.findConst(n) orelse return patternName(c, e, n, subject);
            const v = try c.constRead(e, k);
            if (v.type == .err) return .bad;
            if (v.type != .string) {
                try c.report(e.start, "type-mismatch", try c.print("`{s}` is {f}, and the value matched is a `String`", .{ x, diag.an(try c.tn(v.type)) }), "a pattern of a `match` on a `String` is a string literal, a constant of type `String`, or `_`");
                return .bad;
            }
            break :blk v.kind.string;
        },
        else => return notAPattern(c, e.start, x, .string),
    };
    for (strings.items, 0..) |s, i| if (std.mem.eql(u8, s.bytes, bytes)) return onePattern(@intCast(i));
    try strings.append(c.arena, .{ .bytes = bytes, .written = x });
    return onePattern(@intCast(strings.items.len - 1));
}

/// Reports `p`, a range in a pattern of a `match` on `subject`, a `String`: a range is
/// of numbers or characters. Two string literals as bounds give the comparison to
/// write instead.
fn stringRange(c: *Checker, p: ast.Pattern, r: ast.Pattern.Range, subject: *const ast.Expr) !Pattern {
    const x = c.src.text[p.start..p.end];
    const literal = r.start != null and r.end != null and stripParens(r.start.?).kind == .string and stripParens(r.end.?).kind == .string;
    const fix = if (literal)
        try c.print("compare it with `if`, as in `if {s} >= {s} && {s} {s} {s} {{`, before the `match` or inside its `_` arm", .{ try c.text(subject), c.source(r.start.?), try c.text(subject), if (r.inclusive) "<=" else "<", c.source(r.end.?) })
    else
        "write a string, as in `\"GET\" =>`, a constant, or `_ =>` for every other value";
    try c.report(p.start, "pattern-range", try c.print("`{s}` is not a pattern of a `match` on a `String`: a range in a pattern is of numbers or characters", .{x}), fix);
    return .bad;
}

/// Reports a pattern that is no pattern of a `match` on a `t`, written `text` at `at`.
fn notAPattern(c: *Checker, at: u32, text_: []const u8, t: Type) !Pattern {
    if (t.isInt()) {
        try c.report(at, "type-mismatch", try c.print("`{s}` is not a pattern of a `match` on {f}, whose patterns are integer literals, constants, ranges of two, and `_`", .{ text_, diag.an(try c.tn(t)) }), "write an integer, as in `7 =>`, a constant, a range, as in `0..=9 =>`, or `_ =>` for every other value");
    } else if (t == .string) {
        try c.report(at, "type-mismatch", try c.print("`{s}` is not a pattern of a `match` on a `String`, whose patterns are string literals, constants, and `_`", .{text_}), "write a string, as in `\"GET\" =>`, a constant, or `_ =>` for every other value");
    } else {
        const info = c.table.typeAt(t.namedIndex().?).*;
        try c.report(at, "type-mismatch", try c.print("`{s}` is not a pattern of a `match` on {f}, whose patterns are its variants and `_`", .{ text_, diag.an(try c.named(info)) }), try variantList(c, info));
    }
    return .bad;
}

/// Checks a pattern of a `match` on the number type `t` that is not a range: an integer
/// literal, or a constant of type `t`. Any other name is reported: a pattern binds no
/// name.
fn numberPattern(c: *Checker, e: *const ast.Expr, t: Type, subject: *const ast.Expr) !Pattern {
    switch (e.kind) {
        .char => |b| {
            if (t != .u8) return charPattern(c, e, t);
            return .{ .values = .{ .min = b, .max = b } };
        },
        // `"+"` on a byte: a byte is written in single quotes.
        .string => |bytes| if (t == .u8 and bytes.len == 1 and bytes[0] < 0x80) {
            const x = c.source(e);
            try c.report(e.start, "type-mismatch", try c.print("`{s}` is a `String`, and the value matched is a `u8`", .{x}), try c.print("a byte is written in single quotes: `{s} =>`", .{try c.byteLiteral(bytes[0])}));
            return .bad;
        } else return notAPattern(c, e.start, c.source(e), t),
        .int => {
            const v = literalValue(e).?;
            if (v < t.min() or v > t.max()) {
                return patternMisfit(c, e, t, .{ .text = try c.print("the value matched is {f}, so this arm can't match: remove it, or correct the number", .{diag.an(try c.tn(t))}) });
            }
            return .{ .values = .{ .min = v, .max = v } };
        },
        .name => |n| {
            // A variant of an enum, which no match on a number takes.
            if (ast.isTypeShaped(n) and c.findConst(n) == null and try variantFix(c, n, null) != null) return notAPattern(c, e.start, n, t);
            if (c.findConst(n) == null) return patternName(c, e, n, subject);
            return switch (try constPattern(c, e, t, subject)) {
                .value => |v| .{ .values = .{ .min = v, .max = v } },
                else => .bad,
            };
        },
        .field => switch (try constPattern(c, e, t, subject)) {
            .value => |v| return .{ .values = .{ .min = v, .max = v } },
            .bad => return .bad,
            .none => return notAPattern(c, e.start, c.source(e), t),
        },
        else => return notAPattern(c, e.start, c.source(e), t),
    }
}

/// The value of `e`, a pattern or a bound of a range in a `match` on `subject`, of the
/// integer type `t`, when it is a constant or `T.MIN` or `T.MAX`, which has the type `t`.
fn constPattern(c: *Checker, e: *const ast.Expr, t: Type, subject: *const ast.Expr) !union(enum) { value: i128, bad, none } {
    const k = stripParens(e);
    const limit = try c.typeConstant(k);
    const v = if (limit) |x|
        x
    else if (k.kind == .name) if (c.findConst(k.kind.name)) |j| try c.constRead(k, j) else return .none else return .none;
    if (v.type == .err) return .bad;
    if (v.type != t) {
        const x = c.source(k);
        const fix: Checker.Fix = if (limit != null and v.type.isInt())
            try c.fixOf(.of(k, try c.print("{s}.{s}", .{ try c.tn(t), try std.ascii.allocUpperString(c.arena, k.kind.field.name.text) })))
        else if (v.type.isInt())
            .{ .text = try c.print("declare `{s}` {f}, or match on {f}, as in `match {s}({s}) {{`", .{ x, diag.an(try c.tn(t)), diag.an(try c.tn(v.type)), try c.tn(v.type), try c.text(subject) }) }
        else
            .{ .text = try c.print("a pattern of a `match` on {f} is an integer, a constant of its type, a range of two, or `_`", .{diag.an(try c.tn(t))}) };
        try c.reportFix(k.start, "type-mismatch", try c.print("`{s}` is {f}, and the value matched is {f}", .{ x, diag.an(try c.tn(v.type)), diag.an(try c.tn(t)) }), fix);
        return .bad;
    }
    return .{ .value = v.kind.int };
}

/// Reports the character literal `e` as a pattern of a `match` on `t`, a number type
/// other than `u8`: a character literal is a `u8`.
fn charPattern(c: *Checker, e: *const ast.Expr, t: Type) !Pattern {
    try c.report(e.start, "type-mismatch", try c.print("`{s}` is a `u8`, and the value matched is {f}", .{ c.source(e), diag.an(try c.tn(t)) }), try c.print("match on a `u8`, or write the number, `{d}`", .{e.kind.char}));
    return .bad;
}

/// Reports the name `n` as a pattern at `e`, in a `match` on `subject`: a name binds no
/// value.
fn patternName(c: *Checker, e: *const ast.Expr, n: []const u8, subject: *const ast.Expr) !Pattern {
    const s = stripParens(subject);
    const fix = if (s.kind == .name)
        try c.print("write `_` to match every other value, and use `{s}` by its own name in the arm", .{s.kind.name})
    else
        try c.print("write `_` to match every other value; to use the value in the arm, name it first, as in `let x = {s}`, and write `match x {{`", .{try c.text(subject)});
    try c.report(e.start, "pattern-name", try c.print("a name in a pattern is a constant, and doesn't bind the value: the module has no constant `{s}`", .{n}), fix);
    return .bad;
}

/// Reports the integer literal `e` of a pattern, which doesn't fit `t`, the type of the
/// value matched, with `fix`.
fn patternMisfit(c: *Checker, e: *const ast.Expr, t: Type, fix: Checker.Fix) !Pattern {
    try c.reportFix(e.start, "literal-range", try doesntFit(c, e, t), fix);
    return .bad;
}

/// The error for the integer literal `e`, which doesn't fit `t`.
pub fn doesntFit(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    // A number of `c.h` is a name: its value and C's type are news to the reader.
    if (e.kind == .int) if (e.kind.int.c) |k| return c.print("`c::{s}` is {s}{d} (C: `{s}`), which doesn't fit in `{s}`", .{ k.name, if (e.kind.int.negative) "-" else "", e.kind.int.magnitude, k.c_type, try c.tn(t) });
    return c.print("`{s}` doesn't fit in `{s}`, which holds {d} to {d}", .{ try c.text(e), try c.tn(t), t.min(), t.max() });
}

/// Reports a range in a pattern with a bound left out, as in `5..` or `..=5`, with the
/// fix that writes the bound from `t`, the number type matched, or null when the type
/// is not known or is not a number.
fn openRange(c: *Checker, p: ast.Pattern, r: ast.Pattern.Range, t: ?Type) !Pattern {
    var fix: Checker.Fix = .{ .text = "write both bounds, as in `0..=9`" };
    if (t) |n| {
        if (r.start) |s| {
            fix = try c.fixOf(.{ .start = p.start, .end = p.end, .text = try c.print("{s}..={d}", .{ try c.boundText(s), n.max() }) });
        } else {
            const e = try c.boundText(r.end.?);
            fix = if (r.bare)
                .{ .text = try c.print("write `{d}..<{s}` to stop before `{s}`, or `{d}..={s}` to include it", .{ n.min(), e, e, n.min(), e }) }
            else
                try c.fixOf(.{ .start = p.start, .end = p.end, .text = try c.print("{d}{s}{s}", .{ n.min(), if (r.inclusive) "..=" else "..<", e }) });
        }
    }
    try c.reportFix(p.start, "pattern-range", try c.print("`{s}` is not a pattern: a range in a pattern has two bounds", .{c.src.text[p.start..p.end]}), fix);
    return .bad;
}

/// Reports each range with a bound left out in the patterns of `m`, a `match` whose
/// arms are not checked because the type matched is not known or is not a number.
fn openRanges(c: *Checker, m: ast.Match) !void {
    for (m.arms) |arm| for (arm.patterns) |pat| switch (pat.kind) {
        .range => |r| if (r.start == null or r.end == null) {
            _ = try openRange(c, pat, r, null);
        },
        .value => {},
    };
}

/// Checks a range in a pattern of a `match` on `subject`, of the number type `t`: two
/// bounds that fit `t`, each an integer literal or a constant of type `t`, and not an
/// empty range.
fn rangePattern(c: *Checker, p: ast.Pattern, r: ast.Pattern.Range, t: Type, subject: *const ast.Expr) !Pattern {
    const op = if (r.inclusive) "..=" else "..<";
    const text_ = c.src.text[p.start..p.end];
    const rs = r.start.?;
    const re = r.end.?;
    var bounds: [2]i128 = undefined;
    for ([_]*const ast.Expr{ rs, re }, &bounds) |bound, *value| {
        const k = stripParens(bound);
        if (k.kind == .char and t != .u8) return charPattern(c, k, t);
        if (k.kind == .int or k.kind == .char) {
            value.* = literalValue(k).?;
            continue;
        }
        switch (try constPattern(c, k, t, subject)) {
            .value => |v| value.* = v,
            .bad => return .bad,
            .none => {
                try c.report(bound.start, "pattern-range", try c.print("`{s}` is not a pattern: each bound of a range in a pattern is a literal or a constant", .{text_}), "write each bound as an integer literal, as in `0..=9`, or a constant; to compare with any other value, write `if` inside the arm");
                return .bad;
            },
        }
    }
    const a = bounds[0];
    const b = bounds[1];
    const min = t.min();
    const max = t.max();
    if (a < min or a > max or b < min or b > max) {
        // The values of the range that `t` holds.
        const lo = @max(a, min);
        const hi = @min(if (r.inclusive) b else b - 1, max);
        const name = try c.tn(t);
        const fix: Checker.Fix = if (lo > hi)
            .{ .text = try c.print("the value matched is {f}, so this arm can't match: remove it, or correct the range", .{diag.an(name)}) }
        else if (lo == min and hi == max)
            try c.fixOf(.{ .start = p.start, .end = p.end, .text = "_", .lead = try c.print("the range holds every `{s}`: write ", .{name}) })
        else if (a < min)
            try c.fixOf(.{ .start = p.start, .end = p.end, .text = try c.print("{d}{s}{s}", .{ min, op, try c.boundText(re) }), .lead = try c.print("start the range at the smallest `{s}`: write ", .{name}) })
        else
            try c.fixOf(.{ .start = p.start, .end = p.end, .text = try c.print("{s}..={d}", .{ try c.boundText(rs), max }), .lead = try c.print("end the range at the largest `{s}`: write ", .{name}) });
        return patternMisfit(c, stripParens(if (a < min or a > max) rs else re), t, fix);
    }
    if (if (r.inclusive) a > b else a >= b) {
        const sa = try c.boundText(rs);
        const sb = try c.boundText(re);
        const fix: Checker.Edit = if (a > b)
            .{ .start = p.start, .end = p.end, .text = try c.print("{s}{s}{s}", .{ sb, op, sa }), .lead = "the smaller bound comes first: write " }
        else
            .{ .start = p.start, .end = p.end, .text = sa, .lead = try c.print("to match `{s}` alone, write ", .{sa}) };
        try c.reportEdit(p.start, "empty-range", try c.print("`{s}{s}{s}` is empty, so this arm matches nothing", .{ sa, op, sb }), fix);
        return .bad;
    }
    return .{ .values = .{ .min = a, .max = if (r.inclusive) b else b - 1 } };
}

/// Checks a pattern of a `match` on the enum `s` that is not `_`: one of its variants,
/// with its fields when it has them. A variant written without its enum is reported,
/// and matches as if written with it.
fn variantPattern(c: *Checker, e: *const ast.Expr, s: u32, subject: *const ast.Expr) !Pattern {
    const info = c.table.typeAt(s).*;
    const outer_hint = c.type_hint;
    defer c.type_hint = outer_hint;
    c.type_hint = Type.ofNamed(s);
    switch (e.kind) {
        .name => |n| {
            if (info.variant(n)) |v| {
                try bareVariant(c, e, n, Type.ofNamed(s));
                return onePattern(v);
            }
            // A name that could be a variant gets the list of them.
            if (!ast.isTypeShaped(n)) return if (c.findConst(n) != null) notAPattern(c, e.start, n, Type.ofNamed(s)) else patternName(c, e, n, subject);
        },
        .dot_variant => |n| {
            try bareVariant(c, e, n.text, Type.ofNamed(s));
            return if (info.variant(n.text)) |v| onePattern(v) else .bad;
        },
        .field => |f| {
            const object = stripParens(f.object);
            if (try c.typeNamed(object)) |ty| {
                const v = try patternVariant(c, e, s, ty, f.name) orelse return .bad;
                return onePattern(v);
            }
        },
        // Rust's tuple variant, `Shape.Circle(r)`.
        .method_call => |call| {
            const object = stripParens(call.object);
            if (object.kind == .name and c.findLocal(object.kind.name) == null and c.namesType(object.kind.name) and info.variant(call.name.text) != null) {
                const t = try c.resolveType(.{ .text = object.kind.name, .start = object.start });
                if (t == .err) return .bad;
                if (t != Type.ofNamed(s)) return notAPattern(c, e.start, c.source(e), Type.ofNamed(s));
                const v = info.variant(call.name.text).?;
                return variantCall(c, e, call.name.start, try c.print("`{s}` is a variant, not a function: a pattern is just the variant name", .{try c.named(info.variantRecord(v))}), v, s, call.args, subject);
            }
        },
        // The same with the variant alone, `Circle(r)`, as after Rust's `use Shape::*`, or
        // `.Circle(r)`, as Swift's.
        .call => |call| if (info.variant(call.callee.text)) |v| if (c.findLocal(call.callee.text) == null) {
            const written = c.src.text[e.start .. call.callee.start + call.callee.text.len];
            return variantCall(c, e, call.callee.start, try c.print("`{s}` is a variant of `{s}`, not a function: a pattern is just the variant's full name", .{ written, try c.named(info) }), v, s, call.args, subject);
        },
        // A destructuring `Shape.Circle{ r: x }`, which `removedHabits` has reported: it
        // matches as its variant, so the arm is still checked.
        .struct_lit => |lit| if (lit.variant) |variant| if (c.findLocal(lit.type_name.text) == null and c.namesType(lit.type_name.text)) {
            const t = try c.resolveType(lit.type_name);
            if (t == Type.ofNamed(s)) if (info.variant(variant.text)) |v| return onePattern(v);
        },
        else => {},
    }
    return notAPattern(c, e.start, c.source(e), Type.ofNamed(s));
}

/// Reports the pattern `e`, a call of the variant `v` of the enum `s` with `args`, as
/// Rust's tuple variant is matched, and gives what it matches. Its fields are read
/// through the narrowed subject. The edit only drops what binds nothing: which field
/// each name meant is the writer's guess, and a wrong guess between two fields of one
/// type would still compile. A value it compares, as `0` in `Shape.Circle(0)`, matches
/// part of the variant, so the arm matches no values its neighbours are checked against.
fn variantCall(c: *Checker, e: *const ast.Expr, at: u32, message: []const u8, v: u32, s: u32, args: []const *ast.Expr, subject: *const ast.Expr) !Pattern {
    const r = c.table.typeAt(s).variantRecord(v);
    const full = try c.named(r);
    var binds = false;
    const compared: ?*const ast.Expr = for (args) |a| {
        const x = stripParens(a);
        if (x.kind != .name or ast.isTypeShaped(x.kind.name) or c.findConst(x.kind.name) != null) break x;
        if (!std.mem.eql(u8, x.kind.name, "_")) binds = true;
    } else null;
    if (compared) |x| {
        try c.report(at, "variant-call", message, try c.print("write `{s}`, and move the comparison with `{s}` into the arm as an `if` on the field it means, read through the subject; the arms of one variant become one", .{ full, c.source(x) }));
        return .bad;
    }
    if (!binds) {
        try c.reportEdit(at, "variant-call", message, .of(e, full));
        return onePattern(v);
    }
    if (r.fields.len == 0) {
        try c.report(at, "variant-call", message, try c.print("write `{s}`, which has no fields to read", .{full}));
        return onePattern(v);
    }
    const local = (try c.pathOf(subject)).narrowable().local != null;
    const name = if (local) c.source(stripParens(subject)) else try c.freshNamed("matched");
    var reads: std.ArrayList(u8) = .empty;
    for (r.fields, 0..) |f, i| try reads.print(c.arena, "{s}`{s}.{s}`", .{ if (i == 0) "" else if (i + 1 == r.fields.len) " and " else ", ", name, f.name });
    // A name declared before the match keeps its meaning in the arm, so an arm left
    // using it would compile and read that value, not the field.
    for (args) |a| {
        const n = stripParens(a).kind.name;
        if (c.findLocal(n) != null) try reads.print(c.arena, "; the arm's `{s}` is the `{s}` declared before the match, not a field", .{ n, n });
    }
    const fix = if (local)
        try c.print("write `{s}`, and read its fields through `{s}` in the arm: {s}", .{ full, name, reads.items })
    else
        try c.print("name the subject first, `let {s} = {s}`, then write `match {s}` and `{s}`, and read its fields through `{s}` in the arm: {s}", .{ name, c.source(subject), name, full, name, reads.items });
    try c.report(at, "variant-call", message, fix);
    return onePattern(v);
}

/// The variant of the enum `s` that a pattern `e` names as `Type.Variant`, where `Type`
/// is the struct or enum `t`. Null after an error, which it has reported.
fn patternVariant(c: *Checker, e: *const ast.Expr, s: u32, ty: Type, variant: ast.Name) !?u32 {
    if (ty == .err) return null;
    const t = ty.namedIndex() orelse {
        _ = try notAPattern(c, e.start, c.source(e), Type.ofNamed(s));
        return null;
    };
    if (t == s) return variantOf(c, s, variant, .pattern);
    const info = c.table.typeAt(s).*;
    const other = c.table.typeAt(t).*;
    if (other.variant(variant.text) != null) {
        try c.report(e.start, "type-mismatch", try c.print("`{s}` is {f}, and this `match` is on {f}", .{ c.source(e), diag.an(try c.named(other)), diag.an(try c.named(info)) }), try variantList(c, info));
    } else {
        _ = try notAPattern(c, e.start, c.source(e), Type.ofNamed(s));
    }
    return null;
}

pub const VariantUse = union(enum) { pattern, bare, literal: ast.StructLit };

pub fn variantOf(c: *Checker, s: u32, name: ast.Name, use: VariantUse) !?u32 {
    const info = c.table.typeAt(s).*;
    if (info.variant(name.text)) |v| return v;
    if (try @import("habits/flags.zig").variantHabit(c, s, name, use)) return null;
    if (try c.stdinVariantHabit(info, name)) return null;
    if (try c.hashVariantHabit(info, name)) return null;
    // Another name of a signature's algorithm, as ring's `ECDSA_P256_SHA256_FIXED`.
    if (try c.signatureVariantHabit(info, name)) return null;
    // Another language's word for what `fs::IfExists` says.
    const if_exists = info.src.in_std and std.mem.eql(u8, info.name, "fs::IfExists");
    if (if_exists) {
        const habit: ?[2][]const u8 = if (std.mem.eql(u8, name.text, "Read"))
            .{ "`fs::IfExists` has no variant `Read`: a file to read is an `fs::FileReader`, and `fs::IfExists` says what opening an `fs::FileWriter` does with a file already there", "write `fs::FileReader.open(path, io)`" }
        else if (std.mem.eql(u8, name.text, "Replace") or std.mem.eql(u8, name.text, "Atomic"))
            .{ try c.print("`fs::IfExists` has no variant `{s}`: a file replaced whole, which a reader sees old or new and never a part of, after a crash too, is written through an `fs::Draft`, which has no `fs::IfExists`; `Truncate` empties the file as it opens it, for one written as it goes", .{name.text}), "open `fs::Draft.open(path, io)` in place of the `fs::FileWriter`, written as it is, then `try (own draft).finish(io)`; or write `fs::IfExists.Truncate`" }
        else if (std.mem.eql(u8, name.text, "New"))
            .{ "`fs::IfExists` has no variant `New`: the open that fails when a file is already there is `Fail`", "write `fs::IfExists.Fail`" }
        else
            null;
        if (habit) |h| {
            try c.report(name.start, "unknown-variant", h[0], h[1]);
            return null;
        }
    }
    // C's and Go's names of a signal, as `std::Signal.SIGINT`.
    if (info.src.in_std and std.mem.eql(u8, info.name, "std::Signal")) if (signalNamed(name.text)) |v| {
        try c.report(name.start, "unknown-variant", try c.print("`std::Signal` has no variant `{s}`: a variant is named for what the signal means, not by its name in C", .{name.text}), try c.print("write `std::Signal.{s}`", .{v}));
        return null;
    };
    var near: Nearest = .{ .name = name.text };
    for (info.variants.?, 0..) |v, k| near.add(v.name.text, try c.named(info.variantRecord(@intCast(k))));
    // Another word for what `fs::IfExists` says, as `Write`, gets what each variant does.
    const fix = try near.fix(c.arena) orelse if (if_exists) "write `fs::IfExists.Truncate` to empty a file already there, `fs::IfExists.Append` to write at its end, or `fs::IfExists.Fail` to refuse it" else try variantList(c, info);
    const why = if (if_exists) ": each variant says what opening an `fs::FileWriter` does with a file already there" else "";
    try c.report(name.start, "unknown-variant", try c.print("`{s}` has no variant `{s}`{s}", .{ try c.named(info), name.text, why }), fix);
    return null;
}

/// The variants of an enum, for a fix: ``the variants of `Op` are `Op.Add` and `Op.Sub` ``.
pub fn variantList(c: *Checker, info: TypeInfo) ![]const u8 {
    const variants = info.variants.?;
    if (variants.len == 0) return c.print("`{s}` has no variants yet", .{try c.named(info)});
    var list: std.ArrayList(u8) = .empty;
    for (0..variants.len) |k| try list.print(c.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == variants.len) " and " else ", ", try c.named(info.variantRecord(@intCast(k))) });
    return c.print("the variant{s} of `{s}` {s} {s}", .{ if (variants.len == 1) "" else "s", try c.named(info), if (variants.len == 1) "is" else "are", list.items });
}

/// Reports a variant written without its enum, `.Add` or `Add` at `e`, or called, as
/// `.Add(x)`, with the fix that names the enum.
pub fn bareVariant(c: *Checker, e: *const ast.Expr, name: []const u8, want: ?Type) !void {
    const written = switch (e.kind) {
        .dot_variant => try c.print(".{s}", .{name}),
        .call => |call| c.src.text[e.start .. call.callee.start + call.callee.text.len],
        else => name,
    };
    const message = try c.print("a variant is written after the name of its enum, and `{s}` doesn't name one", .{written});
    const enums = try variantEnums(c, name, want);
    if (enums.len == 1 and e.kind != .call) return c.reportEdit(e.start, "bare-variant", message, .of(e, try c.print("{s}.{s}", .{ enums[0], name })));
    const fix = try variantFix(c, name, want) orelse try c.print("no enum of this module has a variant `{s}`: add it to one, and write that enum's name before it", .{name});
    try c.report(e.start, "bare-variant", message, fix);
}

/// The enums a variant `name` written without its enum may be of: the enum `want` is, if
/// it has the variant, or else each enum this body can see that does. An enum of another
/// module without `pub`, as `std`'s own `http::StreamState`, is no program's to name.
fn variantEnums(c: *Checker, name: []const u8, want: ?Type) ![]const []const u8 {
    if (want) |w| if (w.namedIndex()) |s| if (c.table.typeAt(s).variant(name) != null and seesType(c.src, c.table.typeAt(s).*)) {
        return c.arena.dupe([]const u8, &.{try c.named(c.table.typeAt(s).*)});
    };
    var found: std.ArrayList([]const u8) = .empty;
    for (0..c.table.nominal.count()) |k| {
        const t = c.table.typeAt(c.table.nominal.idAt(k)).*;
        if (!seesVariant(c, t, name)) continue;
        // A generic enum is written with its type arguments, which its parameters stand for.
        try found.append(c.arena, if (t.generic != null) try c.print("{s}<{s}>", .{ try c.named(t), try typeArgsText(c.arena, c.table.types(), t.args, c.src) }) else try c.named(t));
    }
    return found.items;
}

/// The one enum `variantEnums` finds for the variant `name`, when it isn't generic: null
/// when there are none or several.
pub fn variantEnum(c: *Checker, name: []const u8, want: ?Type) ?u32 {
    if (want) |w| if (w.namedIndex()) |s| if (c.table.typeAt(s).variant(name) != null and seesType(c.src, c.table.typeAt(s).*)) return s;
    var one: ?u32 = null;
    for (0..c.table.nominal.count()) |k| {
        const i = c.table.nominal.idAt(k);
        const t = c.table.typeAt(i).*;
        if (!seesVariant(c, t, name)) continue;
        if (one != null or t.generic != null) return null;
        one = @intCast(i);
    }
    return one;
}

/// Whether `t` is an enum with the variant `name` that this body can name.
fn seesVariant(c: *Checker, t: TypeInfo, name: []const u8) bool {
    return t.variant(name) != null and !(t.in_test_file and !c.file.is_test_file) and seesType(c.src, t);
}

/// The fix for the variant `name` written without its enum, in words (see
/// `variantEnums`). Null when no enum has it.
pub fn variantFix(c: *Checker, name: []const u8, want: ?Type) !?[]const u8 {
    const found = try variantEnums(c, name, want);
    if (found.len == 0) return null;
    if (found.len == 1) return try c.print("write `{s}.{s}`", .{ found[0], name });
    var list: std.ArrayList(u8) = .empty;
    for (found, 0..) |t, k| try list.print(c.arena, "{s}`{s}.{s}`", .{ if (k == 0) "" else if (k + 1 == found.len) " or " else ", ", t, name });
    return try c.print("write the name of its enum before it: {s}", .{list.items});
}

/// Selection statements never produce implicit block results.
pub fn rejectChoiceValue(c: *Checker, e: *const ast.Expr) !*C.Expr {
    if (e.kind == .@"if") {
        try c.report(e.start, "if-value", "an `if` is a statement and gives no value; its blocks hold statements, not implicit results", "declare a typed `let` before it and assign it once in each branch, as in `let result: u32`, then `if ready { result = 1 } else { result = 2 }`; for a return, put `return` inside each branch instead");
    } else {
        try c.report(e.start, "match-value", "a `match` is a statement and gives no value; its arms hold statements, not implicit results", "declare a typed `let` before the `match` and assign it once in each arm, or put `return` on its own line inside each arm");
    }
    // Its blocks aren't checked: a `let` they assign has had its error, and gets no
    // `unassigned` for a value they would have given it.
    var targets: std.ArrayList(*const ast.Expr) = .empty;
    try assignsInExpr(c.arena, e, &targets);
    for (targets.items) |t| if (stripParens(t).kind == .name) if (c.findLocal(stripParens(t).kind.name)) |i| {
        const l = &c.locals.items[i];
        l.writes += 1;
        if (l.once) l.once_failed = true;
    };
    return c.err_expr;
}
