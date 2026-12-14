//! C function pointers declared in Kova (design/c-abi.md, Calling C). An `export fn` type,
//! such as `export fn(?AnyPtr, []u8)`, is interned in its module (`written`), as a C
//! function type is (`c_callbacks.fnType`). Its nullable form is `?export fn(…)`; its
//! C signature, by the `export fn` table, is its `C.CRecord.function`, so everything
//! `c_callbacks.zig` does with C's pointers it does with these: an `export fn` named where
//! one is taken, its value held as a `void *`, tested against `null`. Two written the same
//! are one type; a stored pointer can change types only when at least one is C's and
//! their C signatures match (`one`, `moves.coerce`). Two of C's typedefs with that
//! signature are one type (`c_callbacks.fnType`). An `export fn` passed here gets an entry
//! with the requested C ABI, which calls the underlying function (`entries`).
//!
//! `ptr::call(f, args…)` calls one (`call`): for an `export fn` type the arguments are those
//! of a call of the `export fn` it describes; for one of C's those of a `c::` call of that
//! signature (`c_borrow.zig`). Either is a C call (a raw pointer given with no `const` is a
//! change of its handle). Test a nullable `f` against `null` before calling. A pointer
//! with an `own` parameter, a handle result, `...` or another calling convention can
//! be stored and passed but not called.

const Infos = @import("tables.zig").Infos;
const allInfos = @import("tables.zig").allInfos;
const infoAt = @import("tables.zig").infoAt;
const DataModel = @import("../target.zig").Target.DataModel;
const std = @import("std");
const symbols = @import("../c_symbols.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const c_header = @import("../c_header.zig");
const Type = C.Type;
const CType = c_header.CType;
const FnType = c_header.FnType;
const Checker = @import("../checker.zig").Checker;
const report = @import("../checker.zig").report;
const Signature = @import("tables.zig").Signature;
const lastName = @import("tables.zig").lastName;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;
const typeNameIn = @import("types.zig").typeNameIn;
const exports = @import("exports.zig");
const c_callbacks = @import("c_callbacks.zig");
const c_borrow = @import("c_borrow.zig");
const c_names = @import("c_names.zig");
const stripParens = @import("helpers.zig").stripParens;

/// `text`, `export fn(…)` as written at `at`, whose function type is `f`: the `export fn` type,
/// `*` to it, made the first time; `.err` after an error in it, which is reported.
pub fn written(diags: *diag.List, src: *const diag.Source, ts: *Types, at: u32, text: []const u8, f: Type) !Type {
    const ft = ts.funcOf(f).?;
    const arena = ts.arena;
    const kinds = try arena.alloc(C.Export.Param, ft.params.len);
    const params = try arena.alloc(C.ExportFn.Param, ft.params.len);
    var ok = true;
    // Every error is reported at `at`: one type parameter's, for the type as a whole.
    var open = false;
    for (ft.params, ft.modes, kinds, params) |t, m, *k, *p| {
        p.* = .{ .type = t, .mode = m };
        if (!try allowed(diags, src, ts, at, text, t, &open)) {
            ok = false;
            continue;
        }
        k.* = kindOf(ts, m, t) orelse {
            ok = false;
            const mode: []const u8 = switch (m) {
                .borrow => "",
                .mut => "mut ",
                .own => "own ",
            };
            try report(diags, src, at, "export-type", try diags.print("an `export fn` type takes what an `export fn` takes, and C can't pass `{s}{s}`, in `{s}`", .{ mode, try typeNameIn(arena, ts.typeSlice(), t, src), text }), exports.what_c_passes ++ "; or a raw pointer, as `?AnyPtr` for a context C hands back");
            continue;
        };
    }
    var ret_kind: C.Export.Ret = .value;
    if (ft.ret) |r| {
        if (!try allowed(diags, src, ts, at, text, r, &open)) {
            ok = false;
        } else if (retKind(ts, r)) |k| {
            ret_kind = k;
        } else {
            ok = false;
            try report(diags, src, at, "export-type", try diags.print("an `export fn` type returns what an `export fn` returns, and C can't be given `{s}`, in `{s}`", .{ try typeNameIn(arena, ts.typeSlice(), r, src), text }), "return a number, a `bool`, an `export struct`, a struct or an enum of this package, which C gets a handle to, or nothing");
        }
    }
    if (!ok) return .err;
    // One for each set of types and modes: each function type is one.
    if (ts.made.get(.{ .export_fn = f })) |i| return ts.pointer(Type.ofNamed(i));
    // As another module's file names it; `typeNameIn` names it for each file.
    const shown = try std.fmt.allocPrint(arena, "export {s}", .{try typeNameIn(arena, ts.typeSlice(), f, null)});
    const sig = try signature(ts, params, kinds, ft.ret, ret_kind);
    const x = try arena.create(C.ExportFn);
    x.* = .{ .func = f, .params = params, .ret = ft.ret, .kinds = kinds, .ret_kind = ret_kind, .header = sig.spelling };
    const record = try arena.create(C.CRecord);
    record.* = .{
        .spelling = sig.spelling,
        .header = "",
        .size = 0,
        .alignment = 0,
        .natural_alignment = 0,
        .members = &.{},
        .unbuilt = "an `export fn` type points to a C function, which no value of the program is, and reading through one is",
        .pointer_shown = shown,
        .function = sig,
        .export_fn = x,
    };
    const i: u32 = @intCast(ts.typeSlice().len);
    try ts.appendType(.{ .name = shown, .src = src, .public = true, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .c_record = record });
    try ts.made.put(arena, .{ .export_fn = f }, i);
    return ts.pointer(Type.ofNamed(i));
}

/// Whether `t`, a parameter's or the result's type of `text`, written at `at`, may stand in
/// an `export fn` type: not a type parameter, nor a capability. Reports it if not, a type
/// parameter only while `open` is false, which it then sets: `export fn(own T) T` gets one.
fn allowed(diags: *diag.List, src: *const diag.Source, ts: *Types, at: u32, text: []const u8, t: Type, open: *bool) !bool {
    if (t == .err) return false;
    if (ts.capabilityIn(t) != null) {
        try report(diags, src, at, "export-type", try diags.print("`{s}` stands in no `export fn` type, `{s}`: C's call through a pointer gives no `io`, so a function C calls back does no I/O", .{ try typeNameIn(ts.arena, ts.typeSlice(), t, src), text }), "remove it; the callback records what it is given in its context, and its caller does the I/O after the `c::` call returns");
        return false;
    }
    const i = t.base().namedIndex() orelse return true;
    const info = ts.typeAt(i).*;
    if (!info.open and !info.param) return true;
    if (open.*) return false;
    open.* = true;
    try report(diags, src, at, "export-type", try diags.print("an `export fn` type is the type of a C function pointer, whose types C fixes, and `{s}` holds a type parameter, in `{s}`", .{ try typeNameIn(ts.arena, ts.typeSlice(), t, src), text }), "name the type C passes, as `?AnyPtr` for a context it hands back");
    return false;
}

/// How C passes a parameter of type `t` in mode `m` of an `export fn` type, as an `export
/// fn`'s entry takes it (`exports.paramKind`); null for one C can't pass.
fn kindOf(ts: *const Types, m: C.Mode, t: Type) ?C.Export.Param {
    const items = ts.typeSlice();
    if (exports.optionalHandle(items, t) != null) {
        if (t.isOptional() and m == .mut) return null;
        return .{ .at = undefined, .kind = .handle, .mode = m, .optional = t.isOptional() };
    }
    if (m == .own) return null;
    if (ts.pointee(if (t.isOptional() and t.depth() == 1) t.item() else t) != null) {
        if (m == .mut) return null;
        return .{ .at = undefined, .kind = .raw, .optional = t.isOptional() };
    }
    if (exports.scalar(t) or exports.exportStruct(ts, t)) return .{ .at = undefined, .kind = if (m == .mut) .pointer else .value };
    if (t == .string) return if (m == .mut) null else .{ .at = undefined, .kind = .string };
    if (ts.sliceItem(t)) |item| if (exports.scalar(item)) return .{ .at = undefined, .kind = if (m == .mut) .mut_slice else .slice, .item = item };
    return null;
}

/// How C is given a result of type `r` of an `export fn` type; null for one it can't be.
fn retKind(ts: *const Types, r: Type) ?C.Export.Ret {
    if (exports.scalar(r) or exports.exportStruct(ts, r)) return .value;
    if (exports.optionalHandle(ts.typeSlice(), r) != null) return if (r.isOptional()) .optional else .handle;
    return null;
}

/// C's type `ct` and how the header writes it, `text`.
const Typed = struct { ct: CType, text: []const u8 };

/// The C signature of an `export fn` type of `params`, passed as `kinds`, and result `ret`,
/// given as `ret_kind`, by the `export fn` table: one of our types is a record of
/// `marker`'s name, which no C type has.
fn signature(ts: *Types, params: []const C.ExportFn.Param, kinds: []const C.Export.Param, ret: ?Type, ret_kind: C.Export.Ret) !*const FnType {
    const arena = ts.arena;
    var cts: std.ArrayList(CType) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    const size: CType = .{ .int = abiInt(.usize, ts.target.cDataModel()) };
    var primitive_abi = true;
    for (params, kinds) |p, k| {
        const t = p.type;
        const typed: Typed = switch (k.kind) {
            .value => try valueOf(ts, t),
            .pointer => try pointerTo(arena, try valueOf(ts, t), false),
            // The target's plain `char`: unsigned on arm64 Linux.
            .string => try pointerTo(arena, .{ .ct = .{ .int = .{ .bits = 8, .signed = ts.target.cDataModel().char_signed, .rank = .byte, .char = true } }, .text = "char" }, true),
            .slice, .mut_slice => try pointerTo(arena, try valueOf(ts, k.item), k.kind == .slice),
            .handle => try pointerTo(arena, try valueOf(ts, t.base()), k.mode == .borrow),
            .raw => try valueOf(ts, if (k.optional) t.item() else t),
        };
        primitive_abi = primitive_abi and primitiveExportAbi(ts.typeSlice(), typed.ct, t);
        try cts.append(arena, typed.ct);
        try texts.append(arena, typed.text);
        if (k.kind == .string or k.kind == .slice or k.kind == .mut_slice) {
            try cts.append(arena, size);
            try texts.append(arena, "size_t");
        }
    }
    const result: Typed = if (ret) |r| switch (ret_kind) {
        .value => try valueOf(ts, r),
        .handle, .optional => try pointerTo(arena, try valueOf(ts, r.base()), false),
    } else .{ .ct = .void, .text = "void" };
    var spelling: std.ArrayList(u8) = .empty;
    try spelling.print(arena, "{s}{s}(*)(", .{ result.text, if (std.mem.endsWith(u8, result.text, "*")) "" else " " });
    for (texts.items, 0..) |x, k| try spelling.print(arena, "{s}{s}", .{ if (k == 0) "" else ", ", x });
    if (texts.items.len == 0) try spelling.appendSlice(arena, "void");
    try spelling.append(arena, ')');
    const names = try arena.alloc([]const u8, cts.items.len);
    @memset(names, "");
    const out = try arena.create(FnType);
    out.* = .{
        .params = cts.items,
        .result = result.ct,
        .c_params = texts.items,
        .c_result = result.text,
        .names = names,
        .variadic = false,
        .spelling = spelling.items,
        .declarator = "",
        .primitive_abi = primitive_abi and primitiveExportAbi(ts.typeSlice(), result.ct, ret orelse .void),
    };
    return out;
}

/// The export ABI types a callback parameter only when it is itself an `export fn`
/// type. The generated header restates record tags and other pointees.
fn primitiveExportAbi(types: Infos, ct: CType, t: Type) bool {
    if (ct == .pointer and ct.pointer.to.* == .function) {
        return ours(types, t) != null and ct.pointer.to.function.primitive_abi;
    }
    var leaf = ct;
    while (leaf == .pointer) leaf = leaf.pointer.to.*;
    return switch (leaf) {
        .void, .bool, .int, .float => true,
        else => false,
    };
}

/// `to` behind a pointer, `const` where `read_only`.
fn pointerTo(arena: Allocator, to: Typed, read_only: bool) !Typed {
    const p = try arena.create(CType);
    p.* = to.ct;
    return .{ .ct = .{ .pointer = .{ .to = p, .@"const" = read_only, .to_c = to.text } }, .text = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ if (read_only) "const " else "", to.text, if (std.mem.endsWith(u8, to.text, "*")) "*" else " *" }) };
}

/// `t` as C has a value of it, by the first table: a number, `bool`, `void`, a C struct by
/// its spelling, one of our types a record of `marker`'s name, and a raw pointer one to
/// what it points to; a function pointer's type its function.
fn valueOf(ts: *Types, t: Type) !Typed {
    const arena = ts.arena;
    switch (t) {
        .void => return .{ .ct = .void, .text = "void" },
        .bool => return .{ .ct = .bool, .text = "bool" },
        .f32 => return .{ .ct = .{ .float = 32 }, .text = "float" },
        .f64 => return .{ .ct = .{ .float = 64 }, .text = "double" },
        else => {},
    }
    if (t.isInt()) return .{ .ct = .{ .int = abiInt(t, ts.target.cDataModel()) }, .text = intText(t) };
    const i = t.namedIndex().?;
    const info = ts.typeAt(i).*;
    if (info.pointer) {
        const to = info.args[0];
        if (to.namedIndex()) |k| if (ts.typeAt(k).c_record) |r| if (r.function) |f| {
            const p = try arena.create(CType);
            p.* = .{ .function = f };
            return .{ .ct = .{ .pointer = .{ .to = p, .@"const" = false, .to_c = f.spelling } }, .text = if (r.export_fn) |x| x.header else f.spelling };
        };
        return pointerTo(arena, try valueOf(ts, if (to.isOptional()) to.item() else to), false);
    }
    if (info.c_record) |r| return .{ .ct = .{ .record = r.spelling }, .text = r.spelling };
    return .{ .ct = .{ .record = try marker(arena, i) }, .text = lastName(info.name) };
}

/// The record name a C signature gives type `i` of ours: no C type has a `\x02`.
fn marker(arena: Allocator, i: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "\x02{d}", .{i});
}

/// The type of ours `spelling`, a record's, stands for, by index; null for a C struct's.
pub fn markedType(spelling: []const u8) ?u32 {
    if (spelling.len < 2 or spelling[0] != 2) return null;
    return std.fmt.parseInt(u32, spelling[1..], 10) catch null;
}

fn abiInt(t: Type, model: DataModel) CType.Int {
    const bits = t.bits();
    return .{ .bits = bits, .signed = t.isSigned(), .rank = CType.Int.abiRank(bits, t == .usize or t == .isize, model).?, .size = t == .usize };
}

fn intText(t: Type) []const u8 {
    return switch (t) {
        .u8 => "uint8_t",
        .u16 => "uint16_t",
        .u32 => "uint32_t",
        .u64 => "uint64_t",
        .usize => "size_t",
        .i8 => "int8_t",
        .i16 => "int16_t",
        .i32 => "int32_t",
        .i64 => "int64_t",
        else => "ptrdiff_t",
    };
}

/// Whether C function types `a` and `b` are one, as C says two are (C11 6.7.6.3): each
/// parameter's type and the result's alike, typedefs read through, with `...` and the
/// calling convention; `const` on a parameter itself is no part of it. Two such typedefs
/// are one type (`c_callbacks.fnType`).
pub fn one(a: *const FnType, b: *const FnType) bool {
    return signatureMismatch(a, b, false) == null;
}

pub const Mismatch = union(enum) { signature, parameter: usize, result };

/// The first mismatch between two C signatures. Only a named import's adapter can
/// convert an integer by value or pass `char *` as a byte pointer. A callback passes
/// through unchanged, so its whole signature is compared by `one`.
pub fn signatureMismatch(a: *const FnType, b: *const FnType, adapt: bool) ?Mismatch {
    if (a == b) return null;
    if (a.variadic != b.variadic or a.convention != b.convention or a.params.len != b.params.len) return .signature;
    for (a.params, b.params, 0..) |x, y, k| {
        if (!sameType(x, y, true, adapt)) return .{ .parameter = k };
    }
    return if (sameType(a.result, b.result, true, adapt)) null else .result;
}

/// A named import can keep its address if no native types need converting and the
/// export ABI uses those exact primitive types and pointer qualifiers.
pub fn exactAbi(abi: *const FnType, native: *const FnType) bool {
    return abi.primitive_abi and native.primitive_abi and one(abi, native);
}

fn sameType(a: CType, b: CType, top: bool, adapt: bool) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .void, .bool => true,
        .int => |x| sameInt(x, b.int, top, adapt),
        .float => |x| x == b.float,
        .pointer => |x| x.@"const" == b.pointer.@"const" and sameType(x.to.*, b.pointer.to.*, false, adapt),
        .record => |x| std.mem.eql(u8, x, b.record),
        // Function pointers pass through unchanged, even in an adapter.
        .function => |x| one(x, b.function),
        .array => |x| x.len == b.array.len and sameType(x.item.*, b.array.item.*, false, adapt),
        .unsupported => false,
    };
}

fn sameInt(a: CType.Int, b: CType.Int, top: bool, adapt: bool) bool {
    if (a.bits != b.bits) return false;
    if (adapt and !top and (a.char or b.char)) return true;
    return a.signed == b.signed and a.char == b.char and (a.rank == b.rank or (adapt and top));
}

/// The `export fn` type `t`, `*` or `?*` to one; null for any other type, one of C's
/// included.
pub fn ours(types: Infos, t: Type) ?*const C.ExportFn {
    const p = if (t.isOptional() and t.depth() == 1) t.item() else t;
    const i = p.namedIndex() orelse return null;
    if (!infoAt(types, i).pointer or infoAt(types, i).generic == i) return null;
    const k = infoAt(types, i).args[0].namedIndex() orelse return null;
    const r = infoAt(types, k).c_record orelse return null;
    return r.export_fn;
}

/// Two different Kova callback signatures, ignoring whether the pointer itself may be null.
/// Each `written` signature is interned with its parameter types and modes and return type.
pub fn distinctExports(types: Infos, a: Type, b: Type) bool {
    return a.base() != b.base() and ours(types, a) != null and ours(types, b) != null;
}

/// The `export fn` type whose C signature is `ft`, of ours; null for one of C's.
pub fn oursOf(types: Infos, ft: *const FnType) ?*const C.ExportFn {
    for (allInfos(types)) |rows| for (rows) |info| if (info.c_record) |r| if (r.function == ft) return r.export_fn;
    return null;
}

/// The `export fn` type of C's function type `ft`, as written: `?export fn(?AnyPtr, []u8)`
/// for `void (*)(void *, const uint8_t *, size_t)`, a pointer to a number followed by a
/// `size_t` a slice, `const char *` so a `String`; null where none has its signature.
pub fn writtenFor(arena: Allocator, ft: *const FnType, model: DataModel) !?[]const u8 {
    if (ft.variadic or ft.convention) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "?export fn(");
    var k: usize = 0;
    var n: usize = 0;
    while (k < ft.params.len) : (n += 1) {
        const p = ft.params[k];
        if (n > 0) try out.appendSlice(arena, ", ");
        const counted = k + 1 < ft.params.len and ft.params[k + 1] == .int and
            ft.params[k + 1].int.size and sameInt(ft.params[k + 1].int, abiInt(.usize, model), true, false);
        if (p == .pointer and counted and p.pointer.to.* != .void) {
            const to = p.pointer.to.*;
            if (to == .int and to.int.char and p.pointer.@"const") {
                try out.appendSlice(arena, "String");
            } else {
                const item = numberText(to, model) orelse return null;
                try out.print(arena, "{s}[]{s}", .{ if (p.pointer.@"const") "" else "mut ", item });
            }
            k += 2;
            continue;
        }
        try out.appendSlice(arena, try paramText(arena, p, model) orelse return null);
        k += 1;
    }
    try out.append(arena, ')');
    if (ft.result != .void) try out.print(arena, " {s}", .{numberText(ft.result, model) orelse return null});
    return out.items;
}

/// C's parameter type `p` as an `export fn` type writes it: a number, `?AnyPtr` for a
/// `void *`, `?Ptr<T>` for a pointer to a number C may write, `?export fn(…)` for a function
/// pointer; null for one with no form there (a `const` pointer with no length: a raw
/// pointer can't say read-only).
fn paramText(arena: Allocator, p: CType, model: DataModel) error{OutOfMemory}!?[]const u8 {
    if (numberText(p, model)) |n| return n;
    if (p != .pointer or p.pointer.@"const") return null;
    return switch (p.pointer.to.*) {
        .void => "?AnyPtr",
        .function => |f| try writtenFor(arena, f, model),
        else => |to| if (numberText(to, model)) |n| try std.fmt.allocPrint(arena, "?Ptr<{s}>", .{n}) else null,
    };
}

/// A number or `bool` C passes by value, as written here: C's `char` has none.
fn numberText(ct: CType, model: DataModel) ?[]const u8 {
    return switch (ct) {
        .bool => "bool",
        .float => |b| if (b == 32) "f32" else "f64",
        .int => |n| int: {
            const t = c_names.typeOf(ct) orelse break :int null;
            break :int if (sameInt(n, abiInt(t, model), true, false)) @tagName(t) else null;
        },
        else => null,
    };
}

/// Whether the declaration has the same Kova signature as `x`. Compare types,
/// nullability and modes even when their C ABI signatures would be identical.
pub fn matchesNamed(sig: Signature, x: *const C.ExportFn) bool {
    if (sig.ret != x.ret or sig.params.len != x.params.len) return false;
    for (sig.params, x.params) |p, q| {
        const mode: C.Mode = if (p.mut) .mut else if (p.own) .own else .borrow;
        if (p.type != q.type or mode != q.mode) return false;
    }
    return true;
}

/// The header of an `export fn` named `name` that C calls through `x`, an `export fn` type,
/// its parameters `a`, `b`, …: `export fn on_full(a: ?AnyPtr, b: []u8)`.
pub fn exportHeader(c: *Checker, x: *const C.ExportFn, name: []const u8, params: ?[]const ast.Param) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "export fn {s}(", .{name});
    for (x.params, 0..) |p, k| {
        const pname = if (params) |ps| (if (k < ps.len) ps[k].name.text else "_") else "abcdefghijklmnopqrstuvwxyz"[@min(k, 25)..][0..1];
        const mode: []const u8 = switch (p.mode) {
            .borrow => "",
            .mut => "mut ",
            .own => "own ",
        };
        try out.print(c.arena, "{s}{s}: {s}{s}", .{ if (k == 0) "" else ", ", pname, mode, try c.tn(p.type) });
    }
    try out.append(c.arena, ')');
    if (x.ret) |r| try out.print(c.arena, " {s}", .{try c.tn(r)});
    return out.items;
}

/// The adapter of `export fn` `i` for `want`'s C function type. The module,
/// declaration and type determine its symbol, not the order a program reaches them.
pub fn entryOf(c: *Checker, i: u32, want: Type) ![]const u8 {
    const t = if (want.isOptional()) want.item() else want;
    const list = &c.table.list.fn_entries;
    for (list.items) |x| if (x.target == .kova and x.target.kova == i and x.type == t) return x.symbol;
    const sig = c.table.sigAt(i).*;
    const tables = @import("tables.zig");
    const arena = c.table.list.arena;
    const module = try tables.cModule(arena, sig.src.module);
    const ty = try adapterTypeName(c.table.list, t.namedIndex().?);
    const symbol = try std.fmt.allocPrint(arena, "{f}", .{symbols.name(.cb_entry_, .{ module, sig.short, ty })});
    try list.append(c.table.list.bookAllocator(), .{ .target = .{ .kova = i }, .type = t, .symbol = symbol });
    return symbol;
}

/// Declare an exact import with its export signature: the usual C-call declaration
/// erases pointers. Otherwise call by name in the side file, where `c.h` is visible.
pub fn importedEntry(c: *Checker, h: *c_header.Header, native: []const u8, name: []const u8, ft: *const FnType, want: Type, exact_symbol: ?[]const u8) ![]const u8 {
    const t = if (want.isOptional()) want.item() else want;
    const list = &c.table.list.fn_entries;
    for (list.items) |x| {
        const imported = switch (x.target) {
            .imported => |adapter| adapter.name,
            .extern_alias => |alias| alias.name,
            .kova => continue,
        };
        if (x.type == t and std.mem.eql(u8, imported, name)) return x.symbol;
    }
    const ty = try adapterTypeName(c.table.list, t.namedIndex().?);
    const symbol = try c.print("{f}", .{symbols.name(.cb_import_, .{ name, ty })});
    const target: C.FnEntry.Target = if (exact_symbol) |alias|
        .{ .extern_alias = .{ .name = name, .symbol = alias } }
    else
        .{ .imported = .{ .name = name, .bridge = try @import("c_names.zig").pointerBridge(c, h, ft, native) } };
    try list.append(c.table.list.bookAllocator(), .{ .target = target, .type = t, .symbol = symbol });
    return symbol;
}

/// The part of an adapter's symbol that names its function type `i` (`entryOf`,
/// `importedEntry`). Only these private link names spell a type so; native code keys a type
/// by its checked identity and shows it by its written name. A type is its name, or for
/// an instance of a generic type, the generic type's name, then the count of its type
/// arguments and each (see `adapterSuffix`), as `Pair_2_u32_string`. No type's name has a
/// `_`, so no two meet.
fn adapterTypeName(ts: *Types, i: u32) error{OutOfMemory}![]const u8 {
    const arena = ts.arena;
    const types = ts.typeSlice();
    const info = infoAt(types, i).*;
    // A C struct is `c`, a hash of what it is, then C's name for it, as
    // `c5f0e…_struct_stat`: the hash, of its package and `c.h` and its spelling, and of an
    // `export fn` type its types, tells two packages' structs of one name apart. Of what it
    // is, not of its place among the build's types, nor of where the package sits on disk:
    // one package builds to the same names wherever it is.
    if (info.c_record) |r| {
        var h: std.hash.Wyhash = .init(0);
        if (info.identity_header) |header| {
            h.update(header.package);
            h.update(&.{0});
            h.update(header.name);
        }
        h.update(&.{0});
        h.update(r.spelling);
        if (r.export_fn) |x| {
            for (x.params) |p| {
                h.update(&.{ 0, @as(u8, @backingInt(p.mode)) });
                h.update(try adapterSuffix(ts, p.type));
            }
            if (x.ret) |t| {
                h.update(&.{1});
                h.update(try adapterSuffix(ts, t));
            }
        }
        const k = h.final();
        // A C function's type, `c…_fn`: its spelling is no name.
        if (r.function != null) return std.fmt.allocPrint(arena, "c{x:0>16}_fn", .{k});
        // One with no name of its own is named after its holder's field, `struct in6_addr.__in6_u`.
        const name = try arena.dupe(u8, r.spelling);
        std.mem.replaceScalar(u8, name, ' ', '_');
        std.mem.replaceScalar(u8, name, '.', '_');
        return std.fmt.allocPrint(arena, "c{x:0>16}_{s}", .{ k, name });
    }
    // A raw pointer is `ptr_`, then what it points to: no type's name starts lowercase.
    if (info.pointer) return std.fmt.allocPrint(arena, "ptr_{s}", .{if (info.generic == i) "T" else try adapterSuffix(ts, info.args[0])});
    // A function type is `fn_`, a letter for the mode of each parameter, `r` when it
    // returns a value, then the count of its types and each, as `fn_bbr_3_u32_u32_bool`.
    if (info.func) |f| {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "fn_");
        for (f.modes) |m| try out.append(arena, switch (m) {
            .borrow => 'b',
            .mut => 'm',
            .own => 'o',
        });
        if (f.ret) try out.append(arena, 'r');
        if (info.generic == i) return out.items;
        try out.print(arena, "_{d}", .{info.args.len});
        for (info.args) |a| try out.print(arena, "_{s}", .{try adapterSuffix(ts, a)});
        return out.items;
    }
    // An array is `arr`, its length, then the count of its types and each, as `arr4_1_u8`.
    if (info.array) |n| {
        if (info.generic == i) return std.fmt.allocPrint(arena, "arr{d}", .{n});
        return std.fmt.allocPrint(arena, "arr{d}_1_{s}", .{ n, try adapterSuffix(ts, info.args[0]) });
    }
    // A type of `std` is `std_`, then its name, as `std_List`.
    const own = try declaredCName(arena, info);
    const g = info.generic orelse return own;
    if (g == i) return own;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}_{d}", .{ try declaredCName(arena, infoAt(types, g).*), info.args.len });
    for (info.args) |a| try out.print(arena, "_{s}", .{try adapterSuffix(ts, a)});
    return out.items;
}

/// The C name of struct, enum or interface `info`, as its declaration names it: `std_`
/// before a type of `std`, as `std_List`, and the path of its module before one of a
/// module other than the package's root, as `8wordfreq4text__Word` (see `tables.cModule`).
fn declaredCName(arena: Allocator, info: TypeInfo) ![]const u8 {
    if (std.mem.startsWith(u8, info.name, "std::")) return std.fmt.allocPrint(arena, "std_{s}", .{info.name[5..]});
    if (std.mem.indexOf(u8, info.name, "::") == null) return info.name;
    return std.fmt.allocPrint(arena, "{s}__{s}", .{ try @import("tables.zig").cModule(arena, info.src.module), lastName(info.name) });
}

test "a C struct's name is of its package and header, not of where they sit on disk" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = try diag.Source.init(arena.allocator(), "main.kova", "");
    const table: c_header.Table = .{ .target = @import("../host/target.zig").target };
    var ts: Types = .{ .arena = arena.allocator(), .diags = undefined, .target = @import("../host/target.zig").target, .fns_ready = true };
    const places = [_]struct { package: []const u8, path: []const u8 }{
        .{ .package = "p", .path = "/one/p/c.h" },
        .{ .package = "p", .path = "/two/p-copy/c.h" },
        .{ .package = "q", .path = "/one/p/c.h" },
    };
    var names: [places.len][]const u8 = undefined;
    for (places, &names, 0..) |place, *name, i| {
        const record = try arena.allocator().create(C.CRecord);
        record.* = .{ .spelling = "struct counter", .header = place.path, .size = 4, .alignment = 4, .natural_alignment = 4, .members = &.{} };
        try ts.appendType(.{ .name = "c::struct_counter", .src = &src, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .c_record = record, .identity_header = .{ .package = place.package, .name = "c.h", .table = &table } });
        name.* = try adapterTypeName(&ts, @intCast(i));
    }
    try std.testing.expectEqualStrings(names[0], names[1]);
    try std.testing.expect(!std.mem.eql(u8, names[0], names[2]));
    try std.testing.expect(std.mem.endsWith(u8, names[0], "_struct_counter"));
}

/// The part of an adapter's symbol that names type `t`: `u32`, a struct's or an enum's
/// `adapterTypeName`, `o1_u8` for `?u8`, and `r_u8_E` for `u8!E`.
fn adapterSuffix(ts: *Types, t: Type) error{OutOfMemory}![]const u8 {
    const b = t.base();
    const rest = if (b.namedIndex()) |i|
        try adapterTypeName(ts, i)
    else if (b.isUnion())
        try std.fmt.allocPrint(ts.arena, "r_{s}_{s}", .{ try adapterSuffix(ts, b.unionValue()), try adapterTypeName(ts, b.unionError().namedIndex().?) })
    else
        @tagName(b);
    if (!t.isOptional()) return rest;
    return std.fmt.allocPrint(ts.arena, "o{d}_{s}", .{ t.depth(), rest });
}

/// Each named function given an entry of an `export fn` type, with the C the program
/// gives the type (`C.FnEntry`).
pub fn entries(arena: Allocator, ts: *const Types) ![]const C.FnEntry {
    const out = try arena.alloc(C.FnEntry, ts.fn_entries.items.len);
    for (out, ts.fn_entries.items) |*o, x| {
        o.* = .{ .target = x.target, .symbol = x.symbol, .type = ours(ts.typeSlice(), x.type).? };
    }
    return out;
}

/// `ptr::call(f, args…)`, `e` (see the file's header).
/// `alone` on its line, a result is dropped.
pub fn call(c: *Checker, e: *const ast.Expr, alone: bool) !*C.Expr {
    const args = e.kind.path_call.args;
    if (args.len == 0) {
        try c.report(e.start, "argument-count", "`ptr::call` takes the function pointer, then the arguments it is called with", "write `ptr::call(f, …)`");
        return c.err_expr;
    }
    const f = args[0];
    const rest = args[1..];
    const x = c.source(stripParens(f));
    const fv = try c.exprInPlace(f, null);
    if (fv.type == .err) {
        try c_callbacks.argsAlone(c, rest);
        return c.err_expr;
    }
    const types = c.table.types();
    const ft = c_callbacks.cFunction(types, fv.type) orelse {
        try c_callbacks.argsAlone(c, rest);
        const fix = if (c.table.list.funcOf(fv.type) != null)
            try c.print("a function value is called by its name: `{s}({s})`", .{ x, try argsText(c, rest) })
        else
            "give it a C function pointer: a value of an `export fn` type, or of a typedef of `c.h` of one";
        try c.report(f.start, "type-mismatch", try c.print("`ptr::call` calls a C function pointer, and `{s}` is {f}", .{ x, diag.an(try c.tn(fv.type)) }), fix);
        return c.err_expr;
    };
    if (fv.type.isOptional()) {
        try c_callbacks.argsAlone(c, rest);
        if (try c.notNarrowed(f, fv.type)) return c.err_expr;
        try c.report(f.start, "optional-use", try c.print("`{s}` is `{s}`, which may be null, and `ptr::call` jumps to the address it holds", .{ x, try c.tn(fv.type) }), try c.print("test it first, `if {s} != null {{ … }}`, and call `ptr::call` inside", .{x}));
        return c.err_expr;
    }
    const shown = try c.tn(fv.type);
    if (ft.variadic or ft.convention) {
        try c_callbacks.argsAlone(c, rest);
        try c.report(e.start, "not-built", try c.print("`{s}` is `{s}`, which {s}, and calling one is not in the first version", .{ x, shown, if (ft.variadic) "takes more arguments after `...`" else "C calls by another calling convention" }), "pass it to the C function that calls it; or add to `c.h` a `static inline` function that calls it with the arguments this call passes, and call that");
        return c.err_expr;
    }
    const called = if (ours(types, fv.type)) |ef| try callOurs(c, e, fv, ef, x, shown, rest) else try callC(c, e, fv, ft, x, alone, rest);
    if (called.kind == .c_pointer_call) c.foreignCall(e.start, null);
    return called;
}

/// The arguments `rest` as written, joined: `a, b`.
fn argsText(c: *Checker, rest: []const *ast.Expr) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rest, 0..) |a, k| try out.print(c.arena, "{s}{s}", .{ if (k == 0) "" else ", ", c.source(a) });
    return out.items;
}

/// `ptr::call(f, rest…)`, `e`, `f` of `export fn` type `ef`, written `x`, shown `shown`: the
/// arguments of a call of the `export fn` it describes.
fn callOurs(c: *Checker, e: *const ast.Expr, fv: *C.Expr, ef: *const C.ExportFn, x: []const u8, shown: []const u8, rest: []const *ast.Expr) !*C.Expr {
    for (ef.params) |p| if (p.mode == .own) {
        try c_callbacks.argsAlone(c, rest);
        try c.report(e.start, "not-built", try c.print("`{s}` is `{s}`, which takes a value with `own`, and calling one is not in the first version: C would free what it is given", .{ x, shown }), "pass it to the C function that calls it");
        return c.err_expr;
    };
    if (ef.ret_kind != .value) {
        try c_callbacks.argsAlone(c, rest);
        try c.report(e.start, "not-built", try c.print("`{s}` is `{s}`, which returns a handle, and calling one is not in the first version", .{ x, shown }), "pass it to the C function that calls it");
        return c.err_expr;
    }
    if (rest.len != ef.params.len) {
        try c_callbacks.argsAlone(c, rest);
        var example: std.ArrayList(u8) = .empty;
        for (ef.params) |p| try example.print(c.arena, ", {s}…", .{if (p.mode == .mut) "mut " else ""});
        try c.report(e.start, "argument-count", try c.print("`{s}` is `{s}`, which takes {d} value{s}, and is given {d}", .{ x, shown, ef.params.len, if (ef.params.len == 1) "" else "s", rest.len }), try c.print("write `ptr::call({s}{s})`", .{ x, example.items }));
        return c.err_expr;
    }
    // Checked as a call of a function of that type, whose value stands for `f`.
    const modes = try c.arena.alloc(C.Mode, ef.params.len);
    const fargs = try c.arena.alloc(Type, ef.params.len + @intFromBool(ef.ret != null));
    const params = try c.arena.alloc(Signature.Param, ef.params.len);
    for (ef.params, modes, fargs[0..ef.params.len], params) |p, *m, *a, *sp| {
        m.* = p.mode;
        a.* = p.type;
        sp.* = .{ .name = "_", .type = p.type, .mut = p.mode == .mut, .own = false };
    }
    if (ef.ret) |r| fargs[ef.params.len] = r;
    const fty = try c.table.list.function(.{ .modes = modes, .ret = ef.ret != null }, fargs);
    const sig: Signature = .{ .name = x, .short = x, .owner = null, .owner_text = null, .on_value = false, .src = c.src, .name_start = e.start, .line = 0, .in_test_file = c.file.is_test_file, .params = params, .ret = ef.ret };
    // A raw pointer is given as it is, a handle's in place (design/c-abi.md, A C handle).
    for (rest, ef.kinds) |a, k| if (k.kind == .raw) try c.pointers.in_place.append(c.arena, stripParens(a));
    const checked = try c.checkArgsOf(&sig, .{ .value = try c.new(fty, fv.kind) }, e, null, null, rest, try c.arena.alloc(?Type, 0));
    for (rest, ef.kinds) |_, k| if (k.kind == .raw) {
        _ = c.pointers.in_place.pop();
    };
    const got = checked orelse return c.err_expr;
    const out = try c.arena.alloc(C.CArg, rest.len);
    for (got.args, ef.kinds, rest, out, 0..) |v, k, a, *o, n| {
        o.* = switch (k.kind) {
            .value, .pointer => .{ .value = v },
            .string, .slice, .mut_slice => .{ .counted = .{ .value = v, .by_ref = k.kind == .mut_slice } },
            .handle => if (k.mode == .borrow) .{ .context = v } else .{ .value = v },
            .raw => raw: {
                // No raw pointer here says C only reads what it points to.
                if (!try c.cChanges(a, v, try c.print("`{s}` takes `{s}` for its {s} value, a C pointer with no `const`: C may change what `{s}` points to", .{ x, try c.tn(ef.params[n].type), c_borrow.ordinal(n), c.source(stripParens(a)) }))) return c.err_expr;
                break :raw .{ .pointer = v };
            },
        };
    }
    return c.new(ef.ret orelse .void, .{ .c_pointer_call = .{ .through = fv, .target = .{ .export_fn = ef }, .args = out } });
}

/// `ptr::call(f, rest…)`, `e`, `f` of C's function type `ft`, written `x`: the arguments of
/// a `c::` call of that signature.
fn callC(c: *Checker, e: *const ast.Expr, fv: *C.Expr, ft: *const FnType, x: []const u8, alone: bool, rest: []const *ast.Expr) !*C.Expr {
    const h = c.file.c orelse {
        try c_callbacks.argsAlone(c, rest);
        try c.file.missingImport(c.diags, c.src, e.start, try c.print("`ptr::call` of `{s}`, C's function pointer, is a call of C's, whose types `c.h` gives, and `c` is not imported in this file", .{x}), null);
        return c.err_expr;
    };
    if (rest.len != ft.params.len) {
        try c_callbacks.argsAlone(c, rest);
        try c.report(e.start, "argument-count", try c.print("`{s}` is `{s}`, which takes {d} value{s}, and is given {d}", .{ x, ft.spelling, ft.params.len, if (ft.params.len == 1) "" else "s", rest.len }), try c.print("pass {d} value{s} after `{s}`, as C declares it", .{ ft.params.len, if (ft.params.len == 1) "" else "s", x }));
        return c.err_expr;
    }
    const f: c_header.Function = .{ .params = ft.params, .result = ft.result, .c_params = ft.c_params, .c_result = ft.c_result, .variadic = false, .old_style = false, .defined = false, .symbol = "", .c_type = ft.spelling, .type = ft, .at = undefined };
    const checked = try @import("c_names.zig").pointerCall(c, e, h, x, f, rest, alone) orelse return c.err_expr;
    const symbol = try @import("c_names.zig").pointerBridge(c, h, ft, null);
    return c.new(checked.ret, .{ .c_pointer_call = .{ .through = fv, .target = .{ .side = symbol }, .args = checked.args } });
}
