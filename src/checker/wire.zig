//! The walk's marks (design/encoding.md, Marks, and the functions the compiler writes): which of a type's `serialize` and `deserialize` the
//! compiler writes, from `#key("…")` after a field, `#value("…")` after a variant's name and
//! `#key("…")` above an enum with fields. Every declaration's marks and field types are
//! validated in the declaration pass, whether anything calls the functions or not, each error
//! at the mark or the field, with its fix.

const std = @import("std");
const bug_report = @import("../bug_report.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Signature = @import("tables.zig").Signature;
const Scoped = @import("tables.zig").Scoped;
const Table = @import("tables.zig").Table;
const lastName = @import("tables.zig").lastName;
const types_zig = @import("types.zig");
const Types = types_zig.Types;
const TypeInfo = types_zig.TypeInfo;
const typeNameIn = types_zig.typeNameIn;
const spelledIn = @import("written_types.zig").spelledIn;
const ownName = @import("written_types.zig").ownName;
const interfaces = @import("interfaces.zig");
const Target = types_zig.Target;
const isPlainIn = @import("helpers.zig").isPlainIn;

/// What the compiler writes for a struct or an enum that names `serde::Serialize` or
/// `serde::Deserialize` and doesn't declare the interface's function (hand-written wins, per
/// interface), with the declaration it writes them from.
pub const Wire = struct {
    serialize: bool,
    deserialize: bool,
    decl: *const ast.Decl,
    /// Its marks or field types had an error, so no body is written from them.
    erred: bool = false,

    /// "`serialize`", "`deserialize`", or both, for a message.
    pub fn written(w: Wire) []const u8 {
        if (w.serialize and w.deserialize) return "`serialize` and `deserialize`";
        return if (w.serialize) "`serialize`" else "`deserialize`";
    }
};

/// The walk's two interfaces, where the build has `std::serde`.
const Ifaces = struct {
    ser: ?u32,
    de: ?u32,

    fn of(types: *const Types) Ifaces {
        return .{ .ser = types.std_decls.get("serde::Serialize"), .de = types.std_decls.get("serde::Deserialize") };
    }
};

/// Validates the marks and the field types of every struct and enum of `asts` (by type
/// index, null for an interface or an alias), and gives each the compiler writes functions
/// for its `Wire`. `sigs`: the declared functions, which a type's own `serialize` or
/// `deserialize` is among.
pub fn validate(arena: Allocator, diags: *diag.List, types: *Types, asts: []const ?*const ast.Decl, sigs: *std.ArrayList(Signature), scopes: []const []const Scoped, first: u32, run: @import("tables.zig").Runs) !void {
    const ifaces = Ifaces.of(types);
    // The types that declare their own `serialize` (bit 0) or `deserialize` (bit 1).
    var own: std.AutoHashMapUnmanaged(u32, u2) = .empty;
    for (sigs.items[run.start..run.end]) |sig| {
        if (sig.kind != .declared) continue;
        const o = sig.owner orelse continue;
        const bit: u2 = if (std.mem.eql(u8, sig.short, "serialize")) 1 else if (std.mem.eql(u8, sig.short, "deserialize")) 2 else continue;
        const entry = try own.getOrPutValue(arena, o, 0);
        entry.value_ptr.* |= bit;
    }
    // A field can need a fix on a type declared later or in another file.
    for (asts, first..) |maybe, k| if (maybe) |d| {
        types.typeAt(k).marks_whole = marksWhole(d);
    };
    for (asts, first..) |maybe, k_| {
        const d = maybe orelse continue;
        const k: u32 = @intCast(k_);
        const info = types.typeAt(k).*;
        const names_ser = if (ifaces.ser) |i| std.mem.indexOfScalar(u32, info.implements, i) != null else false;
        const names_de = if (ifaces.de) |i| std.mem.indexOfScalar(u32, info.implements, i) != null else false;
        const declared = own.get(k) orelse 0;
        const wire: Wire = .{ .serialize = names_ser and declared & 1 == 0, .deserialize = names_de and declared & 2 == 0, .decl = d };
        var v: Validator = .{ .arena = arena, .diags = diags, .types = types, .info = info, .wire = wire, .ifaces = ifaces };
        if (!wire.serialize and !wire.deserialize) {
            try v.unread(names_ser or names_de);
            continue;
        }
        const w = try arena.create(Wire);
        w.* = wire;
        types.typeAt(k).wire = w;
        const errors = diags.items.items.len;
        switch (d.*) {
            .@"struct" => |st| {
                try v.fields(st.fields, info.fields, false, null);
                if (wire.deserialize and st.fields.len > 64) try diags.add(info.src, info.name_start, "not-built", try diags.print("`{s}` has {d} fields, and a struct the compiler writes `deserialize` for has at most 64", .{ ownName(info), st.fields.len }), "hold some of its fields in a struct of their own, under one key");
            },
            .@"enum" => |en| try v.variants(en),
            else => unreachable,
        }
        // A generic type's line says which instances the compiler's functions serve: what
        // its fields need of its type parameters, exactly (design/generics.md, Interfaces and generics).
        if (wire.serialize) try interfaces.lineExact(diags, types, k, .{ .iface = ifaces.ser.? }, v.needs[0].items, "serialize");
        if (wire.deserialize) try interfaces.lineExact(diags, types, k, .{ .iface = ifaces.de.? }, v.needs[1].items, "deserialize");
        w.erred = diags.items.items.len > errors or v.missing;
        if (wire.serialize) try install(arena, diags, types, sigs, k, scopes[k - first], ifaces.ser.?, "serialize");
        if (wire.deserialize) try install(arena, diags, types, sigs, k, scopes[k - first], ifaces.de.?, "deserialize");
    }
}

/// Installs the signature of interface `iface`'s function `short` for type `k`, as declared
/// on it in its own file (`scope`: its type parameters): a caller is checked against it, and
/// its body is written when a build first reaches it (`Unchecked`).
fn install(arena: Allocator, diags: *diag.List, types: *Types, sigs: *std.ArrayList(Signature), k: u32, scope: []const Scoped, iface: u32, short: []const u8) !void {
    const it = types.typeAt(iface).iface.?;
    const slot = for (if (std.mem.eql(u8, short, "serialize")) it.slots else it.statics) |x| {
        if (std.mem.eql(u8, x.decl.name.text, short)) break x;
    } else return;
    const want = sigs.items[slot.sig];
    const info = types.typeAt(k).*;
    // The line's condition on the interface constrains the function's type parameters, as a
    // hand-written one's header would: `fn (v: Page<T: serde::Serialize>).serialize(…)`.
    var own = scope;
    for (info.conditions) |c| if (c.on.eql(.{ .iface = iface })) {
        if (own.ptr == scope.ptr) own = try arena.dupe(Scoped, scope);
        const p = @constCast(own)[c.parameter].type;
        var fresh = types.typeAt(p.namedIndex().?).*;
        if (p == scope[c.parameter].type) {
            try types.appendType(fresh);
            @constCast(own)[c.parameter].type = Type.ofNamed(@intCast(types.typeSlice().len - 1));
        }
        const at = own[c.parameter].type.namedIndex().?;
        fresh = types.typeAt(at).*;
        switch (c.bound) {
            .iface => |b| types.typeAt(at).constraints = try std.mem.concat(arena, u32, &.{ fresh.constraints, &.{b} }),
            .std => |si| types.typeAt(at).std_ifaces.insert(si),
        }
    };
    for (own, scope) |x, y| if (x.type != y.type) try interfaces.constraintSigsOf(arena, diags, types, sigs, x.type.namedIndex().?);
    const args = try arena.alloc(Type, own.len);
    for (own, args) |x, *a| a.* = x.type;
    const self = if (own.ptr == scope.ptr) Type.ofNamed(k) else try types.instance(k, args);
    const params = try arena.dupe(Signature.Param, want.params);
    if (want.on_value) {
        params[0] = .{ .name = "v", .type = self };
    }
    const type_params = try arena.alloc(Type, own.len);
    for (own, type_params) |x, *t| t.* = x.type;
    const owner_text = try ownedText(arena, info, scope);
    try sigs.append(arena, .{
        .name = try diags.print("{s}{s}.{s}", .{ info.name, owner_text[ownName(info).len..], short }),
        .public = info.public,
        .short = short,
        .owner = k,
        .owner_text = owner_text,
        .owner_type = self,
        .on_value = want.on_value,
        .src = info.src,
        .name_start = info.name_start,
        .line = info.line,
        .in_test_file = info.in_test_file,
        .params = params,
        .ret = if (want.on_value) want.ret else try types.bindSelf(want.ret, self),
        .type_params = type_params,
        .owner_type_params = own.len,
        .scope = own,
        .written = true,
    });
}

/// The type as its own file writes it before a function's name: `Order`, `Page<T>`.
fn ownedText(arena: Allocator, info: TypeInfo, scope: []const Scoped) ![]const u8 {
    const name = ownName(info);
    if (scope.len == 0) return name;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, name);
    for (scope, 0..) |x, i| try out.print(arena, "{s}{s}", .{ if (i == 0) "<" else ", ", x.name });
    try out.append(arena, '>');
    return out.items;
}

const Validator = struct {
    arena: Allocator,
    diags: *diag.List,
    types: *Types,
    info: TypeInfo,
    wire: Wire,
    ifaces: Ifaces,
    /// A field without its `#key`, a variant without its `#value`, or an enum with fields
    /// without its tag's `#key`, whether its error is this check's or the parser's; or a
    /// field whose type had its error: no body is written from them.
    missing: bool = false,
    /// What the fields need of the type's own parameters, for `serialize` (0) and
    /// `deserialize` (1): the line's condition on each says exactly that.
    needs: [2]std.ArrayList(interfaces.Needed) = .{ .empty, .empty },
    /// The field whose type is being routed, for a need's message.
    field: []const u8 = "",

    fn src(v: *const Validator) *const diag.Source {
        return v.info.src;
    }

    fn name(v: *const Validator) []const u8 {
        return ownName(v.info);
    }

    /// The interface `i` as the type's file writes it.
    fn iface(v: *const Validator, i: u32) []const u8 {
        const x = v.types.typeAt(i).*;
        return spelledIn(v.info.src, x.src, x.name);
    }

    /// A type with marks the compiler reads none of: it names neither interface, or
    /// declares the function of each it names (`manual-mark`). The fix removes them all.
    fn unread(v: *Validator, names_any: bool) !void {
        var pieces: std.ArrayList(diag.Piece) = .empty;
        var first: ?u32 = null;
        switch (v.wire.decl.*) {
            .@"struct" => |st| try v.fieldMarks(&pieces, &first, st.fields),
            .@"enum" => |en| {
                if (en.key) |w| {
                    first = w.start;
                    const line = v.src().lineSpan(w.start);
                    try pieces.append(v.arena, .{ .start = line[0], .end = line[1], .text = "" });
                }
                for (en.variants) |variant| {
                    if (variant.value) |w| {
                        if (first == null) first = w.start;
                        try pieces.append(v.arena, .{ .start = variant.name.start + @as(u32, @intCast(variant.name.text.len)), .end = w.end, .text = "" });
                    }
                    try v.fieldMarks(&pieces, &first, variant.fields);
                }
            },
            else => unreachable,
        }
        const at = first orelse return;
        const n = v.name();
        if (names_any) {
            try v.diags.addEdit(v.src(), at, "manual-mark", try v.diags.print("`{s}` declares its own {s}, so the compiler writes nothing for it, and nothing reads its marks", .{ n, ownFunctions(v.info, v.ifaces) }), try v.diags.print("remove its marks: a type that writes its own functions names its keys in them; or remove its functions, and the compiler writes them from the marks", .{}), pieces.items);
        } else {
            try v.diags.addEdit(v.src(), at, "unread-mark", try v.diags.print("`{s}` has marks of the walk, and implements neither `serde::Serialize` nor `serde::Deserialize`, so nothing reads them", .{n}), try v.diags.print("remove its marks; or add `implements serde::Serialize, serde::Deserialize` to `{s}`, whose functions the compiler then writes from them", .{n}), pieces.items);
        }
    }

    fn fieldMarks(v: *Validator, pieces: *std.ArrayList(diag.Piece), first: *?u32, fs: []const ast.Field) !void {
        for (fs) |f| if (f.key) |w| {
            if (first.* == null) first.* = w.start;
            try pieces.append(v.arena, .{ .start = f.mark_at, .end = w.end, .text = "" });
        };
    }

    /// The fields of the struct, or of variant `variant` of the enum (whose tag's key is
    /// `tag`): each has a key, the keys differ, `omit_null` only on a `?T = null`, and the
    /// compiler can write and read each field's type.
    fn fields(v: *Validator, asts: []const ast.Field, checked: []const TypeInfo.Field, in_variant: bool, tag: ?ast.WireMark) !void {
        for (asts, 0..) |f, i| {
            const t: Type = if (i < checked.len) checked[i].type else .err;
            if (f.key == null or t == .err) v.missing = true;
            if (f.key) |w| {
                if (tag) |x| if (std.mem.eql(u8, x.text, w.text)) {
                    try v.diags.add(v.src(), w.start, "duplicate-key", try v.diags.print("`{s}`'s key, `\"{s}\"`, is the key of `{s}`'s tag, on line {d}, which is written beside a variant's fields, so it names none of them", .{ f.name.text, w.text, v.name(), v.src().lineCol(x.start).line }), "give the field another key, or the tag another");
                };
                for (asts[0..i]) |g| if (g.key) |x| if (std.mem.eql(u8, x.text, w.text)) {
                    try v.diags.add(v.src(), w.start, "duplicate-key", try v.diags.print("`{s}`'s key, `\"{s}\"`, is `{s}`'s too, on line {d}: a key names one field", .{ f.name.text, w.text, g.name.text, v.src().lineCol(x.start).line }), try v.diags.print("give `{s}` or `{s}` another key", .{ f.name.text, g.name.text }));
                    break;
                };
                if (w.omit_null) try v.omitNull(f, w, t, in_variant);
                if (v.wire.deserialize and v.presenceOf(t) != null) if (f.default) |default| try v.presenceDefault(f, default);
            } else if (!f.marked) {
                v.missing = true;
                const mark = try v.diags.print(" #key(\"{s}\")", .{f.name.text});
                try v.diags.addEdit(v.src(), f.name.start, "missing-key", try v.diags.print("`{s}` has no `#key`, and the compiler writes `{s}`'s {s}, where each field is under the key its mark names", .{ f.name.text, v.name(), v.wire.written() }), try v.diags.print("name its key on the wire after it: `{s}{s}`, or the key the other side spells", .{ v.src().text[f.name.start..f.mark_at], mark }), try v.arena.dupe(diag.Piece, &.{.{ .start = f.mark_at, .end = f.mark_at, .text = mark }}));
            }
            try v.fieldType(f, t);
        }
    }

    /// `omit_null` leaves a null out, so the field may be absent on the wire: only on a
    /// `?T = null`, which reads an absent key back as the null left out.
    fn omitNull(v: *Validator, f: ast.Field, w: ast.WireMark, t: Type, in_variant: bool) !void {
        // `, omit_null`: from the end of the text to the end of the word.
        const remove = try v.arena.dupe(diag.Piece, &.{.{ .start = @intCast(std.mem.lastIndexOfScalar(u8, v.src().text[0..w.omit_at], ',').?), .end = w.omit_at + @as(u32, "omit_null".len), .text = "" }});
        if (t == .err) return;
        const shown = try typeNameIn(v.arena, v.types.typeSlice(), t, v.src());
        if (!t.isOptional()) {
            return v.diags.addEdit(v.src(), w.omit_at, "omit-null", try v.diags.print("`omit_null` leaves a null out, and `{s}` is {f}, which is never null", .{ f.name.text, diag.an(shown) }), "remove `, omit_null`: every value of it is written", remove);
        }
        if (in_variant) {
            return v.diags.addEdit(v.src(), w.omit_at, "omit-null", try v.diags.print("`omit_null` leaves a null out, so its key may be absent, and `{s}` is a field of a variant, which has no default to read an absent key as", .{f.name.text}), "remove `, omit_null`: its null is written", remove);
        }
        const default = f.default orelse {
            return v.diags.addEdit(v.src(), w.omit_at, "omit-null", try v.diags.print("`omit_null` leaves `{s}`'s null out, so its key may be absent, and `{s}` has no default: an absent key is a missing one, and the value written couldn't be read back", .{ f.name.text, f.name.text }), try v.diags.print("give it the default null: `{s}: {s} = null`", .{ f.name.text, f.type_name.text }), try v.arena.dupe(diag.Piece, &.{.{ .start = f.mark_at, .end = f.mark_at, .text = " = null" }}));
        };
        if (default.kind != .null) {
            const text = v.src().text[default.start..default.end];
            try v.diags.addEdit(v.src(), w.omit_at, "omit-null", try v.diags.print("`omit_null` leaves `{s}`'s null out, and an absent key reads as its default, `{s}`, not null", .{ f.name.text, text }), "remove `, omit_null`: its null is written, and read back as null", remove);
        }
    }

    /// A `serde::Presence`'s absent key reads as `Absent`, so a default it has is `Absent`:
    /// any other would be what a literal gives and never what the wire does.
    fn presenceDefault(v: *Validator, f: ast.Field, default: *const ast.Expr) !void {
        if (default.kind == .field and std.mem.eql(u8, default.kind.field.name.text, "Absent")) return;
        const text = v.src().text[default.start..default.end];
        const absent = try v.diags.print("{s}.Absent", .{f.type_name.text});
        try v.diags.addEdit(v.src(), default.start, "presence-default", try v.diags.print("`{s}`'s default is `{s}`, and an absent key reads as `{s}`: a `serde::Presence` says whether the key was there", .{ f.name.text, text, absent }), try v.diags.print("give it the default `{s}`, or none", .{absent}), try v.arena.dupe(diag.Piece, &.{.{ .start = default.start, .end = default.end, .text = absent }}));
    }

    /// Whether the compiler can write and read a field of type `t`, for each function it writes.
    fn fieldType(v: *Validator, f: ast.Field, t: Type) !void {
        if (t == .err) return;
        const shown = try typeNameIn(v.arena, v.types.typeSlice(), t, v.src());
        // A `serde::Presence<T>` is a field's own, whose key may be absent.
        const inner = if (v.presenceOf(t)) |p| p else t;
        // Its own `Null` and a value that is null would be one null on the wire.
        if (inner != t and inner.isOptional()) {
            const item = try typeNameIn(v.arena, v.types.typeSlice(), inner.base(), v.src());
            return v.diags.add(v.src(), f.type_name.start, "wire-type", try v.diags.print("`{s}` is {f}: a `serde::Presence` has a null of its own, `Null`, and on the wire a null is one null, so a value that is null would read back as `Null`", .{ f.name.text, diag.an(shown) }), try v.diags.print("make it `serde::Presence<{s}>`, whose `Absent`, `Null` and value are told apart; for a state more, an enum of its own with a variant for each", .{item}));
        }
        var missing: [2]?u32 = .{ null, null };
        var culprit: ?Type = null;
        var problem: ?Problem = null;
        v.field = try v.diags.print("`{s}.{s}`, {f}", .{ v.name(), f.name.text, diag.an(shown) });
        for ([_]?u32{ if (v.wire.serialize) v.ifaces.ser else null, if (v.wire.deserialize) v.ifaces.de else null }, 0..) |want, n| {
            const i = want orelse continue;
            const r = try v.route(inner, i, n, false);
            switch (r) {
                .ok => {},
                .missing => |x| {
                    missing[n] = i;
                    culprit = x;
                },
                else => problem = r,
            }
        }
        const at = f.type_name.start;
        if (problem) |p| return v.shapeError(f, shown, p, at);
        const x = culprit orelse return;
        const ifaces = if (missing[0] != null and missing[1] != null)
            try v.diags.print("neither `{s}` nor `{s}`", .{ v.iface(missing[0].?), v.iface(missing[1].?) })
        else
            try v.diags.print("`{s}`", .{v.iface((missing[0] orelse missing[1]).?)});
        const one = (missing[0] orelse missing[1]).?;
        const x_shown = try typeNameIn(v.arena, v.types.typeSlice(), x, v.src());
        const holds = if (x == t) "" else try v.diags.print(", which holds {f}", .{diag.an(x_shown)});
        const what = try v.diags.print("`{s}` is {f}{s}", .{ f.name.text, diag.an(shown), holds });
        const both = if (missing[0] != null and missing[1] != null) try v.diags.print("`{s}, {s}`", .{ v.iface(missing[0].?), v.iface(missing[1].?) }) else try v.diags.print("`{s}`", .{v.iface(one)});
        // The functions it can't write: those of the interfaces missing.
        const fns = if (missing[0] != null and missing[1] != null) "`serialize` and `deserialize`" else if (missing[0] != null) "`serialize`" else "`deserialize`";
        // A built-in type in a generic type's argument whose line names neither, `u8` of a
        // `Set<u8>`: a `List<u8>` is bytes (design/encoding.md, The walk: `std::serde`).
        const xk = x.base().namedIndex() orelse {
            const which = if (missing[0] != null and missing[1] != null) "neither" else "no";
            const bytes = if (x == .u8) "`u8` is bytes, and implements " else try v.diags.print("`{s}` implements ", .{x_shown});
            return v.diags.add(v.src(), at, "wire-type", try v.diags.print("{s}, and {s}{s} {s}, which `{s}` asks of its items, so the compiler can't write `{s}`'s {s} for it", .{ what, bytes, which, if (missing[0] != null and missing[1] != null) try v.diags.print("`{s}` nor `{s}`", .{ v.iface(missing[0].?), v.iface(missing[1].?) }) else ifaces, try typeNameIn(v.arena, v.types.typeSlice(), t, v.src()), v.name(), fns }), if (x == .u8) "hold `u16`s for numbers, or the bytes in a `List<u8>` field, which the compiler writes as bytes" else try v.diags.print("hold the items in a struct of this package's own whose {s} is written by hand", .{fns}));
        };
        const xi = v.types.typeAt(xk).*;
        if (xi.param) {
            const bound = if (missing[0] != null and missing[1] != null) try v.diags.print("{s} & {s}", .{ v.iface(missing[0].?), v.iface(missing[1].?) }) else v.iface(one);
            // Its bound in full: what it has, then what it lacks.
            var full: std.ArrayList(u8) = .empty;
            for (xi.constraints) |c| try full.print(v.arena, "{s} & ", .{v.iface(c)});
            try full.appendSlice(v.arena, bound);
            return v.diags.add(v.src(), at, "wire-type", try v.diags.print("{s}, and `{s}` isn't bounded by `{s}`, so the compiler can't write `{s}`'s {s} for it", .{ what, xi.name, bound, v.name(), fns }), try v.diags.print("bound it where `{s}` declares it, `{s}: {s}`, so each instance's items implement it", .{ v.name(), xi.name, full.items }));
        }
        const decl = v.types.typeAt(xi.decl(xk)).*;
        const mine = !decl.src.in_std and decl.src.package == v.info.src.package;
        const fix = if (mine)
            try v.diags.print("add {s} to what `{s}` implements{s}", .{ both, spelledIn(v.src(), decl.src, decl.name), marksOf(decl) })
        else
            try v.diags.print("hold it in a struct of this package's own, `struct {s}Wire implements {s} {{ value: {s} }}`, whose functions are written by hand, and give `{s}` that type", .{ lastName(decl.name), both[1 .. both.len - 1], x_shown, f.name.text });
        try v.diags.add(v.src(), at, "wire-type", try v.diags.print("{s}, which {s} {s}, so the compiler can't write `{s}`'s {s} for it", .{ what, if (missing[0] != null and missing[1] != null) "implements" else "doesn't implement", ifaces, v.name(), fns }), fix);
    }

    const Problem = union(enum) {
        ok,
        /// A struct, an enum or a type parameter that doesn't implement the interface.
        missing: Type,
        /// An optional of an optional.
        nested_optional: Type,
        /// A map whose keys aren't `String`s.
        map_key: Type,
        /// A `serde::Presence` inside another type.
        inner_presence,
        /// A type with no form on the wire.
        no_form: Type,
    };

    /// Whether the compiler can write (or read) a value of type `t` for interface `i`, the
    /// `n`th function it writes. A type parameter of the type's own that needs `i` is a need
    /// of its line's condition (`needs`), checked against the line once every field is read.
    /// `strict`: `t` is a type argument a call of `serialize` on its instance reaches, so it
    /// implements `i` itself, not by a shape the compiler writes in place: a built-in type
    /// by its line in `std`, which `u8`'s doesn't name, as a `List<u8>` is bytes.
    fn route(v: *Validator, t: Type, i: u32, n: usize, strict: bool) error{OutOfMemory}!Problem {
        if (t == .err) return .ok;
        if (t.depth() > 1) return .{ .nested_optional = t };
        // A built-in type implements it by its line, `?T` for the instances its condition names.
        if (strict) if (v.types.lineOf(t)) |l| {
            const j = for (l.line.implements) |x| {
                if (x == i or v.extends(x, i)) break x;
            } else return .{ .missing = t };
            return v.conditionsRoute(l.line.conditions, if (l.arg) |a| &.{a} else &.{}, j, n);
        };
        if (t.isOptional()) return v.route(t.item(), i, n, strict);
        if (t == .string or t == .bool or t.isInt() or t.isFloat()) return .ok;
        const k = t.namedIndex() orelse return .{ .no_form = t };
        const info = v.types.typeAt(k).*;
        if (info.param) {
            for (info.constraints) |c| if (c == i or v.extends(c, i)) return .ok;
            const p = std.mem.indexOfScalar(Type, v.info.args, t) orelse return .{ .missing = t };
            for (v.needs[n].items) |x| if (x.need.parameter == p and x.need.bound.eql(.{ .iface = i })) return .ok;
            try v.needs[n].append(v.arena, .{ .need = .{ .parameter = @intCast(p), .bound = .{ .iface = i } }, .by = v.field, .field = true });
            return .ok;
        }
        if (info.pointer or info.func != null or info.array != null or info.c_record != null or info.iface != null) return .{ .no_form = t };
        const decl = v.types.typeAt(info.decl(k)).*;
        if (decl.src.in_std and !strict) {
            if (std.mem.eql(u8, decl.name, "List")) {
                if (info.args[0] == .u8) return .ok;
                return v.route(info.args[0], i, n, false);
            }
            if (std.mem.eql(u8, decl.name, "Map")) {
                if (info.args[0] != .string) return .{ .map_key = info.args[0] };
                return v.route(info.args[1], i, n, false);
            }
            if (std.mem.eql(u8, decl.name, "serde::Presence")) return .inner_presence;
        }
        const j = for (decl.implements) |x| {
            if (x == i or v.extends(x, i)) break x;
        } else return .{ .missing = t };
        return v.conditionsRoute(decl.conditions, info.args, j, n);
    }

    /// Whether the instance whose type arguments are `args` meets the conditions on
    /// interface `j` of its line, `conditions`, for the `n`th function written (see `route`).
    fn conditionsRoute(v: *Validator, conditions: []const types_zig.Condition, args: []const Type, j: u32, n: usize) error{OutOfMemory}!Problem {
        // For the instances its line's condition names: each type argument it names meets it.
        for (conditions) |c| if (c.on.eql(.{ .iface = j }) and c.parameter < args.len) {
            const a = args[c.parameter];
            switch (c.bound) {
                .iface => |b| {
                    const r = try v.route(a, b, n, true);
                    if (r != .ok) return r;
                },
                .std => {
                    if (v.types.lacking(a, c.bound, v.info.args) != null) return .{ .missing = a };
                    // What it needs of the type's own parameters, as `T: std::Equality` of
                    // a field `Bag<T>` whose `serialize` compares its items.
                    var needs: std.ArrayList(Types.Need) = .empty;
                    try v.types.needsOf(v.arena, a, v.info.args, c.bound, std.math.maxInt(u32), &needs);
                    for (needs.items) |x| {
                        const known = for (v.needs[n].items) |y| {
                            if (y.need.parameter == x.parameter and y.need.bound.eql(x.bound)) break true;
                        } else false;
                        if (!known) try v.needs[n].append(v.arena, .{ .need = x, .by = v.field, .field = true });
                    }
                },
            }
        };
        return .ok;
    }

    /// Whether interface `c` extends `i`.
    fn extends(v: *const Validator, c: u32, i: u32) bool {
        const it = v.types.typeAt(c).iface orelse return false;
        return std.mem.indexOfScalar(u32, it.ancestors, i) != null;
    }

    /// `T` of a `serde::Presence<T>`, null for any other type.
    fn presenceOf(v: *const Validator, t: Type) ?Type {
        const k = t.namedIndex() orelse return null;
        const info = v.types.typeAt(k).*;
        if (info.param) return null;
        const decl = v.types.typeAt(info.decl(k)).*;
        if (!decl.src.in_std or !std.mem.eql(u8, decl.name, "serde::Presence")) return null;
        return info.args[0];
    }

    fn shapeError(v: *Validator, f: ast.Field, shown: []const u8, p: Problem, at: u32) !void {
        const d = v.diags;
        switch (p) {
            .ok, .missing => unreachable,
            .nested_optional => |t| {
                const x = try typeNameIn(v.arena, v.types.typeSlice(), t, v.src());
                try d.add(v.src(), at, "wire-type", try d.print("`{s}` {s} {f}, and on the wire a null is one null, so an optional of an optional wouldn't read back as written", .{ f.name.text, if (std.mem.eql(u8, x, shown)) "is" else "holds", diag.an(x) }), if (std.mem.eql(u8, x, shown) and t.depth() == 2)
                    try d.print("give it one `?`, `{s}`; or `serde::Presence<{s}>`, whose key may be absent, or be null, or hold a value; or a type of its own that tells the states apart, a struct holding the inner optional as a field or an enum", .{ x[1..], x[2..] })
                else
                    try d.print("give it one `?`, `{s}`, or a type of its own that tells the states apart, a struct holding the inner optional as a field or an enum", .{x[t.depth() - 1 ..]}));
            },
            .map_key => |key| {
                const x = try typeNameIn(v.arena, v.types.typeSlice(), key, v.src());
                try d.add(v.src(), at, "wire-type", try d.print("`{s}` is {f}, and a map on the wire has text keys, so the compiler writes a `Map` whose keys are `String`s, and not `{s}`s", .{ f.name.text, diag.an(shown), x }), "make its keys `String`s, written from each key with `${k}` and read back with its type's `parse`");
            },
            .inner_presence => try d.add(v.src(), at, "wire-type", try d.print("`{s}` is {f}: a `serde::Presence` says whether a field's key is there, so it is a field's whole type, not held in another", .{ f.name.text, diag.an(shown) }), "make the field the `serde::Presence` itself, or an optional of what it holds"),
            .no_form => |t| {
                const x = try typeNameIn(v.arena, v.types.typeSlice(), t, v.src());
                const holds = if (std.mem.eql(u8, x, shown)) "" else try d.print(", which holds {f}", .{diag.an(x)});
                try d.add(v.src(), at, "wire-type", try d.print("`{s}` is {f}{s}, which has no form on the wire: a field the compiler writes is a number, a `bool`, a `String`, a `List<u8>` (bytes), an optional, a `List`, a `Map` with `String` keys, a `serde::Presence`, or a type that implements the walk's interfaces", .{ f.name.text, diag.an(shown), holds }), "give the field one of those types, or send a struct of its own without it");
            },
        }
    }

    /// The variants of the enum: each has a `#value`, the values differ, and an enum with
    /// fields has a `#key` above it, its tag's.
    fn variants(v: *Validator, en: ast.Enum) !void {
        const with_fields = for (en.variants) |x| {
            if (x.fields.len > 0) break true;
        } else false;
        if (with_fields and en.key == null and !en.marked) {
            const line = v.src().lineSpan(en.name.start)[0];
            try v.diags.addEdit(v.src(), en.name.start, "missing-key", try v.diags.print("`{s}` has variants with fields, so each is written as an object with its fields and, under the key the `#key` above the enum names, the variant's `#value`, and `{s}` has no `#key`", .{ v.name(), v.name() }), "name the key of its tag on the line above it: `#key(\"type\")`, or the key the other side spells", try v.arena.dupe(diag.Piece, &.{.{ .start = line, .end = line, .text = "#key(\"type\")\n" }}));
        }
        if (!with_fields) if (en.key) |w| {
            const line = v.src().lineSpan(w.start);
            try v.diags.addEdit(v.src(), w.start, "wire-mark", try v.diags.print("`{s}` has no variant with fields, so each variant is written as the text its `#value` names, with no tag and no key for one", .{v.name()}), "remove this line", try v.arena.dupe(diag.Piece, &.{.{ .start = line[0], .end = line[1], .text = "" }}));
        };
        const checked = v.info.variants orelse &.{};
        if (with_fields and en.key == null) v.missing = true;
        for (en.variants, 0..) |x, i| {
            if (x.value == null) v.missing = true;
            if (x.value) |w| {
                for (en.variants[0..i]) |y| if (y.value) |z| if (std.mem.eql(u8, z.text, w.text)) {
                    try v.diags.add(v.src(), w.start, "duplicate-value", try v.diags.print("`{s}`'s value, `\"{s}\"`, is `{s}`'s too, on line {d}: a value names one variant", .{ x.name.text, w.text, y.name.text, v.src().lineCol(z.start).line }), try v.diags.print("give `{s}` or `{s}` another value", .{ x.name.text, y.name.text }));
                    break;
                };
            } else if (!x.marked) {
                v.missing = true;
                const mark = try v.diags.print(" #value(\"{s}\")", .{x.name.text});
                const after = x.name.start + @as(u32, @intCast(x.name.text.len));
                try v.diags.addEdit(v.src(), x.name.start, "missing-value", try v.diags.print("`{s}` has no `#value`, and the compiler writes `{s}`'s {s}, where each variant is the text its mark names", .{ x.name.text, v.name(), v.wire.written() }), try v.diags.print("name its text on the wire after its name: `{s}{s}`, or the text the other side spells", .{ x.name.text, mark }), try v.arena.dupe(diag.Piece, &.{.{ .start = after, .end = after, .text = mark }}));
            }
            try v.fields(x.fields, if (i < checked.len) checked[i].fields else &.{}, true, en.key);
            // Its keys are its fields' and the tag's.
            if (v.wire.deserialize and x.fields.len > 63) try v.diags.add(v.src(), x.name.start, "not-built", try v.diags.print("`{s}` has {d} fields, and a variant the compiler writes `deserialize` for has at most 63, beside its tag", .{ x.name.text, x.fields.len }), "hold some of its fields in a struct of their own, under one key");
        }
    }
};

/// Whether declaration `d` has every mark the compiler writes its functions from (see
/// `TypeInfo.marks_whole`).
fn marksWhole(d: *const ast.Decl) bool {
    switch (d.*) {
        .@"struct" => |st| {
            for (st.fields) |f| if (f.key == null) return false;
        },
        .@"enum" => |en| for (en.variants) |x| {
            if (x.value == null) return false;
            if (x.fields.len > 0 and en.key == null) return false;
            for (x.fields) |f| if (f.key == null) return false;
        },
        else => {},
    }
    return true;
}

/// The marks a struct or an enum of the program needs for the compiler to write its
/// functions, for a fix: ", and a `#key` after each of its fields", empty where it has them.
pub fn marksOf(info: TypeInfo) []const u8 {
    if (info.marks_whole) return "";
    return marksNeeded(info);
}

fn marksNeeded(info: TypeInfo) []const u8 {
    const variants = info.variants orelse return ", and a `#key` after each of its fields";
    for (variants) |x| if (x.fields.len > 0)
        return ", and a `#key(\"type\")` above it, a `#value` after each of its variants' names and a `#key` after each of their fields";
    return ", and a `#value` after each of its variants' names";
}

/// The functions of the walk `info` declares itself, for a message.
fn ownFunctions(info: TypeInfo, ifaces: Ifaces) []const u8 {
    const ser = if (ifaces.ser) |i| std.mem.indexOfScalar(u32, info.implements, i) != null else false;
    const de = if (ifaces.de) |i| std.mem.indexOfScalar(u32, info.implements, i) != null else false;
    if (ser and de) return "`serialize` and `deserialize`";
    return if (ser) "`serialize`" else "`deserialize`";
}

/// The text of the body the compiler writes for function `i` of `table` (`Signature.written`),
/// a whole function as its type's file would declare it, the names it uses that file's:
/// ordinary Kova, parsed and checked as any function is.
pub fn source(arena: Allocator, table: *const Table, i: u32, file: *const @import("tables.zig").FileScope) ![]const u8 {
    const sig = table.sigAt(i).*;
    const k = sig.owner.?;
    const info = table.typeAt(k).*;
    // `fileOf` binds it where the file doesn't.
    const serde = file.binds[file.modules.find("std::serde").?].?;
    var w: Writer = .{ .arena = arena, .table = table, .info = info, .file = file, .serde = serde };
    w.v = try w.fresh("v");
    w.s = try w.fresh("s");
    if (std.mem.eql(u8, sig.short, "serialize")) {
        const empty = switch (info.wire.?.decl.*) {
            .@"struct" => |st| st.fields.len == 0,
            else => false,
        };
        try w.line(0, "fn ({s}: {s}).serialize({s}: mut {s}::Serializer) !{s}::SerializeError {{", .{ if (empty) "_" else w.v, sig.owner_text.?, w.s, serde, serde });
        switch (info.wire.?.decl.*) {
            .@"struct" => |st| try w.structBody(1, st.fields, info.fields, null),
            .@"enum" => |en| try w.enumBody(en),
            else => unreachable,
        }
        try w.line(0, "}}", .{});
    } else {
        w.d = try w.fresh("d");
        w.seen = try w.fresh("seen");
        w.index = try w.fresh("index");
        const self = sig.owner_text.?;
        try w.line(0, "fn {s}.deserialize({s}: mut {s}::Deserializer) {s}!{s}::DeserializeError {{", .{ self, w.d, serde, self, serde });
        switch (info.wire.?.decl.*) {
            .@"struct" => |st| try Reading.readStruct(&w, 1, st.fields, info.fields, self, null),
            .@"enum" => |en| try Reading.readEnum(&w, en, self),
            else => unreachable,
        }
        try w.line(0, "}}", .{});
    }
    if (@import("builtin").is_test) switch (test_fault) {
        .none => {},
        // A statement that doesn't check, before the closing brace.
        .body => {
            w.out.shrinkRetainingCapacity(w.out.items.len - "}\n".len);
            try w.line(1, "let kova_fault: u32 = true", .{});
            try w.line(0, "}}", .{});
        },
        .declarations => try w.line(0, "\nfn kova_fault() {{\n}}", .{}),
    };
    return w.out.items;
}

/// Unit tests only: a fault put into each function the compiler writes, as nothing it writes
/// has an error, so `written-bug`'s two forms are shown (`driver/std_units.zig`'s tests): an error in
/// the body, or text that isn't one function.
pub var test_fault: enum { none, body, declarations } = .none;

/// Writes the text of a written function.
const Writer = struct {
    arena: Allocator,
    table: *const Table,
    info: TypeInfo,
    file: *const @import("tables.zig").FileScope,
    out: std.ArrayList(u8) = .empty,
    /// The name the file gives `std::serde`.
    serde: []const u8,
    /// The names of the value written and of the serializer.
    v: []const u8 = "v",
    s: []const u8 = "s",
    /// The names of the deserializer, the keys seen and the index of the key read.
    d: []const u8 = "d",
    seen: []const u8 = "seen",
    index: []const u8 = "index",
    /// The next slot's number.
    slots: u32 = 0,
    /// The names `fresh` gave.
    named: std.ArrayList([]const u8) = .empty,
    /// The number of the next reader written in place's deserializer.
    readers: u32 = 0,

    fn line(w: *Writer, depth: usize, comptime fmt: []const u8, args: anytype) !void {
        try w.out.appendNTimes(w.arena, ' ', depth * 4);
        try w.out.print(w.arena, fmt ++ "\n", args);
    }

    /// `base`, or `base` and a number, a name no other in the function nor any of the
    /// module's meets (`FileScope.freshName`). Every local a written function declares is
    /// named here.
    fn fresh(w: *Writer, base: []const u8) ![]const u8 {
        const name = try w.file.freshName(w.arena, w.table, "", w.named.items, base);
        try w.named.append(w.arena, name);
        return name;
    }

    /// Type `t` as the type's file writes it.
    fn typeText(w: *const Writer, t: Type) ![]const u8 {
        return typeNameIn(w.arena, w.table.types(), t, w.info.src);
    }

    fn slot(w: *Writer) ![]const u8 {
        defer w.slots += 1;
        return w.fresh(try std.fmt.allocPrint(w.arena, "slot_{d}", .{w.slots}));
    }

    /// A struct's fields, or a variant's (`tag`: its enum's tag key and the variant's value),
    /// each read from `of` followed by `.` and its name: the count, then a key and a value a
    /// field, a field with `omit_null` only where it isn't null.
    fn structBody(w: *Writer, depth: usize, asts: []const ast.Field, checked: []const TypeInfo.Field, tag: ?[2][]const u8) !void {
        var count: std.ArrayList(u8) = .empty;
        var fixed: usize = if (tag != null) 1 else 0;
        for (asts, 0..) |f, i| {
            if (f.key.?.omit_null) {
                try count.print(w.arena, " + usize({s} != null)", .{try w.path(f)});
            } else if (w.presence(checked[i].type) != null) {
                try count.print(w.arena, " + usize({s}.is_present())", .{try w.path(f)});
            } else fixed += 1;
        }
        if (fixed == 0 and count.items.len > 0) {
            try w.line(depth, "try {s}->begin_struct({s})", .{ w.s, count.items[" + ".len..] });
        } else try w.line(depth, "try {s}->begin_struct({d}{s})", .{ w.s, fixed, count.items });
        if (tag) |t| try w.line(depth, "try {s}::write_field(mut {s}, {s}, {s})", .{ w.serde, w.s, t[0], t[1] });
        for (asts, 0..) |f, i| {
            const key = f.key.?.literal;
            const read = try w.path(f);
            const t = checked[i].type;
            if (f.key.?.omit_null) {
                const param = if (t.item().namedIndex()) |k| w.table.typeAt(k).param else false;
                if (param) {
                    // Don't narrow a generic `?T` to `T`: the optional writer must see both
                    // layers if an instance makes `T` optional. The reader checks them too.
                    const present = try w.slot();
                    try w.line(depth, "let {s} = {s} != null", .{ present, read });
                    try w.line(depth, "if {s} {{", .{present});
                    try w.field(depth + 1, key, read, t);
                } else {
                    try w.line(depth, "if {s} != null {{", .{read});
                    try w.field(depth + 1, key, read, t.item());
                }
                try w.line(depth, "}}", .{});
            } else if (w.presence(t)) |item| {
                // `Absent` is no key at all.
                if (try w.implements(item, "serde::Serialize")) {
                    try w.line(depth, "try {s}::write_presence(mut {s}, {s}, {s})", .{ w.serde, w.s, key, read });
                    continue;
                }
                const held = try w.slot();
                try w.line(depth, "if {s}.is_present() {{", .{read});
                try w.line(depth + 1, "try {s}->field({s})", .{ w.s, key });
                try w.line(depth + 1, "match {s} {{", .{read});
                try w.line(depth + 2, "{s}.Value{{ value: {s} }} => {{", .{ f.type_name.text, held });
                try w.value(depth + 3, held, item);
                try w.line(depth + 2, "}}", .{});
                try w.line(depth + 2, "_ => try {s}->write_null()", .{w.s});
                try w.line(depth + 1, "}}", .{});
                try w.line(depth, "}}", .{});
            } else try w.field(depth, key, read, t);
        }
        try w.line(depth, "try {s}->end_struct()", .{w.s});
    }

    /// Writes a field, its key `key` and its value `expr` of type `t`: one call of
    /// `serde::write_field` for a type that implements `serde::Serialize`, else the key, then
    /// the value by its shape (a `u8`, bytes, a container of them). Where a type parameter
    /// makes `?T` an optional of an optional, the instance reaches the `?T.serialize` guard.
    fn field(w: *Writer, depth: usize, key: []const u8, expr: []const u8, t: Type) !void {
        if (try w.implements(t, "serde::Serialize")) return w.line(depth, "try {s}::write_field(mut {s}, {s}, {s})", .{ w.serde, w.s, key, expr });
        try w.line(depth, "try {s}->field({s})", .{ w.s, key });
        try w.value(depth, expr, t);
    }

    /// Whether to read `t` in place: a type parameter, a program type (avoid extra instances),
    /// or a map (avoid copying each key's text).
    fn readInPlace(w: *const Writer, t: Type) bool {
        const k = t.base().namedIndex() orelse return false;
        const info = w.table.typeAt(k).*;
        if (info.param) return true;
        const decl = w.table.typeAt(info.decl(k)).*;
        if (!decl.src.in_std or std.mem.eql(u8, decl.name, "Map")) return true;
        for (info.args) |a| if (w.readInPlace(a)) return true;
        return false;
    }

    /// Whether a value of type `t` implements the walk's interface `name` itself, by its
    /// declaration's line or a built-in type's in `std`. A type parameter the line's
    /// condition on it names meets it, as the function's own header bounds it (`install`).
    fn implements(w: *const Writer, t: Type, name: []const u8) !bool {
        const types = w.table.list;
        const i = types.std_decls.get(name) orelse return false;
        var met: std.ArrayList(Type) = .empty;
        for (w.info.conditions) |c| if (c.on.eql(.{ .iface = i })) try met.append(w.arena, w.info.args[c.parameter]);
        return types.satisfiesBut(t, i, met.items);
    }

    fn path(w: *Writer, f: ast.Field) ![]const u8 {
        return std.fmt.allocPrint(w.arena, "{s}.{s}", .{ w.v, f.name.text });
    }

    /// Writes `expr`, of type `t`, which validation found a form for.
    fn value(w: *Writer, depth: usize, expr: []const u8, t: Type) error{OutOfMemory}!void {
        const s = w.s;
        if (t.isOptional()) {
            try w.line(depth, "if {s} == null {{", .{expr});
            try w.line(depth + 1, "try {s}->write_null()", .{s});
            try w.line(depth, "}} else {{", .{});
            try w.value(depth + 1, expr, t.item());
            try w.line(depth, "}}", .{});
            return;
        }
        if (t == .u8) return w.line(depth, "try {s}->write_uint(u64({s}))", .{ s, expr });
        const k = t.namedIndex().?;
        const info = w.table.typeAt(k).*;
        const decl = w.table.typeAt(info.decl(k)).*;
        if (!info.param and decl.src.in_std and std.mem.eql(u8, decl.name, "List")) {
            if (info.args[0] == .u8) return w.line(depth, "try {s}->write_bytes({s})", .{ s, expr });
            const item = try w.slot();
            try w.line(depth, "try {s}->begin_list({s}.len())", .{ s, expr });
            try w.line(depth, "for {s} in {s} {{", .{ item, expr });
            try w.value(depth + 1, item, info.args[0]);
            try w.line(depth, "}}", .{});
            return w.line(depth, "try {s}->end_list()", .{s});
        }
        if (!info.param and decl.src.in_std and std.mem.eql(u8, decl.name, "Map")) {
            const entry = try w.slot();
            try w.line(depth, "try {s}->begin_map({s}.len())", .{ s, expr });
            try w.line(depth, "for {s} in {s}.entries() {{", .{ entry, expr });
            try w.line(depth + 1, "try {s}->field({s}.key)", .{ s, entry });
            try w.value(depth + 1, try std.fmt.allocPrint(w.arena, "{s}.value", .{entry}), info.args[1]);
            try w.line(depth, "}}", .{});
            return w.line(depth, "try {s}->end_map()", .{s});
        }
        // A type that implements `serde::Serialize`, or a type parameter it bounds.
        try w.line(depth, "try {s}.serialize(mut {s})", .{ expr, s });
    }

    /// `T` of a `serde::Presence<T>`, null for any other type.
    fn presence(w: *const Writer, t: Type) ?Type {
        const k = t.namedIndex() orelse return null;
        const info = w.table.typeAt(k).*;
        if (info.param) return null;
        const decl = w.table.typeAt(info.decl(k)).*;
        if (!decl.src.in_std or !std.mem.eql(u8, decl.name, "serde::Presence")) return null;
        return info.args[0];
    }

    /// An enum: a `match` with an arm a variant. One without fields is its value's text;
    /// one with fields an object, its tag's key and value, then its fields.
    fn enumBody(w: *Writer, en: ast.Enum) !void {
        const own = try ownedText(w.arena, w.info, &.{});
        const params = en.params;
        var shown: std.ArrayList(u8) = .empty;
        try shown.appendSlice(w.arena, own);
        for (params, 0..) |p, i| try shown.print(w.arena, "{s}{s}", .{ if (i == 0) "<" else ", ", p.name.text });
        if (params.len > 0) try shown.append(w.arena, '>');
        const checked = w.info.variants.?;
        try w.line(1, "match {s} {{", .{w.v});
        for (en.variants, checked) |variant, cv| {
            const value_text = variant.value.?.literal;
            if (en.key == null) {
                try w.line(2, "{s}.{s} => try {s}->write_text({s})", .{ shown.items, variant.name.text, w.s, value_text });
                continue;
            }
            try w.line(2, "{s}.{s} => {{", .{ shown.items, variant.name.text });
            try w.structBody(3, variant.fields, cv.fields, .{ en.key.?.literal, value_text });
            try w.line(2, "}}", .{});
        }
        try w.line(1, "}}", .{});
    }
};

/// Writes the text of a written `deserialize`.
const Reading = struct {
    /// A struct's fields, or a variant's (`tag`: its enum's tag key), read into a slot a
    /// field by `serde::next_field`, then returned as `lit`, the struct or the variant: a slot
    /// a field (null, a `serde::Presence`'s `Absent`), the key table a literal in
    /// `next_field`'s call (a constant: nothing to drop on each way out), an arm a field,
    /// the literal. A field with a default the struct literal's `..` gives, set after it
    /// where the key was read.
    fn readStruct(w: *Writer, depth: usize, asts: []const ast.Field, checked: []const TypeInfo.Field, lit: []const u8, tag: ?[]const u8) !void {
        const d = w.d;
        const serde = w.serde;
        const types = w.table.types();
        try w.line(depth, "try {s}->begin_struct()", .{d});
        const first: usize = @intFromBool(tag != null);
        const n = asts.len + first;
        var keys: std.ArrayList(u8) = .empty;
        if (tag) |t| try keys.appendSlice(w.arena, t);
        for (asts, 0..) |f, i| try keys.print(w.arena, "{s}{s}", .{ if (i + first == 0) "" else ", ", f.key.?.literal });
        try w.line(depth, "var {s}: u64 = 0", .{w.seen});
        const slots = try w.arena.alloc([]const u8, asts.len);
        var required: u64 = @intFromBool(tag != null);
        for (checked[0..asts.len], slots, 0..) |f, *slot, i| {
            slot.* = try w.slot();
            const shown = try w.typeText(f.type);
            if (w.presence(f.type) != null) {
                try w.line(depth, "var {s}: {s} = {s}.Absent", .{ slot.*, shown, shown });
                continue;
            }
            if (f.default == null) required |= @as(u64, 1) << @intCast(i + first);
            try w.line(depth, "var {s}: {s}{s} = null", .{ slot.*, if (f.type.isOptional()) "" else "?", shown });
        }
        if (n == 0) {
            // With no keys, it reads to the struct's end and returns null.
            try w.line(depth, "try {s}::next_field(mut {s}, [], mut {s}, 0)", .{ serde, d, w.seen });
        } else {
            try w.line(depth, "for let {s} = try {s}::next_field(mut {s}, [{s}], mut {s}, {s}) {{", .{ w.index, serde, d, keys.items, w.seen, try bits(w.arena, required) });
            try w.line(depth + 1, "match {s} {{", .{w.index});
            if (tag != null) {
                // The tag `serde::tag` read ahead.
                try w.line(depth + 2, "0 => try {s}->skip()", .{d});
            }
            for (checked[0..asts.len], slots, 0..) |f, slot, i| {
                try w.line(depth + 2, "{d} => {{", .{i + first});
                if (w.presence(f.type)) |item| {
                    try w.line(depth + 3, "{s} = try {s}::presence(mut {s}, {s}, {s})", .{ slot, serde, d, asts[i].key.?.literal, try reader(w, item, depth + 3) });
                } else try arm(w, depth + 3, slot, f.type, asts[i].key.?.literal);
                try w.line(depth + 2, "}}", .{});
            }
            try w.line(depth + 2, "_ => panic(\"next_field returned an index past the keys\")", .{});
            try w.line(depth + 1, "}}", .{});
            try w.line(depth, "}}", .{});
        }
        if (asts.len == 0) return w.line(depth, "return {s}{s}", .{ lit, if (tag == null) "{}" else "" });
        // A field the literal gives a slot or a slot's value, or, where it has a default
        // that isn't null, its `..` does.
        var given: std.ArrayList(u8) = .empty;
        var later = false;
        for (asts, checked[0..asts.len], slots) |a, f, slot| {
            const own = if (isPlainIn(types, f.type)) "" else "own ";
            const sep = if (given.items.len == 0) "" else ", ";
            if (f.default != null and w.presence(f.type) == null and !nullDefault(f)) {
                later = true;
            } else if (f.default != null or f.type.isOptional() or w.presence(f.type) != null) {
                try given.print(w.arena, "{s}{s}: {s}{s}", .{ sep, a.name.text, own, slot });
            } else try given.print(w.arena, "{s}{s}: {s}::take({s}{s})", .{ sep, a.name.text, serde, own, slot });
        }
        if (!later) return w.line(depth, "return {s}{{ {s} }}", .{ lit, given.items });
        const value = try w.fresh("value");
        try w.line(depth, "var {s} = {s}{{ {s}{s}.. }}", .{ value, lit, given.items, if (given.items.len == 0) "" else ", " });
        for (asts, checked[0..asts.len], slots, 0..) |a, f, slot, i| {
            if (f.default == null or w.presence(f.type) != null or nullDefault(f)) continue;
            // An optional's null is a value read; any other field's slot is null until read.
            if (f.type.isOptional()) {
                try w.line(depth, "if ({s} & {s}) != 0 {{", .{ w.seen, try bits(w.arena, @as(u64, 1) << @intCast(i + first)) });
            } else try w.line(depth, "if {s} != null {{", .{slot});
            try w.line(depth + 1, "{s}.{s} = {s}{s}", .{ value, a.name.text, if (isPlainIn(types, f.type)) "" else "own ", slot });
            try w.line(depth, "}}", .{});
        }
        try w.line(depth, "return {s}", .{value});
    }

    /// Whether field `f`'s default, as checked, is null.
    fn nullDefault(f: TypeInfo.Field) bool {
        const d = f.default orelse return false;
        const v = d.value orelse return false;
        return v.kind == .null;
    }

    /// `x` in binary, as `0b101`.
    fn bits(arena: Allocator, x: u64) ![]const u8 {
        if (x == 0) return "0";
        return std.fmt.allocPrint(arena, "0b{b}", .{x});
    }

    /// The arm that reads the value of `key`, a literal, of type `t`, into `slot`, its error
    /// put under the key: one call of `serde::read_field` for a type that implements
    /// `serde::Deserialize`; else through `serde::field`, or the helper that reads it called
    /// in place: a map, even inside an optional or a list, which `serde::map` reads without
    /// copying keys, or an optional or list that holds a program type (whose `read_field`
    /// and line's `deserialize` would be two extra instances per type).
    fn arm(w: *Writer, depth: usize, slot: []const u8, t: Type, key: []const u8) !void {
        const serde = w.serde;
        const in_place = container(w, t) != null and w.readInPlace(t);
        if (!in_place and try w.implements(t, "serde::Deserialize")) return w.line(depth, "{s} = try {s}::read_field<{s}>(mut {s}, {s})", .{ slot, serde, try w.typeText(t), w.d, key });
        if (container(w, t)) |c| {
            const result = try w.slot();
            try w.line(depth, "let {s}: {s}!{s}::DeserializeError = {s}::{s}(mut {s}, {s})", .{ result, try w.typeText(t), serde, serde, c.helper, w.d, try reader(w, c.item, depth) });
            try w.line(depth, "if {s}.error != null {{", .{result});
            try w.line(depth + 1, "return {s}.error.key({s})", .{ result, key });
            try w.line(depth, "}}", .{});
            return w.line(depth, "{s} = {s}{s}", .{ slot, if (isPlainIn(w.table.types(), t)) "" else "own ", result });
        }
        try w.line(depth, "{s} = try {s}::field(mut {s}, {s}, {s})", .{ slot, serde, w.d, key, try reader(w, t, depth) });
    }

    const Container = struct { helper: []const u8, item: Type };

    /// The helper of `std::serde` that reads `t`, an optional, a list but of bytes or a map,
    /// given a reader of its items; null for any other type.
    fn container(w: *const Writer, t: Type) ?Container {
        if (t.isOptional()) return .{ .helper = "optional", .item = t.item() };
        const k = t.namedIndex() orelse return null;
        const info = w.table.typeAt(k).*;
        if (info.param) return null;
        const decl = w.table.typeAt(info.decl(k)).*;
        if (!decl.src.in_std) return null;
        if (std.mem.eql(u8, decl.name, "List") and info.args[0] != .u8) return .{ .helper = "list", .item = info.args[0] };
        if (std.mem.eql(u8, decl.name, "Map")) return .{ .helper = "map", .item = info.args[1] };
        return null;
    }

    /// The callback that reads a value of type `t`: a byte helper, the type's own
    /// `deserialize`, or a function written in place to read a container by shape.
    fn reader(w: *Writer, t: Type, depth: usize) error{OutOfMemory}![]const u8 {
        if (t == .u8) return std.fmt.allocPrint(w.arena, "{s}::read_u8", .{w.serde});
        if (container(w, t)) |c| return inPlace(w, t, depth, c);
        if (w.table.list.listOf(t) != null) return std.fmt.allocPrint(w.arena, "{s}::read_bytes", .{w.serde});
        return std.fmt.allocPrint(w.arena, "{s}.deserialize", .{try w.typeText(t)});
    }

    /// A function without a name that reads a container `t` by its helper, given its
    /// items' reader. Its line starts `depth` levels in.
    fn inPlace(w: *Writer, t: Type, depth: usize, c: Container) ![]const u8 {
        w.readers += 1;
        const d = try w.fresh(try std.fmt.allocPrint(w.arena, "{s}_{d}", .{ w.d, w.readers }));
        var out: std.ArrayList(u8) = .empty;
        try out.print(w.arena, "fn({s}: mut {s}::Deserializer) {s}!{s}::DeserializeError {{\n", .{ d, w.serde, try w.typeText(t), w.serde });
        try out.appendNTimes(w.arena, ' ', (depth + 1) * 4);
        try out.print(w.arena, "return try {s}::{s}(mut {s}, {s})\n", .{ w.serde, c.helper, d, try reader(w, c.item, depth + 1) });
        try out.appendNTimes(w.arena, ' ', depth * 4);
        try out.append(w.arena, '}');
        return out.items;
    }

    /// An enum: one without fields read as its value's text, one with fields as an object,
    /// its tag found first (`serde::tag`), a `match` on it with an arm a variant.
    fn readEnum(w: *Writer, en: ast.Enum, self: []const u8) !void {
        const tag = try w.slot();
        if (en.key) |k| {
            try w.line(1, "let {s}: String = try {s}::tag(mut {s}, {s})", .{ tag, w.serde, w.d, k.literal });
        } else try w.line(1, "let {s}: String = try String.deserialize(mut {s})", .{ tag, w.d });
        try w.line(1, "match {s} {{", .{tag});
        for (en.variants, w.info.variants.?) |variant, cv| {
            const lit = try std.fmt.allocPrint(w.arena, "{s}.{s}", .{ self, variant.name.text });
            if (en.key) |k| {
                try w.line(2, "{s} => {{", .{variant.value.?.literal});
                try readStruct(w, 3, variant.fields, cv.fields, lit, k.literal);
                try w.line(2, "}}", .{});
            } else try w.line(2, "{s} => return {s}", .{ variant.value.?.literal, lit });
        }
        try w.line(2, "_ => return {s}::DeserializeError.new({s}::Fault.UnknownTag){s}", .{ w.serde, w.serde, if (en.key) |k| try std.fmt.allocPrint(w.arena, ".key({s})", .{k.literal}) else "" });
        try w.line(1, "}}", .{});
    }
};

/// The name of the file a written function's text is read from: never on disk, it names
/// the function in an error the compiler's code has (`provenance`).
pub const written_prefix = "<written by kova: ";

/// The scope function `i` of `table` (`Signature.written`) is checked in: `file`'s, the file
/// of its type, with its imports, its module and what it sees, but its text the written
/// function's (`source`). Null where the type's marks had an error, as no body is written
/// from them.
pub fn fileOf(arena: Allocator, table: *const Table, i: u32, file: *const @import("tables.zig").FileScope) !?@import("tables.zig").FileScope {
    const sig = table.sigAt(i).*;
    if (table.typeAt(sig.owner.?).wire.?.erred) return null;
    var out = file.*;
    // A file that names the walk in full, `std::serde::Serialize`, with no `import
    // std::serde`: the written code's scope imports it, under a name no import has.
    const m = file.modules.find("std::serde").?;
    if (file.binds[m] == null) {
        var name: []const u8 = "serde";
        var n: u32 = 0;
        while (for (file.binds) |b| {
            if (b != null and std.mem.eql(u8, b.?, name)) break true;
        } else false) {
            n += 1;
            name = try std.fmt.allocPrint(arena, "serde_{d}", .{n});
        }
        const imports = try arena.dupe(?u32, file.imports);
        const binds = try arena.dupe(?[]const u8, file.binds);
        imports[m] = 0;
        binds[m] = name;
        out.imports = imports;
        out.binds = binds;
    }
    const text = try source(arena, table, i, &out);
    // Named in full, `shop::Item.serialize`: two modules' `Item`s are two functions.
    const virtual: diag.Source = try .init(arena, try std.fmt.allocPrint(arena, "{s}{s}>", .{ written_prefix, sig.name }), text);
    const src = try arena.create(diag.Source);
    src.* = file.src.*;
    src.name = virtual.name;
    src.text = virtual.text;
    src.line_starts = virtual.line_starts;
    out.src = src;
    out.typed = null;
    out.range_draws = &.{};
    out.drain_ranges = &.{};
    out.powers = &.{};
    out.counters = &.{};
    return out;
}

/// Each error or warning of `diags`, from `start`, in a function the compiler wrote: the
/// compiler's bug, so it is shown once a function, at its type, naming the function and the
/// line it wrote, and the way around it. Where the program has an error of its own, they
/// are left out: what was written may have failed from it, as from a type's name refused.
pub fn provenance(arena: Allocator, table: *const Table, diags: *diag.List, start: usize) !void {
    const all = diags.items.items[start..];
    const any = for (all) |d| {
        if (std.mem.startsWith(u8, d.file, written_prefix)) break true;
    } else false;
    if (!any) return;
    // An error in a body nothing reaches doesn't stop a development build, which would
    // then build what was written with its error.
    const own_error = for (diags.items.items) |d| {
        if (!d.warning and d.unreached == null and !std.mem.startsWith(u8, d.file, written_prefix)) break true;
    } else false;
    var kept: std.ArrayList(diag.Diagnostic) = .empty;
    var shown: std.ArrayList([]const u8) = .empty;
    for (all) |d| {
        if (!std.mem.startsWith(u8, d.file, written_prefix)) {
            try kept.append(arena, d);
            continue;
        }
        if (own_error) continue;
        const seen = for (shown.items) |x| {
            if (std.mem.eql(u8, x, d.file)) break true;
        } else false;
        if (seen) continue;
        try shown.append(arena, d.file);
        const full = d.file[written_prefix.len .. d.file.len - 1];
        const sig = for (table.allSigs()) |g| {
            if (g.written and std.mem.eql(u8, g.name, full)) break g;
        } else continue;
        const name = ownName(sig);
        const info = table.typeAt(sig.owner.?).*;
        const type_short = info.declared_name orelse ownName(info);
        const doc_target = if (sig.src.module.len > 0)
            try std.fmt.allocPrint(arena, "pkg:{s}::{s}.{s}", .{ sig.src.module, type_short, sig.short })
        else
            try std.fmt.allocPrint(arena, "pkg:{s}.{s}", .{ type_short, sig.short });
        var one: diag.List = .{ .arena = arena };
        try one.addDetail(sig.src, sig.name_start, "written-bug", try one.print("the compiler writes `{s}` from `{s}`'s marks, and the error is in what it wrote, not in this file", .{ name, ownName(info) }), try one.print(bug_report.report ++ " with this message and what `kova doc --src {s}` shows the compiler wrote; until it is fixed, declare `{s}` by hand, and the compiler writes none", .{ doc_target, name }), try one.print("  {s}:{d}:{d}: {s}\n    {s}\n", .{ d.file, d.line, d.col, d.message, d.line_text }));
        try kept.append(arena, one.items.items[0]);
    }
    diags.items.shrinkRetainingCapacity(start);
    try diags.items.appendSlice(diags.arena, kept.items);
}
