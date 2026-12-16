//! Declaration fingerprints and body keys, computed between the two checker passes.
//!
//! A fingerprint hashes the resolved record, not its source: a type reference is the
//! referenced declaration's identity (module path and name, an instance's declaration and
//! arguments), never a table index, and the record's fingerprint folds in the
//! fingerprints of every declaration it references, over strongly connected components
//! for cycles. Records are walked by reflection: each field of each record type is hashed
//! by its kind, and a field whose kind can't be told from its type (an integer, which may
//! be an index or an offset, or a pointer) needs an entry in `actions`, or the build fails.
//!
//! A body's key hashes the compiler, the target, the module, the file's displayed path,
//! the body's first line, its bytes, its own signature's fingerprint, and for each name its
//! tokens mention (names inside `${…}` too) the fingerprints of the declarations of that
//! name it can see (see `buildIndex`). The compiler already identifies carried std:
//! its declarations are leaves and ordinary bodies need no name scan (src/design/build.md).

const std = @import("std");
const store = @import("../body_store.zig");
const compiler = @import("cache_options").compiler;
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const c_header = @import("../c_header_table.zig");
const diag = @import("../diag.zig");
const std_c_slots = @import("../std_c_slots.zig");
const HeaderHashes = @import("../std_artifact.zig").HeaderHashes;

const tables = @import("tables.zig");
const Table = tables.Table;
const FileScope = tables.FileScope;
const Signature = tables.Signature;
const Unit = @import("../checker.zig").Unit;
const types_zig = @import("types.zig");
const TypeInfo = types_zig.TypeInfo;
const helpers = @import("helpers.zig");

const Hash = @import("../store.zig").BodyHash;
pub const Fp = [16]u8;

// ---------------------------------------------------------------------------------------
// The reflective walk.

const Action = enum {
    /// Hashed by its kind (the default; a compile error where the kind is ambiguous).
    auto,
    /// Left out: an offset, a line, a diagnostic's index, a cache, or a syntax node whose
    /// resolved form is another field.
    skip,
    /// An integer that is a value (a length, a size, a parameter's place).
    value,
    /// An index into the table's types: hashed as that type's identity, and an edge.
    type_ref,
    /// An index into the table's signatures: hashed as that signature's identity, and an edge.
    sig_ref,
    /// A pointer whose target is part of the record.
    deref,
    /// A checked constant value: hashed as the literal it is (`C.Expr.constantValue`).
    literal,
    /// A struct's or enum's declaration, for the marks the compiler writes functions from:
    /// its text from its first mark to its end.
    decl_text,
    /// The offset of a written type (a field's, a parameter's, a result's): hashed as the
    /// spelling if it mentions an alias. Diagnostics repeat the text; inserted types
    /// can look up its names again, so its references are edges.
    type_site,
};

/// The fields of each record type whose kind doesn't say how to hash them. A field not
/// listed is `auto`.
const actions = .{
    .{
        TypeInfo,
        .{
            .name_start = .skip,
            .decl_start = .skip,
            .line = .skip,
            .c_record = .deref,
            .alias = .deref,
            .generic = .type_ref,
            .held = .skip, // a cache; `Derived` hashes it worked out
            .thread = .skip, // a cache; `Derived` hashes it worked out
            .iface = .deref,
            .constraints = .type_ref,
            .inherited_constraints = .value,
            .implements = .type_ref,
            .implements_at = .skip, // as written; `implements` is resolved
            .written_implements = .skip,
            .written_conditions = .skip, // as written; `conditions` is resolved
            .std_at = .skip,
            .array = .value,
            .made_by = .skip, // specialization path
            .seen = .skip,
            .used_up = .deref,
            .wire = .deref,
            .pending = .skip, // pass-1 state
        },
    },
    .{ std.meta.Child(@FieldType(TypeInfo, "identity_header")), .{ .table = .skip } },
    .{ TypeInfo.Field, .{ .start = .type_site, .default = .deref, .c = .deref } },
    .{ TypeInfo.FieldDefault, .{ .expr = .skip, .file = .skip, .value = .literal, .checking = .skip } },
    .{ @import("c_structs.zig").CField, .{ .offset = .value, .size = .value, .alignment = .value } },
    .{ C.CRecord, .{ .size = .value, .alignment = .value, .natural_alignment = .value, .function = .deref, .export_fn = .deref } },
    .{ C.CRecord.Member, .{ .offset = .value, .field = .value, .bits = .value, .bit_shift = .value } },
    .{ std.meta.Child(@FieldType(C.CRecord.Member, "long_double")), .{ .size = .value, .item = .value } },
    .{ C.Loc, .{ .line = .skip, .col = .skip } },
    .{ C.Export.Param, .{ .at = .skip } }, // undefined in a function pointer type's entry
    .{ c_header.FnType, .{} },
    .{ c_header.CType, .{ .float = .value, .function = .deref } },
    .{ c_header.CType.Int, .{ .bits = .value } },
    .{ c_header.CType.Pointer, .{ .to = .deref } },
    .{ c_header.CType.Array, .{ .len = .value, .item = .deref } },
    .{ types_zig.Alias, .{ .state = .skip } },
    // Own slots are also the leading entries of the flattened slot list.
    .{ tables.Iface, .{ .decl = .skip, .own = .skip, .extends = .type_ref, .ancestors = .type_ref } },
    .{ tables.Iface.Slot, .{ .sig = .sig_ref, .decl = .skip } },
    .{ types_zig.Condition, .{ .parameter = .value, .at = .skip, .part = .skip } },
    .{ types_zig.Target, .{ .iface = .type_ref } },
    .{ @import("wire.zig").Wire, .{ .decl = .decl_text } },
    .{ ast.Name, .{ .start = .skip } },
    .{ ast.WireMark, .{ .start = .skip, .end = .skip, .omit_at = .skip } },
    .{ ast.Mark, .{ .start = .skip } },
    .{ helpers.Held, .{ .copies_depth = .value } },
    .{ helpers.Plain.FieldSite, .{ .list = .value, .index = .value } },
    .{ helpers.COwner, .{ .field = .deref, .arg = .value } },
    .{ helpers.Plain, .{ .handle = .deref } },
    .{
        Signature,
        .{
            .name_start = .skip,
            .line = .skip,
            .owner = .type_ref,
            .ret_at = .type_site,
            .view = .value,
            .owner_type_params = .value,
            .single_type_params = .skip, // indices of diagnostics
            .pair = .sig_ref,
        },
    },
    .{ Signature.Param, .{ .start = .type_site } },
    .{ c_header.Function, .{ .at = .skip, .type = .deref } },
    .{ c_header.Typedef, .{ .at = .skip } },
    .{ c_header.Constant, .{ .at = .skip } },
    .{ c_header.Macro, .{ .at = .skip } },
    .{ c_header.Global, .{ .at = .skip } },
    .{ c_header.Enum, .{ .at = .skip } },
    .{ c_header.Record, .{ .at = .skip, .size = .value, .alignment = .value, .natural_alignment = .value } },
    .{ c_header.Record.Field, .{ .offset_bits = .value, .bits = .value, .size = .value, .alignment = .value } },
    .{ c_header.Value, .{ .int = .value } },
    .{
        tables.Constant,
        .{
            .decl = .skip, // its value is `value`, folded
            .file = .skip,
            .line = .skip,
            .type_state = .skip,
            .state = .skip,
            .value = .literal,
            .used = .skip, // whether another constant uses it
        },
    },
};

fn actionOf(comptime T: type, comptime field: []const u8) Action {
    inline for (actions) |entry| if (entry[0] == T) {
        if (@hasField(@TypeOf(entry[1]), field)) return @field(entry[1], field);
        return .auto;
    };
    return .auto;
}

comptime {
    // Each listed field exists.
    @setEvalBranchQuota(20_000);
    for (actions) |entry| for (@typeInfo(@TypeOf(entry[1])).@"struct".field_names) |name| {
        if (!@hasField(entry[0], name)) @compileError("fingerprints: " ++ @typeName(entry[0]) ++ " has no field " ++ name);
    };
}

/// Prefix vertices have stable IDs within this compiler and target. The three
/// vertex runs move apart when package declarations are appended, so keep
/// candidate buckets and the reverse index in the producer's numbering.
pub const Library = struct {
    types: u32,
    n_sigs: u32,
    candidates: Index,
    headers: HeaderHashes,
    count: u32,

    // The common key already binds the entire library. Give each ordinal a
    // reversible fingerprint instead of hashing it, storing it, and building
    // another hash table to recover that same ordinal during cache replay.
    const domain = "library leaf";
    fn fingerprint(i: usize) Fp {
        return domain.* ++ std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(i)));
    }

    pub fn lookup(lib: *const Library, fp: Fp) ?u32 {
        if (!std.mem.startsWith(u8, &fp, domain)) return null;
        const i = std.mem.readInt(u32, fp[domain.len..], .little);
        return if (i < lib.count) i else null;
    }
};

pub fn library(a: Allocator, table: *const Table) !?*Library {
    const lib = try a.create(Library);
    lib.* = .{
        .headers = try headerHashes(table.units) orelse return null,
        .types = @intCast(table.types().len),
        .n_sigs = @intCast(table.sigCount()),
        .count = @intCast(table.types().len + table.sigCount() + table.consts.count()),
        .candidates = try buildIndex(a, table, table.list.files),
    };
    return lib;
}

pub const Graph = struct {
    pub const Run = struct { start: u32, end: u32 };
    pub fn runs(g: *const Graph) [3]Run {
        const nt = g.n_types;
        const end = nt + g.n_sigs;
        const a = if (g.lib) |l| l.types else 0;
        const b = if (g.lib) |l| l.n_sigs else 0;
        const c: u32 = if (g.lib) |l| @intCast(l.count - a - b) else 0;
        return .{ .{ .start = a, .end = nt }, .{ .start = nt + b, .end = end }, .{ .start = end + c, .end = @intCast(g.fp.len) } };
    }
    pub fn leaf(g: *const Graph, v: u32) ?u32 {
        const l = g.lib orelse return null;
        if (v < g.n_types) return if (v < l.types) v else null;
        const i = v - g.n_types;
        if (i < g.n_sigs) return if (i < l.n_sigs) l.types + i else null;
        const k = l.types + l.n_sigs + (i - g.n_sigs);
        return if (k < l.count) k else null;
    }
    pub fn vertex(g: *const Graph, v: u32) u32 {
        const l = g.lib.?;
        if (v < l.types) return v;
        const i = v - l.types;
        return if (i < l.n_sigs) g.sigVertex(i) else g.constVertex(i - l.n_sigs);
    }
    pub fn digest(g: *const Graph, v: u32) Fp {
        return if (g.leaf(v)) |i| Library.fingerprint(i) else g.fp[v];
    }
    pub fn deps(g: *const Graph, v: u32) []const u32 {
        return if (g.leaf(v) != null or g.edges.len == 0) &.{} else g.edges[v];
    }

    lib: ?*const Library = null,
    arena: Allocator,
    table: *const Table,
    n_types: u32,
    n_sigs: u32,
    idents: []Fp,
    headers: std.AutoHashMapUnmanaged(*const c_header.Table, Fp) = .empty,
    ident_done: []bool,
    own: []Fp,
    edges: []const []const u32,
    fp: []Fp,
    /// Digests are positions (`positional`), bound to one world's root.
    positional: bool = false,

    fn sigVertex(g: *const Graph, i: u32) u32 {
        return g.n_types + i;
    }
    fn constVertex(g: *const Graph, i: u32) u32 {
        return g.n_types + g.n_sigs + i;
    }

    /// The identity of type `i`: what it is called, never where it is in the table.
    fn ident(g: *Graph, i: u32) Fp {
        if (i >= g.n_types) {
            // Made after pass 1 (not in the graph): by name.
            var h: Hash = .init(.{});
            h.update("late");
            h.update(g.table.typeAt(i).name);
            return h.digest();
        }
        if (g.leaf(i)) |v| return Library.fingerprint(v);
        if (g.ident_done[i]) return g.idents[i];
        const info = g.table.typeAt(i).*;
        var h: Hash = .init(.{});
        if (info.param) {
            h.update("P");
            h.update(info.src.module);
            h.update(&.{0});
            h.update(info.name);
        } else if ((info.generic != null and info.generic.? != i) or info.array != null or info.func != null or info.pointer) {
            h.update("I");
            if (info.generic) |d| if (d != i) h.update(&g.ident(d));
            for (info.args) |a| g.identOfType(&h, a);
            if (info.array) |n| h.update(std.mem.asBytes(&n));
            if (info.func) |f| {
                h.update(std.mem.sliceAsBytes(f.modes));
                h.update(&.{@intFromBool(f.ret)});
            }
            h.update(&.{@intFromBool(info.pointer)});
        } else if (info.identity_header) |ih| {
            h.update("C");
            h.update(ih.package);
            h.update(&.{0});
            h.update(ih.name);
        } else {
            h.update("D");
            h.update(if (info.src.in_std) "std:" else "pkg:");
            if (g.table.list.packages.get(info.src.package)) |p| {
                h.update(p.name);
                h.update("@");
                h.update(p.version);
            }
            h.update(&.{0});
            h.update(info.src.module);
            h.update(&.{0});
            h.update(info.declared_name orelse info.name);
            h.update(&.{0});
            h.update(info.name);
        }
        g.idents[i] = h.digest();
        g.ident_done[i] = true;
        return g.idents[i];
    }

    fn identOfType(g: *Graph, h: *Hash, t: Type) void {
        if (t.isOptional()) {
            h.update("?");
            return g.identOfType(h, t.item());
        }
        if (t.isUnion()) {
            h.update("!");
            g.identOfType(h, t.unionValue());
            return g.identOfType(h, t.unionError());
        }
        if (t.namedIndex()) |i| {
            h.update("N");
            h.update(&g.ident(i));
        } else {
            h.update("B");
            h.update(std.mem.asBytes(&@backingInt(t)));
        }
    }

    /// A dictionary key names a declaration independently of its resolved
    /// contents. In particular, adding an overload must not renumber its peers.
    pub fn logical(g: *Graph, v: u32) Fp {
        if (v < g.n_types) return g.ident(v);
        var h: Hash = .init(.{});
        const i = v - g.n_types;
        if (i < g.n_sigs) {
            const s = g.table.sigAt(i);
            h.update("signature");
            h.update(s.src.name);
            h.update(&.{ 0, @backingInt(s.kind), @intFromBool(s.written), @intFromBool(s.public) });
            if (s.owner_type) |t| g.identOfType(&h, t);
            if (s.owner) |o| h.update(&g.ident(o));
            g.sigIdent(&h, i);
        } else {
            const c = g.table.consts.at(i - g.n_sigs);
            h.update("constant");
            h.update(c.src.module);
            h.update(&.{0});
            h.update(c.src.name);
            h.update(&.{ 0, @intFromBool(c.public), @intFromBool(c.in_test_file) });
            h.update(c.decl.name.text);
        }
        return h.digest();
    }

    fn sigIdent(g: *Graph, h: *Hash, i: u32) void {
        const s = g.table.sigAt(i).*;
        h.update(s.src.module);
        h.update(&.{0});
        h.update(s.name);
        h.update(&.{ @intFromBool(s.twin), @intFromBool(s.in_test_file) });
        if (s.operator) |op| h.update(@tagName(op));
        for (s.params) |p| g.identOfType(h, p.type);
    }
};

const Walker = struct {
    // C declarations have no edges into the Kova declaration graph.
    g: ?*Graph,
    h: *Hash,
    edges: *std.ArrayList(u32),
    src: ?*const diag.Source = null,

    fn edge(w: *Walker, v: u32) !void {
        try w.edges.append(w.g.?.arena, v);
    }

    fn typeRef(w: *Walker, t: Type) !void {
        w.g.?.identOfType(w.h, t);
        var x = t;
        while (true) {
            if (x.isOptional()) {
                x = x.item();
                continue;
            }
            if (x.isUnion()) {
                if (x.unionError().namedIndex()) |e| if (e < w.g.?.n_types) try w.edge(e);
                x = x.unionValue();
                continue;
            }
            break;
        }
        if (x.namedIndex()) |i| if (i < w.g.?.n_types) try w.edge(i);
    }

    fn int(w: *Walker, v: anytype) void {
        const x: i128 = @intCast(v);
        // Most lengths, tags and ordinals need one byte. Keep an escape for
        // signed values and the full range of every field in the walk.
        if (x >= 0 and x < 255) {
            w.h.update(&.{@intCast(x)});
        } else {
            w.h.update(&.{255});
            w.h.update(std.mem.asBytes(&x));
        }
    }

    fn walk(w: *Walker, comptime T: type, v: T) error{OutOfMemory}!void {
        if (T == Type) return w.typeRef(v);
        if (T == *const diag.Source) {
            try w.walk([]const u8, v.module);
            try w.walk([]const u8, v.name);
            w.h.update(&.{@intFromBool(v.package != null)});
            if (v.package) |id| {
                const p = w.g.?.table.list.packages.get(id).?;
                try w.walk([]const u8, p.name);
                try w.walk([]const u8, p.version);
                // A typed local may need to import a return type's module
                // even when no token of the caller names it.
                try w.walk(bool, p.exports(v.module));
            }
            return;
        }
        switch (@typeInfo(T)) {
            .bool => w.h.update(&.{@intFromBool(v)}),
            .void => {},
            .float => w.h.update(std.mem.asBytes(&v)),
            .@"enum" => w.int(@backingInt(v)),
            .optional => |o| if (v) |x| {
                w.h.update(&.{1});
                try w.walk(o.child, x);
            } else w.h.update(&.{0}),
            .pointer => |p| switch (p.size) {
                .slice => if (p.child == u8) {
                    w.int(v.len);
                    w.h.update(v);
                } else {
                    w.int(v.len);
                    for (v) |x| try w.walk(p.child, x);
                },
                else => @compileError("fingerprints: a pointer of type " ++ @typeName(T) ++ " needs an action"),
            },
            .@"struct" => |s| {
                if (comptime isEnumSet(T)) return w.h.update(std.mem.asBytes(&v.bits));
                if (s.layout == .@"packed") return w.h.update(std.mem.asBytes(&v));
                const outer = w.src;
                defer if (T == TypeInfo or T == Signature) {
                    w.src = outer;
                };
                if (T == TypeInfo or T == Signature) w.src = v.src;
                if (T == TypeInfo) if (v.alias) |a| try w.typeSite(a.written.start);
                if (T == TypeInfo.FieldDefault and v.specialize) try w.walk([]const u8, v.file.src.text[v.expr.start..v.expr.end]);
                inline for (s.field_names, s.field_types) |name, FT| try w.field(T, name, FT, @field(v, name));
            },
            .@"union" => |u| {
                if (u.tag_type == null) @compileError("fingerprints: an untagged union " ++ @typeName(T));
                w.int(@backingInt(v));
                switch (v) {
                    inline else => |payload, tag| try w.field(T, @tagName(tag), @TypeOf(payload), payload),
                }
            },
            .int => @compileError("fingerprints: an integer of " ++ @typeName(T) ++ " needs an action: is it a value, an index or an offset?"),
            else => @compileError("fingerprints: no rule for " ++ @typeName(T)),
        }
    }

    fn isEnumSet(comptime T: type) bool {
        return @hasDecl(T, "Indexer") and @hasField(T, "bits");
    }

    fn field(w: *Walker, comptime Owner: type, comptime name: []const u8, comptime F: type, v: F) error{OutOfMemory}!void {
        const action = comptime actionOf(Owner, name);
        switch (action) {
            .skip => {},
            .auto => {
                // An integer or a single pointer is never hashed without an action.
                switch (@typeInfo(Unopt(F))) {
                    .int => @compileError("fingerprints: " ++ @typeName(Owner) ++ "." ++ name ++ " is an integer: give it an action"),
                    .pointer => |p| if (p.size != .slice and Unopt(F) != *const diag.Source) @compileError("fingerprints: " ++ @typeName(Owner) ++ "." ++ name ++ " is a pointer: give it an action"),
                    else => {},
                }
                try w.walk(F, v);
            },
            .value => try w.each(F, v, valueOne),
            .type_ref => try w.each(F, v, typeRefOne),
            .sig_ref => try w.each(F, v, sigRefOne),
            .deref => try w.each(F, v, derefOne),
            .literal => try w.each(F, v, literalOne),
            .decl_text => try w.each(F, v, declTextOne),
            .type_site => try w.each(F, v, typeSiteOne),
        }
    }

    fn Unopt(comptime F: type) type {
        return switch (@typeInfo(F)) {
            .optional => |o| o.child,
            else => F,
        };
    }

    /// Applies `one` to the value, through an optional and over a slice.
    fn each(w: *Walker, comptime F: type, v: F, comptime one: anytype) error{OutOfMemory}!void {
        switch (@typeInfo(F)) {
            .optional => |o| if (v) |x| {
                w.h.update(&.{1});
                try w.each(o.child, x, one);
            } else w.h.update(&.{0}),
            .pointer => |p| if (p.size == .slice) {
                w.int(v.len);
                for (v) |x| try one(w, p.child, x);
            } else try one(w, F, v),
            else => try one(w, F, v),
        }
    }

    fn valueOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        w.int(v);
    }

    fn typeRefOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        const i: u32 = @intCast(v);
        w.h.update(&w.g.?.ident(i));
        if (i < w.g.?.n_types) try w.edge(i);
    }

    fn sigRefOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        const i: u32 = @intCast(v);
        w.g.?.sigIdent(w.h, i);
        try w.edge(w.g.?.sigVertex(i));
    }

    fn derefOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        const P = @typeInfo(F).pointer;
        try w.walk(P.child, v.*);
    }

    fn literalOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        try w.literal(v);
    }

    fn literal(w: *Walker, e: *const C.Expr) error{OutOfMemory}!void {
        try w.typeRef(e.type);
        const value = e.constantValue() orelse {
            // Defaults can wrap an optional or defer arithmetic to specialization
            // (exprs.foldStep). The text of T(OFFSET) doesn't give OFFSET's value.
            w.h.update("~");
            try w.walk([]const u8, @tagName(e.kind));
            switch (e.kind) {
                .wrap, .not, .bit_not, .wrap_convert => |inner| try w.literal(inner),
                .neg => |n| try w.literal(n.operand),
                .convert => |cv| try w.literal(cv.operand),
                .field => |f| try w.literal(f.object),
                .binary => |op| {
                    try w.walk(C.BinOp, op.op);
                    try w.literal(op.lhs);
                    try w.literal(op.rhs);
                },
                .param_float => |x| try w.walk(@TypeOf(x), x),
                .type_const => |k| try w.walk(C.TypeConst, k),
                .null, .ptr_null => {},
                else => {}, // An error has no folded value.
            }
            return;
        };
        w.h.update(@tagName(value));
        switch (value) {
            .array => |xs| {
                w.int(xs.len);
                for (xs) |x| try w.literal(x);
            },
            .record => |r| {
                w.h.update(&.{@intFromBool(r.variant != null)});
                if (r.variant) |k| w.int(k);
                w.int(r.fields.len);
                for (r.fields) |x| try w.literal(x);
            },
            .int => |n| w.h.update(std.mem.asBytes(&n)),
            .float => |f| w.h.update(std.mem.asBytes(&f)),
            .bool => |b| w.h.update(&.{@intFromBool(b)}),
            .string => |s| {
                w.int(s.len);
                w.h.update(s);
            },
        }
    }

    fn typeSiteOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        try w.typeSite(v);
    }

    fn typeSite(w: *Walker, start: u32) !void {
        const g = w.g orelse return;
        const src = w.src orelse return;
        const spelled = g.table.list.type_spellings.get(.{ .src = src, .start = start }) orelse return w.h.update(&.{0});
        w.h.update(&.{1});
        try w.walk([]const u8, spelled.text);
        w.h.update(&.{ @intFromBool(spelled.repeatable), @intFromBool(spelled.declaration != null) });
        if (spelled.declaration) |d| try w.typeRefOne(u32, d);
        w.int(spelled.references.len);
        for (spelled.references) |r| {
            try w.walk(@TypeOf(r.kind), r.kind);
            try w.walk([]const u8, r.text);
            switch (r.kind) {
                .type => try w.typeRefOne(u32, r.index),
                .constant => {
                    const v = g.constVertex(r.index);
                    w.h.update(&g.logical(v));
                    try w.edge(v);
                },
            }
        }
    }

    fn declTextOne(w: *Walker, comptime F: type, v: F) error{OutOfMemory}!void {
        const text = (w.src orelse return).text;
        switch (v.*) {
            .@"struct" => |s| {
                for (s.marks) |m| try w.walk(ast.Mark, m);
                try w.walk([]const u8, text[s.start..@min(text.len, s.end + 1)]);
            },
            .@"enum" => |e| {
                try w.walk(?ast.WireMark, e.key);
                try w.walk([]const u8, text[e.start..@min(text.len, e.end + 1)]);
            },
            else => w.h.update("?"),
        }
    }
};

// ---------------------------------------------------------------------------------------
// Fingerprints.

// The source position distinguishes overloads without consulting their types.
// Writable twins share a position, generated methods can share a type's mark.
fn stdPath(src: *const diag.Source, at: u32, kind: u8, name: []const u8) Fp {
    var h: Hash = .init(.{});
    h.update(&.{kind});
    h.update(std.mem.asBytes(&at));
    h.update(src.name);
    h.update(&.{0});
    h.update(name);
    return h.digest();
}

// A copied slot keeps its source, not its receiver. For example, a package
// interface inherits std::Format.format, but its own slots determine where
// the generated dispatch reads the display entry.
fn stdSignature(table: *const Table, s: Signature) bool {
    if (!s.src.in_std) return false;
    return if (s.owner) |o| table.typeAt(o).src.in_std else true;
}

/// Under one exact package world every pass-one table is the same, so a
/// vertex's position names it. Only keys and records bound to that world's
/// root may use these digests: no edges, no closures, no containment. The
/// prefix keeps its leaves, which the fence already fixes.
pub fn positional(arena: Allocator, table: *const Table) !*Graph {
    const n_types: u32 = @intCast(table.types().len);
    const n_sigs: u32 = @intCast(table.sigCount());
    const n = n_types + n_sigs + @as(u32, @intCast(table.consts.count()));
    const g = try arena.create(Graph);
    g.* = .{ .arena = arena, .table = table, .lib = if (table.prefix) |p| p.leaves.? else null, .n_types = n_types, .n_sigs = n_sigs, .idents = &.{}, .ident_done = &.{}, .own = &.{}, .edges = &.{}, .fp = try arena.alloc(Fp, n), .positional = true };
    // A prefix vertex is a leaf: `digest` names it by its library ordinal.
    for (g.runs()) |run| for (g.fp[run.start..run.end], run.start..) |*d, v| {
        d.* = position(@intCast(v));
    };
    return g;
}

const position_tag = "\xffposition\xff".*;

pub fn position(v: u32) Fp {
    return position_tag ++ std.mem.toBytes(std.mem.nativeToLittle(u32, v)) ++ [2]u8{ 0, 0 };
}

/// A vertex whose declaration a world change didn't keep: no world's key
/// hashes it, so a key derived from it misses.
pub fn changed(v: u32) Fp {
    return position_tag ++ std.mem.toBytes(std.mem.nativeToLittle(u32, v)) ++ [2]u8{ 0xff, 0xff };
}

pub fn unposition(d: Fp) ?u32 {
    if (!std.mem.eql(u8, d[0..position_tag.len], &position_tag) or d[14] != 0 or d[15] != 0) return null;
    return std.mem.readInt(u32, d[position_tag.len..][0..4], .little);
}

pub fn fingerprints(arena: Allocator, table: *const Table, carried: bool) !*Graph {
    const n_types: u32 = @intCast(table.types().len);
    const n_sigs: u32 = @intCast(table.sigCount());
    const n_consts: u32 = @intCast(table.consts.count());
    const n = n_types + n_sigs + n_consts;
    const g = try arena.create(Graph);
    g.* = .{
        .arena = arena,
        .table = table,
        .lib = if (table.prefix) |p| p.leaves.? else null,
        .n_types = n_types,
        .n_sigs = n_sigs,
        .idents = try arena.alloc(Fp, n_types),
        .ident_done = try arena.alloc(bool, n_types),
        .own = try arena.alloc(Fp, n),
        .edges = undefined,
        .fp = try arena.alloc(Fp, n),
    };
    @memset(g.ident_done, false);
    const edges = try arena.alloc([]const u32, n);

    // Derived attributes the checker works out on demand: worked out here for each type
    // whose fields are given, so they are hashed whatever asked first.
    // The functions the compiler calls on a type without a name in the body: those that
    // give it an interface's function (`fixed_by`: its drop, clone, hash, format, …), those
    // it writes (`written`), and its declared operators, from the checker's own index.
    const hooks = try arena.alloc(std.ArrayList(u32), n_types - table.nominal.start);
    @memset(hooks, .empty);
    for (table.localSigs(), table.written.start..) |s, k| {
        const o = s.attachedTo() orelse continue;
        // A generated deserializer can take T.deserialize as a value. The
        // slot copied onto T is determined by T's constraints, but there's
        // no source identifier to put that signature in the generated key.
        if (s.fixed_by == null and !s.written and s.operator == null and s.kind != .constraint) continue;
        const d = table.typeAt(o).decl(o);
        if (d >= table.nominal.start) try hooks[d - table.nominal.start].append(arena, g.sigVertex(@intCast(k)));
    }
    {
        const index = &table.operators;
        var ops = index.own.iterator();
        while (ops.next()) |e| for ([_]Type{ e.key_ptr.left, e.key_ptr.right }) |side| {
            const i = side.namedIndex() orelse continue;
            if (i >= n_types) continue;
            const d = table.typeAt(i).decl(i);
            if (d >= table.nominal.start) try hooks[d - table.nominal.start].append(arena, g.sigVertex(e.value_ptr.*));
        };
    }

    for (table.nominal.start..n_types) |k| {
        const i: u32 = @intCast(k);
        const info = table.typeAt(i).*;
        // Instances inherit their declaration's source, even List<User>.
        if (carried and table.nominal.contains(i) and info.src.in_std and info.isDecl(i)) {
            g.own[i] = stdPath(info.src, info.name_start, 't', info.name);
            edges[i] = &.{};
            continue;
        }
        var h: Hash = .init(.{});
        var list: std.ArrayList(u32) = .empty;
        var w: Walker = .{ .g = g, .h = &h, .edges = &list };
        h.update("T");
        h.update(&g.ident(i));
        try w.walk(TypeInfo, info);
        // A signature can expose a C type to a file without `import c`.
        if (info.identity_header) |ih| h.update(&try headerHash(g, ih.table));
        if (info.settled and !info.param and !info.open) {
            try w.walk(?helpers.Held, if (helpers.heldOf(table.types(), i)) |held| held.* else null);
            try w.walk(helpers.Plain, helpers.classifyPlain(table.types(), Type.ofNamed(i)));
            try w.walk(?types_zig.Types.ThreadBound, table.list.threadBound(Type.ofNamed(i)));
        }
        for (hooks[i - table.nominal.start].items) |v| {
            g.sigIdent(&h, v - n_types);
            try list.append(arena, v);
        }
        g.own[i] = h.digest();
        edges[i] = list.items;
    }
    for (table.localSigs(), table.written.start..) |s, k| {
        const v = g.sigVertex(@intCast(k));
        if (carried and s.kind != .constraint and stdSignature(table, s)) {
            g.own[v] = stdPath(s.src, s.name_start, if (s.twin) 'w' else 's', s.name);
            edges[v] = &.{};
            continue;
        }
        var h: Hash = .init(.{});
        var list: std.ArrayList(u32) = .empty;
        var w: Walker = .{ .g = g, .h = &h, .edges = &list };
        h.update("S");
        try w.walk(Signature, s);
        g.own[v] = h.digest();
        edges[v] = list.items;
    }
    for (table.consts.local(), table.consts.frozen.len..) |ct, k| {
        const v = g.constVertex(@intCast(k));
        if (carried and ct.src.in_std) {
            g.own[v] = stdPath(ct.src, ct.decl.name.start, 'k', ct.decl.name.text);
            edges[v] = &.{};
            continue;
        }
        var h: Hash = .init(.{});
        var list: std.ArrayList(u32) = .empty;
        var w: Walker = .{ .g = g, .h = &h, .edges = &list };
        h.update("K");
        try w.walk([]const u8, ct.decl.name.text);
        try w.walk(tables.Constant, ct);
        // A read of the constant keeps the alias its declaration writes.
        if (ct.decl.type_name) |written| {
            w.src = ct.src;
            try w.typeSite(written.start);
        }
        g.own[v] = h.digest();
        edges[v] = list.items;
    }
    g.edges = edges;

    try merkle(arena, g);
    return g;
}

/// Each vertex's fingerprint: its own hash, the sorted own hashes of its strongly
/// connected component, and the fingerprints of the components it reaches (Tarjan,
/// iterative; components come out sinks first).
fn merkle(arena: Allocator, g: *Graph) !void {
    const n: u32 = @intCast(g.own.len);
    const index = try arena.alloc(u32, n);
    const low = try arena.alloc(u32, n);
    const on_stack = try arena.alloc(bool, n);
    // Leaves, including carried declarations, are already complete.
    for (g.runs()) |run| {
        for (run.start..run.end) |v| {
            const id = &index[v];
            const deps = g.edges[v];
            if (deps.len == 0) {
                id.* = 0;
                g.fp[v] = g.own[v];
            } else id.* = std.math.maxInt(u32);
        }
    }
    @memset(on_stack, false);
    var stack: std.ArrayList(u32) = .empty;
    const Frame = struct { v: u32, next: u32 };
    var calls: std.ArrayList(Frame) = .empty;
    var counter: u32 = 0;
    var members: std.ArrayList(Fp) = .empty;
    var outside: std.ArrayList(Fp) = .empty;
    const comp = try arena.alloc(u32, n);
    @memset(comp, std.math.maxInt(u32));
    var comp_count: u32 = 0;

    for (g.runs()) |run| {
        for (run.start..run.end) |root| {
            if (index[root] != std.math.maxInt(u32)) continue;
            try calls.append(arena, .{ .v = @intCast(root), .next = 0 });
            index[root] = counter;
            low[root] = counter;
            counter += 1;
            try stack.append(arena, @intCast(root));
            on_stack[root] = true;
            while (calls.items.len > 0) {
                const top = &calls.items[calls.items.len - 1];
                const v = top.v;
                if (top.next < g.edges[v].len) {
                    const u = g.edges[v][top.next];
                    top.next += 1;
                    if (g.leaf(u) != null) continue;
                    if (index[u] == std.math.maxInt(u32)) {
                        index[u] = counter;
                        low[u] = counter;
                        counter += 1;
                        try stack.append(arena, u);
                        on_stack[u] = true;
                        try calls.append(arena, .{ .v = u, .next = 0 });
                    } else if (on_stack[u]) low[v] = @min(low[v], index[u]);
                    continue;
                }
                _ = calls.pop();
                if (calls.items.len > 0) {
                    const parent = calls.items[calls.items.len - 1].v;
                    low[parent] = @min(low[parent], low[v]);
                }
                if (low[v] != index[v]) continue;
                // `v` roots a component: pop it.
                const begin = blk: {
                    var k = stack.items.len;
                    while (true) {
                        k -= 1;
                        if (stack.items[k] == v) break :blk k;
                    }
                };
                const scc = stack.items[begin..];
                for (scc) |x| {
                    on_stack[x] = false;
                    comp[x] = comp_count;
                }
                members.clearRetainingCapacity();
                outside.clearRetainingCapacity();
                for (scc) |x| {
                    try members.append(arena, g.own[x]);
                    for (g.edges[x]) |u| if (comp[u] != comp_count) {
                        // Reached components are finished: their fingerprints are known.
                        try outside.append(arena, g.digest(u));
                    };
                }
                std.mem.sort(Fp, members.items, {}, lessFp);
                std.mem.sort(Fp, outside.items, {}, lessFp);
                var h: Hash = .init(.{});
                h.update(std.mem.asBytes(&scc.len));
                h.update(std.mem.sliceAsBytes(members.items));
                var last: ?Fp = null;
                for (outside.items) |o| {
                    if (last != null and std.mem.eql(u8, &last.?, &o)) continue;
                    h.update(&o);
                    last = o;
                }
                const scc_fp = h.digest();
                for (scc) |x| {
                    if (scc.len == 1) {
                        g.fp[x] = scc_fp;
                        break;
                    }
                    var hx: Hash = .init(.{});
                    hx.update(&scc_fp);
                    hx.update(&g.own[x]);
                    g.fp[x] = hx.digest();
                }
                comp_count += 1;
                stack.shrinkRetainingCapacity(begin);
            }
        }
    }
}

fn lessFp(_: void, a: Fp, b: Fp) bool {
    return std.mem.order(u8, &a, &b) == .lt;
}

// ---------------------------------------------------------------------------------------
// Visible declarations.
//
// What a body can see under a name, as the checker resolves names:
// - a top-level declaration (type, interface, alias, constant, plain function) of that
//   name in the body's own module, in a module its file imports (public ones only), or in
//   `std`'s root module, which every file sees bare (`String`, `List`); one of a test file
//   only from a test file of its module;
// - every function attached to a type, or to a built-in type, of that name, in any module:
//   a method call resolves through the receiver's type, which may come from a module the
//   file doesn't import (a callee's result);
// - the module an import of the file binds to that name, by path;
// - with `import c`, the `c.h` entries of that name.
// Fields, variants and the functions the compiler calls without a name (`fixed_by`,
// written, operators) are in the fingerprints of the types that hold them, which every
// value a body can reach is in the closure of (a parameter's, a callee's result's, a
// field's, a named type's).

const Entry = struct { vertex: u32, module: u32, in_std: bool, public: bool, test_file: bool };

pub const Index = struct {
    const Overlay = @import("type_job.zig").Overlay;
    top: Overlay(std.StringHashMapUnmanaged(std.ArrayList(Entry)), []const u8, std.ArrayList(Entry)) = .empty,
    attached: Overlay(std.StringHashMapUnmanaged(std.ArrayList(u32)), []const u8, std.ArrayList(u32)) = .empty,
};

fn moduleIndex(files: []const FileScope, src: *const diag.Source) u32 {
    const m = files[0].modules;
    return m.by_path.get(src.module) orelse 0;
}

pub fn buildIndex(arena: Allocator, table: *const Table, files: []const FileScope) !Index {
    const nt: u32 = @intCast(table.types().len);
    var x: Index = .{};
    const put = struct {
        fn top(a: Allocator, idx: *Index, name: []const u8, e: Entry) !void {
            const r = try idx.top.own.getOrPut(a, name);
            if (!r.found_existing) r.value_ptr.* = .empty;
            try r.value_ptr.append(a, e);
        }
    };
    for (table.nominal.start..table.nominal.end) |k| {
        const i: u32 = @intCast(k);
        const info = table.typeAt(i).*;
        if (!info.isDecl(i)) continue;
        const name = info.declared_name orelse lastName(info.name);
        try put.top(arena, &x, name, .{ .vertex = i, .module = moduleIndex(files, info.src), .in_std = info.src.in_std, .public = info.public, .test_file = info.in_test_file });
    }
    for (table.localSigs(), table.written.start..) |s, k| {
        const v = nt + @as(u32, @intCast(k));
        // returnedPath sees pairs by name even when the receiver failed to resolve.
        if (s.pair != null or s.attachedTo() != null or s.builtin() != null or s.owner_type != null) {
            const r = try x.attached.own.getOrPut(arena, s.short);
            if (!r.found_existing) r.value_ptr.* = .empty;
            try r.value_ptr.append(arena, v);
        } else if (s.kind == .declared) {
            try put.top(arena, &x, s.short, .{ .vertex = v, .module = moduleIndex(files, s.src), .in_std = s.src.in_std, .public = s.public, .test_file = s.in_test_file });
        }
    }
    for (table.consts.local(), table.consts.frozen.len..) |ct, k| {
        try put.top(arena, &x, ct.decl.name.text, .{ .vertex = nt + @as(u32, @intCast(table.sigCount() + k)), .module = moduleIndex(files, ct.src), .in_std = ct.src.in_std, .public = ct.public, .test_file = ct.in_test_file });
    }
    return x;
}

fn lastName(name: []const u8) []const u8 {
    const generic_at = std.mem.indexOfScalar(u8, name, '<') orelse name.len;
    const head = name[0..generic_at];
    const at = std.mem.lastIndexOf(u8, head, "::") orelse return head;
    return head[at + 2 ..];
}

/// The direct vertices determine the same read set in every phase.
pub const Body = struct {
    pub const unused: Body = .{ .key = @splat(0), .roots = &.{}, .publishable = false };

    key: store.Key,
    roots: []const u32,
    publishable: bool = true,
    // Replaying specialization events doesn't disqualify a body from emission.
    replayed: bool = false,
    label: ?[]const u8 = null,
    // A read of an instance depends on its signature and argument types,
    // not on the declarations mentioned inside the template body.
    instance_of: ?u32 = null,
    arguments: []const u32 = &.{},
    closure: ?std.DynamicBitSetUnmanaged = null,
    expanded: bool = false,
    /// Roots not worked out yet (`lazy`).
    pending: bool = false,

    /// A module declaration can force a fresh local name in a generated serde
    /// method, shifting the source columns embedded in its fragment. Complete
    /// the key when the text exists, before any instance takes the template key.
    pub fn includeWrittenSource(body: *Body, text: []const u8) void {
        if (!body.publishable) return;
        var b = store.KeyBuilder.init(body.key, "written source", "1");
        b.add(text);
        body.key = b.finish();
    }

    /// Direct references and compiler inputs often cover every read. Walk the
    /// graph only if they don't, updating the set shared by all phases in place.
    pub fn readSet(body: *Body, k: *Keys) !std.DynamicBitSetUnmanaged {
        if (body.closure) |set| return set;
        var set = try k.common.clone(k.graph.arena);
        for (body.roots) |v| set.set(v);
        body.closure = set;
        return set;
    }

    pub fn expand(body: *Body, k: *Keys) void {
        var set = body.closure.?;
        // A common vertex reached from a root can itself name non-common
        // dependencies. Only the roots seed the walk, not the common set.
        set.unsetAll();
        var pending: std.ArrayList(u32) = .initBuffer(k.pending);
        var edges = body.roots;
        while (true) {
            for (edges) |v| {
                if (set.isSet(v)) continue;
                set.set(v);
                pending.appendAssumeCapacity(v);
            }
            edges = k.graph.deps(pending.pop() orelse break);
        }
        set.setUnion(k.common);
        body.expanded = true;
    }
};

pub const Keys = struct {
    graph: *Graph,
    base: store.Key,
    bodies: std.ArrayList(Body) = .empty,
    tests: []Body,
    types: []const Body = &.{},
    sealed: bool = false,
    library_bodies: []Body = &.{},
    ready: std.DynamicBitSetUnmanaged = .{},

    common: std.DynamicBitSetUnmanaged = undefined,
    pending: []u32 = undefined,
    proofs: C.Reads.Proofs = .initFill(.empty),
    /// Debug: containment's reference walk's proofs, apart from the lazy walk's
    /// (`result_hashes.Scope.proved`).
    reference_proofs: if (C.Reads.cross_check) C.Reads.Proofs else void = if (C.Reads.cross_check) .initFill(.empty) else {},
    diagnostic_context: ?store.Key = null,
    /// Another family of keys for the same bodies, kept in step with these
    /// (instances, written sources), with its own followers: an audit's fine
    /// keys lead the world's keys, which lead the previous world's.
    shadow: ?*Keys = null,
    /// The candidate index the fine keys used, over `index_files` files.
    index: ?Index = null,
    index_files: usize = 0,
    /// Roots worked out on demand (`lazy`).
    later: ?*Later = null,
    /// Each named type's key and roots as `argument` worked them out before
    /// `freeze`: a type nested N deep is hashed once, not once per enclosing
    /// type and per instance that names it.
    type_keys: *std.AutoHashMapUnmanaged(u32, Body),

    pub const Later = struct {
        units: []const Unit,
        files: []const FileScope,
        /// Each written function's and test's file and text, in order.
        places: ?[]const Place = null,
        visible: std.DynamicBitSetUnmanaged = .{},
        scanned: std.ArrayList([2]u32) = .empty,
        vertices: std.ArrayList(u32) = .empty,
        seen: std.StringHashMapUnmanaged(void) = .empty,

        const Place = struct { unit: u32, start: u32, end: u32 };
    };

    /// A sampled body's read roots, as `build` works them out: its own
    /// signature or test input, C exports, and every candidate of each name
    /// it mentions.
    pub fn ensureRoots(k: *Keys, subject: *Body) !void {
        if (!subject.pending) return;
        subject.pending = false;
        const l = k.later.?;
        const g = k.graph;
        const arena = g.arena;
        const table = g.table;
        const places = l.places orelse places: {
            var list: std.ArrayList(Later.Place) = .empty;
            var tests: std.ArrayList(Later.Place) = .empty;
            for (l.units, 0..) |unit, u| for (unit.file.decls) |decl| switch (decl) {
                inline .func, .@"test" => |d, tag| {
                    const start = if (d.marks.len > 0) @min(d.start, d.marks[0].start) else d.start;
                    try (if (tag == .func) &list else &tests).append(arena, .{ .unit = @intCast(u), .start = start, .end = d.end });
                },
                else => {},
            };
            try list.appendSlice(arena, tests.items);
            l.places = list.items;
            l.visible = try std.DynamicBitSetUnmanaged.initEmpty(arena, if (l.files.len == 0) 0 else l.files[0].modules.paths.len);
            break :places list.items;
        };
        // Only written functions and tests are pending; a test image also
        // numbers its tests after the functions.
        const n_written = table.written.end - table.written.start;
        const own = k.bodies.items[0..n_written];
        const at, const function: ?usize, const test_body: ?usize = if (inside(own, subject)) |i|
            .{ i, table.written.start + i, null }
        else if (inside(k.tests, subject)) |t| .{ n_written + t, null, t } else return;
        if (at >= places.len) return;
        const place = places[at];
        const unit = l.units[place.unit];
        const file = &l.files[place.unit];
        const src = unit.src;
        var direct: std.ArrayList(u32) = .empty;
        if (function) |i| try direct.append(arena, g.sigVertex(@intCast(i)));
        if (test_body) |t| if (table.test_io[t]) |io| if (io.namedIndex()) |i| try direct.append(arena, i);
        if (file.c != null) for (table.io_exports) |x| {
            if (x.belongsTo(src)) try direct.append(arena, g.sigVertex(x.sig));
        };
        const own_module = visibleFrom(&l.visible, l.files, file, src);
        const tape = @import("../parser.zig").collect_identifiers;
        const spans = if (tape) unit.file.identifiers else try words(arena, &l.scanned, src.text, place.start, place.end);
        l.seen.clearRetainingCapacity();
        for (spans) |span| {
            if (span[0] < place.start) continue;
            if (span[0] > place.end) break;
            const word = src.text[span[0]..span[1]];
            if ((try l.seen.getOrPut(arena, word)).found_existing) continue;
            try candidatesOf(arena, &direct, g, &k.index.?, word, &l.visible, own_module, src.in_std);
        }
        subject.roots = direct.items;
    }

    fn inside(list: []const Body, item: *const Body) ?usize {
        const at = @intFromPtr(item);
        const first = @intFromPtr(list.ptr);
        if (at < first or at >= first + list.len * @sizeOf(Body)) return null;
        return (at - first) / @sizeOf(Body);
    }

    /// A declaration's construction roots: frozen, or worked out from the
    /// final table when the keys didn't freeze it.
    pub fn typeRoots(k: *const Keys, i: usize) ![]const u32 {
        const offset = if (k.graph.lib) |l| l.types else 0;
        if (k.sealed) return k.types[i - offset].roots;
        var roots: std.ArrayList(u32) = .empty;
        try k.argument(null, .ofNamed(@intCast(i)), &roots);
        return roots.items;
    }

    /// A written method's source, once generated, completes its key.
    pub fn written(k: *Keys, i: usize, text: []const u8) void {
        k.body(i).includeWrittenSource(text);
        if (k.shadow) |s| s.written(i, text);
    }

    pub fn init(g: *Graph, base: store.Key) !Keys {
        const first = g.table.written.start;
        const type_keys = try g.arena.create(std.AutoHashMapUnmanaged(u32, Body));
        type_keys.* = .empty;
        var keys: Keys = .{ .graph = g, .base = base, .tests = try g.arena.alloc(Body, g.table.test_io.len), .type_keys = type_keys };
        keys.library_bodies = try g.arena.alloc(Body, first);
        keys.ready = try std.DynamicBitSetUnmanaged.initEmpty(g.arena, first);
        try keys.bodies.resize(g.arena, g.n_sigs - first);
        return keys;
    }

    /// Nearest-name and repair searches can inspect any declaration. A
    /// diagnostic is therefore a separate, never reusable result, with the
    /// ordered table and source text (including diagnostic locations) as inputs.
    pub fn diagnosticKey(k: *Keys, probe: store.Key) store.Key {
        if (k.diagnostic_context == null) {
            var b = store.KeyBuilder.init(k.base, "diagnostic context", "1");
            for (k.graph.runs()) |run| b.add(std.mem.sliceAsBytes(k.graph.fp[run.start..run.end]));
            for (k.graph.table.units) |u| {
                b.add(u.src.name);
                b.add(u.src.text);
            }
            k.diagnostic_context = b.finish();
        }
        var b = store.KeyBuilder.init(k.diagnostic_context.?, "diagnostic", "1");
        b.add(&probe);
        return b.finish();
    }

    /// Compiler identity covers the carried library (a replacement library is
    /// hashed whole). A List<User>, unlike List itself, still needs User.
    pub fn initCommon(k: *Keys) !void {
        const g = k.graph;
        k.common = try std.DynamicBitSetUnmanaged.initEmpty(g.arena, g.fp.len);
        // Mark before pushing: even a cyclic walk queues each vertex at most once.
        k.pending = try g.arena.alloc(u32, g.fp.len);
        if (g.lib != null) {
            var start: usize = 0;
            for (g.runs()) |run| {
                k.common.setRangeValue(.{ .start = start, .end = run.start }, true);
                start = run.end;
            }
        }
        for (g.table.nominal.start..g.n_types) |i| {
            const t = g.table.typeAt(i).*;
            if (t.decl(@intCast(i)) != i) continue;
            if (t.src.in_std or t.identity_header != null or t.pointer or t.func != null or t.array != null or (t.param and t.line == 0)) k.common.set(i);
        }
        for (g.table.localSigs(), g.table.written.start..) |s, i| if (stdSignature(g.table, s)) {
            k.common.set(g.sigVertex(@intCast(i)));
        };
        for (g.table.consts.local(), g.table.consts.frozen.len..) |c, i| if (c.src.in_std) {
            k.common.set(g.constVertex(@intCast(i)));
        };
    }

    /// Lowering runs after the checker frees its type store. Keep a fingerprint
    /// and its nominal dependencies, not a pointer back into that store.
    /// `readable`: the caller keeps a copy of the final table for the keys
    /// to read. Keys by position then read it rather than freezing every type.
    pub fn freeze(k: *Keys, readable: bool) !void {
        if (k.shadow) |s| try s.freeze(readable);
        const g = k.graph;
        if (readable and (g.positional or k.later != null)) return;
        const start = g.table.nominal.start;
        const frozen = try g.arena.alloc(Body, g.table.types().len - start);
        for (frozen, start..) |*out, i| out.* = try k.typeKey(@intCast(i));
        k.types = frozen;
        k.sealed = true;
        g.table = undefined;
    }

    /// The test image appends the tests to the checked module's functions.
    pub fn body(k: *const Keys, i: usize) *Body {
        if (i < k.library_bodies.len) {
            if (!k.ready.isSet(i)) {
                var b = store.KeyBuilder.init(k.base, "library body", "1");
                b.add(&Library.fingerprint(k.graph.lib.?.types + i));
                k.library_bodies[i] = .{ .key = b.finish(), .roots = &.{} };
                var set = k.ready;
                set.set(i);
            }
            return &k.library_bodies[i];
        }
        const local = i - k.library_bodies.len;
        return if (local < k.bodies.items.len) &k.bodies.items[local] else &k.tests[local - k.bodies.items.len];
    }

    pub fn linkedInstance(k: *Keys, generic: u32) !void {
        if (k.shadow) |s| try s.linkedInstance(generic);
        var b: Body = .unused;
        b.instance_of = generic;
        try k.bodies.append(k.graph.arena, b);
    }

    pub fn instance(k: *Keys, generic: u32, args: []const Type) !void {
        if (k.shadow) |s| try s.instance(generic, args);
        if (k.later != null) try k.ensureRoots(k.body(generic));
        const template = k.body(generic).*;
        // Containment's keys need an instance's roots, not its key.
        var b = if (k.later == null) store.KeyBuilder.init(template.key, "instance", "1") else null;
        var roots: std.ArrayList(u32) = .empty;
        try roots.appendSlice(k.graph.arena, template.roots);
        for (args) |arg| try k.argument(if (b) |*builder| builder else null, arg, &roots);
        try k.bodies.append(k.graph.arena, .{ .key = if (b) |*builder| builder.finish() else @splat(0), .roots = roots.items, .publishable = template.publishable, .instance_of = generic, .arguments = roots.items[template.roots.len..] });
    }

    /// A type interned by a body may not exist in pass 1. Hash its construction,
    /// including the fingerprints (not just identities) of every nominal leaf.
    pub fn argument(k: *const Keys, b: ?*store.KeyBuilder, t: Type, roots: *std.ArrayList(u32)) Allocator.Error!void {
        if (t.isOptional()) {
            put(b, "?");
            return k.argument(b, t.item(), roots);
        }
        if (t.isUnion()) {
            put(b, "!");
            try k.argument(b, t.unionValue(), roots);
            return k.argument(b, t.unionError(), roots);
        }
        const i = t.namedIndex() orelse {
            put(b, std.mem.asBytes(&@backingInt(t)));
            return;
        };
        const g = k.graph;
        const offset = if (g.lib) |l| l.types else 0;
        if (i < offset) {
            put(b, &Library.fingerprint(i));
            return;
        }
        const named = if (k.sealed) k.types[i - offset] else try k.typeKey(i);
        put(b, &named.key);
        return roots.appendSlice(g.arena, named.roots);
    }

    /// A named type's key and roots, from its construction, where each named
    /// type it nests stands as its own key.
    fn typeKey(k: *const Keys, i: u32) Allocator.Error!Body {
        if (k.type_keys.get(i)) |found| return found;
        const g = k.graph;
        var b = store.KeyBuilder.init(k.base, "type", "1");
        var roots: std.ArrayList(u32) = .empty;
        try k.construction(&b, i, &roots);
        const named: Body = .{ .key = b.finish(), .roots = roots.items };
        try k.type_keys.put(g.arena, i, named);
        return named;
    }

    fn construction(k: *const Keys, b: *store.KeyBuilder, i: u32, roots: *std.ArrayList(u32)) Allocator.Error!void {
        const g = k.graph;
        const info = g.table.typeAt(i).*;
        // An `export fn` record is interned on demand from the Kova function
        // type. Its first use may or may not have been in a declaration.
        if (info.c_record) |record| if (record.export_fn) |callback| {
            put(b, "export fn");
            return k.argument(b, callback.func, roots);
        };
        const d = info.decl(i);
        if (info.identity_header) |ih| {
            put(b, "C");
            put(b, ih.package);
            put(b, ih.name);
            put(b, &try headerHash(g, ih.table));
            if (d < g.n_types) try roots.append(g.arena, d);
        } else if (d < g.n_types and info.array == null and info.func == null and !info.pointer) {
            put(b, &g.digest(d));
            try roots.append(g.arena, d);
        } else if (info.array) |n| {
            put(b, "array");
            put(b, std.mem.asBytes(&n));
        } else if (info.func) |f| {
            put(b, "function");
            put(b, std.mem.sliceAsBytes(f.modes));
            put(b, &.{@intFromBool(f.ret)});
        } else if (info.pointer) put(b, "pointer") else put(b, info.name);
        put(b, std.mem.asBytes(&info.args.len));
        for (info.args) |arg| try k.argument(b, arg, roots);
    }

    /// Without a builder (`lazy`'s keys), only the roots.
    fn put(b: ?*store.KeyBuilder, bytes: []const u8) void {
        if (b) |builder| builder.add(bytes);
    }
};

/// C types can name other records, including through function pointers. Hash the
/// resolved header once, not its file names or the order bodies first use it.
fn headerHash(g: *Graph, ct: *const c_header.Table) !Fp {
    const slot = try g.headers.getOrPut(g.arena, ct);
    if (!slot.found_existing) slot.value_ptr.* = try headerFingerprint(ct);
    return slot.value_ptr.*;
}

// Embedded c.h can include host headers. Hash the resolved declarations
// once per library, without loading a header just for this check.
fn headerHashes(units: []const Unit) !?HeaderHashes {
    var hashes: HeaderHashes = @splat(null);
    for (units) |unit| {
        const h = unit.c orelse continue;
        const i = std_c_slots.moduleOf(h.shown) orelse return null;
        if (hashes[i] != null) continue;
        if (h.table == null or h.table.?.errors.len != 0) return null;
        hashes[i] = try headerFingerprint(&h.table.?);
    }
    return hashes;
}

/// Pack production has one row per emitted C header, in checked module order.
pub fn packHeaderHashes(headers: []const C.CHeader) !HeaderHashes {
    var hashes: HeaderHashes = @splat(null);
    for (headers) |h| hashes[std_c_slots.moduleOf(h.shown).?] = try headerFingerprint(h.table);
    return hashes;
}

pub fn headerFingerprint(ct: *const c_header.Table) !Fp {
    var h: Hash = .init(.{});
    var edges: std.ArrayList(u32) = .empty;
    var w: Walker = .{ .g = null, .h = &h, .edges = &edges };
    inline for (.{ ct.functions, ct.typedefs, ct.records, ct.enums, ct.constants, ct.macros, ct.globals }) |map| {
        w.int(map.count());
        for (map.keys(), map.values()) |name, value| {
            try w.walk([]const u8, name);
            try w.walk(@TypeOf(value), value);
        }
    }
    try w.walk(@TypeOf(ct.symbols), ct.symbols);
    return h.digest();
}

const Resolution = struct { digest: Fp, first: usize, end: usize, last: ?u32 = null };

/// Most identifiers repeat. Keep a dense, stable index into the file's
/// resolutions so a repeat needn't hash the spelling again. A collision
/// costs a normal lookup; only an exact byte match can reuse a resolution.
const Spellings = struct {
    entries: std.StringArrayHashMapUnmanaged(Resolution) = .empty,
    recent: [256]u32 = @splat(0),

    const Slot = struct { value_ptr: *Resolution, found_existing: bool };

    fn getOrPut(s: *Spellings, arena: Allocator, word: []const u8) !Slot {
        const bucket: u8 = @truncate(word.len *% 31 +% word[0] +% word[word.len - 1]);
        const i = s.recent[bucket];
        if (i < s.entries.count() and std.mem.eql(u8, s.entries.keys()[i], word)) {
            return .{ .value_ptr = &s.entries.values()[i], .found_existing = true };
        }
        const slot = try s.entries.getOrPut(arena, word);
        s.recent[bucket] = @intCast(slot.index);
        return .{ .value_ptr = slot.value_ptr, .found_existing = slot.found_existing };
    }
};

test "a body key includes both colliding spellings, not a third unused one" {
    const parser = @import("../parser.zig");
    const hashes = @import("../result_hashes.zig");
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;

    // Same length and endpoints: CAT and COT evict each other's hint.
    const source =
        \\pub const CAT: u32 = {d}
        \\pub const COT: u32 = {d}
        \\pub const CUT: u32 = {d}
        \\pub fn sum() u32 {{ return CAT + COT + CAT }}
        \\
    ;
    var keys: [4]store.Key = undefined;
    for (&keys, [_][3]u8{ .{ 1, 2, 3 }, .{ 4, 2, 3 }, .{ 1, 4, 3 }, .{ 1, 2, 4 } }) |*key, values| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var state: hashes.State = .{ .a = a };
        const prior = hashes.active;
        hashes.active = &state;
        defer hashes.active = prior;
        const src = try diag.Source.init(a, "sum.kova", try std.fmt.allocPrint(a, source, .{ values[0], values[1], values[2] }));
        var diags: diag.List = .{ .arena = a };
        const unit: Unit = .{ .src = &src, .file = try parser.parse(a, &src, &diags) };
        _ = try @import("../checker.zig").check(a, &.{unit}, &.{}, &diags, .{ .purpose = .fast }, "");
        try std.testing.expectEqual(0, diags.items.items.len);
        key.* = state.keys.?.bodies.items[0].key;
    }
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[1]));
    try std.testing.expect(!std.mem.eql(u8, &keys[0], &keys[2]));
    try std.testing.expectEqual(keys[0], keys[3]);
}

/// The modules a file's names can resolve in: the root and `ptr`, its own,
/// those it imports. Returns its own module's index.
pub fn visibleFrom(visible: *std.DynamicBitSetUnmanaged, files: []const FileScope, file: *const FileScope, src: *const diag.Source) u32 {
    visible.unsetAll();
    visible.set(tables.Modules.root);
    visible.set(tables.Modules.ptr);
    const own_module = moduleIndex(files, src);
    visible.set(own_module);
    for (file.imports, 0..) |imp, m| if (imp != null) {
        visible.set(m);
    };
    // Missing-import recovery still checks and specializes the call.
    // Include the module the written qualifier can name without a binder,
    // even when a different import shadows it but lacks the member.
    for (file.qualified) |q| if (file.modules.find(q.module)) |m| {
        visible.set(m);
    };
    return own_module;
}

/// The vertices a name can resolve to in a file: visible top-level
/// declarations of the package and the library, and every attached function.
fn candidatesOf(arena: Allocator, out: *std.ArrayList(u32), g: *const Graph, index: *const Index, word: []const u8, visible: *const std.DynamicBitSetUnmanaged, own_module: u32, in_std: bool) !void {
    for ([_]?*const Index{ index, if (g.lib) |l| &l.candidates else null }, 0..) |maybe, side| {
        const candidates = maybe orelse continue;
        if (candidates.top.get(word)) |list| for (list.items) |e| {
            if (!visible.isSet(e.module)) continue;
            if (e.module != own_module and !e.public and !(e.module == tables.Modules.root and in_std)) continue;
            if (e.test_file and e.module != own_module) continue;
            try out.append(arena, if (side == 0) e.vertex else g.vertex(e.vertex));
        };
        if (candidates.attached.get(word)) |list| for (list.items) |v| {
            try out.append(arena, if (side == 0) v else g.vertex(v));
        };
    }
}

/// Containment's half of the fine keys, for a build whose lookups use other
/// keys: the declaration graph and each body's read roots, worked out only
/// for the bodies containment samples (`Keys.ensureRoots`). Body keys are
/// not derived; a recipe's or an instance's key only names it in a sample.
pub fn lazy(arena: Allocator, g: *Graph, table: *const Table, units: []const Unit, files: []const FileScope, base: store.Key, summaries_only: bool) !Keys {
    var keys = try Keys.init(g, base);
    keys.index = try buildIndex(arena, table, files);
    keys.index_files = files.len;
    const later = try arena.create(Keys.Later);
    later.* = .{ .units = units, .files = files };
    keys.later = later;
    const pending: Body = .{ .key = @splat(0), .roots = &.{}, .pending = true };
    for (table.written.start..table.written.end) |i| keys.body(i).* = pending;
    @memset(keys.tests, pending);
    for (table.written.end..g.n_sigs) |i| {
        if (summaries_only) {
            keys.body(i).* = .unused;
            continue;
        }
        keys.body(i).* = .{ .key = @splat(0), .roots = try arena.dupe(u32, &.{g.sigVertex(@intCast(i))}) };
    }
    return keys;
}

/// The spans of the whole words in `text[start..end]`: runs of letters,
/// digits and `_` that don't start with a digit, as the lexer reads names.
fn words(arena: Allocator, out: *std.ArrayList([2]u32), text: []const u8, start: u32, end: u32) ![]const [2]u32 {
    out.clearRetainingCapacity();
    var i: usize = start;
    const last = @min(text.len, @as(usize, end) + 1);
    while (i < last) {
        const c = text[i];
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        if (!std.ascii.isDigit(c)) try out.append(arena, .{ @intCast(from), @intCast(i) });
    }
    return out.items;
}

/// Digests of each written function's and test's origin, location and text,
/// in declaration order (`world.Scan`), to key by instead of the bytes.
pub const Locals = struct { written: []const Fp, tests: []const Fp };

pub fn build(arena: Allocator, table: *const Table, units: []const Unit, files: []const FileScope, target: @import("../target.zig").Target, std_key: ?store.Key, summaries_only: bool, linked: ?[]const ?@import("../std_pack.zig").Record, locals: ?Locals) !Keys {
    const g = try fingerprints(arena, table, std_key == null);
    const index = try buildIndex(arena, table, files);
    var common = store.KeyBuilder.init(compiler, "body", "1");
    common.add(target.name());
    // Frozen leaves identify rows by ordinal rather than by content. Never
    // mix those keys with the source path, or with a different C environment.
    if (g.lib) |lib| {
        common.add("closed library");
        for (lib.headers) |digest| common.add(if (digest) |*d| d else "");
    }
    // Carried std is included in the compiler identity. An override must also
    // cover compiler-selected names (for example the expansion of `expect`).
    if (std_key) |digest| common.add(&digest);
    // The checker interns C records lazily, before or after pass 1. A record
    // can cross a package boundary in a signature. Key every loaded header,
    // independent of when its records were first requested or file order.
    for (files) |file| if (file.c) |header| {
        if (header.table) |*ct| _ = try headerHash(g, ct);
    };
    var headers: std.ArrayList(Fp) = .empty;
    var it = g.headers.valueIterator();
    while (it.next()) |hash| try headers.append(arena, hash.*);
    std.mem.sort(Fp, headers.items, {}, lessFp);
    common.add(std.mem.sliceAsBytes(headers.items));
    var keys = try Keys.init(g, common.finish());
    keys.index = index;
    keys.index_files = files.len;
    var visible = try std.DynamicBitSetUnmanaged.initEmpty(arena, if (files.len == 0) 0 else files[0].modules.paths.len);
    var scope: Spellings = .{};
    var vertices: std.ArrayList(u32) = .empty;
    var fps: std.ArrayList(Fp) = .empty;
    var direct: std.ArrayList(u32) = .empty;
    var inputs: std.ArrayList(Fp) = .empty;
    // mayScanCall consults generic methods by short name before it knows
    // the receiver. Keep the ordinary name scan if the package supplies any.
    const closed = closed: {
        if (std_key != null) break :closed false;
        if (table.prefix != null) break :closed true;
        var candidates = table.context_methods.own.valueIterator();
        while (candidates.next()) |bucket| for (bucket.items) |i| {
            if (!table.sigAt(i).src.in_std) break :closed false;
        };
        break :closed true;
    };
    // Without the parser's identifier list, every whole word of the body:
    // a superset (comments and strings too), so the key only covers more.
    const tape = @import("../parser.zig").collect_identifiers;
    var scanned: std.ArrayList([2]u32) = .empty;
    var next_fn: u32 = 0;
    var next_test: u32 = 0;
    for (units, files) |unit, *file| {
        const src = unit.src;
        if (summaries_only and src.in_std) {
            for (unit.file.decls) |decl| switch (decl) {
                .func => {
                    keys.body(table.written.start + next_fn).* = .unused;
                    next_fn += 1;
                },
                .@"test" => {
                    keys.tests[next_test] = .unused;
                    next_test += 1;
                },
                else => {},
            };
            continue;
        }
        var prefix = common;
        prefix.add(if (src.in_std) "std" else "package");
        if (table.list.packages.get(src.package)) |p| {
            prefix.add(p.name);
            prefix.add(p.version);
            // Only direct dependencies can supply a typed local's import.
            prefix.add(&.{@intFromBool(p.dep)});
            prefix.add(std.mem.asBytes(&p.deps.len));
            for (p.deps) |dep| prefix.add(dep);
        }
        prefix.add(src.module);
        prefix.add(src.name);
        prefix.add(&.{ @intFromBool(src.own_lines), @intFromBool(src.root) });
        if (file.c) |header| if (header.table) |*ct| {
            prefix.add(header.prefix);
            prefix.add(&try headerHash(g, ct));
        };
        const own_module = visibleFrom(&visible, files, file, src);
        // A typed-local insertion can need a name absent from the body. Any
        // import can occupy that name and prevent the insertion. Hash the
        // resolved bindings once per file, independent of module order.
        fps.clearRetainingCapacity();
        for (file.binds, 0..) |binder, m| if (binder) |name| {
            var h: Hash = .init(.{});
            h.update(name);
            h.update(&.{0});
            h.update(file.modules.paths[m]);
            try fps.append(arena, h.digest());
        };
        std.mem.sort(Fp, fps.items, {}, lessFp);
        prefix.add(std.mem.sliceAsBytes(fps.items));
        var file_hash: Hash = .init(.{});
        file_hash.update(&prefix.finish());
        scope.entries.clearRetainingCapacity();
        vertices.clearRetainingCapacity();
        for (unit.file.decls) |decl| {
            var start: u32 = undefined;
            var end: u32 = undefined;
            var result: *Body = undefined;
            direct.clearRetainingCapacity();
            switch (decl) {
                .func => |f| {
                    const id = table.written.start + next_fn;
                    result = keys.body(id);
                    if (linked != null and linked.?[id] != null) {
                        result.* = .unused;
                        next_fn += 1;
                        continue;
                    }
                    const sig = table.sigAt(id);
                    const v = g.sigVertex(id);
                    next_fn += 1;
                    // returnedPath also inspects package pairs by name in a twin.
                    if (src.in_std and closed and sig.type_params.len == 0 and !sig.twin) {
                        var b = file_hash;
                        b.update("std");
                        b.update(&g.fp[v]);
                        result.* = .{ .key = b.finalResult(), .roots = &.{} };
                        continue;
                    }
                    try direct.append(arena, v);
                    start = if (f.marks.len > 0) @min(f.start, f.marks[0].start) else f.start;
                    end = f.end;
                },
                .@"test" => |t| {
                    result = &keys.tests[next_test];
                    if (table.test_io[next_test]) |io| if (io.namedIndex()) |i| {
                        try direct.append(arena, i);
                    };
                    next_test += 1;
                    start = if (t.marks.len > 0) @min(t.start, t.marks[0].start) else t.start;
                    end = t.end;
                },
                else => continue,
            }
            // c_names.ioExport reads only this package's C entries.
            if (file.c != null) for (table.io_exports) |x| {
                if (x.belongsTo(src)) try direct.append(arena, g.sigVertex(x.sig));
            };
            var h_body = file_hash;
            if (locals) |l| {
                // The ordinal was advanced above: the body's own entry is the last.
                h_body.update(if (decl == .func) &l.written[next_fn - 1] else &l.tests[next_test - 1]);
            } else {
                const loc = src.lineCol(start);
                h_body.update(std.mem.asBytes(&loc.line));
                h_body.update(std.mem.asBytes(&loc.col));
                const text = src.text[start..@min(src.text.len, end + 1)];
                h_body.update(std.mem.asBytes(&text.len));
                h_body.update(text);
            }
            h_body.update(std.mem.asBytes(&direct.items.len));
            for (direct.items) |v| h_body.update(&g.digest(v));
            // The raw bytes already give the names and their order. Append one
            // fixed-size digest per distinct name, including an absent name.
            inputs.clearRetainingCapacity();
            const spans = if (tape) unit.file.identifiers else try words(arena, &scanned, src.text, start, end);
            var lo: usize = 0;
            var hi = spans.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (spans[mid][0] < start) lo = mid + 1 else hi = mid;
            }
            for (spans[lo..]) |span| {
                if (span[0] > end) break;
                const word = src.text[span[0]..span[1]];
                const memo = try scope.getOrPut(arena, word);
                if (!memo.found_existing) {
                    fps.clearRetainingCapacity();
                    const first = vertices.items.len;
                    try candidatesOf(arena, &vertices, g, &index, word, &visible, own_module, src.in_std);
                    for (vertices.items[first..]) |v| try fps.append(arena, g.digest(v));
                    const digest: Fp = switch (fps.items.len) {
                        0 => @splat(0),
                        1 => fps.items[0],
                        else => blk: {
                            std.mem.sort(Fp, fps.items, {}, lessFp);
                            var h: Hash = .init(.{});
                            h.update(std.mem.sliceAsBytes(fps.items));
                            break :blk h.digest();
                        },
                    };
                    memo.value_ptr.* = .{ .digest = digest, .first = first, .end = vertices.items.len };
                }
                const r = memo.value_ptr;
                const ordinal = next_fn + next_test;
                if (r.last == ordinal) continue;
                r.last = ordinal;
                try inputs.append(arena, r.digest);
                try direct.appendSlice(arena, vertices.items[r.first..r.end]);
            }
            h_body.update(std.mem.sliceAsBytes(inputs.items));
            result.* = .{ .key = h_body.finalResult(), .roots = try arena.dupe(u32, direct.items) };
        }
    }
    std.debug.assert(next_fn == table.written.end - table.written.start);
    // Derived and dispatch entries start with their resolved signatures.
    // Written methods add their source when first reached (includeWrittenSource).
    for (table.localSigs(), table.written.start..) |sig, i| {
        if (table.written.contains(i)) continue;
        if (summaries_only or (linked != null and linked.?[i] != null)) {
            keys.body(i).* = .unused;
            continue;
        }
        const v = g.sigVertex(@intCast(i));
        var b = store.KeyBuilder.init(keys.base, "generated", "1");
        b.add(&g.fp[v]);
        b.add(std.mem.asBytes(&sig.line));
        keys.body(i).* = .{ .key = b.finish(), .roots = try arena.dupe(u32, &.{v}) };
    }
    return keys;
}
