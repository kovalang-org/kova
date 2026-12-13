//! Field defaults are checked in the declaring file for all admitted types.
//! Struct literals share constants folded with their instance's type arguments.

const std = @import("std");
const C = @import("../checked.zig");
const Type = C.Type;
const diag = @import("../diag.zig");
const Checker = @import("../checker.zig").Checker;
const Table = @import("tables.zig").Table;
const Signature = @import("tables.zig").Signature;
const Field = @import("types.zig").TypeInfo.Field;
const Default = @import("types.zig").TypeInfo.FieldDefault;
const exprs = @import("exprs.zig");
const numeric = @import("numeric.zig");

const Key = struct { owner: Type, default: *const Default };
pub const State = struct {
    values: @import("type_job.zig").Overlay(std.AutoHashMapUnmanaged(Key, *C.Expr), Key, *C.Expr) = .empty,

    /// Omitted fields of open types in each checked generic body, indexed
    /// here so their concrete constants can be resolved without a body walk.
    uses: std.AutoHashMapUnmanaged(*const Signature, std.ArrayList(Use)) = .empty,
};

const Use = struct { owner: Type, default: *Default, open_value: *const C.Expr };
const DefaultBindings = @import("../instances.zig").DefaultBindings;

fn inDeclaration(table: *const Table, warnings: *diag.List, d: *const Default) !Checker {
    const arena = table.list.arena;
    const err_expr = try arena.create(C.Expr);
    err_expr.* = .{ .type = .err, .kind = .{ .bool = false } };
    return .{ .arena = arena, .diags = table.list.diags, .warnings = warnings, .src = d.file.src, .file = d.file, .table = table, .sig = null, .field_scope = d.scope, .err_expr = err_expr };
}

pub fn checkDeclarations(table: *const Table) !void {
    for (table.nominal.start..table.nominal.end) |i| for (table.typeAt(i).fields) |field| {
        if (field.default) |d| try checkDeclaration(table, field, d);
    };
}

/// A constant literal can take a default before the declaration walk reaches it.
fn checkDeclaration(table: *const Table, field: Field, d: *Default) error{OutOfMemory}!void {
    if (d.value != null) return;
    d.checking = true;
    defer d.checking = false;
    var warnings: diag.List = .{ .arena = table.list.arena };
    var c = try inDeclaration(table, &warnings, d);
    const outer_spot = table.list.spot;
    defer table.list.spot = outer_spot;
    table.list.spot = .{ .diags = c.diags, .src = c.src, .at = field.start };
    var needed: ?Type = null;
    d.value = try exprs.fieldDefault(&c, field, d, &needed);
    if (needed) |p| if (d.value.?.type != .err) {
        var scratch: std.heap.ArenaAllocator = .init(c.arena);
        defer scratch.deinit();
        const from = try scratch.allocator().alloc(Type, d.scope.len);
        const to = try scratch.allocator().alloc(Type, d.scope.len);
        if (!try checkMembers(&c, d, d.value.?, p, from, to, 0)) d.value = c.err_expr;
    };
    for (c.types.items) |k| table.type_used[k] = true;
    for (c.consts.items) |k| table.consts.at(k).used = true;
}

/// Split on a parameter only when folding actually needs it. This checks
/// combinations when an expression uses several parameters, but does not
/// enumerate irrelevant ones (e.g. the `T` of `?T = null`).
fn checkMembers(c: *Checker, d: *const Default, v: *const C.Expr, p: Type, from: []Type, to: []Type, depth: usize) error{OutOfMemory}!bool {
    const param = c.table.typeAt(p.namedIndex().?).*;
    if (param.constraint_error) return false;
    if (param.numeric.count() == 0) {
        try c.report(d.expr.start, "constant-value", try c.print("a field's default cannot evaluate an operation that depends on `{s}`: its possible types cannot be enumerated", .{param.name}), "use a constant whose value does not depend on that parameter, or remove the default and give the field in the literal");
        return false;
    }
    from[depth] = p;
    for (Type.integers ++ Type.floats) |member| {
        if (!numeric.admits(param.numeric, member)) continue;
        // All numbers meet the other standard interfaces a numeric parameter can name.
        if (param.std_ifaces.contains(.hash) and c.table.list.unhashed(member) != null) continue;
        to[depth] = member;
        var scratch: std.heap.ArenaAllocator = .init(c.arena);
        defer scratch.deinit();
        var probe = c.*;
        probe.arena = scratch.allocator();
        var needed: ?Type = null;
        const before = c.diags.items.items.len;
        const checked = try exprs.foldDefault(&probe, d, v, .{ .from = from[0 .. depth + 1], .to = to[0 .. depth + 1], .needed = &needed });
        if (checked.type == .err) {
            var when: std.ArrayList(u8) = .empty;
            for (from[0 .. depth + 1], to[0 .. depth + 1], 0..) |f, a, i| {
                try when.print(probe.arena, "{s}`{s}` is `{s}`", .{ if (i == 0) "" else " and ", try c.tn(f), try c.tn(a) });
            }
            for (c.diags.items.items[before..]) |*err| {
                err.message = try c.print("default `{s}` fails when {s}: {s}", .{ try c.text(d.expr), when.items, err.message });
                // A fix for one concrete expression may be ill-typed in the
                // declaration (`f32.INF` for a field of type `T`, for example).
                if (std.mem.eql(u8, err.name, "constant-range") or std.mem.eql(u8, err.name, "not-finite"))
                    err.fix = "use a default that is valid for every admitted type, or remove it and give the field in the literal";
            }
            return false;
        }
        if (needed) |next| if (!try checkMembers(c, d, v, next, from, to, depth + 1)) return false;
    }
    return true;
}

fn specialized(table: *const Table, owner: Type, d: *Default) !*C.Expr {
    const v = d.value.?;
    if (v.type == .err or !d.specialize) return v;
    const key: Key = .{ .owner = owner, .default = d };
    const values = &table.list.defaults.values;
    if (values.get(key)) |found| return found;
    const info = table.typeAt(owner.namedIndex().?).*;
    const params = table.typeAt(info.generic.?).args;
    var warnings: diag.List = .{ .arena = table.list.arena };
    var c = try inDeclaration(table, &warnings, d);
    // The declaration already checked this numeric assignment. Here we only
    // materialize the constant with its concrete types for the literal.
    const value = try exprs.foldDefault(&c, d, v, .{ .from = params, .to = info.args });
    try values.put(c.arena, key, value);
    return value;
}

pub fn use(c: *Checker, owner: Type, field: Field, index: usize, at: u32, slot: **C.Expr) !void {
    const d = field.default.?;
    if (d.value == null) {
        if (d.checking) {
            try c.report(at, "constant-cycle", try c.print("this literal uses the default of `{s}` while that default is being worked out", .{field.name}), "give the field explicitly, or write its default without the constant that uses it");
            slot.* = c.err_expr;
            return;
        }
        const i = owner.namedIndex().?;
        const decl = c.table.typeAt(i).decl(i);
        try checkDeclaration(c.table, c.table.typeAt(decl).fields[index], d);
    }
    const v = d.value.?;
    if (v.type == .err or !d.specialize) {
        slot.* = v;
    } else if (!c.table.list.isOpen(owner)) {
        slot.* = try specialized(c.table, owner, d);
    } else {
        // The checker sees the substituted field type. The value inside it is
        // only needed once this literal's enclosing function is instantiated.
        const open_value = try c.new(field.type, v.kind);
        slot.* = open_value;
        var outer = c;
        while (outer.statement.enclosing) |parent| outer = parent;
        const sig = outer.iter.sig orelse outer.sig orelse return;
        const arena = if (c.table.list.job) |job| job.scratch else c.arena;
        const entry = try c.table.list.defaults.uses.getOrPut(arena, sig);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, .{ .owner = owner, .default = d, .open_value = open_value });
    }
}

pub fn usesOf(table: *const Table, sig: *const Signature) []const Use {
    return if (table.list.defaults.uses.get(sig)) |uses| uses.items else &.{};
}

pub fn resolveUses(table: *const Table, uses: []const Use, from: []const Type, to: []const Type, out: *DefaultBindings) !void {
    out.clearRetainingCapacity();
    for (uses) |u| {
        const owner = try table.list.subst(u.owner, from, to);
        if (owner == .err or table.list.isOpen(owner)) continue;
        try out.put(table.list.arena, u.open_value, try specialized(table, owner, u.default));
    }
}
