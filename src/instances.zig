//! Visit a checked body for specialization: resolve its types, calls and tables.
//! Only emission materializes changes; unchanged nodes in the checked template are shared.
//! A generic body is checked once with each type parameter a type of its own. An instance
//! replaces each type parameter with its argument. Nothing is checked again: whatever the
//! arguments, the body only moves, drops and clones what was a type parameter, and calls
//! the functions its constraints grant, or compares or hashes it as `std::Equality`,
//! `std::Order` and `std::Hash` grant, which every type argument was checked to give, or
//! works on it as a numeric constraint grants, which only a number meets: a literal or a
//! constant of the type parameter becomes the type argument's, rounded once to a float.
//!
//! Specialization changes four things: every type, through `Ctx.ty`; the function each call
//! names, through `Ctx.call`, which gives a call of a generic function the instance for its
//! type arguments, and a call of a function a constraint grants the type argument's own;
//! the function each function value names, through `Ctx.funcValue`, in the same way; and
//! the table each value borrowed as an interface takes, through `Ctx.tableOf`. The checked
//! walker visits the rest field by field. Non-generic bodies still resolve tables and thunks.
//! Anonymous functions are specialized as part of their parent.

const std = @import("std");
const C = @import("checked.zig");
const Type = C.Type;
const checked_walk = @import("checked.zig").walk;

const Error = error{OutOfMemory};

/// The private checks in std's heap source, both parameterized by the heap's item type.
pub const HeapCheck = enum {
    item,
    items,

    pub fn of(in_std: bool, file: []const u8, name: []const u8) ?HeapCheck {
        if (!in_std or !std.mem.eql(u8, file, "std/heap.kova")) return null;
        if (std.mem.eql(u8, name, "check_nan_item")) return .item;
        if (std.mem.eql(u8, name, "check_nan_items")) return .items;
        return null;
    }
};

/// Development counters for the checked specialization boundary.
pub const Census = struct {
    pub const Kind = enum { declaration, instance, test_ };
    pub const Count = struct { visited: usize = 0, rewritten: usize = 0 };
    counts: std.EnumArray(Kind, Count) = .initFill(.{}),

    pub fn record(s: *Census, kind: Kind, source: C.Body, result: C.Body) void {
        const c = s.counts.getPtr(kind);
        c.visited += 1;
        if (source.stmts.ptr != result.stmts.ptr or source.locals.ptr != result.locals.ptr or
            source.anons.ptr != result.anons.ptr or source.formats.ptr != result.formats.ptr) c.rewritten += 1;
    }
};

/// The CLI counts one compilation at a time, including work it hands off to a joined thread.
pub var census: ?*Census = null;

/// Build-local occurrence to resolved constant, for one instance. The open
/// expression is unique to this use; neither expression is modified.
pub const DefaultBindings = std.AutoHashMapUnmanaged(*const C.Expr, *C.Expr);

/// `Ctx` has `fn ty(Ctx, Type) Error!Type`, the type that replaces a type;
/// `fn call(Ctx, C.Call) Error!u32`, the function a call names, given its type arguments
/// before `ty` changes them; `fn tableOf(Ctx, Type, u32) Error!u32`, the table of a
/// type, which `ty` has changed, borrowed as an interface; and `fn funcValue(Ctx, …, Type)
/// Error!u32`, the function a function value names, given its type, which `ty` has changed;
/// and `fn hashed(Ctx) void`, told of each `.hash()` the compiler writes in the body.
/// An instance's `Ctx` also has `fn omitCall(Ctx, C.Call) Error!bool` for stand-alone
/// calls of private builtins that do no work for this type argument.
pub fn Copier(comptime Ctx: type) type {
    return Specialize(Ctx, true);
}

/// Runs the same specialization callbacks in the same order, without building a body.
/// Only the top-level substituted format types are returned, for the reach pass.
pub fn Validator(comptime Ctx: type) type {
    return Specialize(Ctx, false);
}

fn Specialize(comptime Ctx: type, comptime emit: bool) type {
    return struct {
        arena: std.mem.Allocator,
        ctx: Ctx,
        defaults: *const DefaultBindings = &.empty,
        instance: u32 = @import("checked.zig").facts.BodyKey.template,

        const Self = @This();
        const Walk = checked_walk.Walk(Self, emit);

        pub fn body(s: Self, b: C.Body) Error!if (emit) C.Body else []const Type {
            return (Walk{ .hooks = s }).body(b, true);
        }

        pub fn bodyFormats(_: Self, walk: Walk, formats: []const Type, comptime root: bool) Error!if (emit or root) []const Type else void {
            return walk.slice(formats, emit or root);
        }

        pub fn ty(s: Self, t: Type) Error!Type {
            return s.ctx.ty(t);
        }

        pub fn sourceExpr(s: Self, ptr: *C.Expr) *C.Expr {
            return s.defaults.get(ptr) orelse ptr;
        }

        /// A `Ctx` may also hear each statement and expression first (`enterStmt`, `enterExpr`).
        pub inline fn enterStmt(s: Self, stmt: C.Stmt) Error!void {
            if (@hasDecl(@typeInfo(Ctx).pointer.child, "enterStmt")) try s.ctx.enterStmt(stmt);
        }

        pub inline fn enterExpr(s: Self, x: *const C.Expr) Error!void {
            if (@hasDecl(@typeInfo(Ctx).pointer.child, "enterExpr")) try s.ctx.enterExpr(x);
        }

        const Context = @typeInfo(Ctx).pointer.child;
        pub const finishBody = if (@hasDecl(Context, "finishBody") and @TypeOf(Context.finishBody) != @TypeOf(null)) endBody else null;

        inline fn endBody(s: Self) Error!void {
            try s.ctx.finishBody();
        }

        pub fn omitStmt(s: Self, stmt: C.Stmt) Error!bool {
            if (!@hasDecl(@typeInfo(Ctx).pointer.child, "omitCall")) return false;
            return stmt == .call and try s.ctx.omitCall(stmt.call);
        }

        /// Resolve the target before substituting its operands. Indirect calls have no
        /// function index to resolve, but can still affect reachability.
        pub fn call(s: Self, walk: Walk, c: C.Call) Error!Walk.Output(C.Call) {
            const func = if (c.through == null) try s.ctx.call(c) else blk: {
                if (@hasDecl(@typeInfo(Ctx).pointer.child, "observeIndirect")) try s.ctx.observeIndirect();
                break :blk c.func;
            };
            return walk.callOperands(c, func);
        }

        pub fn assignmentTarget(s: Self, c: C.Call) Error!u32 {
            return s.ctx.call(c);
        }

        pub fn callArgs(s: Self, walk: Walk, c: C.Call) Error!Walk.Output([]*C.Expr) {
            if (!@hasField(@typeInfo(Ctx).pointer.child, "args_of")) return walk.of(c.args);
            const outer = s.ctx.args_of;
            defer s.ctx.args_of = outer;
            if (c.location()) |l| s.ctx.args_of = l;
            return walk.of(c.args);
        }

        pub fn funcValue(s: Self, f: @FieldType(C.Expr.Kind, "func"), t: Type) Error!Walk.Output(C.Expr.Kind) {
            const func = try s.ctx.funcValue(f, t);
            return if (emit) .{ .func = .{ .func = func } } else {};
        }

        pub fn tableOf(s: Self, impl: Type, iface: u32) Error!u32 {
            return s.ctx.tableOf(impl, iface);
        }

        pub fn kind(s: Self, walk: Walk, k: C.Expr.Kind, t: Type) Error!Walk.Output(C.Expr.Kind) {
            if (k == .hash) s.ctx.hashed();
            // A literal of a type parameter under a numeric constraint, rounded once to
            // the float its type argument is, and a constant of it.
            if (emit) switch (k) {
                .int => |n| if (t.isFloat()) return .{ .float = if (t == .f32) @as(f32, @floatFromInt(n)) else @floatFromInt(n) },
                .param_float => |x| if (t.isFloat()) return .{ .float = if (t == .f32) x.f32 else x.f64 },
                .type_const => |x| if (t.isNumber()) return x.of(t),
                else => {},
            };
            return walk.parts(k);
        }
    };
}

test "validation resolves a call and interface conversion without allocating a body" {
    const iface = Type.ofNamed(7);
    const Context = struct {
        visited: enum { start, call, table, unexpected } = .start,

        pub fn ty(_: *@This(), t: Type) Error!Type {
            return if (t == .u8) .u32 else t;
        }

        pub fn call(c: *@This(), site: C.Call) Error!u32 {
            c.visited = if (c.visited == .start and site.func == 1) .call else .unexpected;
            return 2;
        }

        pub fn tableOf(c: *@This(), impl: Type, index: u32) Error!u32 {
            c.visited = if (c.visited == .call and impl == .u32 and index == 7) .table else .unexpected;
            return 0;
        }

        pub fn hashed(_: *@This()) void {
            unreachable;
        }

        pub fn funcValue(_: *@This(), _: @FieldType(C.Expr.Kind, "func"), _: Type) Error!u32 {
            unreachable;
        }
    };
    var literal: C.Expr = .{ .type = .u8, .kind = .{ .int = 1 } };
    var borrowed: C.Expr = .{ .type = iface, .kind = .{ .dyn = .{ .operand = &literal, .borrowed = true } } };
    var actuals = [_]*C.Expr{&borrowed};
    var stmts = [_]C.Stmt{.{ .call = .{ .func = 1, .args = &actuals } }};
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    var context: Context = .{};
    const input: C.Body = .{ .locals = &.{}, .stmts = &stmts, .formats = &.{.u64} };
    const validator: Validator(*Context) = .{ .arena = empty.allocator(), .ctx = &context };
    const formats = try validator.body(input);
    try std.testing.expectEqual(.table, context.visited);
    const copier: Copier(*Context) = .{ .arena = empty.allocator(), .ctx = &context };
    try std.testing.expectError(error.OutOfMemory, copier.body(input));
    try std.testing.expectEqualSlices(Type, &.{.u64}, formats);
    try std.testing.expectEqual(@as(u32, 1), stmts[0].call.func);
    try std.testing.expectEqual(Type.u8, literal.type);
}

test "specialization shares unchanged nodes and reads defaults without modifying the template" {
    const Identity = struct {
        pub fn ty(_: *@This(), t: Type) Error!Type {
            return t;
        }

        pub fn call(_: *@This(), c: C.Call) Error!u32 {
            return c.func;
        }

        pub fn tableOf(_: *@This(), _: Type, _: u32) Error!u32 {
            unreachable;
        }

        pub fn hashed(_: *@This()) void {
            unreachable;
        }

        pub fn funcValue(_: *@This(), f: @FieldType(C.Expr.Kind, "func"), _: Type) Error!u32 {
            return f.func;
        }
    };
    var literal: C.Expr = .{ .type = .u32, .kind = .{ .int = 1 } };
    var actuals = [_]*C.Expr{&literal};
    var stmts = [_]C.Stmt{.{ .call = .{ .func = 1, .args = &actuals } }};
    const input: C.Body = .{ .locals = &.{}, .stmts = &stmts, .formats = &.{.u64} };
    var context: Identity = .{};
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    const copier: Copier(*Identity) = .{ .arena = empty.allocator(), .ctx = &context };
    const shared = try copier.body(input);
    try std.testing.expect(shared.stmts.ptr == input.stmts.ptr);
    try std.testing.expect(shared.formats.ptr == input.formats.ptr);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var first: C.Expr = .{ .type = .u32, .kind = .{ .int = 2 } };
    var second: C.Expr = .{ .type = .u32, .kind = .{ .int = 3 } };
    var bindings: DefaultBindings = .empty;
    const resolved: Copier(*Identity) = .{ .arena = arena.allocator(), .ctx = &context, .defaults = &bindings };
    try bindings.put(arena.allocator(), &literal, &first);
    const copied = try resolved.body(input);
    bindings.clearRetainingCapacity();
    try bindings.put(arena.allocator(), &literal, &second);
    const other = try resolved.body(input);
    bindings.clearRetainingCapacity();
    const no_default = try resolved.body(input);
    try std.testing.expect(no_default.stmts.ptr == input.stmts.ptr);
    try std.testing.expect(copied.stmts[0].call.args[0] == &first);
    try std.testing.expect(other.stmts[0].call.args[0] == &second);
    try std.testing.expect(input.stmts[0].call.args[0] == &literal);
}

test "checked occurrences survive shared nodes, defaults, omitted calls and anonymous frames" {
    const F = @import("checked.zig").facts;
    const Instance = struct {
        replacement: Type,
        omit: bool,

        pub fn ty(c: *@This(), t: Type) Error!Type {
            return if (t == .u32) c.replacement else t;
        }
        pub fn call(_: *@This(), site: C.Call) Error!u32 {
            return site.func;
        }
        pub fn omitCall(c: *@This(), site: C.Call) Error!bool {
            return c.omit and site.func == 0;
        }
        pub fn tableOf(_: *@This(), _: Type, _: u32) Error!u32 {
            unreachable;
        }
        pub fn hashed(_: *@This()) void {
            unreachable;
        }
        pub fn funcValue(_: *@This(), f: @FieldType(C.Expr.Kind, "func"), _: Type) Error!u32 {
            return f.func;
        }
    };
    // Two uses of one literal in this frame, and a third in a different frame.
    var shared: C.Expr = .{ .type = .u32, .kind = .{ .int = 7 } };
    var default: C.Expr = .{ .type = .u32, .kind = .{ .wrap_convert = &shared } };
    var resolved: C.Expr = .{ .type = .u64, .kind = .{ .int = 2 } };
    var anon_expr: C.Expr = .{ .type = .u32, .kind = .{ .anon = 0 } };
    var args = [_]*C.Expr{&shared};
    var stmts = [_]C.Stmt{ .{ .call = .{ .func = 0, .args = &args } }, .{ .eval = &shared }, .{ .eval = &default }, .{ .eval = &anon_expr } };
    var nested_stmts = [_]C.Stmt{.{ .eval = &shared }};
    const rows: []const F.Occurrence = &.{
        F.Occurrence.init(.root, 11, .root, null),
        F.Occurrence.init(.root, 4, .statement, null),
        F.Occurrence.init(@fromBackingInt(1), 4, .call, null),
        F.Occurrence.init(@fromBackingInt(2), 4, .expression, 0),
        F.Occurrence.init(.root, 6, .statement, null),
        F.Occurrence.init(@fromBackingInt(4), 6, .expression, 1),
        F.Occurrence.init(.root, 9, .statement, null),
        F.Occurrence.init(@fromBackingInt(6), 9, .expression, 2),
        F.Occurrence.init(@fromBackingInt(7), 9, .expression, 3),
        F.Occurrence.init(.root, 11, .statement, null),
        F.Occurrence.init(@fromBackingInt(9), 11, .expression, 4),
    };
    const nested_rows: []const F.Occurrence = &.{
        F.Occurrence.init(.root, 3, .root, null),
        F.Occurrence.init(.root, 3, .statement, null),
        F.Occurrence.init(@fromBackingInt(1), 3, .expression, 0),
    };
    const anon_facts: F.Body = .{ .template = &.{ .occurrences = nested_rows, .values = &.{.{ .source = .u32 }}, .binding_count = 0 } };
    const anons: []const C.Anon = &.{.{ .body = .{ .locals = &.{}, .stmts = &nested_stmts, .facts = &anon_facts }, .first_param = 0, .params = 0, .ret = null, .captures = &.{}, .file = "", .in_std = false }};
    const values: [5]F.ValueRow = @splat(.{ .source = .u32 });
    const frame: F.Body = .{ .template = &.{ .occurrences = rows, .values = &values, .binding_count = 0 } };
    const body: C.Body = .{ .locals = &.{}, .stmts = &stmts, .anons = anons, .facts = &frame };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var defaults: DefaultBindings = .empty;
    try defaults.put(a, &default, &resolved);
    var small: Instance = .{ .replacement = .u16, .omit = false };
    var large: Instance = .{ .replacement = .u64, .omit = true };
    const left = try (Copier(*Instance){ .arena = a, .ctx = &small, .instance = 1 }).body(body);
    const right = try (Copier(*Instance){ .arena = a, .ctx = &large, .defaults = &defaults, .instance = 2 }).body(body);
    try std.testing.expect(left.facts.?.template == right.facts.?.template);
    try std.testing.expect(!left.facts.?.key.eql(right.facts.?.key));
    try std.testing.expectEqual(@as(u32, 2), right.anons[0].body.facts.?.key.instance);
    try std.testing.expect(left.facts.?.value(@fromBackingInt(3)) != null);
    try std.testing.expect(right.facts.?.value(@fromBackingInt(3)) == null);
    try std.testing.expectEqual(Type.u16, left.facts.?.value(@fromBackingInt(5)).?.type.source);
    try std.testing.expectEqual(Type.u64, right.facts.?.value(@fromBackingInt(5)).?.type.source);
    try std.testing.expect(right.stmts[1].eval == &resolved);
    try std.testing.expect(right.facts.?.value(@fromBackingInt(8)) == null);
    try std.testing.expectEqual(Type.u64, right.facts.?.value(@fromBackingInt(10)).?.type.source);
    try std.testing.expectEqual(Type.u64, right.facts.?.value(@fromBackingInt(7)).?.type.source);
    try std.testing.expect(left.anons[0].body.facts.?.template == right.anons[0].body.facts.?.template);
    try std.testing.expectEqual(Type.u64, right.anons[0].body.facts.?.value(@fromBackingInt(2)).?.type.source);
}
