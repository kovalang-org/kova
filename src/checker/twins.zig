//! `#also_mut` declares a writable signature beside the written read-only one. Both use
//! the same body. In the writable check the receiver is writable, and calls on paths a
//! `return` or `yield` gives take their twins. Elsewhere a call takes either by its mark.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const Table = @import("tables.zig").Table;
const Signature = @import("tables.zig").Signature;
const Unit = @import("../checker.zig").Unit;
const report = @import("../checker.zig").report;
const stripParens = @import("helpers.zig").stripParens;

/// What `Checker` holds about twins: `c.twins`.
pub const CheckerState = struct {
    /// In a twin's body, the `.f` body checked again: each call of a function of a pair on a
    /// path a `return` gives, which is taken as its twin (see `returnedPath`).
    returned: std.AutoHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// A `for` whose item lies on a path the writable iterator yields.
    mutable_loops: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Each call of a twin written with `->`, in the order checked, each once (see `onlyRead`).
    arrowed: std.ArrayList(*const ast.Expr) = .empty,
    /// Each call that hands out a place that is changed, borrowed with `mut` or `->`, named
    /// writable or handed out in turn (see `wrote`).
    written: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,

    pub const walk_state = .{
        .returned = .fixed, // `returnedPath` fills it before the body is checked
        .mutable_loops = .fixed, // as `returned`
        .arrowed = .grown,
        .written = .grown,
    };
};

/// Passes over declarations and signatures use the same indices. In the checker's copy
/// only, drop `#compiler` documentation stubs and put each `#also_mut` writable header
/// directly after its declaration, sharing its body.
pub fn expand(arena: std.mem.Allocator, input: []const Unit, diags: *diag.List) ![]const Unit {
    const units = try arena.dupe(Unit, input);
    for (units) |*u| {
        const written = u.file.decls;
        var decls: std.ArrayList(ast.Decl) = .empty;
        var start: usize = 0;
        var changed = false;
        for (written, 0..) |d, i| {
            if (d != .func) continue;
            var f = d.func;
            if (u.src.in_std and f.isCompiler()) {
                try decls.appendSlice(arena, written[start..i]);
                start = i + 1;
                changed = true;
                continue;
            }
            const mark = f.alsoMut() orelse continue;
            const h = f.writableHeader() orelse {
                try report(diags, u.src, mark.start, "also-mut", if (f.arrow) "`#also_mut` declares `->` from the read-only `.` declaration, not the other way round" else "`#also_mut` needs a read-only receiver and a result that is a view of it", "remove the mark, or put it on the read-only function or iterator returning `T in receiver`");
                continue;
            };
            if (h.place.?.maybe and (f.iterator or std.mem.startsWith(u8, h.ret.?, "??"))) {
                try report(diags, u.src, mark.start, "not-built", if (f.iterator) "a writable iterator yields a place for each pass; an optional borrow of a place is not built for iterators" else "a writable place that may be absent and holds an optional is not built", "remove `#also_mut`, or return a nonoptional view");
                continue;
            }
            f.synthetic_twin = true;
            f.arrow = true;
            f.params = try arena.dupe(ast.Param, f.params);
            f.params[0] = h.value.?;
            f.place = h.place;
            try decls.appendSlice(arena, written[start .. i + 1]);
            try decls.append(arena, .{ .func = f });
            start = i + 1;
            changed = true;
        }
        if (changed) {
            try decls.appendSlice(arena, written[start..]);
            u.file.decls = decls.items;
        }
    }
    return units;
}

/// The writable shape of an already resolved read-only signature.
pub fn writableShape(arena: std.mem.Allocator, sig: Signature, place: ast.Place) !Signature {
    var twin = sig;
    const params = try arena.dupe(Signature.Param, sig.params);
    params[0].mut = true;
    twin.params = params;
    twin.place = if (place.maybe) .maybe else .whole;
    return twin;
}

/// The original signature already resolved every type, visibility and mark.
pub fn signature(arena: std.mem.Allocator, sigs: *std.ArrayList(Signature), f: ast.Fn) !void {
    const index: u32 = @intCast(sigs.items.len - 1);
    var twin = try writableShape(arena, sigs.items[index], f.place.?);
    twin.twin = true;
    twin.pair = index;
    const owner = twin.name[0 .. twin.name.len - twin.short.len - 1];
    twin.name = try std.fmt.allocPrint(arena, "{s}->{s}", .{ owner, twin.short });
    sigs.items[index].pair = index + 1;
    try sigs.append(arena, twin);
}

/// Marks calls and loops on paths the twin hands out. Walking an item's path through its
/// loop uses the collection in the enclosing scope, where the loop's item is not yet bound.
pub fn returnedPath(c: *Checker, stmts: []const ast.Stmt) !void {
    const w: PathWalk = .{ .c = c };
    if (c.iter.sig != null) try w.block(stmts) else try ast.walk(stmts, w);
}

const PathWalk = struct {
    c: *Checker,
    loop: ?*const Loop = null,

    const Loop = struct { at: u32, each: ast.For.Each, outer: ?*const Loop };
    const Error = error{OutOfMemory};

    fn path(w: PathWalk, e: *const ast.Expr) Error!void {
        var at = stripParens(e);
        while (true) at = stripParens(switch (at.kind) {
            .method_call => |m| blk: {
                if (paired(w.c.table, m.name.text)) try w.c.twins.returned.put(w.c.arena, at, {});
                break :blk m.object;
            },
            .field => |f| f.object,
            .index => |x| x.object,
            .slice => |x| if (w.c.iter.sig != null) x.object else return,
            .@"try" => |x| x,
            .name => |n| {
                var outer = w.loop;
                while (outer) |l| : (outer = l.outer) if (std.mem.eql(u8, n, l.each.item.text)) {
                    const marked = try w.c.twins.mutable_loops.getOrPut(w.c.arena, l.at);
                    if (!marked.found_existing) try (PathWalk{ .c = w.c, .loop = l.outer }).path(l.each.items);
                    return;
                };
                return;
            },
            else => return,
        });
    }

    pub fn ret(w: PathWalk, r: ast.Return) Error!void {
        if (r.value) |v| {
            if (w.c.iter.sig == null) try w.path(v);
            try w.expr(v);
        }
    }

    pub fn expr(w: PathWalk, e: *const ast.Expr) Error!void {
        if (w.c.iter.sig != null) switch (e.kind) {
            .anon => return, // its statements belong to a different function
            .@"if" => |i| {
                for (i.branches) |b| {
                    try w.expr(b.cond);
                    try w.block(b.block.stmts);
                }
                if (i.else_block) |b| {
                    try w.block(b.stmts);
                }
                return;
            },
            .match => |m| {
                try w.expr(m.subject);
                for (m.arms) |a| {
                    try ast.walk(a.guard, w);
                    try w.block(a.body.stmts);
                }
                return;
            },
            else => {},
        };
        try e.children(w);
    }

    fn block(w: PathWalk, stmts: []const ast.Stmt) Error!void {
        for (stmts) |s| switch (s) {
            .yield => |y| {
                try w.path(y.value);
                try w.expr(y.value);
            },
            .@"for" => |f| {
                try ast.walk(f.header, w);
                if (f.header == .each) {
                    const loop: Loop = .{ .at = f.start, .each = f.header.each, .outer = w.loop };
                    try (PathWalk{ .c = w.c, .loop = &loop }).block(f.body.stmts);
                } else try w.block(f.body.stmts);
            },
            // A yield in these blocks already has `yield-place`.
            .taskgroup, .lock, .hold, .unsafe => {},
            else => try ast.walk(s, w),
        };
    }
};

/// Whether a pair of functions is named `name`.
fn paired(table: *const Table, name: []const u8) bool {
    for (table.sigs) |s| if (s.pair != null and std.mem.eql(u8, s.short, name)) return true;
    return false;
}

/// Whether the method call `e` is taken with `->`: written so, or in a twin's body on a path a
/// `return` gives, where its function has a twin.
pub fn taken(c: *const Checker, e: *const ast.Expr) bool {
    return e.kind.method_call.arrow or c.twins.returned.contains(e);
}

/// Selects the signature of a pair with the requested mark. A declaration with no twin
/// stays as written, so its caller can diagnose a mismatch.
pub fn forMark(sigs: []const Signature, i: u32, arrow: bool) u32 {
    const sig = sigs[i];
    const other = sig.pair orelse return i;
    return if (arrow == sig.arrow()) i else other;
}

/// Function `i`, called by `e` on a value, or the other of its pair, as the call's mark says.
/// Notes a call of a twin written with `->` (see `onlyRead`).
pub fn chosen(c: *Checker, e: *const ast.Expr, i: u32) !u32 {
    const k = forMark(c.table.sigs, i, taken(c, e));
    const sig = c.table.sigs[k];
    if (sig.twin and !sig.iterator and e.kind.method_call.arrow) {
        for (c.twins.arrowed.items) |x| {
            if (x == e) break;
        } else try c.twins.arrowed.append(c.arena, e);
    }
    return k;
}

/// Notes `root`, a call that hands out a place, or `try` on one, as changed: borrowed, named
/// writable, or handed out in turn.
pub fn wrote(c: *Checker, root: *const ast.Expr) !void {
    const x = stripParens(root);
    try c.twins.written.put(c.arena, if (x.kind == .@"try") stripParens(x.kind.@"try") else x, {});
}

/// Reports each call of a twin written with `->` whose place is only read, once the body has no
/// other error since `errors`: its `.` function reads the same place.
pub fn onlyRead(c: *Checker, errors: usize) !void {
    if (c.diags.items.items.len > errors) return;
    for (c.twins.arrowed.items) |e| {
        if (c.twins.written.contains(e)) continue;
        const call = e.kind.method_call;
        const between = c.src.text[call.object.end..call.name.start];
        const arrow: u32 = call.object.end + @as(u32, @intCast(std.mem.indexOf(u8, between, "->") orelse continue));
        const x = c.source(e);
        const piece = try c.arena.dupe(diag.Piece, &.{.{ .start = arrow, .end = arrow + 2, .text = "." }});
        try c.reportFix(call.name.start, "extra-arrow", try c.print("`{s}` hands out a place in `{s}` to change, and here it is only read: `.{s}` reads the same place, and `->` marks a call whose place is changed", .{ x, c.source(call.object), call.name.text }), .{ .text = try c.print("write `{s}.{s}`", .{ c.source(call.object), c.src.text[call.name.start..e.end] }), .edit = piece });
    }
}

/// A receiver-view lookup with no writable signature: opt in at its declaration,
/// not at the call. A fix can edit one file; otherwise name the declaration.
pub fn unmarked(c: *Checker, e: *const ast.Expr, sig: Signature) !bool {
    if (!sig.on_value or sig.view != 0 or sig.arrow() or sig.params[0].own or sig.pair != null or sig.place != .none) return false;
    const call = e.kind.method_call;
    const name = try c.named(sig);
    const message = try c.print("`{s}` returns a read-only view: it has no writable twin `->{s}`", .{ name, sig.short });
    const fallback: Checker.Fix = if (call.arrow)
        .{ .text = try c.print("to read it, write `{s}`; to change it, use a separate operation that writes to the receiver", .{try c.fixedCall(e, sig)}) }
    else
        .{ .text = "change the receiver directly or use one of its writable operations; this call only reads it" };
    const fix: Checker.Fix = if (sig.src.in_std or @import("tables.zig").ofDep(sig.src) or sig.kind != .declared)
        fallback
    else fix: {
        const text = try c.print("put `#also_mut` above `.{s}` at {s}:{d}{s}", .{ sig.short, sig.src.name, sig.line, if (call.arrow) "" else try c.print(" and call `->{s}` to change the place", .{sig.short}) });
        // Check the written header before suggesting a mark, even across files.
        const unit = for (c.table.units) |u| {
            if (u.src == sig.src) break u;
        } else unreachable;
        const f = for (unit.file.decls) |d| {
            if (d == .func and d.func.name.start == sig.name_start) break d.func;
        } else break :fix .{ .text = text };
        const h = f.writableHeader() orelse break :fix fallback;
        if (f.alsoMut() != null or (h.place.?.maybe and (f.iterator or std.mem.startsWith(u8, h.ret.?, "??")))) break :fix fallback;
        if (sig.src != c.src) break :fix .{ .text = text };
        const at = c.src.line_starts[c.src.lineCol(f.start).line - 1];
        var edit: std.ArrayList(diag.Piece) = .empty;
        try edit.append(c.arena, .{ .start = at, .end = at, .text = "#also_mut\n" });
        if (!call.arrow) try edit.append(c.arena, dotToArrow(c, call) orelse break :fix .{ .text = text });
        break :fix .{ .text = text, .edit = edit.items };
    };
    try c.reportFix(call.name.start, "also-mut", message, fix);
    return true;
}

fn dotToArrow(c: *Checker, call: anytype) ?diag.Piece {
    const between = c.src.text[call.object.end..call.name.start];
    const dot: u32 = call.object.end + @as(u32, @intCast(std.mem.lastIndexOfScalar(u8, between, '.') orelse return null));
    return .{ .start = dot, .end = dot + 1, .text = "->" };
}

/// Reports a write through a lookup: change `.` to `->`, and opt in first if needed.
pub fn writeError(c: *Checker, e: *const ast.Expr, v: *const C.Expr, at: u32, code: []const u8, message: []const u8) !bool {
    const x = stripParens(e);
    if (x.kind != .method_call or v.kind != .call or v.kind.call.through != null) return false;
    const sig = c.table.sigs[v.kind.call.func];
    if (sig.pair == null) return unmarked(c, x, sig);
    if (sig.twin) return false;
    const call = x.kind.method_call;
    const piece = dotToArrow(c, call) orelse return false;
    try c.reportFix(at, code, message, .{ .text = try c.print("write `{s}->{s}`, which hands out the same place to change", .{ c.source(call.object), c.src.text[call.name.start..x.end] }), .edit = try c.arena.dupe(diag.Piece, &.{piece}) });
    return true;
}

/// `writeError` for a borrow whose root is a call checked already.
pub fn placeError(c: *Checker, place: *const ast.Expr, message: []const u8) !bool {
    var root = stripParens(place);
    while (true) root = stripParens(switch (root.kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        else => break,
    });
    return writeError(c, root, c.places.checked.get(root) orelse return false, place.start, "borrow-value", message);
}

/// Reports `e`, a call on a value of struct `s` of `name`, another language's writable lookup:
/// `at_mut`, `index_mut` and `get_mut`, Rust's, where `s` has `at` or `get`, whose twin is
/// `->at` or `->get`; `find`, where it has `get`. True where it did.
pub fn habit(c: *Checker, e: *const ast.Expr, s: u32, name: []const u8) !bool {
    if (e.kind != .method_call) return false;
    const call = e.kind.method_call;
    const Row = struct { names: []const []const u8, to: []const u8, arrow: bool };
    const rows = [_]Row{
        .{ .names = &.{ "at_mut", "index_mut" }, .to = "at", .arrow = true },
        .{ .names = &.{"get_mut"}, .to = "get", .arrow = true },
        .{ .names = &.{"find"}, .to = "get", .arrow = call.arrow },
    };
    const row = found: for (rows) |r| {
        for (r.names) |n| if (std.mem.eql(u8, n, name)) break :found r;
    } else return false;
    if (c.table.findAttached(s, row.to) == null) return false;
    for (call.args) |a| try c.argAlone(a);
    const mark = if (row.arrow) "->" else ".";
    const why = if (std.mem.eql(u8, row.to, "at")) "the item that must exist" else "the item that may be absent";
    const piece = try c.arena.dupe(diag.Piece, &.{.{ .start = call.object.end, .end = call.name.start + @as(u32, @intCast(name.len)), .text = try c.print("{s}{s}", .{ mark, row.to }) }});
    try c.reportFix(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: `.{s}` reads {s}, and `->{s}` hands it out to change", .{ try c.named(c.table.types()[s]), name, row.to, why, row.to }), .{ .text = try c.print("write `{s}{s}{s}{s}`", .{ c.source(call.object), mark, row.to, c.src.text[call.name.start + name.len .. e.end] }), .edit = piece });
    return true;
}

fn fixture(a: std.mem.Allocator, src: *const diag.Source, diags: *diag.List) !?C.Module {
    const parsed = try @import("../parser.zig").parse(a, src, diags);
    var lists = try diag.Source.init(a, "slice.kova", "pub struct Slice<T> { items: Ptr<T>, count: usize }\n");
    lists.in_std = true;
    lists.root = false;
    lists.module = "std";
    const list_file = try @import("../parser.zig").parseStd(a, &lists, diags);
    return @import("../checker.zig").check(a, &.{ .{ .src = src, .file = parsed }, .{ .src = &lists, .file = list_file } }, &.{"std"}, diags, .{ .purpose = .complete, .every = true, .emit = true }, "");
}

test "writable iterator yields through a list loop and delegates an item by address" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "iterator.kova",
        \\struct Pair {
        \\    slots: [2]u32
        \\}
        \\#also_mut
        \\iterator (p: Pair).numbers() u32 in p {
        \\    for n in p.slots {
        \\        yield n
        \\    }
        \\}
        \\#also_mut
        \\iterator (p: Pair).numbers_again() u32 in p {
        \\    for n in p.numbers() {
        \\        yield n
        \\    }
        \\}
        \\fn main() {
        \\    var p = Pair{slots: [10, 20]}
        \\    for i, n in mut p->numbers_again() {
        \\        n.* += u32(i) + 1
        \\    }
        \\    if p.slots[0] != 11 || p.slots[1] != 22 {
        \\        panic("writable item must refer to the original receiver")
        \\    }
        \\}
        \\
    );
    var diags: diag.List = .{ .arena = a };
    const module = try fixture(a, &src, &diags);
    if (diags.items.items.len != 0) {
        var output: std.Io.Writer.Allocating = .init(a);
        try diag.render(&output.writer, diags.items.items);
        std.debug.print("{s}", .{output.written()});
    }
    try std.testing.expectEqual(0, diags.items.items.len);
    try std.testing.expect(module != null);
}

test "a writable iterator cannot yield a copy or let its loop read the receiver" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "iterator_errors.kova",
        \\struct Parcel {
        \\    count: u32
        \\}
        \\#also_mut
        \\iterator (b: Parcel).items() u32 in b {
        \\    yield b.count
        \\}
        \\#also_mut
        \\iterator (b: Parcel).copies() u32 in b {
        \\    let x = b.count + 1
        \\    yield x
        \\}
        \\fn main() {
        \\    var b = Parcel{count: 1}
        \\    for x in mut b->items() {
        \\        x.* += b.count
        \\    }
        \\    for _ in mut b.items() {}
        \\}
        \\
    );
    var diags: diag.List = .{ .arena = a };
    _ = try fixture(a, &src, &diags);
    for ([_][]const u8{ "place-return", "loop-borrow", "loop-mut" }) |name| {
        for (diags.items.items) |d| {
            if (std.mem.eql(u8, d.name, name)) break;
        } else {
            var output: std.Io.Writer.Allocating = .init(a);
            try diag.render(&output.writer, diags.items.items);
            std.debug.print("expected {s}:\n{s}", .{ name, output.written() });
            return error.TestExpectedEqual;
        }
    }
}
