//! A value selected once belongs in a definite-assignment `let`.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const diag = @import("../diag.zig");
const match = @import("match.zig");
const typed = @import("typed_locals.zig");
const fresh_stack = @import("../host/fresh_stack.zig");

pub fn check(c: *Checker, stmts: []const ast.Stmt, checked: []const C.Stmt) !void {
    if (c.diags.trial) return;
    var at: usize = 0;
    var takes_address: ?bool = null;
    var candidates: std.ArrayList(Candidate) = .empty;
    for (checked) |s| {
        if (s != .local) continue;
        const l = c.locals.items[s.local.local];
        if (l.var_start == null or l.writes == 0 or l.indirect_writes != 0 or
            l.in_unreachable_code or l.reads + l.moves == 0 or l.type == .err) continue;
        const bound = l.bound orelse continue;
        while (at < stmts.len and match.stmtStart(stmts[at]) < bound.decl.start) at += 1;
        if (at == stmts.len or stmts[at] != .local or stmts[at].local.start != bound.decl.start) continue;
        if (try candidate(c, l, bound.decl, bound.value, stmts[at + 1 ..], &takes_address)) |item|
            try candidates.append(c.arena, item);
    }
    for (candidates.items, 0..) |item, i| {
        if (item.choice) |choice| {
            // All defaults for one `if` go in the same `else`.
            for (candidates.items[0..i]) |earlier| {
                if (earlier.choice == choice) break;
            } else try report(c, item, candidates.items[i + 1 ..]);
        } else try report(c, item, &.{});
    }
}

const Candidate = struct {
    decl: ast.Local,
    spelling: typed.Spelling,
    choice: ?*const ast.Expr,
    may_orphan_name: bool,
    /// The `hold try … {` whose block assigns the local: its `try` leaves where the value
    /// is an error, so the starting value is read nowhere, though it reads as the value
    /// where the `hold` can't hold, as where another holds an `fs::Lock`.
    hold_try: ?ast.Hold = null,
};

fn candidate(c: *Checker, l: Checker.LocalDecl, decl: ast.Local, init: *const C.Expr, tail: []const ast.Stmt, takes_address: *?bool) !?Candidate {
    // Parser recovery can supply a mutable binding or a value that wasn't written.
    const value = decl.value orelse return null;
    if (decl.start >= value.start or value.start >= value.end or value.end > c.src.text.len or
        !std.mem.startsWith(u8, c.src.text[decl.start..], "var")) return null;
    if (decl.type_name) |n| if (decl.type_end <= n.start or decl.type_end > value.start) return null;
    var proof: Proof = .{ .name = l.name, .dead_arms = c.match.dead_arms.items };
    for (tail, 0..) |s, k| {
        const choice = if (s == .expr) ast.Choice.of(s.expr) else null;
        const fallback = if (choice) |ch| !ch.complete() else false;
        const reaches = if (choice) |ch|
            proof.arms(ch, .unset, !fallback) catch return null
        else
            proof.statement(s, .unset) catch return null;
        if (proof.stores == 0) {
            if (reaches == .leaves and !fallback) return null;
            continue;
        }
        // Count only whole, single stores in the selection. The checker's count also
        // includes later stores, compound updates and writable borrows, wherever they lie.
        if (choice == null and s != .lock and s != .hold and s != .taskgroup) return null;
        if ((reaches != .set and reaches != .leaves) or proof.stores != l.writes) return null;
        var effect: Init = .{ .c = c, .removing = !fallback };
        const w: Walk = .{ .hooks = &effect };
        try w.of(@constCast(init));
        if (effect.observable or (init.kind != .null and l.type.base().namedIndex() != null and
            try dropsCleanup(c, l.type))) return null;
        if (fallback) {
            // A name resolved before the binding must not resolve to the new `let`.
            ast.walk(value, Use{ .name = l.name }) catch return null;
            if (effect.reads) {
                const heads = choice.?.@"if".branches;
                if (effect.external_read or !stableGap(tail[0..k]) or !conds(heads, stable)) return null;
                // A call or a written `==` before the moved default can change an input
                // through a raw address, with no `mut` at the call site: one this body
                // takes, or one the caller took to storage a view or parameter reads.
                if (!plain(tail[0..k]) or !conds(heads, plain)) {
                    if (effect.views) return null;
                    if (takes_address.* == null) takes_address.* = takesAddress(c);
                    if (takes_address.*.?) return null;
                }
            }
        }
        const may_orphan_name = !fallback and mayOrphanName(c, value, effect);
        const spelling = (try bindingType(c, l, decl, init)) orelse return null;
        const hold_try: ?ast.Hold = if (s == .hold and s.hold.value.stripParens().kind == .@"try") s.hold else null;
        return .{ .decl = decl, .spelling = spelling, .choice = if (fallback) s.expr else null, .may_orphan_name = may_orphan_name, .hold_try = hold_try };
    }
    return null;
}

fn bindingType(c: *Checker, l: Checker.LocalDecl, decl: ast.Local, init: *const C.Expr) !?typed.Spelling {
    const n = decl.type_name orelse return typed.spelling(c, l.type, init, l.start, null);
    const written = c.src.text[n.start..decl.type_end];
    if (!std.mem.startsWith(u8, n.text, "[_]")) return .{ .text = written, .imports = &.{} };
    // Without its literal, the declaration needs the length that literal gave it.
    const array = c.table.list.arrayOf(l.type) orelse return null;
    const at = std.mem.indexOfScalar(u8, written, '_') orelse return null;
    return .{ .text = try c.print("{s}{d}{s}", .{ written[0..at], array.len, written[at + 1 ..] }), .imports = &.{} };
}

// The join only needs to distinguish zero, one, and differing assignments.
// Paths that leave count for reads/stores up to their exit, not for the join.
const State = enum { leaves, unset, set, mixed };
const Invalid = error{NotSingleAssignment};

const Proof = struct {
    name: []const u8,
    dead_arms: []const u32,
    stores: u32 = 0,

    fn block(p: *Proof, b: ast.Block, in: State) Invalid!State {
        var state = in;
        for (b.stmts) |s| {
            state = try p.statement(s, state);
            if (state == .leaves) break;
        }
        return state;
    }

    fn arms(p: *Proof, choice: ast.Choice, in: State, include_missing: bool) Invalid!State {
        if (choice == .match) {
            if (choice.match.skipped) return error.NotSingleAssignment;
            try p.read(choice.match.subject, in);
        }
        var out: State = if (include_missing and !choice.complete()) in else .leaves;
        for (0..choice.len()) |i| {
            switch (choice) {
                .@"if" => |x| if (i < x.branches.len) try p.read(x.branches[i].cond, in),
                .match => |x| if (std.mem.indexOfScalar(u32, p.dead_arms, x.arms[i].patterns[0].start) != null) continue,
            }
            const arm = try p.block(choice.block(i), in);
            if (arm != .leaves) out = if (out == .leaves or out == arm) arm else .mixed;
        }
        return out;
    }

    fn statement(p: *Proof, s: ast.Stmt, in: State) Invalid!State {
        if (fresh_stack.low()) return fresh_stack.call(statement, .{ p, s, in });
        switch (s) {
            .assign => |a| {
                const target = a.target.stripParens();
                if (target.kind == .name and eql(target.kind.name, p.name)) {
                    if (in != .unset or a.op != null) return error.NotSingleAssignment;
                    // A spawned assignment is made at the group's end; the checker
                    // already forbids reads of its destination before then.
                    try p.read(a.value, in);
                    p.stores += 1;
                    return .set;
                }
            },
            .expr => |e| if (ast.Choice.of(e)) |choice| return p.arms(choice, in, true),
            .lock => |l| {
                try p.read(l.mutex, in);
                return p.block(l.body, in);
            },
            .hold => |h| {
                try p.read(h.value, in);
                return p.block(h.body, in);
            },
            .taskgroup => |g| {
                try p.read(g.cap, in);
                try p.read(g.limit, in);
                return p.block(g.body, in);
            },
            else => {},
        }
        // In particular, a loop can't supply the single store of an outer `let`.
        try p.read(s, in);
        return if (match.leaves(p.dead_arms, s) != null) .leaves else in;
    }

    fn read(p: *Proof, node: anytype, in: State) Invalid!void {
        if (in != .set) try ast.walk(node, Use{ .name = p.name });
    }
};

const Use = struct {
    name: []const u8,

    pub fn expr(u: Use, e: *const ast.Expr) Invalid!void {
        const name = switch (e.kind) {
            .name => |n| n,
            .call => |f| f.callee.text,
            else => "",
        };
        if (eql(name, u.name)) return error.NotSingleAssignment;
        try e.children(u);
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A delayed default with inputs must still observe their original values. Reject
/// potential changes through any alias, not just writes spelled with the input's name.
fn stable(node: anytype) bool {
    ast.walk(node, Stable{}) catch return false;
    return true;
}

fn stableGap(stmts: []const ast.Stmt) bool {
    for (stmts) |s| switch (s) {
        .lock, .hold, .taskgroup, .@"for" => return false,
        else => if (!stable(s)) return false,
    };
    return true;
}

fn conds(branches: []const ast.If.Branch, comptime ok: anytype) bool {
    for (branches) |b| if (!ok(b.cond)) return false;
    return true;
}

const Stable = struct {
    pub fn expr(s: Stable, e: *const ast.Expr) Invalid!void {
        switch (e.kind) {
            .borrow_mut, .give, .spawn => return error.NotSingleAssignment,
            .method_call => |m| if (m.arrow) return error.NotSingleAssignment,
            .path_call => |m| if (eql(m.module.text, "c") or eql(m.module.text, "ptr")) return error.NotSingleAssignment,
            else => {},
        }
        try e.children(s);
    }

    pub fn assign(_: Stable, _: ast.Assign) Invalid!void {
        return error.NotSingleAssignment;
    }
};

/// Whether `node` runs no code but built-in operators on names, fields and literals.
fn plain(node: anytype) bool {
    ast.walk(node, Plain{}) catch return false;
    return true;
}

const Plain = struct {
    pub fn expr(p: Plain, e: *const ast.Expr) Invalid!void {
        switch (e.kind) {
            .int, .float, .span, .bool, .string, .char, .name, .null, .dot_variant, .paren, .unary, .field => {},
            // A comparison of two values of a named type may call its written hook.
            .binary => |b| switch (b.op) {
                .eq, .ne, .lt, .le, .gt, .ge => if (!literal(b.lhs) and !literal(b.rhs)) return error.NotSingleAssignment,
                else => {},
            },
            else => return error.NotSingleAssignment,
        }
        try e.children(p);
    }

    fn literal(e: *const ast.Expr) bool {
        return switch (e.stripParens().kind) {
            .int, .float, .span, .bool, .string, .char, .null => true,
            else => false,
        };
    }
};

fn takesAddress(c: *Checker) bool {
    const Find = struct {
        pub fn expr(f: @This(), e: *const ast.Expr) Invalid!void {
            if (e.kind == .path_call and eql(e.kind.path_call.module.text, "ptr") and eql(e.kind.path_call.name.text, "of"))
                return error.NotSingleAssignment;
            try e.children(f);
        }
    };
    var scope: ?*Checker = c;
    while (scope) |b| : (scope = b.statement.enclosing) {
        ast.walk(b.statement.body, Find{}) catch return true;
    }
    return false;
}

const dropsCleanup = @import("held.zig").dropsCleanup;
const Walk = @import("../checked.zig").walk.Walk(*Init, false);
const Init = struct {
    c: *Checker,
    removing: bool,
    observable: bool = false,
    reads: bool = false,
    /// A read of more than a number or a `bool`: a view, or storage behind one.
    views: bool = false,
    external_read: bool = false,
    uses: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty,

    pub fn expression(s: *Init, w: Walk, e: *C.Expr) error{OutOfMemory}!void {
        if (s.observable) return;
        if (fresh_stack.low()) return fresh_stack.call(expression, .{ s, w, e });
        switch (e.kind) {
            .local => |i| {
                s.reads = true;
                const local = s.c.locals.items[i];
                const t = local.type.base();
                if (!t.isNumber() and !t.isLanes() and t != .bool) s.views = true;
                if (local.mut_param or local.binding != null or Checker.mutItem(local)) s.external_read = true;
                if (s.removing) {
                    const count = try s.uses.getOrPut(s.c.arena, i);
                    count.value_ptr.* = if (count.found_existing) count.value_ptr.* + 1 else 1;
                }
            },
            .struct_lit, .variant => if (try dropsCleanup(s.c, e.type)) {
                s.observable = true;
                return;
            },
            .interp => |text| {
                if (text.out != null) {
                    s.observable = true;
                    return;
                }
                for (text.pieces) |p| switch (p) {
                    .bytes => {},
                    .value => |v| if (!scalar(v.expr.type) or v.places != null) {
                        s.observable = true;
                        return;
                    },
                };
            },
            .clone => |cl| if (!s.simpleClone(cl.operand.type)) {
                s.observable = true;
                return;
            },
            .binary => |b| if (!total(b)) {
                s.observable = true;
                return;
            },
            .call, .int, .float, .param_float, .type_const, .bool, .string, .null, .wrap, .payload, .error_of, .array_lit, .borrowed_items, .field, .not, .bit_not, .bits_convert, .wrap_convert, .checked_convert, .default, .str_len, .str_bytes, .array_slice, .as_slice, .bytes_str, .ptr_null, .ptr_add, .c_zero => {},
            // No observable checks, moves, writable borrows, `try`, raw loads or C calls.
            else => {
                s.observable = true;
                return;
            },
        }
        try w.parts(e.kind);
    }

    pub fn call(s: *Init, w: Walk, call_: C.Call) error{OutOfMemory}!void {
        // A written call can execute code not visible in its signature. Limit this proof
        // to the standard operations whose result is a read or an allocation only.
        const sig = if (call_.through == null and call_.func < s.c.table.sigCount()) s.c.table.sigAt(call_.func).* else {
            s.observable = true;
            return;
        };
        if (!sig.src.in_std or !(eql(sig.name, "List<T>.len") or eql(sig.name, "List<T>.new"))) {
            s.observable = true;
            return;
        }
        try w.of(call_.args);
    }

    pub fn funcValue(_: *Init, _: @FieldType(C.Expr.Kind, "func"), _: C.Type) error{OutOfMemory}!void {}

    fn simpleClone(s: *const Init, t: C.Type) bool {
        if (scalar(t)) return true;
        return scalar(s.c.table.list.itemsOf(t.base()) orelse return false);
    }

    /// A checked operation that could panic isn't dead work, even if its value is unused.
    fn total(b: @FieldType(C.Expr.Kind, "binary")) bool {
        return switch (b.op) {
            .add, .sub, .mul => b.lhs.type.isFloat() or (b.lhs.kind == .int and b.rhs.kind == .int),
            .div, .rem => b.lhs.type.isFloat() or
                (b.rhs.kind == .int and b.rhs.kind.int != 0 and b.rhs.kind.int != -1),
            .shl, .shr => b.lhs.type.isInt() and b.rhs.kind == .int and
                b.rhs.kind.int >= 0 and b.rhs.kind.int < b.lhs.type.bits(),
            // Non-scalar comparisons may call a written equality or ordering hook.
            .eq, .ne, .lt, .le, .gt, .ge => scalar(b.lhs.type) or b.lhs.kind == .null or b.rhs.kind == .null,
            else => true,
        };
    }

    fn scalar(ty: C.Type) bool {
        const t = ty.base();
        return t.isNumber() or t.isLanes() or t == .bool or t == .string;
    }
};

// A check of this body alone can't decide how to fix an unused parameter,
// constant or import that the initializer alone may have used.
fn mayOrphanName(c: *Checker, value: *const ast.Expr, init: Init) bool {
    for (init.uses.keys(), init.uses.values()) |i, n| {
        if (c.locals.items[i].reads <= n) return true;
    }
    ast.walk(value, DeclUse{ .c = c }) catch return true;
    return false;
}

const DeclUse = struct {
    c: *Checker,

    pub fn expr(u: DeclUse, e: *const ast.Expr) Invalid!void {
        switch (e.kind) {
            .name => |name| if (u.c.findConst(name)) |i| {
                const constant = u.c.table.consts.at(i).*;
                if (!constant.public and !constant.used) return error.NotSingleAssignment;
            },
            .path_call => return error.NotSingleAssignment,
            else => {},
        }
        try e.children(u);
    }
};

fn report(c: *Checker, first: Candidate, later: []const Candidate) !void {
    const a = c.arena;
    const value = first.decl.value.?;
    const name = first.decl.name.text;
    var edit: Checker.Edit = .{
        .start = first.decl.start,
        .end = value.end,
        .text = try c.print("let {s}: {s}", .{ name, first.spelling.text }),
    };
    edit = first.spelling.forEdit(edit);
    const choice = first.choice orelse {
        edit.note = ", with no starting value; keep the assignments in the branches";
        var message = try c.print("the starting value of `{s}` is never read: every path that reaches it assigns it once in the branches", .{name});
        var fix: Checker.Fix = if (first.may_orphan_name)
            .{ .text = try c.print("write `{s}` without a starting value, keep the branch assignments, and address any names left unused by removing the starting value", .{edit.text}) }
        else
            try c.fixOf(edit);
        if (first.hold_try) |h| {
            const tried = h.value.stripParens().kind.@"try";
            message = try c.print("the starting value of `{s}` is never read: the `try` of the `hold` on line {d} leaves where `{s}` fails, and its block assigns `{s}` where it doesn't", .{ name, c.lineOf(h.start), c.source(tried), name });
            // The type of its value, that of the local the `hold` keeps it in.
            var t: C.Type = .err;
            for (c.locals.items) |l| if (l.held.hold != null and l.start == h.start) {
                t = l.type;
            };
            fix.text = try c.print("{s}; or, to give `{s}` a value where `{s}` fails, {s}", .{ fix.text, name, c.source(tried), try c.testedHold(c.source(tried), t) });
        }
        try c.reportFix(first.decl.start, "branch-let", message, fix);
        return;
    };
    const line = c.src.line_starts[c.src.lineCol(choice.start).line - 1];
    const indent = c.src.text[line..choice.start];
    var fallback: std.ArrayList(u8) = .empty;
    var advice: std.ArrayList(u8) = .empty;
    var extra: std.ArrayList(diag.Piece) = .empty;
    try fallback.print(a, " else {{\n{s}    {s} = {s}\n", .{ indent, name, c.source(value) });
    var names: std.ArrayList(u8) = .empty;
    try names.print(a, "`{s}`", .{name});
    var has_imports = true;
    for (later) |item| {
        if (item.choice != choice) continue;
        const n = item.decl.name.text;
        const binding = try c.print("let {s}: {s}", .{ n, item.spelling.text });
        try names.print(a, ", `{s}`", .{n});
        try advice.print(a, ", `{s}`", .{binding});
        try fallback.print(a, "{s}    {s} = {s}\n", .{ indent, n, c.source(item.decl.value.?) });
        try extra.append(a, .{ .start = item.decl.start, .end = item.decl.value.?.end, .text = binding });
        for (item.spelling.imports) |path| {
            if (edit.import == null) edit.import = path else if (eql(edit.import.?, path)) continue else if (edit.import_also == null) edit.import_also = path else if (!eql(edit.import_also.?, path)) has_imports = false;
        }
    }
    try fallback.print(a, "{s}}}", .{indent});
    try extra.append(a, .{ .start = choice.end, .end = choice.end, .text = fallback.items });
    edit.note = if (advice.items.len == 0)
        try c.print(", and move the default to a final `else`: `{s} = {s}`", .{ name, c.source(value) })
    else
        try c.print("{s}, and assign their starting values in a final `else`", .{advice.items});
    edit.also = extra.items;
    const message = if (advice.items.len == 0)
        try c.print("`{s}` is chosen once: the `if` either assigns it or keeps its default", .{name})
    else
        try c.print("these locals are chosen once: the `if` either assigns them or keeps their defaults ({s})", .{names.items});
    var fix = try c.fixOf(edit);
    if (!has_imports) fix = .{ .text = try c.print("declare {s} with `let` and their types but no values, and assign their starting values in a final `else`", .{names.items}) };
    try c.reportFix(first.decl.start, "branch-let", message, fix);
}
