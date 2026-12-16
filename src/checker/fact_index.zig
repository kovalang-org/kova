//! Owning-edge order for checked occurrences. Evaluation order is deliberately
//! separate: a graph can evaluate an indirect target before its arguments or a
//! store RHS before its destination without renumbering any of them.
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const fresh_stack = @import("../host/fresh_stack.zig");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

pub const Index = struct {
    a: Allocator,
    rows: std.ArrayList(F.Occurrence) = .empty,
    types: std.ArrayList(C.Type) = .empty,
    current: F.OccId = .root,

    const Walk = @import("../checked.zig").walk.Walk(*Index, false);

    pub fn build(a: Allocator, body: *const C.Body) !Index {
        var index: Index = .{ .a = a };
        errdefer index.deinit();
        const w: Walk = .{ .hooks = &index };
        const root = try index.enter(.root, null);
        for (body.locals) |local| index.leave(try index.enter(.binding, local.type));
        for (body.anons) |anon| try w.of(anon.captures);
        try w.slice(body.stmts, false);
        index.leave(root);
        return index;
    }

    pub fn deinit(index: *Index) void {
        index.rows.deinit(index.a);
        index.types.deinit(index.a);
    }

    fn enter(index: *Index, role: F.Role, typ: ?C.Type) !F.OccId {
        const id: F.OccId = @fromBackingInt(@as(u32, @intCast(index.rows.items.len)));
        const val: ?u32 = if (typ) |t| blk: {
            const n: u32 = @intCast(index.types.items.len);
            try index.types.append(index.a, t);
            break :blk n;
        } else null;
        try index.rows.append(index.a, F.Occurrence.init(index.current, undefined, role, val));
        index.current = id;
        return id;
    }

    fn leave(index: *Index, id: F.OccId) void {
        std.debug.assert(index.current == id);
        const row = &index.rows.items[@backingInt(id)];
        row.end = @intCast(index.rows.items.len);
        index.current = row.parent;
    }

    pub fn expression(index: *Index, w: Walk, expr: *C.Expr) Error!void {
        if (fresh_stack.low()) return fresh_stack.call(expression, .{ index, w, expr });
        const id = try index.enter(.expression, expr.type);
        try w.parts(expr.kind);
        index.leave(id);
    }

    pub fn statementPointer(index: *Index, w: Walk, stmt: *const C.Stmt) Error!void {
        if (fresh_stack.low()) return fresh_stack.call(statementPointer, .{ index, w, stmt });
        const id = try index.enter(.statement, null);
        try w.parts(stmt.*);
        index.leave(id);
    }

    pub fn branchBlock(index: *Index, w: Walk, part: C.Block) Error!void {
        const id = try index.enter(.block, null);
        try w.slice(part.stmts, false);
        try w.of(part.value);
        index.leave(id);
    }

    pub fn block(index: *Index, w: Walk, stmts: []C.Stmt) Error!void {
        const id = try index.enter(.block, null);
        try w.slice(stmts, false);
        index.leave(id);
    }

    pub fn assignment(index: *Index, w: Walk, store: C.Assign) Error!void {
        if (store.rhsFirst()) try w.of(store.value);
        const id = try index.enter(.destination, store.type);
        try w.of(store.bind);
        try w.of(store.path);
        index.leave(id);
        if (!store.rhsFirst()) try w.of(store.value);
    }

    /// The source, then the destination and its path, then both bounds.
    pub fn copyRun(index: *Index, w: Walk, copy: C.CopyRun) Error!void {
        try w.of(copy.src);
        const id = try index.enter(.destination, copy.type);
        try w.of(copy.path);
        index.leave(id);
        try w.of(copy.start);
        try w.of(copy.end);
    }

    pub fn call(index: *Index, w: Walk, invoked: C.Call) Error!void {
        const id = try index.enter(.call, invoked.facts_result);
        try w.callOperands(invoked, invoked.func);
        index.leave(id);
    }
};

test "shared checked nodes are separate operand occurrences" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var operand: C.Expr = .{ .type = .bool, .kind = .{ .bool = true } };
    var args = [_]*C.Expr{ &operand, &operand };
    var stmts = [_]C.Stmt{.{ .call = .{ .func = 0, .args = &args } }};
    const body: C.Body = .{ .locals = &.{}, .stmts = &stmts };
    const index = try Index.build(arena.allocator(), &body);
    try std.testing.expectEqual(@as(usize, 5), index.rows.items.len);
    try std.testing.expectEqual(F.Role.call, index.rows.items[2].meta.role);
    try std.testing.expectEqual(F.Role.expression, index.rows.items[3].meta.role);
    try std.testing.expectEqual(F.Role.expression, index.rows.items[4].meta.role);
    try std.testing.expectEqual(@as(u32, 0), index.rows.items[3].valueIndex().?);
    try std.testing.expectEqual(@as(u32, 1), index.rows.items[4].valueIndex().?);
}
