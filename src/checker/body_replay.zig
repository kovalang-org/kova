//! A declaration can reach the image planner with only its formals, recipe
//! requests and resolved calls. Keep its source until the fragment probe: a
//! check hit need not have code for the image this build finally chooses.
const std = @import("std");
const A = std.mem.Allocator;
const C = @import("../checked.zig");
const F = @import("../facts.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const tables = @import("tables.zig");
const job = @import("type_job.zig");
const Types = @import("types.zig").Types;
const Encoder = @import("check_cache.zig").Encoder;

pub const Source = struct {
    file: *const tables.FileScope,
    root: F.BodyKey.Root,
    params: []const ast.Param,
    stmts: []const ast.Stmt,
    start: u32,
    end: u32,
    close: u32,
    test_io: ?C.Type,
    header: @import("../checker.zig").Checker.Header,
    pending: ?*ast.Fn.Pending,

    /// A check miss and a later fragment miss need the same statements, including
    /// C literal substitutions and the locations a diagnostic's edits would use.
    /// Return false for an incomplete parse: control flow is unknown.
    pub fn read(s: *Source, a: A, diags: *diag.List) !bool {
        const p = s.pending orelse return true;
        if (p.read == null) {
            const block = try @import("../parser.zig").pendingBody(a, s.file.src, p, s.start, s.close, diags);
            try @import("c_names.zig").literalsIn(a, s.file, block.stmts);
        }
        if (p.read.?.incomplete) return false;
        const body = p.read.?.stmts;
        s.stmts = body;
        if (s.header.test_decl) |*t| t.body = body;
        if (body.len > 0) s.header.first = @import("match.zig").stmtStart(body[0]);
        return true;
    }
};

pub const Summary = struct {
    source: Source,
    drops: []const F.ValueTypeId,
    recipes: []const Recipe,
    calls: []u32,
};

/// A private type job reads the now complete table. No additions or diagnostic
/// state are published a second time. Reuse its prefix and row buffers.
pub const Workspace = struct {
    types: job.Workspace = .{},
    rows: @import("facts.zig").Rows = .{},

    pub fn deinit(w: *Workspace) void {
        w.types.deinit();
        w.rows.deinit();
    }

    pub fn materialize(w: *Workspace, a: A, table: *const tables.Table, summary: Summary) !C.Body {
        // Keep the whole job alive through emission: for example, expect
        // embeds the diagnostic writer's operand labels as string literals.
        var work: job.Job = .{ .scratch = a };
        var local: Types = undefined;
        var errors: diag.List = .{ .arena = a };
        var warnings: diag.List = .{ .arena = a };
        const view = try work.begin(table, &local, &w.types, &errors, if (summary.source.root.test_) null else summary.source.root.ordinal);
        defer {
            local.list.shrinkRetainingCapacity(work.prefix);
            w.types.list = local.list;
        }
        var s = summary.source;
        // Here `a` lasts one fragment. Memoize the parse only in this copy,
        // never in the declaration another image may materialize again.
        var pending: ast.Fn.Pending = undefined;
        if (s.pending) |p| {
            pending = p.*;
            s.pending = &pending;
            if (!try s.read(a, &errors)) @panic("cached body did not parse");
        }
        const sig = if (s.root.test_) null else table.sigAt(s.root.ordinal);
        const result = try @import("declarations.zig").checkBody(a, a, &w.rows, &errors, &warnings, s.file, &view, s.root, sig, s.params, s.test_io, s.stmts, s.end, s.start, s.close, s.header.test_decl, s.header);
        if (errors.items.items.len != 0 or warnings.items.items.len != 0) @panic("cached check did not reproduce");
        var targets: Targets = .{ .calls = summary.calls };
        const copier: @import("../instances.zig").Copier(*Targets) = .{ .arena = a, .ctx = &targets };
        const body = try copier.body(result.body);
        std.debug.assert(targets.calls.len == 0);
        return body;
    }
};

/// No type substitution in a concrete declaration. The normal specialization
/// walk has already resolved every call, in traversal order, for this build.
const Targets = struct {
    calls: []const u32,

    pub fn ty(_: *Targets, t: C.Type) !C.Type {
        return t;
    }
    pub fn call(t: *Targets, _: C.Call) !u32 {
        defer t.calls = t.calls[1..];
        return t.calls[0];
    }
    pub fn funcValue(_: *Targets, _: @FieldType(C.Expr.Kind, "func"), _: C.Type) !u32 {
        unreachable;
    }
    pub fn hashed(_: *Targets) void {
        unreachable;
    }
    pub fn tableOf(_: *Targets, _: C.Type, _: u32) !u32 {
        unreachable;
    }
};

/// Discovery requests interleave with direct calls. Store the operand type,
/// not the choice of built-in, written operator or generated implementation.
pub const Recipe = struct {
    operation: enum(u8) { equal, clone },
    ty: C.Type,
    calls_before: u32,
};

/// Collect recipe requests while recording the specialization events of
/// a concrete body: types and direct calls, in the same order as Copier.
/// Additional effects (outlines, witnesses, C, constant pools, etc.) need
/// the checked body; on null the encoder discards the partial recording.
pub fn recipes(e: *Encoder, b: C.Body) !?[]const Recipe {
    if (b.anons.len != 0 or b.calls_c) return null;
    const facts = b.facts orelse return null;
    if (facts.template.tracked_parts.len != 0 or facts.template.replacements.len != 0) return null;
    for (facts.template.boundaries) |boundary| if (boundary.adjustment == .adapt_callback) return null;
    var v: Simple = .{ .encoder = e };
    const w: Simple.Walk = .{ .hooks = &v };
    try w.of(b.locals);
    try w.of(b.formats);
    for (b.stmts) |st| try w.of(st);
    return if (v.ok) v.requests.items else null;
}

const Simple = struct {
    encoder: *Encoder,
    requests: std.ArrayList(Recipe) = .empty,
    calls: u32 = 0,
    ok: bool = true,
    const Walk = @import("../checked_walk.zig").Walk(*Simple, false);

    pub fn stmt(v: *Simple, w: Walk, st: C.Stmt) A.Error!void {
        if (!v.ok) return;
        switch (st) {
            .assign => |x| for (x.path) |step| {
                if (step == .error_of) v.ok = false;
            },
            .local, .call, .eval, .block, .@"if", .loop, .@"break", .@"continue", .ret, .range, .each, .panic, .match => {},
            else => v.ok = false,
        }
        if (v.ok) try w.parts(st);
    }

    pub const assignmentTarget = direct;

    fn direct(v: *Simple, c: C.Call) A.Error!u32 {
        v.calls += 1;
        return v.encoder.call(c);
    }

    pub inline fn ty(v: *Simple, t: C.Type) A.Error!C.Type {
        return v.encoder.ty(t);
    }

    fn builtin(t: C.Type) bool {
        return t.isNumber() or t == .bool or t == .string;
    }

    pub fn expression(v: *Simple, w: Walk, x: *const C.Expr) A.Error!void {
        if (!v.ok) return;
        const stack = @import("../host/fresh_stack.zig");
        if (stack.low()) return stack.call(expression, .{ v, w, x });
        switch (x.kind) {
            .binary => |b| switch (b.op) {
                // A null test checks presence without requesting equality.
                // Otherwise the planner compares the optional's payload.
                .eq, .ne => if (b.lhs.kind != .null and b.rhs.kind != .null and !b.lhs.type.isLanes()) {
                    const t = if (b.lhs.type.isOptional()) b.lhs.type.item() else b.lhs.type;
                    if (!builtin(t)) try v.requests.append(v.encoder.scratch, .{ .operation = .equal, .ty = t, .calls_before = v.calls });
                },
                .lt, .le, .gt, .ge => v.ok = builtin(b.lhs.type),
                else => {},
            },
            .clone => try v.requests.append(v.encoder.scratch, .{ .operation = .clone, .ty = x.type, .calls_before = v.calls }),
            .interp => |text| for (text.pieces) |piece| {
                if (piece == .value and !builtin(piece.value.expr.type)) {
                    v.ok = false;
                    break;
                }
            },
            // Tests need a display recipe for the propagated error. Folded
            // arrays reserve constant storage during discovery.
            .@"try" => |t| v.ok = t.ret != null,
            .array_lit => v.ok = !x.constant_array,
            .borrowed_items, .own_items, .borrowed_slice, .string, .str_bytes, .str_slice, .bytes_str => {},
            .int, .float, .bool, .local, .moved, .neg, .not, .bit_not, .select, .convert, .call, .field, .struct_lit, .variant, .@"if", .null, .wrap, .payload, .error_of, .ok, .fail, .default, .ref, .place_bound, .str_len, .list_index, .list_slice, .as_slice, .array_slice, .wrap_convert, .bits_convert => {},
            else => v.ok = false,
        }
        if (!v.ok) return;
        _ = try v.ty(x.type);
        try w.parts(x.kind);
    }
    pub fn call(v: *Simple, w: Walk, c: C.Call) A.Error!void {
        if (c.through != null) v.ok = false;
        if (!v.ok) return;
        _ = try v.direct(c);
        const outer = v.encoder.args_of;
        defer v.encoder.args_of = outer;
        if (c.location()) |l| v.encoder.args_of = l;
        try w.of(c.args);
    }
    pub fn funcValue(_: *Simple, _: @FieldType(C.Expr.Kind, "func"), _: C.Type) A.Error!void {
        unreachable;
    }
};
