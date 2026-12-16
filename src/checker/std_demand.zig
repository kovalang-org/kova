//! Resolve the generated code pack roots in the standard library's own declarations.
//! Identities, not checked indices: a removed declaration is just a stale hint.
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const Table = @import("tables.zig").Table;
const A = std.mem.Allocator;
const Type = C.Type;
const Error = error{ OutOfMemory, Stale };

pub const Roots = struct {
    instances: std.ArrayList(C.Call) = .empty,
    recipes: std.ArrayList(Recipe) = .empty,
    witnesses: std.ArrayList(struct { iface: u32, impl: Type }) = .empty,

    const Recipe = struct {
        op: enum { drop, clone, equal, hash, literal, text },
        ty: F.ValueTypeId,
    };

    pub fn resolve(roots: *Roots, a: A, table: *const Table, functions: *const C.Functions) !void {
        var templates: std.StringHashMapUnmanaged(u32) = .empty;
        for (C.functionRows(functions), 0..) |f, i| if (f.generic) {
            try templates.put(a, f.identity orelse continue, @intCast(i));
        };
        var lines = std.mem.tokenizeScalar(u8, @embedFile("../std_demand.txt"), '\n');
        while (lines.next()) |line| {
            var r: Reader = .{ .a = a, .table = table, .rest = line };
            r.root(roots, &templates) catch |err| switch (err) {
                error.Stale => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }
};

const Reader = struct {
    a: A,
    table: *const Table,
    rest: []const u8,

    fn root(r: *Reader, roots: *Roots, templates: *const std.StringHashMapUnmanaged(u32)) Error!void {
        if (r.eat("kova|I")) {
            const i = templates.get(try r.part()) orelse return error.Stale;
            const args = try r.arguments();
            if (args.len != r.table.sigAt(i).type_params.len or r.rest.len != 0) return error.Stale;
            return roots.instances.append(r.a, .{ .func = i, .type_args = args, .args = &.{} });
        }
        if (r.eat("core witness|w")) {
            const iface = (try r.ty()).namedIndex() orelse return error.Stale;
            const impl = try r.ty();
            if (r.rest.len != 0 or r.table.typeAt(iface).iface == null) return error.Stale;
            return roots.witnesses.append(r.a, .{ .iface = iface, .impl = impl });
        }
        // Closures, continuations, tasks and visits come with their parents.
        const clone = r.eat("core clone|t");
        const cleanup = r.eat("core cleanup|drop.");
        const display = r.eat("core display|");
        if (!clone and !cleanup and !display and !r.eat("core key|")) return;
        const op: @FieldType(Roots.Recipe, "op") = if (clone) .clone else if (cleanup) .drop else std.meta.stringToEnum(@FieldType(Roots.Recipe, "op"), try r.until('.')) orelse return error.Stale;
        const mode: F.ValueTypeId.Mode = if (display or cleanup) std.meta.stringToEnum(F.ValueTypeId.Mode, try r.until('.')) orelse return error.Stale else .value;
        const t = try r.ty();
        if (r.rest.len != 0) return error.Stale;
        try roots.recipes.append(r.a, .{ .op = op, .ty = .{ .source = t, .mode = mode } });
    }

    fn eat(r: *Reader, prefix: []const u8) bool {
        if (!std.mem.startsWith(u8, r.rest, prefix)) return false;
        r.rest = r.rest[prefix.len..];
        return true;
    }

    fn until(r: *Reader, end: u8) Error![]const u8 {
        const n = std.mem.indexOfScalar(u8, r.rest, end) orelse return error.Stale;
        const text = r.rest[0..n];
        r.rest = r.rest[n + 1 ..];
        return text;
    }

    fn count(r: *Reader) Error!usize {
        return std.fmt.parseInt(usize, try r.until(':'), 10) catch error.Stale;
    }

    fn part(r: *Reader) Error![]const u8 {
        const n = try r.count();
        if (n > r.rest.len) return error.Stale;
        const text = r.rest[0..n];
        r.rest = r.rest[n..];
        return text;
    }

    fn arguments(r: *Reader) Error![]const Type {
        const args = try r.a.alloc(Type, try r.count());
        for (args) |*t| t.* = try r.ty();
        return args;
    }

    // body_identity.writeType, with plan.writeType's length around a named type.
    fn ty(r: *Reader) Error!Type {
        if (r.rest.len == 0) return error.Stale;
        if (std.ascii.isDigit(r.rest[0])) {
            var inner = r.*;
            inner.rest = try r.part();
            return inner.ty();
        }
        if (r.eat("B")) return std.meta.stringToEnum(Type, try r.part()) orelse error.Stale;
        if (r.eat("?")) return (try r.ty()).optional();
        if (r.eat("!")) return .errorUnion(try r.ty(), try r.ty());
        const types = r.table.list;
        if (r.eat("*")) return types.pointer(try r.ty());
        if (r.eat("A")) return types.array(try r.count(), try r.ty());
        if (r.eat("F")) {
            const modes = try r.a.alloc(C.Mode, try r.count());
            const ret = r.eat("R");
            if (!ret and !r.eat("V")) return error.Stale;
            for (modes) |*m| m.* = std.meta.stringToEnum(C.Mode, try r.part()) orelse return error.Stale;
            return types.function(.{ .modes = modes, .ret = ret }, try r.arguments());
        }
        if (!r.eat("NS")) return error.Stale;
        const module = try r.part();
        const name = try r.part();
        const args = try r.arguments();
        for (0..r.table.nominal.count()) |k| {
            const i = r.table.nominal.idAt(k);
            const d = r.table.typeAt(i);
            if (d.args.len != args.len or !std.mem.eql(u8, d.src.module, module) or !std.mem.eql(u8, d.declared_name orelse d.name, name)) continue;
            return types.instance(i, args);
        }
        return error.Stale;
    }
};
