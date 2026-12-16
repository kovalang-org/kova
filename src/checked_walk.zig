//! Checked body traversal, either read-only or copy on first change.

const std = @import("std");
const C = @import("checked.zig");
const Type = C.Type;
const F = @import("facts.zig");
const fresh_stack = @import("host/fresh_stack.zig");
const Error = error{OutOfMemory};

/// Hooks handle body format types, calls before their operands, and function values.
/// Specialization also supplies hooks for types, defaults and rewrites. `enterStmt` and
/// `enterExpr` hear each statement and expression before its parts, in walk order. Neither
/// the hooks nor the walk see syntax inside a checked interpolation's `Spec`.
pub fn Walk(comptime Hooks: type, comptime emit: bool) type {
    return struct {
        hooks: Hooks,
        replay: if (emit) ?*F.Replay else void = if (emit) null else {},
        folding_default: if (emit) bool else void = if (emit) false else {},

        const Self = @This();
        const HookDecl = if (@typeInfo(Hooks) == .pointer) @typeInfo(Hooks).pointer.child else Hooks;

        pub fn Output(comptime T: type) type {
            return if (emit) T else void;
        }

        pub fn body(outer: Self, b: C.Body, comptime root: bool) Error!if (emit) C.Body else if (root) []const Type else void {
            var w = outer;
            var replay: F.Replay = undefined;
            if (emit) {
                w.replay = if (b.facts) |facts| blk: {
                    replay = .init(facts);
                    break :blk &replay;
                } else null;
            }
            const locals = try w.of(b.locals);
            if (emit) if (w.replay) |r| {
                if (locals.ptr != b.locals.ptr) for (b.locals, locals, 1..) |source, local, i| {
                    try w.replayType(r, @fromBackingInt(@intCast(i)), source.type, local.type);
                };
            };
            const formats = if (@hasDecl(HookDecl, "bodyFormats")) try w.hooks.bodyFormats(w, b.formats, root) else {};
            // In each anonymous function, visit its body before its return type
            // and captures, and all anonymous functions before the statements.
            const anons = try w.of(b.anons);
            const stmts = try w.slice(b.stmts, emit);
            if (@hasDecl(HookDecl, "finishBody") and @TypeOf(HookDecl.finishBody) != @TypeOf(null)) try w.hooks.finishBody();
            if (emit) return .{ .locals = locals, .formats = formats, .anons = anons, .stmts = stmts, .end = b.end, .facts = if (w.replay) |r| try r.seal(w.hooks.arena, w.hooks.instance) else null, .calls_c = b.calls_c, .foreign_call = b.foreign_call };
            if (root) return formats;
        }

        pub fn of(w: Self, v: anytype) Error!Output(@TypeOf(v)) {
            const T = @TypeOf(v);
            if (comptime !holds(T)) return if (emit) v else {};
            if (T == C.Body) return w.body(v, false);
            if (T == C.Block and @hasDecl(HookDecl, "branchBlock")) return w.hooks.branchBlock(w, v);
            if (T == C.Assign and @hasDecl(HookDecl, "assignment")) return w.hooks.assignment(w, v);
            if (T == C.CopyRun and @hasDecl(HookDecl, "copyRun")) return w.hooks.copyRun(w, v);
            if (T == []C.Stmt and @hasDecl(HookDecl, "block")) return w.hooks.block(w, v);
            if (T == *C.Expr and @hasDecl(HookDecl, "expression")) return w.hooks.expression(w, v);
            if (T == C.Call) {
                if (emit) if (w.replay) |r| {
                    const site = r.take(.call);
                    if (v.facts_result) |t| try w.replayType(r, site, t, try w.ty(t));
                };
                return w.hooks.call(w, v);
            }
            if (T == C.Assign and (emit or @hasDecl(HookDecl, "assignmentTarget"))) return w.assignment(v, if (emit) w.replay else null);
            if (emit and T == C.CopyRun) return w.copyRun(v, w.replay);
            if (emit) if (w.replay) |r| {
                if (T == []C.Stmt) _ = r.take(.block);
                if (T == C.Stmt) _ = r.take(.statement);
                if (T == *C.Expr) return w.replayExpr(v, r);
            };
            if ((T == *C.Stmt or T == *const C.Stmt) and @hasDecl(HookDecl, "statementPointer")) return w.hooks.statementPointer(w, v);
            if (T == C.Stmt and @hasDecl(HookDecl, "enterStmt")) try w.hooks.enterStmt(v);
            if (T == C.Stmt and @hasDecl(HookDecl, "stmt")) return w.hooks.stmt(w, v);
            if (T == Type or T == C.Expr) {
                const out = if (T == Type) try w.ty(v) else try w.expr(v);
                return if (emit) out else {};
            }
            switch (@typeInfo(T)) {
                .optional => {
                    if (v) |x| return try w.of(x);
                    return if (emit) null else {};
                },
                .pointer => |p| switch (p.size) {
                    .slice => return w.slice(v, emit),
                    .one => {
                        const source = if (p.child == C.Expr) w.sourceExpr(v) else v;
                        const item = try w.of(source.*);
                        return if (emit) w.copyNode(source, item) else {};
                    },
                    else => comptime unreachable,
                },
                .array => {
                    var out: Output(T) = undefined;
                    for (v, 0..) |x, i| {
                        const item = try w.of(x);
                        if (emit) out[i] = item;
                    }
                    return out;
                },
                .@"struct", .@"union" => return w.parts(v),
                else => comptime unreachable,
            }
        }

        /// Copying in a read-only walk is only for the root's returned format types.
        pub fn slice(w: Self, items: anytype, comptime copy: bool) Error!if (copy) @TypeOf(items) else void {
            const T = @typeInfo(@TypeOf(items)).pointer.child;
            var out: ?[]T = null;
            var n: usize = 0;
            for (items) |*ptr| {
                const x = ptr.*;
                if (T == C.Stmt and @hasDecl(HookDecl, "omitStmt")) {
                    if (try w.hooks.omitStmt(x)) {
                        if (emit) if (w.replay) |r| try r.omit(w.hooks.arena, .statement);
                        if (copy and out == null) out = try w.hooks.arena.dupe(T, items);
                        continue;
                    }
                }
                const item = if (copy and !emit) blk: {
                    comptime std.debug.assert(T == Type);
                    break :blk try w.ty(x);
                } else if (T == C.Stmt and @hasDecl(HookDecl, "statementPointer")) try w.hooks.statementPointer(w, ptr) else try w.of(x);
                if (copy) {
                    if (out == null and !std.meta.eql(items[n], item)) out = try w.hooks.arena.dupe(T, items);
                    if (out) |xs| xs[n] = item;
                    n += 1;
                }
            }
            return if (copy) if (out) |xs| xs[0..n] else items else {};
        }

        pub fn parts(w: Self, v: anytype) Error!Output(@TypeOf(v)) {
            const T = @TypeOf(v);
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    var out: Output(T) = undefined;
                    inline for (info.field_names) |name| {
                        const field = try w.of(@field(v, name));
                        if (emit) @field(out, name) = field;
                    }
                    return out;
                },
                .@"union" => switch (v) {
                    inline else => |x, tag| {
                        const part = try w.of(x);
                        return if (emit) @unionInit(T, @tagName(tag), part) else {};
                    },
                },
                else => comptime unreachable,
            }
        }

        /// Visit arguments before the indirect callee, outside the argument hook's scope.
        pub fn callOperands(w: Self, c: C.Call, func: u32) Error!Output(C.Call) {
            const args = if (@hasDecl(HookDecl, "callArgs")) try w.hooks.callArgs(w, c) else try w.of(c.args);
            const through = try w.of(c.through);
            return if (emit) .{ .func = func, .args = args, .through = through, .loc = c.loc, .reversed = c.reversed, .facts_result = if (c.facts_result) |t| try w.ty(t) else null } else {};
        }

        fn ty(w: Self, t: Type) Error!Type {
            return if (@hasDecl(HookDecl, "ty")) w.hooks.ty(t) else t;
        }

        fn assignment(w: Self, value: C.Assign, r: ?*F.Replay) Error!Output(C.Assign) {
            const target = if (@hasDecl(HookDecl, "assignmentTarget"))
                if (value.func) |func| try w.hooks.assignmentTarget(.{ .func = func, .args = &.{}, .type_args = value.type_args, .loc = &value.loc }) else null
            else
                value.func;
            // Validation records calls for the copier. A plain store visits
            // its RHS before any calls in the destination, not in field order.
            const first = value.rhsFirst();
            const rhs = if (first) try w.of(value.value) else undefined;
            const site = if (r) |replay| replay.take(.destination) else .root;
            const bind = try w.of(value.bind);
            const path = try w.of(value.path);
            const resolved = try w.ty(value.type);
            if (emit) if (r) |replay| try w.replayType(replay, site, value.type, resolved);
            const result = if (first) rhs else try w.of(value.value);
            if (!emit) return w.of(value.type_args);
            var out = value;
            out.func = target;
            out.type_args = &.{};
            out.bind = bind;
            out.path = path;
            out.type = resolved;
            out.value = result;
            return out;
        }

        fn copyRun(w: Self, value: C.CopyRun, r: ?*F.Replay) Error!C.CopyRun {
            var out = value;
            out.src = try w.of(value.src);
            const site = if (r) |replay| replay.take(.destination) else .root;
            out.path = try w.of(value.path);
            out.type = try w.ty(value.type);
            if (r) |replay| try w.replayType(replay, site, value.type, out.type);
            out.start = try w.of(value.start);
            out.end = try w.of(value.end);
            return out;
        }

        fn replayExpr(w: Self, ptr: *C.Expr, r: *F.Replay) Error!*C.Expr {
            if (fresh_stack.low()) return fresh_stack.call(replayExpr, .{ w, ptr, r });
            const id = r.take(.expression);
            const source = w.sourceExpr(ptr);
            var checked = w;
            checked.folding_default = w.folding_default or source != ptr;
            const item = try checked.expr(source.*);
            if (checked.folding_default) try r.finishFold(w.hooks.arena, id);
            try checked.replayType(r, id, ptr.type, item.type);
            return w.copyNode(source, item);
        }

        /// The template is indexed from the same checked tree. Read its type
        /// column only when substitution changes a type, or when a resolved
        /// default supplies a different subtree from the one that was indexed.
        inline fn replayType(w: Self, r: *F.Replay, id: F.OccId, before: Type, after: Type) Error!void {
            if (w.folding_default or before != after) try r.edit(w.hooks.arena, id, after);
        }

        fn sourceExpr(w: Self, ptr: *C.Expr) *C.Expr {
            return if (@hasDecl(HookDecl, "sourceExpr")) w.hooks.sourceExpr(ptr) else ptr;
        }

        fn copyNode(w: Self, source: anytype, item: @TypeOf(source.*)) Error!@TypeOf(source) {
            if (std.meta.eql(source.*, item)) return source;
            const out = try w.hooks.arena.create(@TypeOf(item));
            out.* = item;
            return out;
        }

        fn expr(w: Self, e: C.Expr) Error!if (emit) C.Expr else Type {
            if (e.kind == .binary and (!emit or w.replay == null)) return w.binaryRun(e);
            // A run of calls or fields, as `b.add(1).add(2)…`, nests as long as it is written.
            if (fresh_stack.low()) return fresh_stack.call(expr, .{ w, e });
            if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(&e);
            const t = try w.ty(e.type);
            const kind: Output(C.Expr.Kind) = switch (e.kind) {
                .func => |f| try w.hooks.funcValue(f, t),
                .dyn => |d| if (@hasDecl(HookDecl, "tableOf")) blk: {
                    const operand = if (emit) try w.of(d.operand) else try w.expr(d.operand.*);
                    const table = try w.hooks.tableOf(if (emit) operand.type else operand, t.namedIndex().?);
                    break :blk if (emit) .{ .dyn = .{ .operand = operand, .table = table, .borrowed = d.borrowed } } else {};
                } else try w.exprKind(e.kind, t),
                else => try w.exprKind(e.kind, t),
            };
            return if (emit) .{ .type = t, .kind = kind, .constant_array = e.constant_array, .run_item = e.run_item, .intent = e.intent, .origin = e.origin } else t;
        }

        fn exprKind(w: Self, kind: C.Expr.Kind, t: Type) Error!Output(C.Expr.Kind) {
            return if (@hasDecl(HookDecl, "kind")) w.hooks.kind(w, kind, t) else w.parts(kind);
        }

        /// Visit the left spine without recursion, in the same order as the fields:
        /// each node's type before both operands, then the right operands on the way back.
        fn binaryRun(w: Self, top: C.Expr) Error!if (emit) C.Expr else Type {
            if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(&top);
            const t = try w.ty(top.type);
            const scratch = std.heap.smp_allocator;
            var run: std.ArrayList(struct { *C.Expr, Type }) = .empty;
            defer run.deinit(scratch);
            var lhs = top.kind.binary.lhs;
            while (true) {
                const source = w.sourceExpr(lhs);
                if (source.kind != .binary) break;
                if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(source);
                try run.append(scratch, .{ source, try w.ty(source.type) });
                lhs = source.kind.binary.lhs;
            }
            var walked = try w.of(lhs);
            while (run.pop()) |node| {
                const source, const node_type = node;
                const item = try w.binaryNode(source.*, node_type, walked);
                if (emit) walked = try w.copyNode(source, item);
            }
            const out = try w.binaryNode(top, t, walked);
            return if (emit) out else t;
        }

        fn binaryNode(w: Self, e: C.Expr, t: Type, lhs: Output(*C.Expr)) Error!Output(C.Expr) {
            const b = e.kind.binary;
            const rhs = try w.of(b.rhs);
            return if (emit) .{ .type = t, .kind = .{ .binary = .{ .op = b.op, .lhs = lhs, .rhs = rhs, .loc = b.loc } }, .constant_array = e.constant_array, .intent = e.intent, .origin = e.origin } else {};
        }

        /// Stop the comptime search at recursive nodes, and prune parts with no
        /// checked children or types, such as locations, names and paths.
        fn holds(comptime T: type) bool {
            if (T == Type) return @hasDecl(HookDecl, "ty");
            if (T == C.Expr or T == C.Stmt or T == C.Call or T == C.Body) return true;
            if (T == C.Spec) return false;
            switch (@typeInfo(T)) {
                .optional => |o| return holds(o.child),
                .pointer => |p| return holds(p.child),
                .array => |a| return holds(a.child),
                inline .@"struct", .@"union" => |info| {
                    inline for (info.field_types) |f| if (holds(f)) return true;
                    return false;
                },
                .int, .float, .bool, .@"enum", .void => return false,
                else => @compileError("checked walk can't tell what a " ++ @typeName(T) ++ " holds"),
            }
        }
    };
}
