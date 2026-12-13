//! Declarations and exact-match resolution for operators on named values.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const diag = @import("../diag.zig");
const Checker = @import("../checker.zig").Checker;
const report = @import("../checker.zig").report;
const declarations = @import("declarations.zig");
const generics = @import("generics.zig");
const calls = @import("calls.zig");
const helpers = @import("helpers.zig");
const tables = @import("tables.zig");
const types = @import("types.zig");
const written_types = @import("written_types.zig");
const Type = C.Type;
const Signature = tables.Signature;
const Allocator = std.mem.Allocator;

/// Bare operand declarations, with a separate slot for the one possible scalar.
const Key = struct { op: ast.Operator, left: Type, right: Type };
pub const Index = @import("type_job.zig").Overlay(std.AutoHashMapUnmanaged(Key, u32), Key, u32);
const scalar: Type = .err;

fn nominal(store: *const types.Types, t: Type) ?u32 {
    const i = t.namedIndex() orelse return null;
    const info = store.typeAt(i).*;
    if (info.param or info.iface != null or info.array != null or info.pointer or info.func != null or info.c_record != null or (store.sliceItem(t) != null and !info.src.in_std)) return null;
    return info.decl(i);
}

fn number(store: *const types.Types, t: Type) bool {
    if (t.isNumber()) return true;
    const i = t.namedIndex() orelse return false;
    return store.typeAt(i).param and store.typeAt(i).numeric.count() != 0;
}

fn plain(store: *const types.Types, t: Type) bool {
    return t != .void and !t.isOptional() and !t.isUnion() and store.ifaceIn(t) == null and
        store.capabilityIn(t) == null and helpers.classifyPlain(store.typeSlice(), t) == .plain;
}

/// Each local generic operand introduces its type's own parameters. The other operand
/// can add constraints to the same parameter, or give another local type's parameters.
pub fn scopeOf(r: *declarations.Resolver, src: *const diag.Source, f: ast.Fn) ![]const tables.Scoped {
    const a = r.diags.arena;
    const Origin = struct { index: u32, base: []const u8, written: []const ast.TypeParam };
    var origins: std.ArrayList(Origin) = .empty;
    var params: std.ArrayList(ast.TypeParam) = .empty;
    for (f.params) |p| {
        const o = p.type_name;
        const base = ast.attachmentBase(o.text);
        if (base.len == o.text.len) continue;
        const local = if (types.typeIndex(r.type_by_name, r.fileOf(src), base)) |i| blk: {
            const info = r.types.typeAt(i).*;
            break :blk if (info.generic == i and tables.sameModule(info.src, src)) i else null;
        } else null;
        const i = local orelse {
            if (std.mem.indexOf(u8, o.text, ": ") != null) {
                try report(r.diags, src, o.start, "operator-constraint", "an operator can add constraints only to a local generic operand's own parameters", try r.diags.print("write `{s}` without constraints, using concrete type arguments for a type declared in another module", .{try ast.withoutTypeConstraints(a, o.text)}));
            }
            continue;
        };
        const info = r.types.typeAt(i).*;
        const written = try generics.operandTypeParams(a, src, o, base.len);
        if (written.len != info.args.len or for (written, info.args) |w, t| {
            if (!std.mem.eql(u8, w.name.text, r.types.typeAt(t.namedIndex().?).name)) break true;
        } else false) {
            const names = try types.typeArgsText(a, r.types.typeSlice(), info.args, src);
            try report(r.diags, src, o.start, "operator-specialisation", "an operator on its module's generic type is declared for the type's own parameters, not for one instance", try r.diags.print("write `{s}<{s}>`, or use a named function for a particular instance", .{ base, names }));
            continue;
        }
        try origins.append(a, .{ .index = i, .base = base, .written = written });
        for (written) |w| {
            for (params.items) |*param| {
                if (!std.mem.eql(u8, param.name.text, w.name.text)) continue;
                var combined: std.ArrayList(ast.Path) = .empty;
                try combined.appendSlice(a, param.constraints);
                for (w.constraints) |q| {
                    const seen = for (combined.items) |old| {
                        if (std.mem.eql(u8, old.text, q.text)) break true;
                    } else false;
                    if (!seen) try combined.append(a, q);
                }
                param.constraints = combined.items;
                break;
            } else try params.append(a, w);
        }
    }
    if (params.items.len == 0) return &.{};
    const scope = try @import("interfaces.zig").typeParams(a, r.diags, r.types, r.type_by_name, r.fileOf(src), params.items, &.{});
    try r.constrain(src, params.items, scope);
    for (origins.items, 0..) |origin, k| {
        const seen = for (origins.items[0..k]) |prev| {
            if (prev.index == origin.index) break true;
        } else false;
        if (!seen) {
            const inherited = r.types.typeAt(origin.index).args;
            const matching = try a.alloc(tables.Scoped, inherited.len);
            for (origin.written, matching) |w, *out| {
                out.* = for (scope) |q| {
                    if (std.mem.eql(u8, q.name, w.name.text)) break q;
                } else unreachable;
            }
            try generics.inheritConstraints(a, r.diags, r.types, src, origin.base, matching, inherited, null);
        }
    }
    return scope;
}

pub fn label(diags: *diag.List, store: *const types.Types, src: *const diag.Source, op: ast.Operator, params: []const Signature.Param) ![]const u8 {
    const l = try types.typeNameIn(diags.arena, store.typeSlice(), params[0].type, src);
    if (params.len == 1) return diags.print("-{s}", .{l});
    return diags.print("{s} {s} {s}", .{ l, op.symbol(), try types.typeNameIn(diags.arena, store.typeSlice(), params[1].type, src) });
}

const named_fix = "use a named function for an operation that needs this signature";

fn shape(store: *const types.Types, op: ast.Operator, l: Type, r: Type, out: Type) bool {
    if (op.isComparison()) return l == r and out == .bool;
    if (l == .bool or r == .bool or number(store, l) or !plain(store, l) or !plain(store, out)) return false;
    if (op == .neg) return out == l;
    if (!plain(store, r)) return false;
    if (number(store, r)) return (op == .mul or op == .div) and out == l;
    return op != .add or out == l or out == r;
}

pub fn register(a: Allocator, diags: *diag.List, store: *const types.Types, index: *Index, sigs: *const @import("tables.zig").Signatures, f: ast.Fn, sig: Signature) !void {
    const op = f.operator.?;
    const src = sig.src;
    const at = sig.name_start;
    const l = sig.params[0].type;
    const r = if (sig.params.len == 2) sig.params[1].type else .void;
    const out = sig.ret orelse .void;
    var valid = l != .err and r != .err and out != .err;
    for (sig.params, f.params) |p, w| {
        if (w.mode) |mode| {
            valid = false;
            const word = @tagName(mode.kind);
            try diags.addEdit(src, mode.start, "operator-mode", if (op.isComparison()) "a comparison reads its operands; it can't change or take them" else "an arithmetic operator reads its operands; it can't change or take them", try diags.print("remove `{s}`, leaving `{s}: {s}`", .{ word, w.name.text, w.type_name.text }), try a.dupe(diag.Piece, &.{.{ .start = mode.start, .end = w.type_name.start, .text = "" }}));
        }
        if (!op.isComparison() and p.type == .bool) {
            valid = false;
            try report(diags, src, w.type_name.start, "operator-operand", "a `bool` is not an arithmetic operand", "use a named function for a boolean choice, or scale by a number after an explicit conversion");
        }
        if (!op.isComparison() and p.type != .err and !plain(store, p.type)) {
            valid = false;
            try report(diags, src, w.type_name.start, "operator-operand", "an arithmetic operand must be plain data, not an optional, result, view or capability", named_fix);
        }
    }
    if (op.isComparison()) {
        if (l != .err and r != .err and l != r) {
            valid = false;
            try report(diags, src, f.params[1].type_name.start, "operator-operand", "a comparison reads two operands of the same type", "give both operands the same type, or " ++ named_fix);
        }
        if (out != .err and (out != .bool or f.view != null or f.place != null)) {
            valid = false;
            try report(diags, src, sig.ret_at orelse at, "operator-result", "a comparison returns a `bool` value", "write `bool` as the result, or " ++ named_fix);
        }
    } else if (out != .err and (!plain(store, out) or f.view != null or f.place != null)) {
        valid = false;
        try report(diags, src, sig.ret_at orelse at, "operator-result", "an arithmetic operator returns plain data, not an optional, result or view", "return a plain-data value, or " ++ named_fix);
    }
    if (!valid) return;
    if (!op.isComparison() and (number(store, l) or (number(store, r) and !(op == .mul or op == .div)))) {
        try report(diags, src, at, "operator-scalar", "a number can only be the right operand of a declared `*` or `/`, scaling the left value", "declare `fn (v: T) * (k: N) T` or `fn (v: T) / (k: N) T`; the multiplication also accepts `k * v`");
        return;
    }
    const left = nominal(store, l);
    const right = nominal(store, r);
    if (!(if (left) |i| tables.sameModule(src, store.typeAt(i).src) else false) and
        !(if (right) |i| tables.sameModule(src, store.typeAt(i).src) else false))
    {
        try report(diags, src, at, "operator-home", "an operator is declared in the module that declares one of its operand types", "move the declaration to an operand's module, or " ++ named_fix);
        return;
    }
    if (!op.isComparison() and !shape(store, op, l, r, out)) {
        const reason = if (number(store, r)) "scaling by a number must return the left operand's type" else if (op == .neg) "unary `-` must return its operand's type" else "`+` must return one of its operand types";
        try report(diags, src, at, "operator-result", reason, "use the required type in the signature, or " ++ named_fix);
        return;
    }
    for (sig.params, f.params) |param, written| {
        const open = store.isOpen(param.type);
        if (nominal(store, param.type)) |i| {
            const info = store.typeAt(i).*;
            if (tables.sameModule(src, info.src)) {
                // `scopeOf` diagnoses written specialisations; an alias can't hide one.
                if (info.generic != null and !open and ast.attachmentBase(written.type_name.text).len == written.type_name.text.len) {
                    try report(diags, src, written.type_name.start, "operator-specialisation", "a type alias can't specialise an operator on its module's generic type", try diags.print("write `{s}` with its own type parameters, or use a named function for the concrete instance", .{info.name}));
                    return;
                }
                continue;
            }
        }
        if (open and !number(store, param.type)) {
            try report(diags, src, written.type_name.start, "operator-specialisation", "a generic operand can use type parameters only on a type this module declares", "give that operand a concrete type, or " ++ named_fix);
            return;
        }
    }
    const is_scalar = number(store, r);
    const entry = try index.own.getOrPut(a, key(store, op, l, if (is_scalar) scalar else r));
    if (entry.found_existing) {
        const first = sigs.get(entry.value_ptr.*);
        const what = if (is_scalar) "only one number type can scale a given left type with this operator" else "an operator can be declared once for a pair of bare operand types; type arguments don't distinguish declarations";
        try report(diags, src, at, "duplicate-operator", try diags.print("{s}; `{s}` is already declared at {s}:{d}", .{ what, first.name, first.src.name, first.line }), "keep one declaration, or give the other operation a function name");
        return;
    }
    entry.value_ptr.* = @intCast(sigs.count());
}

pub fn habit(diags: *diag.List, store: *const types.Types, f: ast.Fn, sig: Signature) !void {
    if (!f.on_value or f.iterator or f.view != null or f.place != null or f.arrow or f.type_params.len != 0) return;
    const op = std.StaticStringMap(ast.Operator).initComptime(.{
        .{ "plus", .add }, .{ "minus", .sub }, .{ "times", .mul }, .{ "negated", .neg },
    }).get(f.name.text) orelse comparisonHabit(f.name.text) orelse return;
    if (sig.params.len != @as(usize, if (op == .neg) 1 else 2)) return;
    for (f.params, sig.params) |w, p| if (w.mode != null or p.type == .err) return;
    const out = sig.ret orelse return;
    if (out == .err or !shape(store, op, sig.params[0].type, if (op == .neg) .void else sig.params[1].type, out)) return;
    const h: ast.FnHeader = .{ .operator = op, .name = op.symbol(), .params = f.params, .ret = f.ret.?.text };
    try report(diags, sig.src, f.name.start, "operator-name", try diags.print("`{s}` has the shape of `{s}`; an operator is declared and used by its symbol", .{ f.name.text, op.symbol() }), try diags.print("write `{s}{f}` and use `{s}` at its calls", .{ if (f.public) "pub " else "", h, op.symbol() }));
}

/// Spell a legal declaration for a missing operator, in an operand's module.
/// Use a local generic type's declaration, not a specialization at the use site.
pub fn declarationFix(c: *Checker, op: ast.Operator, l: Type, r: Type) !?[]const u8 {
    const store = c.table.list;
    if (l == .err or r == .err or !shape(store, op, l, r, l)) return null;
    const left = nominal(store, l);
    const right = nominal(store, r);
    // Prefer matching enum variants when that can make the operation numeric.
    if (left != null and store.typeAt(left.?).isEnum() and
        (r == .void or number(store, r) or (right != null and store.typeAt(right.?).isEnum()))) return null;
    if (left != null and left == right and l != r) return null;
    var elsewhere: ?*const diag.Source = null;
    const home = for ([_]?u32{ left, right }) |operand| {
        const i = operand orelse continue;
        const src = store.typeAt(i).src;
        if (src.in_std or tables.ofDep(src)) continue;
        if (tables.sameModule(src, c.src)) break src;
        if (elsewhere == null) elsewhere = src;
    } else elsewhere orelse return null;
    const params: [2]Type = .{ l, r };
    const names = [2]?u32{ left, right };
    var written: [2]ast.Param = undefined;
    for (params, names, &written, 0..) |t, name, *p, k| {
        if (t == .void) break;
        const local = if (name) |i| tables.sameModule(home, store.typeAt(i).src) else false;
        if (!local and store.isOpen(t)) return null;
        p.* = .{
            .name = .{ .text = if (k == 0) "a" else "b", .start = 0 },
            .type_name = .{ .text = try types.typeNameIn(c.arena, store.typeSlice(), if (local) Type.ofNamed(name.?) else t, home), .start = 0 },
            .mode = null,
        };
    }
    const h: ast.FnHeader = .{ .operator = op, .name = op.symbol(), .params = written[0..@as(usize, if (op == .neg) 1 else 2)], .ret = written[0].type_name.text };
    return try c.print("declare the operator, as in `{s}{f}`{s}", .{ if (tables.sameModule(home, c.src)) "" else "pub ", h, if (tables.sameModule(home, c.src)) "" else " in the operand's module" });
}

pub fn comparisonHabit(name: []const u8) ?ast.Operator {
    return std.StaticStringMap(ast.Operator).initComptime(.{
        .{ "eq", .eq },        .{ "equals", .eq },   .{ "equal", .eq }, .{ "eql", .eq },
        .{ "is_equal", .eq },  .{ "isEqual", .eq },  .{ "lt", .lt },    .{ "less", .lt },
        .{ "less_than", .lt }, .{ "lessThan", .lt },
    }).get(name);
}

/// Find the written member of a comparison conformance, if it has one.
pub fn comparison(index: *const Index, store: *const types.Types, op: ast.Operator, t: Type) ?u32 {
    return index.get(key(store, op, t, t));
}

fn bare(store: *const types.Types, t: Type) Type {
    if (nominal(store, t)) |i| return Type.ofNamed(i);
    if (t.namedIndex()) |i| {
        const info = store.typeAt(i).*;
        // `Ptr<T>` has a built-in family rather than a source declaration. `AnyPtr`
        // has no type argument and is a distinct type.
        if (info.pointer and info.args[0] != .void) return Type.ofNamed(info.decl(i));
    }
    return t;
}

const Candidate = struct {
    func: u32,
    reversed: bool = false,
};

fn key(store: *const types.Types, op: ast.Operator, left: Type, right: Type) Key {
    return .{ .op = op, .left = bare(store, left), .right = bare(store, right) };
}

fn lookup(c: *Checker, op: ast.Operator, lhs: Type, rhs: Type, commute: bool) ?Candidate {
    const index = &c.table.operators;
    if (!index.any() or lhs == .err or rhs == .err) return null;
    // An operator must have a declared operand, even when a scalar is written first.
    if (lhs.namedIndex() == null and rhs.namedIndex() == null) return null;
    const store = c.table.list;
    if (index.get(key(store, op, lhs, if (number(store, rhs)) scalar else rhs))) |i| return .{ .func = i };
    if (commute and op == .mul and number(store, lhs)) {
        if (scalarFor(c, op, rhs)) |i| return .{ .func = i, .reversed = true };
    }
    return null;
}

fn bind(c: *Checker, func: u32, l: ?Type, r: ?Type) ![]?Type {
    const sig = c.table.sigAt(func).*;
    const bindings = try calls.unbound(c, func);
    if (bindings.len == 0) return bindings;
    if (l) |t| calls.unify(c, sig.type_params, bindings, sig.params[0].type, t);
    if (r) |t| calls.unify(c, sig.type_params, bindings, sig.params[1].type, t);
    return bindings;
}

fn scalarFor(c: *Checker, op: ast.Operator, on: Type) ?u32 {
    return c.table.operators.get(key(c.table.list, op, on, scalar));
}

/// Type a context-dependent scalar without rescanning or rechecking either operand.
pub fn scalarContext(c: *Checker, op: ast.BinOp, on: Type, literal_left: bool) !?Type {
    if (!c.table.operators.any()) return null;
    const kind = ast.Operator.fromBinary(op) orelse return null;
    if (kind != .mul and (kind != .div or literal_left)) return null;
    const f = scalarFor(c, kind, on) orelse return null;
    const sig = c.table.sigAt(f).*;
    return calls.applied(c, sig.type_params, try bind(c, f, on, null), sig.params[1].type);
}

/// Only scalar multiplication is commuted. Name the written order that does scale.
pub fn reversedDivision(c: *Checker, at: u32, left: *const ast.Expr, right: *const ast.Expr, lhs: ?Type, rhs: Type) !bool {
    if (lhs) |t| if (!number(c.table.list, t)) return false;
    if (scalarFor(c, .div, rhs) == null) return false;
    try c.report(at, "operator-scalar", "scalar division scales only with the number on the right", try c.print("to scale by division, write `{s} / {s}`; for the inverse use a named function", .{ c.source(right), c.source(left) }));
    return true;
}

const Resolved = struct {
    func: u32,
    result: Type,
    args: []const Type,

    fn noteCall(s: Resolved, c: *Checker) !void {
        try c.calls.append(c.arena, s.func);
        try c.genericUse(s.func, s.args, false);
    }
};

fn resolve(c: *Checker, candidate: Candidate, at: u32, left: Type, right: ?Type) !?Resolved {
    const i = candidate.func;
    const sig = c.table.sigAt(i).*;
    const l = if (candidate.reversed) right.? else left;
    const r = if (candidate.reversed) left else right;
    const bound = try bind(c, i, l, r);
    const args = try c.arena.alloc(Type, bound.len);
    var matches = true;
    for (bound, args) |b, *out| out.* = b orelse missing: {
        matches = false;
        break :missing .err;
    };
    const operands = [2]Type{ l, r orelse .void };
    if (matches) for (sig.params, operands[0..sig.params.len]) |p, given| {
        const wanted = try c.table.list.subst(p.type, sig.type_params, args);
        if (given == wanted) continue;
        const advice = if (number(c.table.list, given) and number(c.table.list, wanted))
            try c.print("convert the scalar to `{s}` explicitly, as in `{s}(value)`", .{ try c.tn(wanted), try c.tn(wanted) })
        else
            try c.print("supply {f} instead", .{diag.an(try c.tn(wanted))});
        try c.report(at, "operator-types", try c.print("`{s}` takes {f}, not {f}, for `{s}`", .{ sig.name, diag.an(try c.tn(wanted)), diag.an(try c.tn(given)), p.name }), advice);
        return null;
    };
    if (!matches) {
        try c.report(at, "operator-types", try c.print("these operands don't give the type parameters of `{s}`", .{sig.name}), "use operand types that match the operator's declaration");
        return null;
    }
    if (!(if (sig.fixed_by != null and sig.operator.?.isComparison()) c.visible(i) else c.reaches(i))) {
        try c.report(at, "operator-private", try c.print("`{s}` is not visible here", .{sig.name}), if (!c.visible(i)) "move the declaration out of the test file" else "mark its declaration `pub` in the operand's module");
        return null;
    }
    if (!try calls.constraintsMet(c, at, sig.name, sig.type_params, args, .call)) return null;
    const ret = try c.table.list.subst(sig.ret.?, sig.type_params, args);
    return .{ .func = i, .result = ret, .args = args };
}

fn parameterNumber(c: *Checker, e: *const ast.Expr) ?u32 {
    const x = helpers.stripParens(e);
    return if (x.kind == .name) c.findLocal(x.kind.name) else null;
}

fn rejectSelf(c: *Checker, selected: Resolved, at: u32, l: *const ast.Expr, r: ?*const ast.Expr) !bool {
    const enclosing = c.sig orelse return false;
    const sig = c.table.sigAt(selected.func).*;
    if (enclosing.src != sig.src or enclosing.name_start != sig.name_start) return false;
    const a = parameterNumber(c, l) orelse return false;
    if (r) |right| {
        const b = parameterNumber(c, right) orelse return false;
        if (!((a == 0 and b == 1) or (a == 1 and b == 0))) return false;
    } else if (a != 0) return false;
    try c.report(at, "operator-recursion", "this operator applies itself to its own parameters, with no progress", "compute with the operands' fields, or give the operation a named function");
    return true;
}

pub fn expression(c: *Checker, op: ast.Operator, at: u32, exprs: []const *const ast.Expr, operands: []const *C.Expr, comparison_form: ?ast.Operator.Comparison) !?*C.Expr {
    const l = operands[0].type;
    const r = if (operands.len == 2) operands[1].type else null;
    var candidate = lookup(c, op, l, r orelse .void, true) orelse return null;
    if (comparison_form) |form| candidate.reversed = form.reversed;
    const selected = try resolve(c, candidate, at, l, r) orelse return c.err_expr;
    if (c.in_constant) {
        try c.report(at, "constant-operator", try c.print("`{s}` calls a declared operator, and a constant never calls a function", .{c.table.sigAt(selected.func).name}), @import("exprs.zig").const_call_fix);
        return c.err_expr;
    }
    if (!op.isComparison() and try rejectSelf(c, selected, at, exprs[0], if (r != null) exprs[1] else null)) return c.err_expr;
    try selected.noteCall(c);
    const result = try c.new(selected.result, .{ .call = .{ .func = selected.func, .args = try c.arena.dupe(*C.Expr, operands), .type_args = selected.args, .loc = try c.loc(at).save(c.arena), .reversed = candidate.reversed } });
    if (comparison_form) |form| return if (form.negate) c.new(.bool, .{ .not = result }) else result;
    // A written return alias wins; otherwise use the same rule as built-in operators.
    if (written_types.valueSpelling(c, result) != null) return result;
    return written_types.operatorAlias(c, result, operands);
}

/// The assignment uses the ordinary compound-update path, which evaluates its destination
/// once and reads the old value before invoking the selected operator.
pub fn assignment(c: *Checker, a: ast.Assign, left: Type, right: Type) !?union(enum) { invalid, call: Resolved } {
    const op = ast.Operator.fromBinary(a.op.?) orelse return null;
    const candidate = lookup(c, op, left, right, false) orelse return null;
    const selected = try resolve(c, candidate, a.op_start, left, right) orelse return .invalid;
    if (selected.result != left) {
        try c.report(a.op_start, "operator-assignment", try c.print("`{s}=` can't store {f} in {f}", .{ op.symbol(), diag.an(try c.tn(selected.result)), diag.an(try c.tn(left)) }), try c.print("bind the result instead: `let result = {s} {s} {s}`", .{ c.source(a.target), op.symbol(), c.source(a.value) }));
        return .invalid;
    }
    if (try rejectSelf(c, selected, a.op_start, a.target, a.value)) return .invalid;
    try selected.noteCall(c);
    return .{ .call = selected };
}

/// This is a lexical restriction on the operator's own body, not on its callees.
pub fn checkBody(c: *Checker, stmts: []const ast.Stmt) !bool {
    const Walker = struct {
        checker: *Checker,
        found: bool = false,

        pub fn expr(w: *@This(), e: *const ast.Expr) Allocator.Error!void {
            const c_ = w.checker;
            if (e.kind == .path_call and !e.kind.path_call.value) {
                const m = e.kind.path_call.module;
                const foreign = std.mem.eql(u8, m.text, "c") or if (c_.file.lookup(m.text)) |i|
                    std.mem.eql(u8, c_.file.modules.path(i), "std::ptr")
                else
                    false;
                if (foreign) {
                    w.found = true;
                    try c_.report(m.start, "operator-foreign-call", "an operator can't call `c::` or `ptr::` directly; unchecked work must be named", "put the call in a named function and call that function from the operator");
                }
            }
            try e.children(w);
        }
    };
    var w: Walker = .{ .checker = c };
    try ast.walk(stmts, &w);
    return w.found;
}
