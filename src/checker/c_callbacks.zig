//! Check C function pointer types and callbacks passed to C.
//! A function's type of `c.h` is a type of the module, made
//! the first time a pointer to it is named (`fnType`), as a C struct that isn't built: only a
//! pointer reaches it, `?*` to it is C's function pointer, held as a `void *`, null included,
//! named by its typedef, `c::cmp_fn`, or with none, as C writes it. It is plain data, tested
//! against `null` and not otherwise compared. Where one is taken (`value`) goes the name of an
//! `export fn` whose C signature matches (`mismatch`), the name of a `c::` function of that
//! type (`c_names.zig`), `null`, or a value of the type; among a variadic call's arguments, a
//! name written with its type, `c::curl_write_callback(on_write)`. A plain function, an
//! anonymous one or a function value there is an error whose fix is the `export fn` to
//! declare. An `export fn` passed is given an entry of C's exact type, which the header's
//! `callbacks` list and the image defines (`core/plan.zig`, `cEntry`). A context of ours C borrows as a
//! `void *` beside it is `c_borrow.zig`'s (`contextTaker`). The `export fn` type, and calling one
//! with `ptr::call`, are `fn_pointers.zig`'s; `f(args)` is `pointer-call` (`pointerCall`).

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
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
const DataModel = @import("../target.zig").Target.DataModel;
const Checker = @import("../checker.zig").Checker;
const Signature = @import("tables.zig").Signature;
const lastName = @import("tables.zig").lastName;
const ofDep = @import("tables.zig").ofDep;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;
const stripParens = @import("helpers.zig").stripParens;
const optionalHandle = @import("exports.zig").optionalHandle;
const pointerHere = @import("c_names.zig").pointerHere;
const typeOf = @import("c_names.zig").typeOf;
const fn_pointers = @import("fn_pointers.zig");

/// The type of C function type `ft` of header `h`, named in `src`: made the first time, one
/// for each spelling, as a C struct that isn't built, whose `?*` is the function pointer
/// (see the file's header).
pub fn fnType(ts: *Types, h: *c_header.Header, ft: *const FnType, src: *const diag.Source) error{OutOfMemory}!Type {
    // Two that C says are one are one (`fn_pointers.one`).
    for (ts.c_fns.items) |i| {
        const r = ts.typeAt(i).c_record.?;
        if (std.mem.eql(u8, r.header, h.path) and fn_pointers.one(r.function.?, ft)) return Type.ofNamed(i);
    }
    const arena = ts.arena;
    const shown = try shownName(arena, &h.table.?, ft);
    const record = try arena.create(C.CRecord);
    record.* = .{
        .spelling = ft.spelling,
        .header = h.path,
        .size = 0,
        .alignment = 0,
        .natural_alignment = 0,
        .members = &.{},
        .unbuilt = try std.fmt.allocPrint(arena, "`{s}` is a pointer to a C function, which no value of the program is, and reading through one is", .{shown}),
        .pointer_shown = shown,
        .function = ft,
    };
    const i: u32 = @intCast(ts.typeSlice().len);
    try ts.appendType(.{ .name = shown, .src = src, .public = true, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .c_record = record, .identity_header = .{ .package = h.prefix, .name = if (std.mem.eql(u8, h.prefix, "std")) h.shown else "c.h", .table = &h.table.? } });
    try ts.c_fns.append(ts.bookAllocator(), i);
    return Type.ofNamed(i);
}

/// The name a pointer to function type `ft` of `t` is shown by: a typedef of the pointer, the
/// first without a leading `_`, `c::cmp_fn`; else as C writes the type.
fn shownName(arena: Allocator, t: *const c_header.Table, ft: *const FnType) ![]const u8 {
    for (t.typedefs.keys(), t.typedefs.values()) |name, td| {
        if (name.len == 0 or name[0] == '_') continue;
        const f = typedefFn(td) orelse continue;
        if (std.mem.eql(u8, f.spelling, ft.spelling)) return std.fmt.allocPrint(arena, "c::{s}", .{name});
    }
    return ft.spelling;
}

/// The function type typedef `td` is a pointer to, as `typedef int (*cmp_fn)(int)`; null
/// for any other.
pub fn typedefFn(td: c_header.Typedef) ?*const FnType {
    if (td.type != .pointer) return null;
    return switch (td.type.pointer.to.*) {
        .function => |f| f,
        else => null,
    };
}

/// The C function type `t` points to, `Ptr<F>` or `?Ptr<F>`; null for any other type.
pub fn cFunction(types: Infos, t: Type) ?*const FnType {
    const p = if (t.isOptional() and t.depth() == 1) t.item() else t;
    const i = p.namedIndex() orelse return null;
    if (!infoAt(types, i).pointer or infoAt(types, i).generic == i) return null;
    return function(types, infoAt(types, i).args[0]);
}

/// The C function type `t` is, `F`; null for any other type.
pub fn function(types: Infos, t: Type) ?*const FnType {
    const k = t.namedIndex() orelse return null;
    const r = infoAt(types, k).c_record orelse return null;
    return r.function;
}

/// `e`, written where a value of `want` is, a C function pointer: the name of an `export fn`,
/// checked against the expected signature, or the error of a function C can't call through it, a plain
/// one, an anonymous one or a function value. Null for any other `e` and `want`: it is
/// checked as any value.
pub fn value(c: *Checker, e: *const ast.Expr, want: Type) !?*C.Expr {
    const ft = cFunction(c.table.types(), want) orelse return null;
    const x = stripParens(e);
    switch (x.kind) {
        .name => |name| {
            if (c.findLocal(name)) |i| {
                const l = c.locals.items[i];
                if (c.table.list.funcOf(l.type) == null) return null;
                try c.report(e.start, "c-callback", try c.print("`{s}` is a function value, {f}, and C takes `{s}`: C calls only an `export fn`, whose entry takes C's arguments", .{ name, diag.an(try c.tn(l.type)), try taken(c, want, ft) }), try declareFix(c, ft, null, null));
                return c.err_expr;
            }
            const i = c.findFn(name) orelse return null;
            return try named(c, e, i, want, ft);
        },
        .path_call => |pc| {
            if (!pc.value or std.mem.eql(u8, pc.module.text, "c") or std.mem.eql(u8, pc.module.text, "ptr")) return null;
            const m = try c.pathModule(x) orelse return c.err_expr;
            const i = c.moduleFn(m, pc.name.text) orelse return null;
            return try named(c, e, i, want, ft);
        },
        .anon => |a| {
            try c.report(e.start, "c-callback", try c.print("C takes `{s}` here, and an anonymous function is a function of this language, which C can't call: C calls only an `export fn`, declared at the top level", .{try taken(c, want, ft)}), try declareFix(c, ft, null, a.params));
            return c.err_expr;
        },
        else => return null,
    }
}

/// Function `i`, named at `e` where a C function pointer of type `ft` is taken, `want`: the
/// address of an entry of the `export fn`, with an identical Kova signature or a
/// compatible C signature, as `want` requires; else the error that says why.
fn named(c: *Checker, e: *const ast.Expr, i: u32, want: Type, ft: *const FnType) !*C.Expr {
    const sig = c.table.sigAt(i).*;
    if (!c.visible(i)) {
        try c.report(e.start, "test-only", try c.print("`{s}` is declared in the test file {s}, and an ordinary file can't use what a test file declares", .{ try c.named(sig), sig.src.name }), try c.print("move `{s}` to an ordinary file of the module", .{try c.named(sig)}));
        return c.err_expr;
    }
    if (!c.reaches(i)) {
        try c.privateFn(e.start, i);
        return c.err_expr;
    }
    const ours = fn_pointers.ours(c.table.types(), want);
    if (!sig.exported) {
        const matches = if (ours) |cb| fn_pointers.matchesNamed(sig, cb) else (try mismatch(c, sig, ft)) == null;
        const x = c.source(stripParens(e));
        const fix = if (matches)
            try c.print("write `export` before its `fn`, at {s}:{d}, so C has an entry for it, and pass `{s}`", .{ sig.src.name, sig.line, x })
        else
            try declareFix(c, ft, try c.print("{s}_c", .{sig.short}), null);
        try c.report(e.start, "c-callback", try c.print("`{s}` is a function of this language, and C takes `{s}` here: C calls only an `export fn`, whose entry takes C's arguments", .{ x, try taken(c, want, ft) }), fix);
        return c.err_expr;
    }
    // An `export fn` with an error in its signature has had it; a dependency's has an entry
    // only in its own library.
    const exported = exportedOf(c, i);
    // Were one a callback, any function could get a real `io` by handing it to C, a test on a
    // simulated world's too.
    if (exported != null and exported.?.io) {
        const x = c.source(stripParens(e));
        try c.report(e.start, "c-callback", try c.print("`{s}` takes the `io` that only C's call of it by name gives, and C takes `{s}` here, a function pointer, through which it would get none", .{ x, try taken(c, want, ft) }), try c.print("{s}: with no `io`, it records what it needs where its caller reads it, and the caller does the I/O after C returns", .{try declareFix(c, ft, try c.print("{s}_c", .{sig.short}), null)}));
        return c.err_expr;
    }
    if (exported == null) {
        if (ofDep(sig.src)) try c.report(e.start, "not-built", try c.print("`{s}` is an `export fn` of a dependency, whose entry is its own library's, and passing one where C takes a function pointer is not built yet", .{try c.named(sig)}), try declareFix(c, ft, try c.print("{s}_c", .{sig.short}), null));
        return c.err_expr;
    }
    if (ours) |cb| {
        if (!fn_pointers.matchesNamed(sig, cb)) {
            const from = try c.sigType(sig, &.{});
            if (from == .err) return c.err_expr;
            try c.report(e.start, "type-mismatch", try c.print("`{s}` has type `export {s}`, but this place takes `{s}`: `export fn` signatures must match, including modes and `?`", .{ try c.named(sig), try c.tn(from), try c.tn(want) }), try c.print("declare it with the expected signature: `{s}`", .{try fn_pointers.exportHeader(c, cb, sig.short, null)}));
            return c.err_expr;
        }
    } else if (try mismatch(c, sig, ft)) |reason| {
        const fix = if (pointeeRankFix(ft, c.model())) |fix|
            fix
        else if (try modeFixed(c, sig, ft)) |header|
            try c.print("keep the type, in the mode C passes it: `{s}`", .{header})
        else
            try c.print("declare it as C calls it: `{s}`", .{try exportHeader(c, ft, sig.short, null)});
        try c.report(e.start, "type-mismatch", try c.print("`{s}` is `{s}` in C, and C takes `{s}` here: {s}", .{ try c.named(sig), try cSignature(c, sig), try taken(c, want, ft), reason }), fix);
        return c.err_expr;
    }
    try c.calls.append(c.arena, i);
    // An `export fn` type's: a native ABI entry point.
    if (ours != null) return c.new(want, .{ .c_function = try fn_pointers.entryOf(c, i, want) });
    const h = c.file.c.?;
    const ts = c.table.list;
    for (0..ts.cCount(h, .callbacks)) |k| {
        const cb = ts.cEntry(h, .callbacks, k);
        if (cb.func == i and std.mem.eql(u8, cb.type.spelling, ft.spelling)) return c.new(want, .{ .c_function = cb.symbol });
    }
    // Cached callers need the same symbol regardless of callback order or
    // which typedef first interned this C type. Nullability is not ABI.
    const module = try @import("tables.zig").cModule(c.arena, sig.src.module);
    const pointer = if (want.isOptional()) want.item() else want;
    const identity = try @import("body_identity.zig").concreteType(c.arena, c.table.types(), &c.table.list.packages, pointer);
    const ty = try std.fmt.allocPrint(c.arena, "{x}", .{identity orelse ft.spelling});
    const symbol = try std.fmt.allocPrint(c.arena, "{f}", .{symbols.name(.cb_side_, .{ h.prefix, module, sig.short, ty })});
    _ = try ts.addC(h, .callbacks, .{ .func = i, .type = ft, .symbol = symbol });
    return c.new(want, .{ .c_function = symbol });
}

/// The type taken, `want`, of C function type `ft`, as a message shows it: an `export fn`
/// type as written, one of C's as C writes it.
fn taken(c: *Checker, want: Type, ft: *const FnType) ![]const u8 {
    return if (fn_pointers.oursOf(c.table.types(), ft) != null) c.tn(want) else ft.spelling;
}

/// What C sees of `export fn` `i`, or null where its signature had an error.
pub fn exportedOf(c: *Checker, i: u32) ?C.Export {
    for (c.table.exports) |x| if (x.sig == i) return x.info;
    return null;
}

/// Why the `export fn` signature `sig` doesn't match the C function type `ft`, or null
/// on a match or an earlier type error. Raw `Ptr<T>` and read-only borrows match either
/// pointee qualification; `mut T` and `own T` reject `const` pointees, and `own T`
/// also rejects `void*`. A raw `void*` matches any pointer the function declares.
/// Other types follow the C mapping (design/c-abi.md, Calling C).
pub fn mismatch(c: *Checker, sig: Signature, ft: *const FnType) !?[]const u8 {
    if (ft.variadic) return "C passes more arguments after `...`, which an `export fn` doesn't take";
    if (ft.convention) return "C calls it by another calling convention";
    var k: usize = 0;
    for (sig.params) |p| {
        if (p.type == .err) return null;
        const wide = takesLength(c, p.type);
        const count: usize = if (wide) 2 else 1;
        if (k + count > ft.params.len) return try c.print("C passes {d} argument{s}, and `{s}` takes more", .{ ft.params.len, if (ft.params.len == 1) "" else "s", sig.short });
        if (try paramMismatch(c, p, ft.params[k], ft.c_params[k])) |why| return why;
        if (wide and !isLength(ft.params[k + 1])) return try c.print("`{s}` takes `{s}` as a pointer and its length, and C passes `{s}` after it, which is no `size_t`", .{ p.name, try c.tn(p.type), ft.c_params[k + 1] });
        k += count;
    }
    if (k < ft.params.len) return try c.print("C passes {d} argument{s}, and `{s}` takes {d}", .{ ft.params.len, if (ft.params.len == 1) "" else "s", sig.short, k });
    const r = sig.ret orelse return if (ft.result == .void) null else try c.print("C reads a result, `{s}`, and `{s}` returns none", .{ ft.c_result, sig.short });
    if (r == .err) return null;
    if (ft.result == .void) return try c.print("C reads no result, and `{s}` returns {f}", .{ sig.short, diag.an(try c.tn(r)) });
    if (!valueMatches(c, r, ft.result)) return try c.print("C reads `{s}`, and `{s}` returns {f}", .{ ft.c_result, sig.short, diag.an(try c.tn(r)) });
    return null;
}

/// Whether C passes parameter type `t` as a pointer and a length: a `String` or a slice.
fn takesLength(c: *Checker, t: Type) bool {
    return t == .string or c.table.list.sliceItem(t) != null;
}

/// Whether `ct` is a `size_t`, or an unsigned integer of its width.
fn isLength(ct: CType) bool {
    return ct == .int and !ct.int.signed and ct.int.bits == @import("../target.zig").pointer_bits;
}

/// Whether the number or `bool` `t`, or C struct, is C's type `ct`: an integer by width and
/// sign, C's `char` as `u8`.
fn valueMatches(c: *Checker, t: Type, ct: CType) bool {
    return switch (ct) {
        .bool => t == .bool,
        .int => |n| t.isInt() and (if (n.char) t == .u8 else t.bits() == n.bits and t.isSigned() == n.signed),
        .float => |bits| (bits == 32 and t == .f32) or (bits == 64 and t == .f64),
        .record => |spelling| if (t.namedIndex()) |i| if (fn_pointers.markedType(spelling)) |k| k == i else if (c.table.typeAt(i).c_record) |r| r.function == null and std.mem.eql(u8, r.spelling, spelling) else false else false,
        else => false,
    };
}

/// Why parameter `p` doesn't take C's `ct`, written `c_type`; null when it does.
fn paramMismatch(c: *Checker, p: Signature.Param, ct: CType, c_type: []const u8) !?[]const u8 {
    const t = p.type;
    const types = c.table.types();
    const mode: []const u8 = if (p.own) "own " else if (p.mut) "mut " else "";
    const shown = try c.print("`{s}: {s}{s}`", .{ p.name, mode, try c.tn(t) });
    const ptr: ?CType.Pointer = if (ct == .pointer) ct.pointer else null;
    const to_void = if (ptr) |q| q.to.* == .void else false;
    if (nonAbiIntegerPointee(ct, c.model())) return try c.print("C passes `{s}` to {s}: the callback entry can convert an integer of another C rank only by value, not through a pointer", .{ c_type, shown });
    if (optionalHandle(types, t) != null) {
        // A pointer to one of our types (`fn_pointers.markedType`).
        const ours = if (ptr) |q| q.to.* == .record and fn_pointers.markedType(q.to.record) == optionalHandle(types, t) else false;
        if (p.own) {
            if (ours and !ptr.?.@"const") return null;
            if (to_void) return try c.print("{s} gives C's pointer up, and C's `void *` may hold any address: the entry would free one no `export fn` returned", .{shown});
            return try c.print("{s} gives C's pointer up, and C passes `{s}`", .{ shown, c_type });
        }
        if (!to_void and !ours) return try c.print("{s} is a handle, a `void *` in C, and C passes `{s}`", .{ shown, c_type });
        if (p.mut and ptr.?.@"const") return try c.print("{s} changes what C passes, and C passes `{s}`, which says it doesn't", .{ shown, c_type });
        return null;
    }
    if (c.table.list.pointee(t) != null or (t.isOptional() and t.depth() == 1 and c.table.list.pointee(t.item()) != null)) {
        const q = ptr orelse return try c.print("{s} is a pointer, and C passes `{s}`", .{ shown, c_type });
        if (q.to.* == .void) return null;
        const here = try pointee(c, q) orelse return try c.print("C passes `{s}`, which has no form here", .{c_type});
        const mine = c.table.list.pointee(if (t.isOptional()) t.item() else t).?;
        if (mine == c.table.list.pointee(here.item()).?) return null;
        return try c.print("{s} points to {f}, and C passes `{s}`, {f}", .{ shown, diag.an(try c.tn(mine)), c_type, diag.an(try c.tn(here)) });
    }
    if (t == .string or c.table.list.sliceItem(t) != null) {
        const q = ptr orelse return try c.print("{s} is a pointer and a length in C, and C passes `{s}`", .{ shown, c_type });
        const item: Type = if (t == .string) .u8 else c.table.list.sliceItem(t).?;
        const fits = q.to.* == .void or (t == .string and q.to.* == .int and q.to.int.bits == 8) or valueMatches(c, item, q.to.*);
        if (!fits) return try c.print("{s} is a pointer to {s} and a length in C, and C passes `{s}`", .{ shown, try c.print("`{s}`s", .{try c.tn(item)}), c_type });
        if (p.mut and q.@"const") return try c.print("{s} changes the items, and C passes `{s}`, which says it doesn't", .{ shown, c_type });
        return null;
    }
    if (p.mut) {
        const q = ptr orelse return try c.print("{s} is a pointer in C, and C passes `{s}`", .{ shown, c_type });
        if (q.@"const") return try c.print("{s} changes what C passes, and C passes `{s}`, which says it doesn't", .{ shown, c_type });
        if (q.to.* == .void or valueMatches(c, t, q.to.*)) return null;
        return try c.print("{s} is a pointer to {f} in C, and C passes `{s}`", .{ shown, diag.an(try c.tn(t)), c_type });
    }
    if (valueMatches(c, t, ct)) return null;
    return try c.print("{s} is C's `{s}`, and C passes `{s}`", .{ shown, try cText(c, t, false, false), c_type });
}

/// A data pointer to an integer that Kova cannot access through its corresponding integer type.
/// Native callback pointers have their own signature comparison, not this data-pointer rule.
fn nonAbiIntegerPointee(ct: CType, model: DataModel) bool {
    if (ct != .pointer) return false;
    var to = ct.pointer.to.*;
    while (to == .pointer) to = to.pointer.to.*;
    return to == .int and to.int.rank != CType.Int.abiRank(to.int.bits, to.int.size, model);
}

pub fn pointeeRankFix(ft: *const FnType, model: DataModel) ?[]const u8 {
    for (ft.params) |p| if (nonAbiIntegerPointee(p, model)) return "write a `static inline` callback in `c.h` with C's signature and pass it by name; convert integers by value, not by casting their pointers";
    return null;
}

/// The raw pointer here, `?Ptr<T>`, of C's pointer `q`: of `c.h`'s, or of an `export fn` type's,
/// whose pointees are numbers, our types and function pointers; null for one with no form.
fn pointee(c: *Checker, q: CType.Pointer) !?Type {
    if (c.file.c) |h| return pointerHere(c.table.list, h, c.src, q);
    const to: Type = switch (q.to.*) {
        .record => |r| Type.ofNamed(fn_pointers.markedType(r) orelse return null),
        .function => |f| for (0..c.table.types().len) |i| {
            const info = c.table.typeAt(i).*;
            if (info.c_record) |r| if (r.function == f) break Type.ofNamed(@intCast(i));
        } else return null,
        .pointer => |p| try pointee(c, p) orelse return null,
        else => |to| typeOf(to) orelse return null,
    };
    return (try c.table.list.pointer(to)).optional();
}

/// `sig`'s C type, as a pointer to it is written: `int32_t (*)(uint32_t *, uint32_t *)`.
fn cSignature(c: *Checker, sig: Signature) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "{s} (*)(", .{if (sig.ret) |r| try cText(c, r, false, false) else "void"});
    for (sig.params, 0..) |p, k| {
        if (k > 0) try out.appendSlice(c.arena, ", ");
        if (p.type == .string) {
            try out.appendSlice(c.arena, "const char *, size_t");
        } else if (c.table.list.sliceItem(p.type)) |item| {
            try out.print(c.arena, "{s}{s} *, size_t", .{ if (p.mut) "" else "const ", try cText(c, item, false, false) });
        } else try out.appendSlice(c.arena, try cText(c, p.type, p.mut or p.own, optionalHandle(c.table.types(), p.type) != null and !p.mut and !p.own));
    }
    if (sig.params.len == 0) try out.appendSlice(c.arena, "void");
    try out.append(c.arena, ')');
    return out.items;
}

/// `t` as C writes it in an `export fn`'s signature: its address where `borrowed`, a handle's
/// `const` where `read_only`.
fn cText(c: *Checker, t: Type, borrowed: bool, read_only: bool) ![]const u8 {
    const types = c.table.types();
    if (optionalHandle(types, t)) |i| return c.print("{s}{s} *", .{ if (read_only) "const " else "", lastName(infoAt(types, i).name) });
    const base = if (t.isOptional() and t.depth() == 1) t.item() else t;
    if (c.table.list.pointee(base)) |to| {
        if (cFunction(types, base)) |f| return f.spelling;
        const inner = if (to == .void) "void" else try cText(c, to, false, false);
        return c.print("{s}{s}*", .{ inner, if (std.mem.endsWith(u8, inner, "*")) "" else " " });
    }
    const own: []const u8 = switch (t) {
        .u8 => "uint8_t",
        .u16 => "uint16_t",
        .u32 => "uint32_t",
        .u64 => "uint64_t",
        .usize => "size_t",
        .i8 => "int8_t",
        .i16 => "int16_t",
        .i32 => "int32_t",
        .i64 => "int64_t",
        .isize => "ptrdiff_t",
        .f32 => "float",
        .f64 => "double",
        .bool => "bool",
        else => if (t.namedIndex()) |i| if (infoAt(types, i).c_record) |r| r.spelling else lastName(infoAt(types, i).name) else try c.tn(t),
    };
    return if (borrowed) c.print("{s} *", .{own}) else own;
}

/// `sig`'s header with each of our types taken in the mode C's pointer allows, borrowed for
/// a `const` one, else `mut` where it was `own`, when that alone makes it match `ft`: the fix
/// keeps the type the body reads (`sink: Sink`), where C's own types would lose it. Null
/// when no mode is wrong, or more than modes are.
fn modeFixed(c: *Checker, sig: Signature, ft: *const FnType) !?[]const u8 {
    const types = c.table.types();
    const params = try c.arena.dupe(Signature.Param, sig.params);
    var changed = false;
    var k: usize = 0;
    for (params) |*p| {
        const at = k;
        k += if (takesLength(c, p.type)) 2 else 1;
        if (optionalHandle(types, p.type) == null or at >= ft.params.len or ft.params[at] != .pointer) continue;
        const read_only = ft.params[at].pointer.@"const";
        if (!p.own and !(p.mut and read_only)) continue;
        p.own = false;
        p.mut = !read_only;
        changed = true;
    }
    if (!changed) return null;
    var fixed = sig;
    fixed.params = params;
    if (try mismatch(c, fixed, ft) != null) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "export fn {s}(", .{sig.short});
    for (params, 0..) |p, i| try out.print(c.arena, "{s}{s}: {s}{s}", .{ if (i == 0) "" else ", ", p.name, if (p.mut) "mut " else "", try c.tn(p.type) });
    try out.append(c.arena, ')');
    if (sig.ret) |r| try out.print(c.arena, " {s}", .{try c.tn(r)});
    return out.items;
}

/// The fix that declares an `export fn` C calls through `ft`, named `name` (`callback` where
/// null), its parameters named as `params` names them, as an anonymous function's, else as
/// C's type, else `a`, `b`, ….
fn declareFix(c: *Checker, ft: *const FnType, name: ?[]const u8, params: ?[]const ast.Param) ![]const u8 {
    if (pointeeRankFix(ft, c.model())) |fix| return fix;
    const n = name orelse "callback";
    return c.print("declare at the top level `{s} {{ … }}`, which C calls, and pass `{s}`", .{ try exportHeader(c, ft, n, params), n });
}

/// The header of an `export fn` named `name` that C calls through `ft`, each parameter of
/// the type C passes: `export fn compare(a: ?AnyPtr, b: ?AnyPtr) i32`.
pub fn exportHeader(c: *Checker, ft: *const FnType, name: []const u8, params: ?[]const ast.Param) ![]const u8 {
    if (fn_pointers.oursOf(c.table.types(), ft)) |x| return fn_pointers.exportHeader(c, x, name, params);
    var out: std.ArrayList(u8) = .empty;
    try out.print(c.arena, "export fn {s}(", .{name});
    for (ft.params, 0..) |p, k| {
        if (k > 0) try out.appendSlice(c.arena, ", ");
        const pname = if (params) |ps| (if (k < ps.len) ps[k].name.text else "_") else if (ft.names[k].len > 0) ft.names[k] else "abcdefghijklmnopqrstuvwxyz"[@min(k, 25)..][0..1];
        try out.print(c.arena, "{s}: {s}", .{ pname, try hereText(c, p) });
    }
    try out.append(c.arena, ')');
    if (ft.result != .void) try out.print(c.arena, " {s}", .{try hereText(c, ft.result)});
    return out.items;
}

/// C's type `ct` as the program writes it: `i32`, `?AnyPtr`, `c::struct_tm`.
fn hereText(c: *Checker, ct: CType) ![]const u8 {
    if (typeOf(ct)) |t| return @tagName(t);
    return switch (ct) {
        .pointer => |p| if (try pointerHere(c.table.list, c.file.c.?, c.src, p)) |t| try c.tn(t) else "?AnyPtr",
        .record => |r| try c.tn(try @import("c_structs.zig").recordType(c.table.list, c.file.c.?, r, c.src)),
        else => "?AnyPtr",
    };
}

/// The `export fn` passed by name among `args`, a C call's, whose parameter of type `t` in
/// that mode (`mut` or borrowed) takes a context C borrows as a `void *` (design/c-abi.md, Calling C);
/// null when none does. `found` is set when any `export fn` is passed: for the error.
pub fn contextTaker(c: *Checker, args: []const *ast.Expr, t: Type, mut: bool, found: *?u32) ?u32 {
    for (args) |a| {
        const x = stripParens(a);
        const i = namedFn(c, x) orelse continue;
        const sig = c.table.sigAt(i).*;
        if (!sig.exported) continue;
        if (found.* == null) found.* = i;
        for (sig.params) |p| if (p.type.base() == t and p.mut == mut and !p.own) return i;
    }
    return null;
}

/// The function `x` names, by its name, `add_to`, or its module's, `acc::add_to`, found
/// quietly: what is wrong with it is `value`'s to report. Null for any other `x`.
pub fn namedFn(c: *Checker, x: *const ast.Expr) ?u32 {
    return switch (x.kind) {
        .name => |name| if (c.findLocal(name) != null) null else c.findFn(name),
        .path_call => |pc| if (!pc.value) null else c.moduleFn(c.file.lookup(pc.module.text) orelse return null, pc.name.text),
        else => null,
    };
}

/// The typedef of `h` of a pointer to a function whose type `sig` matches: the name a
/// variadic call writes its value with; null when none.
pub fn typedefFor(c: *Checker, sig: Signature) !?[]const u8 {
    const t = &c.file.c.?.table.?;
    for (t.typedefs.keys(), t.typedefs.values()) |name, td| {
        const f = typedefFn(td) orelse continue;
        if (try mismatch(c, sig, f) == null) return name;
    }
    return null;
}

/// Checks `args`, a call's that has its error, alone: `null` among them has no type to take.
pub fn argsAlone(c: *Checker, args: []const *ast.Expr) !void {
    for (args) |a| if (stripParens(a).kind != .null) try c.argAlone(a);
}

/// Reports a call, at `at`, of `name`, a C function pointer of type `t`, written `e` as a
/// call of a function value: one is called with `ptr::call`, whose line the fix writes.
/// Returns null.
pub fn called(c: *Checker, e: *const ast.Expr, at: u32, name: []const u8, t: Type, args: []const *ast.Expr) !?C.Call {
    try argsAlone(c, args);
    try pointerCall(c, e, at, name, t, args);
    return null;
}

/// Reports `e`, a call of `f`, a C function pointer of type `t`, with `args`, in another
/// language's form: `f(args)` or `r.on_full(args)` (design/c-abi.md, C structs, unions and function pointers).
pub fn pointerCall(c: *Checker, e: *const ast.Expr, at: u32, f: []const u8, t: Type, args: []const *ast.Expr) !void {
    var text: std.ArrayList(u8) = .empty;
    try text.print(c.arena, "ptr::call({s}", .{f});
    for (args) |a| try text.print(c.arena, ", {s}", .{c.source(a)});
    try text.append(c.arena, ')');
    const message = try c.print("`{s}` is a C function pointer, `{s}`, which jumps to an address C chose, and nothing checks where it lands: the call is written with `ptr::call`, so its line is marked as every unchecked line is", .{ f, try c.tn(t) });
    const mark_note = c.cCallFixNote();
    // One that may be null is tested first.
    if (t.isOptional()) return c.report(at, "pointer-call", message, try c.print("test it against `null` first, and call it with `ptr::call` inside: `if {s} != null {{ {s} }}`{s}", .{ f, text.items, mark_note }));
    if (c.anon or c.iter.sig != null) return c.report(at, "pointer-call", message, try c.print("write `{s}`{s}", .{ text.items, mark_note }));
    try c.reportEdit(at, "pointer-call", message, .{ .start = e.start, .end = e.end, .text = text.items, .import = "std::ptr", .note = mark_note });
}
