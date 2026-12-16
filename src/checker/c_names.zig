//! `c::` names (design/c-abi.md, Calling C): what a file with `import c` reaches of its
//! package's `c.h`, through the `c_header.Table` alone (`driver/c_build.zig` reads it). Built: a function
//! whose result is a number, a `bool`, a C struct or a pointer, `?Ptr<T>`, a `void *` one `?AnyPtr`, called (one `c.h` defines, as a `static inline` one, through the side file's
//! wrapper; with `...`, `c-inline`), its arguments as `c_borrow.zig` checks them, numbers, C
//! structs, raw pointers and what a pointer borrows; a C struct, a type (`c_structs.zig`),
//! one not built only behind a pointer, `?Ptr<c::FILE>`; a typedef of a number, an alias
//! (`c::uLong(n)` converts as `u64(n)` does), of a pointer, C's pointer, `?Ptr<T>`; an enum
//! constant or a `#define` of a number or a string, a literal (`literals`). A C variable, or a
//! macro that isn't a constant, read or assigned (`assigned`), is an error whose fix is the
//! functions to add to `c.h`. Each name used is added to its header's `used`, which the side
//! file checks against `c.h` (`headers`). The rest of C is an error that says
//! what isn't built yet, or isn't in the first version.

const std = @import("std");
const symbols = @import("../c_symbols.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const c_header = @import("../c_header.zig");
const Type = C.Type;
const CType = c_header.CType;
const Checker = @import("../checker.zig").Checker;
const Unit = @import("../checker.zig").Unit;
const report = @import("../checker.zig").report;
const FileScope = @import("tables.zig").FileScope;
const Nearest = @import("helpers.zig").Nearest;
const needsContext = @import("helpers.zig").needsContext;
const Param = @import("c_borrow.zig").Param;
const c_structs = @import("c_structs.zig");
const c_callbacks = @import("c_callbacks.zig");
const fn_pointers = @import("fn_pointers.zig");
const Types = @import("types.zig").Types;

/// The type of `ct` here (design/c-abi.md, Calling C): an integer of its width and sign,
/// `usize` for a `size_t`, `u8` for C's `char`, `f32`, `f64`, `bool`, and `void` for a result
/// of none. Null for one with no number type here: a pointer, a struct, a function, or an
/// unsupported C type.
pub fn typeOf(ct: CType) ?Type {
    return switch (ct) {
        .void => .void,
        .bool => .bool,
        .int => |i| if (i.size) .usize else if (i.char) .u8 else Type.intOf(i.bits, i.signed),
        .float => |bits| switch (bits) {
            32 => .f32,
            64 => .f64,
            else => null,
        },
        else => null,
    };
}

/// Checks `import c`, `imp`, in `unit`; `again` when the file has one already. Returns
/// whether it binds the package's `c.h`.
pub fn importC(diags: *diag.List, unit: Unit, imp: ast.Import, again: bool) !bool {
    if (imp.alias) |a| {
        try report(diags, unit.src, a.start, "import-alias", "`c` is the package's C declarations, always named `c::`, and takes no other name", "write `import c`");
        return false;
    }
    if (again) {
        try report(diags, unit.src, imp.start, "duplicate-import", "`c` is already imported in this file", "remove this line");
        return true;
    }
    const h = unit.c orelse return false;
    if (h.table == null) {
        const beside = if (unit.src.package != null) "beside `kova.toml`" else "beside the module's files";
        try report(diags, unit.src, imp.start, "c-header-missing", try diags.print("`import c` binds the C declarations of the package's `c.h`, and there is no `c.h` {s}", .{beside}), try diags.print("create `c.h` {s}, with an `#include` line for each C header the package uses, as `#include <stdlib.h>`", .{beside}));
        return false;
    }
    return true;
}

/// A number of `c.h`, a `#define` or an enum constant, reads
/// as the literal of its value, which takes the type its place asks, as `c::EXIT_FAILURE`
/// where an `i32` is wanted, and a `#define` of a string as a string literal. Each such
/// `c::NAME` in `tree`, a pattern's included, is made that literal before the file is
/// checked, so every rule a literal meets, it meets; a number keeps its name and C's type
/// (`ast.FromC`) for the errors that name them.
pub fn literals(arena: Allocator, file: *const FileScope, tree: ast.File) !void {
    try literalsIn(arena, file, tree.decls);
}

/// `literals` of a part of a tree of `file`'s, as a body read late (`ast.Fn.pending`).
pub fn literalsIn(arena: Allocator, file: *const FileScope, node: anytype) !void {
    const h = file.c orelse return;
    const v: Literals = .{ .arena = arena, .h = h };
    try ast.walk(node, v);
}

const Literals = struct {
    arena: Allocator,
    h: *c_header.Header,

    pub fn expr(v: Literals, e: *const ast.Expr) error{OutOfMemory}!void {
        switch (e.kind) {
            .path_call => |pc| if (pc.value and std.mem.eql(u8, pc.module.text, "c")) if (v.h.table.?.constants.get(pc.name.text)) |k| {
                const from = try v.arena.create(ast.FromC);
                from.* = .{ .name = pc.name.text, .c_type = k.c_type, .type = if (typeOf(k.type)) |t| @tagName(t) else null };
                const kind: ?@FieldType(ast.Expr, "kind") = switch (k.value) {
                    // Past 64 bits, as an `__int128` shift: no literal holds it.
                    .int => |n| if (std.math.cast(u64, @abs(n))) |m| .{ .int = .{ .magnitude = m, .negative = n < 0, .c = from } } else null,
                    .float => |x| if (std.math.isFinite(x)) .{ .float = .{ .digits = try std.fmt.allocPrint(v.arena, "{e}", .{@abs(x)}), .negative = x < 0, .c = from } } else null,
                    .string => |s| .{ .string = s },
                };
                if (kind) |x| {
                    @constCast(e).kind = x;
                    try v.h.used.put(v.arena, pc.name.text, true);
                    return;
                }
            },
            // The walk doesn't enter a pattern, which holds no statement.
            .match => |m| for (m.arms) |arm| for (arm.patterns) |p| switch (p.kind) {
                .value => |x| try v.expr(x),
                .range => |r| {
                    if (r.start) |x| try v.expr(x);
                    if (r.end) |x| try v.expr(x);
                },
            },
            else => {},
        }
        try e.children(v);
    }
};

/// The header `e`, a `c::` path, names a declaration of, after the error of a file that
/// doesn't import `c`; null when there is none to look in, and `e`'s arguments are checked.
fn bound(c: *Checker, e: *const ast.Expr) !?*c_header.Header {
    const call = e.kind.path_call;
    if (c.file.c) |h| return h;
    for (call.args) |a| try c.argAlone(a);
    // A rejected `import c` has had its error.
    if (c.file.rejectedImport("c") != null) return null;
    try c.file.missingImport(c.diags, c.src, call.module.start, "`c` is not imported in this file", null);
    return null;
}

/// `c::name` or `c::name(args)`, `e`, as a value (see the file's header). `want` is the context for a C function value.
pub fn value(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    const call = e.kind.path_call;
    const h = try bound(c, e) orelse return c.err_expr;
    const t = &h.table.?;
    const name = call.name.text;
    if (t.functions.get(name)) |f| {
        if (call.value) return functionValue(c, e, h, name, f, want);
        const v = try callOf(c, e, h, name, f, false) orelse return c.err_expr;
        if (v.type == .void) {
            try c.report(e.start, "no-value", try c.print("`c::{s}` returns nothing, so its call has no value", .{name}), "call it on a line of its own");
            return c.err_expr;
        }
        return v;
    }
    if (t.constants.get(name)) |k| {
        if (!call.value) {
            for (call.args) |a| try c.argAlone(a);
            try c.report(e.start, "c-call", try c.print("`c::{s}` is a constant of `c.h`, not a function", .{name}), try c.print("write `c::{s}`", .{name}));
            return c.err_expr;
        }
        // `literals` leaves numbers without a Kova literal, such as infinities and
        // unsupported `__int128` values, for this path to diagnose.
        _ = try typeAllowed(c.diags, c.src, call.name, name, k.type) orelse return c.err_expr;
        try c.report(e.start, "c-macro", try c.print("`c::{s}` is a {s} of `c.h` whose value is no number a literal can hold", .{ name, if (k.kind == .define) "macro" else "constant" }), try accessFix(c.diags, name, k.c_type, false, null, c.cCallFixNote()));
        return c.err_expr;
    }
    if (c_structs.spellingOf(t, name)) |spelling| {
        for (call.args) |a| try c.argAlone(a);
        const what = if (call.value) try c.print("`c::{s}` is a C struct type, not a value", .{name}) else try c.print("`c::{s}` is a C struct type, which converts no value", .{name});
        const r = try c_structs.recordType(c.table.list, h, spelling, c.src);
        const fix = if (c_structs.unbuilt(c.table.types(), r) != null) try c.print("hold the pointer C hands over, `?Ptr<c::{s}>`", .{name}) else try c.print("make one with every byte zero, `c::{s}.zero()`, then assign its fields", .{name});
        try c.report(e.start, "not-a-value", what, fix);
        return c.err_expr;
    }
    if (t.typedefs.get(name)) |td| {
        if (call.value) {
            try c.report(e.start, "not-a-value", try c.print("`c::{s}` is a type of `c.h`, not a value", .{name}), try c.print("convert a value to it, as in `c::{s}(x)`", .{name}));
            return c.err_expr;
        }
        // A function pointer's typedef, as a variadic call's argument writes one.
        if (c_callbacks.typedefFn(td)) |ft| {
            const p = (try c.table.list.pointer(try c_callbacks.fnType(c.table.list, h, ft, c.src))).optional();
            try c.table.list.useCName(h, name, true);
            if (call.args.len != 1 or call.args[0].kind == .borrow_mut) {
                for (call.args) |a| try c.argAlone(a);
                try c.report(e.start, "argument-count", try c.print("`c::{s}` is a C function pointer's type, which gives one value its type", .{name}), try c.print("write `c::{s}(f)`, with `f` an `export fn`'s name, or `null`", .{name}));
                return c.err_expr;
            }
            if (needsContext(call.args[0])) {
                try c.report(call.args[0].start, "type-mismatch", try c.print("`c::{s}` is `{s}`, and `{s}` is a number", .{ name, td.c_type, c.source(call.args[0]) }), "give it the name of an `export fn` C calls through it, or `null`");
                return c.err_expr;
            }
            const v = try c.expr(call.args[0], p);
            if (v.type == .err or v.type == p) return v;
            if (call.args[0].kind == .null) return c.coerce(v, p);
            try c.report(call.args[0].start, "type-mismatch", try c.print("`c::{s}` is `{s}`, and `{s}` is {f}", .{ name, td.c_type, c.source(call.args[0]), diag.an(try c.tn(v.type)) }), "give it the name of an `export fn` C calls through it");
            return c.err_expr;
        }
        const ty = try typeAllowed(c.diags, c.src, call.name, name, td.type) orelse {
            for (call.args) |a| try c.argAlone(a);
            return c.err_expr;
        };
        try c.table.list.useCName(h, name, true);
        // An alias: `c::uLong(n)` is `u64(n)` on this target.
        return c.conversion(e, .{ .text = try c.tn(ty), .start = call.module.start }, call.args);
    }
    for (call.args) |a| try c.argAlone(a);
    try notFound(c.diags, c.src, call.name, t, c, if (call.value) null else call.args.len);
    return c.err_expr;
}

/// `c::name`, `e`, C function `f` of header `h`, as a value: its address, C's function
/// pointer, of the type `want` names where it is one, else of its own.
fn functionValue(c: *Checker, e: *const ast.Expr, h: *c_header.Header, name: []const u8, f: c_header.Function, want: ?Type) !*C.Expr {
    // Use the C declaration's parameter and result types for the call ABI.
    const params = try c.arena.alloc(Param, f.params.len);
    if (try ioExport(c, e.kind.path_call.name, name, f)) return c.err_expr;
    _ = try callable(c, h, e.kind.path_call.name, name, f, params, false) orelse return c.err_expr;
    // A function's address is never null: a bare one where a bare one is taken.
    const bare = try c.table.list.pointer(try c_callbacks.fnType(c.table.list, h, f.type, c.src));
    const own = if (want) |w| if (!w.isOptional() and c_callbacks.cFunction(c.table.types(), w) != null) bare else bare.optional() else bare.optional();
    const symbol = try externName(c.arena, h, name);
    if (want) |w| if (c_callbacks.cFunction(c.table.types(), w)) |ft| {
        const adapted = fn_pointers.ours(c.table.types(), w) != null;
        if (fn_pointers.signatureMismatch(ft, f.type, adapted)) |mismatch| {
            if (try callbackMismatch(c, e, name, f.type, ft, mismatch, adapted)) return c.err_expr;
            const fix = if (adapted) try keepNativeSignature(c, name) else "pass a C function of that type, or an `export fn` declared as C calls it";
            try c.report(e.start, "type-mismatch", try c.print("`c::{s}` is `{s}`, and `{s}` is taken here", .{ name, f.c_type, try c.tn(w) }), fix);
            return c.err_expr;
        }
        if (adapted) {
            const exact_symbol = if (!fn_pointers.exactAbi(ft, f.type)) null else if (f.defined) symbol else f.symbol;
            try c.table.list.useCName(h, name, exact_symbol != null);
            return c.new(w, .{ .c_function = try fn_pointers.importedEntry(c, h, name, symbol, f.type, w, exact_symbol) });
        }
    };
    try c.table.list.useCName(h, name, true);
    return c.new(own, .{ .c_function = symbol });
}

/// If the mismatched parameter or result is a callback, show both C signatures.
fn callbackMismatch(c: *Checker, e: *const ast.Expr, name: []const u8, native: *const c_header.FnType, want: *const c_header.FnType, mismatch: fn_pointers.Mismatch, adapted: bool) !bool {
    const actual, const expected = switch (mismatch) {
        .signature => return false,
        .parameter => |k| .{ native.params[k], want.params[k] },
        .result => .{ native.result, want.result },
    };
    const a = callbackSignature(actual) orelse return false;
    const b = callbackSignature(expected) orelse return false;
    if (fn_pointers.one(a, b)) return false;
    const place = switch (mismatch) {
        .signature => unreachable,
        .parameter => |k| if (native.names[k].len > 0) try c.print("parameter `{s}`", .{native.names[k]}) else try c.print("C parameter {d}", .{k + 1}),
        .result => "the result",
    };
    const callback_type = if (adapted and mismatch == .parameter and actual.pointer.to.* == .function and expected.pointer.to.* == .function)
        try fn_pointers.writtenFor(c.arena, a, c.model())
    else
        null;
    const fix = if (callback_type) |exact|
        try c.print("use `{s}` for that callback parameter (`{s}` if it may be null)", .{ exact[1..], exact })
    else
        try keepNativeSignature(c, name);
    try c.report(e.start, "type-mismatch", try c.print("`c::{s}` uses C callback type `{s}` for {s}, not `{s}`: callback signatures must match exactly", .{ name, a.spelling, place, b.spelling }), fix);
    return true;
}

fn keepNativeSignature(c: *Checker, name: []const u8) ![]const u8 {
    return c.print("keep the imported function's C signature: bind it as `let f = c::{s}`, or use a matching function-pointer typedef from `c.h`", .{name});
}

fn callbackSignature(t: CType) ?*const c_header.FnType {
    var inner = t;
    while (inner == .pointer) inner = inner.pointer.to.*;
    return if (inner == .function) inner.function else null;
}

/// The name of the enum type `e` gives, where it is a call of a C function whose result is an
/// enum: `c::CURLcode`, `c::enum_color`. Its integer is the target compiler's (design/c-abi.md, Calling C),
/// so a place declared by that name is right on every target. Null for any other `e`.
pub fn enumResult(c: *Checker, e: *const ast.Expr) !?[]const u8 {
    if (e.kind != .path_call) return null;
    const call = e.kind.path_call;
    if (call.value or !std.mem.eql(u8, call.module.text, "c")) return null;
    const t = &(c.file.c orelse return null).table.?;
    const r = (t.functions.get(call.name.text) orelse return null).c_result;
    if (std.mem.startsWith(u8, r, "enum ")) {
        // Aro writes an enum of a fixed type as `enum level: unsigned char`.
        const name = r["enum ".len .. std.mem.indexOfScalar(u8, r, ':') orelse r.len];
        return if (t.enums.contains(try c.print("enum {s}", .{name}))) try c.print("c::enum_{s}", .{name}) else null;
    }
    const td = t.typedefs.get(r) orelse return null;
    return if (std.mem.startsWith(u8, td.c_type, "enum ")) try c.print("c::{s}", .{r}) else null;
}

/// `c::name(args)`, `e`, on a line of its own.
pub fn stmt(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    const call = e.kind.path_call;
    if (c.file.c) |h| if (h.table.?.functions.get(call.name.text)) |f| {
        const v = try callOf(c, e, h, call.name.text, f, true) orelse return null;
        // Checked here, not by `c.expr`, which gives an expression its position.
        v.origin = try c.loc(e.start).save(c.arena);
        return .{ .eval = v };
    };
    const v = try value(c, e, null);
    if (v.type != .err) try c.unusedValue(e);
    return null;
}

/// Whether `c::name` is the C entry of this package's `export fn name` that takes `io`, which
/// gives it the real one: only C's own call by name gets that, so Kova code, a test's on a
/// simulated world too, reaches it neither by calling it through C nor by handing C its
/// address, `f` where it is one. Reported.
fn ioExport(c: *Checker, at: ast.Name, name: []const u8, f: ?c_header.Function) !bool {
    for (c.table.io_exports) |x| if (x.belongsTo(c.src) and std.mem.eql(u8, c.table.sigAt(x.sig).short, name)) {
        const what = try c.print("`c::{s}` is the C entry of this package's `export fn {s}`, which gives it the real `io`, and only C's own call of it by name may get that one", .{ name, name });
        if (f) |given| {
            const io_less = try c.print("{s}_c", .{name});
            try c.report(at.start, "c-callback", try c.print("{s}: its address, handed to C, would give the real `io` to whatever calls it, a test on a simulated world too", .{what}), try c.print("declare at the top level `{s} {{ … }}`, with no `io`, which C calls, and pass `{s}`: it records what it needs where its caller reads it, and the caller does the I/O after C returns", .{ try c_callbacks.exportHeader(c, given.type, io_less, null), io_less }));
        } else try c.report(at.start, "c-callback", try c.print("{s}: Kova code calls `{s}` as any function, with the `io` it has", .{ what, name }), try c.print("call `{s}(…, io)`, passing the caller's `io` last", .{name}));
        return true;
    };
    return false;
}

/// The call `e` of C function `name`, `f`, of header `h`: each argument checked as its
/// parameter takes it (`c_borrow.zig`). Its result is dropped where the call is `alone`
/// on its line, as `memcpy`'s often is. Null after an error.
fn callOf(c: *Checker, e: *const ast.Expr, h: *c_header.Header, name: []const u8, f: c_header.Function, alone: bool) !?*C.Expr {
    const call = e.kind.path_call;
    if (c.c_call == null) c.c_call = name;
    const args = call.args;
    const params = try c.arena.alloc(Param, f.params.len);
    const ret = (if (try ioExport(c, call.name, name, null)) null else try callable(c, h, call.name, name, f, params, alone)) orelse {
        for (args) |a| try c.argAlone(a);
        return null;
    };
    if (args.len < params.len or (args.len > params.len and !f.variadic)) {
        for (args) |a| try c.argAlone(a);
        const takes = if (f.variadic) try c.print("{d} value{s} or more", .{ params.len, if (params.len == 1) "" else "s" }) else try c.print("{d} value{s}", .{ params.len, if (params.len == 1) "" else "s" });
        try c.report(e.start, "argument-count", try c.print("`c::{s}` takes {s}, but is given {d}", .{ name, takes, args.len }), try c.print("pass {d} value{s}{s}, as C declares it: `{s}`", .{ params.len, if (params.len == 1) "" else "s", if (f.variadic) ", then the rest `...` takes" else "", try declared(c.arena, name, f) }));
        return null;
    }
    // A variadic function's arguments past its last parameter.
    const each = try c.arena.alloc(Param, args.len);
    for (each, 0..) |*p, k| p.* = if (k < params.len) params[k] else .extra;
    const checked = try c.cArgs(e, try c.print("c::{s}", .{name}), each, args) orelse return null;
    if (try @import("ptr_copy.zig").memcpy(c, e, name, checked)) return null;
    try c.table.list.useCName(h, name, true);
    c.foreignCall(e.start, name);
    return try c.new(ret, .{ .c_call = .{ .name = try externName(c.arena, h, name), .args = checked } });
}

/// A call through a C function pointer, `ptr::call(f, args…)`, `e`, of C's function type,
/// `f` (`fn_pointers.zig`), of header `h`, written `x`: its result type,
/// `void` where it is `alone` on its line; each argument checked as a `c::`
/// call's. Null after an error.
pub fn pointerCall(c: *Checker, e: *const ast.Expr, h: *c_header.Header, x: []const u8, f: c_header.Function, args: []const *ast.Expr, alone: bool) !?struct { ret: Type, args: []const C.CArg } {
    if (c.c_call == null) c.c_call = x;
    const params = try c.arena.alloc(Param, f.params.len);
    const ret = try callable(c, h, .{ .text = x, .start = e.start }, x, f, params, alone) orelse {
        for (args) |a| try c.argAlone(a);
        return null;
    };
    const checked = try c.cArgs(e, x, params, args) orelse return null;
    return .{ .ret = ret, .args = checked };
}

/// The side bridge that calls a function by name or through its native C pointer type.
pub fn pointerBridge(c: *Checker, h: *c_header.Header, ft: *const c_header.FnType, native: ?[]const u8) ![]const u8 {
    const ts = c.table.list;
    const count = ts.cCount(h, .pointer_calls);
    for (0..count) |k| {
        const call = ts.cEntry(h, .pointer_calls, k);
        if (call.type != ft) continue;
        if (native) |name| {
            if (call.native) |other| if (std.mem.eql(u8, name, other)) return call.symbol;
        } else if (call.native == null) return call.symbol;
    }
    // A named bridge has one prototype in this header. Cached code can
    // import it directly. Indirect calls only use a local prototype index.
    const name = if (native) |n|
        try c.print("{f}", .{symbols.name(.ptr_call_, .{ h.prefix, n })})
    else
        try c.print("{f}", .{symbols.name(.ptr_call_, .{ h.prefix, count })});
    const params = try c.arena.alloc(C.ExternType, ft.params.len);
    for (params, ft.params) |*t, p| t.* = try externType(c.table.list, h, c.src, p);
    const ret = try externType(c.table.list, h, c.src, ft.result);
    _ = try ts.addC(h, .pointer_calls, .{ .symbol = name, .type = ft, .native = native, .params = params, .ret = ret });
    return name;
}

/// `f` as C declares it, named `name`: `int abs(int)`.
fn declared(arena: Allocator, name: []const u8, f: c_header.Function) ![]const u8 {
    const k = std.mem.indexOf(u8, f.c_type, "(*)") orelse return f.c_type;
    return std.mem.concat(arena, u8, &.{ f.c_type[0..k], name, f.c_type[k + 3 ..] });
}

/// The private name of C function `name` of `h`, qualified by the package.
fn externName(arena: Allocator, h: *const c_header.Header, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{symbols.name(.c_call_, .{ h.prefix, name })});
}

/// The result type of C function `name`, `f`, of `h`, written at `at`, with what its
/// parameters take in `params`; else null, and the error that says why. A pointer result
/// is `?Ptr<T>` (see `pointerHere`), and `void *` returns `?AnyPtr`. A discarded pointer
/// result, `alone` on its line, is `void` here.
fn callable(c: *Checker, h: *c_header.Header, at: ast.Name, name: []const u8, f: c_header.Function, params: []Param, alone: bool) !?Type {
    if (f.old_style) {
        try c.report(at.start, "c-prototype", try c.print("`c::{s}` is declared in C with no parameter list, as `{s} {s}()`, so C doesn't say what it takes", .{ name, f.c_result, name }), try c.print("declare it in `c.h` with its parameters, as `int {s}(void)` for none", .{name}));
        return null;
    }
    if (f.defined and f.variadic) {
        try c.report(at.start, "c-inline", try c.print("`c::{s}` is defined in a header, as a `static inline` function is, and takes `...`: it is called through a function of C's, which can't pass on the arguments `...` takes", .{name}), try c.print("add to `c.h` a function with the parameters this call passes that calls it, as `static inline {s} {{ {s}{s}(…, x); }}` with its parameters for `…`, and write `c::{s}_int(…)`{s}", .{ try named(c.arena, f.c_result, try c.print("{s}_int(…, int x)", .{name})), if (f.result == .void) "" else "return ", name, name, c.cCallFixNote() }));
        return null;
    }
    for (f.params, 0..) |p, k| if (p == .unsupported and std.mem.eql(u8, p.unsupported, "a `transparent_union`")) {
        try transparent(c, at, name, f, k);
        return null;
    };
    for (f.params, f.c_params, params) |p, cp, *x| x.* = switch (p) {
        .pointer => |ptr| .{
            .pointer = .{
                .read_only = ptr.@"const",
                .c_type = cp,
                .chars = ptr.to.* == .int and ptr.to.int.char,
                .to = switch (ptr.to.*) {
                    .void => .any,
                    .function => |ft| .{ .value = try c_callbacks.fnType(c.table.list, h, ft, c.src) },
                    // A pointer to a pointer, as `char **`, holds a `?Ptr<u8>`; a C struct is borrowed, or
                    // pointed to.
                    .pointer => |q| .{ .value = try pointerHere(c.table.list, h, c.src, q) orelse {
                        try c.report(at.start, "not-built", try c.print("`c::{s}` takes `{s}`, a pointer to a C function pointer, which is not built yet", .{ name, cp }), "until it is, use the C functions whose parameters and result are numbers");
                        return null;
                    } },
                    .record => |r| .{ .value = try c_structs.recordType(c.table.list, h, r, c.src) },
                    // A number, or an unsupported C type, which gets its own diagnostic.
                    else => |to| .{ .value = try typeAllowed(c.diags, c.src, at, name, to) orelse return null },
                },
            },
        },
        .record => |r| .{ .record = try recordHere(c, h, at, r) orelse return null },
        else => .{ .number = try typeAllowed(c.diags, c.src, at, name, p) orelse return null },
    };
    if (f.result == .record) return recordHere(c, h, at, f.result.record);
    if (f.result != .pointer) return try typeAllowed(c.diags, c.src, at, name, f.result);
    if (alone) return .void;
    const t = try pointerHere(c.table.list, h, c.src, f.result.pointer) orelse {
        try c.report(at.start, "not-built", try c.print("`c::{s}` returns `{s}`, a C function pointer, which is not built yet", .{ name, f.c_result }), "until it is, call a C function that returns a number or a pointer to data");
        return null;
    };
    return t;
}

/// Reports a call of C function `name`, `f`, written at `at`, whose parameter `k` is a
/// `transparent_union`, which C fills from a value of any of its members' types: the fix is
/// a `static inline` function of `c.h` that takes the first member's.
fn transparent(c: *Checker, at: ast.Name, name: []const u8, f: c_header.Function, k: usize) !void {
    const t = &c.file.c.?.table.?;
    const first = blk: {
        const td = t.typedefs.get(f.c_params[k]) orelse break :blk "T";
        if (td.type != .record) break :blk "T";
        const r = t.records.get(td.type.record) orelse break :blk "T";
        break :blk if (r.fields.len > 0) r.fields[0].c_type else "T";
    };
    var params: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    for (f.c_params, 0..) |cp, j| {
        const decl = try c.print("a{d}", .{j});
        try params.print(c.arena, "{s}{s}", .{ if (j == 0) "" else ", ", try named(c.arena, if (j == k) first else cp, decl) });
        try args.print(c.arena, "{s}{s}", .{ if (j == 0) "" else ", ", decl });
    }
    const wrapper = try c.print("{s}_of", .{name});
    try c.report(at.start, "c-type", try c.print("`c::{s}` takes `{s}` for its {s} value, a `transparent_union`, which C fills from a value of any of its members' types, and which has no form here", .{ name, f.c_params[k], @import("c_borrow.zig").ordinal(k) }), try c.print("add to `c.h` `static inline {s} {{ {s}{s}({s}); }}`, with the member's type the call passes, and write `c::{s}(…)`{s}", .{ try named(c.arena, f.c_result, try c.print("{s}({s})", .{ wrapper, params.items })), if (f.result == .void) "" else "return ", name, args.items, wrapper, c.cCallFixNote() }));
}

/// The raw pointer `want` names, through a `?` and a `T!E`: `Ptr<Buf>` of `?Ptr<Buf>`; null for none.
pub fn rawPointer(c: *Checker, want: Type) ?Type {
    const w = if (want.isUnion()) want.unionValue() else want;
    if (w == .err) return null;
    if (c.table.list.pointee(w) != null) return w;
    if (w.isOptional() and w.depth() == 1 and c.table.list.pointee(w.item()) != null) return w.item();
    return null;
}

/// The type of record `spelling` of `h`, which a C function written at `at` takes or
/// gives by value; else null, and the error that says why it isn't built yet.
fn recordHere(c: *Checker, h: *c_header.Header, at: ast.Name, spelling: []const u8) !?Type {
    const t = try c_structs.recordType(c.table.list, h, spelling, c.src);
    const why = c_structs.unbuilt(c.table.types(), t) orelse return t;
    try unbuiltRecord(c.diags, c.src, at.start, why, c.table.typeAt(t.namedIndex().?).name);
    return null;
}

/// The type here of `ct`, a C type that `name`, written at `at`, takes, gives or stands for;
/// else null, and the error that says why: what isn't built yet, or isn't in the first
/// version (design/c-abi.md, Calling C).
fn typeAllowed(diags: *diag.List, src: *const diag.Source, at: ast.Name, name: []const u8, ct: CType) !?Type {
    if (typeOf(ct)) |t| return t;
    switch (ct) {
        .pointer => try report(diags, src, at.start, "not-built", try diags.print("`c::{s}` has a C pointer in its type, and a C pointer is not built yet", .{name}), "until it is, use the C functions whose parameters and result are numbers"),
        // Where only a number goes: a C struct is a type of its own (`c_structs.zig`).
        .record => |r| try report(diags, src, at.start, "c-type", try diags.print("`c::{s}` has `{s}` in its type, a C struct, where only a number goes", .{ name, r }), "give it a `static inline` function in `c.h` that returns the number wanted, and call that"),
        .array => try report(diags, src, at.start, "c-type", try diags.print("`c::{s}` has a C array in its type, which C passes as a pointer to its first item", .{name}), "declare it in `c.h` with a pointer"),
        .function => try report(diags, src, at.start, "not-built", try diags.print("`c::{s}` has a C function in its type, and a C function pointer is not built yet", .{name}), "until it is, use the C functions whose parameters and result are numbers"),
        .unsupported => |what| try report(diags, src, at.start, "c-type", try diags.print("`c::{s}` has {s} in its type, which is not in the first version", .{ name, what }), "give it a `static inline` function in `c.h` that takes and returns the numbers the language has, as `double` for a `long double`, and call that"),
        // `void` where a value is.
        else => try report(diags, src, at.start, "c-type", try diags.print("`c::{s}` stands for `void`, which holds no value", .{name}), "name a C type that holds one"),
    }
    return null;
}

/// The fix of C variable or macro `name`, of C type `c_type` (null: unknown): the typed
/// `static inline` functions to add to `c.h` that read it (`getterOf`) and, where `set`,
/// write it, `set_` before its lowercase name. Where it is assigned the value `given`,
/// writing it comes first.
fn accessFix(diags: *diag.List, name: []const u8, c_type: ?[]const u8, set: bool, given: ?[]const u8, mark_note: []const u8) ![]const u8 {
    const getter = try getterOf(diags.arena, name);
    const setter = try diags.print("set_{s}", .{std.mem.trimStart(u8, try std.ascii.allocLowerString(diags.arena, name), "_")});
    const ty = c_type orelse "T";
    const typed = if (c_type == null) ", with its C type for `T`," else "";
    const read = try diags.print("`static inline {s} {{ return {s}; }}`", .{ try named(diags.arena, ty, try diags.print("{s}(void)", .{getter})), name });
    const write = try diags.print("`static inline void {s}({s}) {{ {s} = v; }}`", .{ setter, try named(diags.arena, ty, "v"), name });
    if (given) |v| return diags.print("add to `c.h` {s}{s} and write `c::{s}({s})`; to read it, {s} and `c::{s}()`{s}", .{ write, typed, setter, v, read, getter, mark_note });
    if (!set) return diags.print("add to `c.h` {s}{s} and write `c::{s}()`{s}", .{ read, typed, getter, mark_note });
    return diags.print("add to `c.h` {s}{s} and write `c::{s}()`; to assign it, {s} and `c::{s}(…)`{s}", .{ read, typed, getter, write, setter, mark_note });
}

/// The name of the function that reads C variable or macro `name`: its name lowercase, or
/// `get_` before a lowercase name.
fn getterOf(arena: Allocator, name: []const u8) ![]const u8 {
    const lower = try std.ascii.allocLowerString(arena, name);
    return if (std.mem.eql(u8, lower, name)) std.fmt.allocPrint(arena, "get_{s}", .{name}) else lower;
}

/// C type `c_type` declaring `decl`: `int x`, `char *x`, `int (*x)(int)`.
fn named(arena: Allocator, c_type: []const u8, decl: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, c_type, "(*)")) |k| return std.mem.concat(arena, u8, &.{ c_type[0 .. k + 2], decl, c_type[k + 2 ..] });
    return std.mem.concat(arena, u8, &.{ c_type, if (std.mem.endsWith(u8, c_type, "*")) "" else " ", decl });
}

/// Reports `target`, a `c::` name assigned `given` with `=` (`c::optind = 1`), or with `op`
/// and `=` (`c::optind += 1`), where the file's `c.h` holds it as a C variable or a macro,
/// and returns true; else false.
pub fn assigned(c: *Checker, target: *const ast.Expr, op: ?ast.BinOp, given: *const ast.Expr) !bool {
    if (target.kind != .path_call) return false;
    const call = target.kind.path_call;
    if (!call.value or !std.mem.eql(u8, call.module.text, "c")) return false;
    const t = &((c.file.c orelse return false).table orelse return false);
    const name = call.name.text;
    // `c::set_optind(c::get_optind() + 1)` for `+=`, the value in parentheses where it is
    // an operation too.
    const v = if (op) |o|
        try c.print("c::{s}() {s} {s}", .{ try getterOf(c.arena, name), o.symbol(), if (given.kind == .binary) try c.print("({s})", .{c.source(given)}) else c.source(given) })
    else
        c.source(given);
    if (t.globals.get(name)) |g| {
        const fix = if (g.fixed) |why|
            try c.print("C can't assign it, as it is {s}; to read it, {s}", .{ why, try accessFix(c.diags, name, g.c_type, false, null, c.cCallFixNote()) })
        else
            try accessFix(c.diags, name, g.c_type, true, v, c.cCallFixNote());
        try c.report(call.name.start, "c-global", try globalMessage(c.diags, name), fix);
        return true;
    }
    const m = t.macros.get(name) orelse return false;
    if (m.function_like) return false;
    // Only one worked out as the program runs, as `errno`, may be a place C can assign.
    if (m.why == null or !std.mem.eql(u8, m.why.?, "not a constant")) {
        const fix = if (m.c_type) |_| try c.print("to read it, {s}", .{try accessFix(c.diags, name, m.c_type, false, null, c.cCallFixNote())}) else "assign a `var` of the program's";
        try c.report(call.name.start, "c-macro", try c.print("`c::{s}` is a macro of `c.h` that stands for no variable, so nothing assigns it", .{name}), fix);
        return true;
    }
    try c.report(call.name.start, "c-macro", try c.print("`c::{s}` is a macro of `c.h`, which only C can expand, and so only C can assign", .{name}), try accessFix(c.diags, name, m.c_type, true, v, c.cCallFixNote()));
    return true;
}

/// The fix for a call of macro `name`: a function of `c.h` that calls it, passing on
/// `params`, the call's.
fn wrapperFix(diags: *diag.List, name: []const u8, params: []const []const u8, mark_note: []const u8) ![]const u8 {
    var typed: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    for (params, 0..) |p, k| {
        try typed.print(diags.arena, "{s}T {s}", .{ if (k == 0) "" else ", ", p });
        try args.print(diags.arena, "{s}{s}", .{ if (k == 0) "" else ", ", p });
    }
    const call = try diags.print("call_{s}", .{name});
    return diags.print("add to `c.h` `static inline T {s}({s}) {{ return {s}({s}); }}`, with its C types for `T`, and write `c::{s}(…)`{s}", .{ call, if (params.len == 0) "void" else typed.items, name, args.items, call, mark_note });
}

/// The message of `c-global` for C variable `name`.
fn globalMessage(diags: *diag.List, name: []const u8) ![]const u8 {
    return diags.print("`c::{s}` is a C variable, and after `c::` stands a function, a type or a constant: a variable in one C library is a macro in another, so it is read and written through functions of `c.h`", .{name});
}

/// Reports `name`, written at `at`, which `t` holds as nothing it can be used as here, or
/// doesn't hold: the nearest names when it holds none. A header with errors has had them,
/// which may be why. `body` is null for a name written as a type; `called`, of a name
/// written as a call, the number of its arguments.
fn notFound(diags: *diag.List, src: *const diag.Source, at: ast.Name, t: *const c_header.Table, body: ?*const Checker, called: ?usize) !void {
    const name = at.text;
    const mark_note = if (body) |c| c.cCallFixNote() else "";
    // A variable first: glibc's `stderr` is a macro of itself too.
    if (t.globals.get(name)) |g| {
        return report(diags, src, at.start, "c-global", try globalMessage(diags, name), try accessFix(diags, name, g.c_type, g.fixed == null, null, mark_note));
    }
    if (t.macros.get(name)) |m| {
        if (m.function_like) {
            return report(diags, src, at.start, "c-macro", try diags.print("`c::{s}` is a function-like macro of `c.h`, which only C can expand", .{name}), try wrapperFix(diags, name, m.params, mark_note));
        }
        // A field's name, `#define st_mtime st_mtim.tv_sec`: written after a value's `.`.
        if (m.path.len > 0) {
            const text = try c_structs.oneSpace(diags.arena, m.at.text);
            var holders: std.ArrayList(u8) = .empty;
            var n: usize = 0;
            for (t.records.keys(), t.records.values()) |spelling, r| {
                if (std.mem.indexOfScalar(u8, spelling, '.') != null or n == 3) continue;
                for (r.fields) |f| if (std.mem.eql(u8, f.name, m.path[0])) {
                    try holders.print(diags.arena, "{s}`{s}`", .{ if (n == 0) "" else " or ", try c_structs.shownName(diags.arena, t, spelling) });
                    n += 1;
                    break;
                };
            }
            const of = if (n > 0) try diags.print(" of a {s}", .{holders.items}) else "";
            // Not one name no struct has a field of, called: that is a function `c.h`
            // doesn't declare, below.
            if (m.path.len > 1 or n > 0 or called == null) return report(diags, src, at.start, "c-macro", try diags.print("`c::{s}` is a macro of `c.h`, `{s}`, which names a field: it stands after the `.` of a C struct's value, as C writes it, and after `c::` stands a function, a type or a constant", .{ name, text }), try diags.print("write it after the value's `.`, as `v.{s}`{s}", .{ name, of }));
        }
        const why = m.why orelse "not an expression";
        // A flag, as `#define _GNU_SOURCE`: no value to give, only whether it is defined.
        if (std.mem.eql(u8, why, "empty")) {
            const lower = try std.ascii.allocLowerString(diags.arena, name);
            const has = try diags.print("has_{s}", .{std.mem.trimStart(u8, lower, "_")});
            return report(diags, src, at.start, "c-macro", try diags.print("`c::{s}` is a macro of `c.h` defined as nothing, which holds no value, only whether it is defined", .{name}), try diags.print("add to `c.h`, under `#ifdef {s}`, `static inline int {s}(void) {{ return 1; }}`, and under `#else` one that returns 0; then write `c::{s}()`{s}", .{ name, has, has, mark_note }));
        }
        const said = if (std.mem.eql(u8, why, "a pointer"))
            "its value is a pointer"
        else if (std.mem.eql(u8, why, "a function pointer"))
            "its value is a function pointer"
        else if (std.mem.eql(u8, why, "not a constant"))
            "its value is worked out as the program runs"
        else if (std.mem.eql(u8, why, "not an expression"))
            "it is not an expression"
        else
            "its value is neither";
        // Called with arguments, or with none and a function or a function pointer: C
        // calls it, passing them on (a function has no type a value has).
        if (called) |n| if (n > 0 or m.c_type == null or std.mem.eql(u8, why, "a function pointer")) {
            const params = try diags.arena.alloc([]const u8, n);
            for (params, 0..) |*p, k| p.* = if (k < 26) try diags.print("{c}", .{@as(u8, 'a') + @as(u8, @intCast(k))}) else try diags.print("x{d}", .{k});
            return report(diags, src, at.start, "c-macro", try diags.print("`c::{s}` is a macro of `c.h` that names no function `c.h` declares: only C can expand it, and call what it stands for", .{name}), try wrapperFix(diags, name, params, mark_note));
        };
        // Worked out as the program runs, as `errno`: maybe a place C can assign.
        return report(diags, src, at.start, "c-macro", try diags.print("`c::{s}` is a macro of `c.h` that isn't a number or a string: {s}", .{ name, said }), try accessFix(diags, name, m.c_type, std.mem.eql(u8, why, "not a constant"), null, mark_note));
    }
    if (t.errors.len > 0) return;
    var near: Nearest = .{ .name = name };
    const maps = .{ t.functions.keys(), t.typedefs.keys(), t.constants.keys(), t.macros.keys(), t.globals.keys() };
    inline for (maps) |keys| for (keys) |k| {
        if (k.len > 0 and k[0] != '_') near.add(k, try diags.print("c::{s}", .{k}));
    };
    // A struct or a union by its tag: `c::struct_stat` for `struct stat`.
    for (t.records.keys()) |k| if (std.mem.indexOfScalar(u8, k, ' ')) |sp| if (std.mem.indexOfScalar(u8, k, '.') == null) {
        const tagged = try diags.print("{s}_{s}", .{ k[0..sp], k[sp + 1 ..] });
        if (k[sp + 1] != '_') near.add(tagged, try diags.print("c::{s}", .{tagged}));
    };
    for ([_][]const u8{ "struct_", "union_" }) |prefix| if (std.mem.startsWith(u8, name, prefix)) {
        const fix = try near.fix(diags.arena) orelse "`#include` in `c.h` the header that defines it";
        return report(diags, src, at.start, "unknown-type", try diags.print("`c.h` declares no `{s} {s}`, and nothing it includes does", .{ prefix[0 .. prefix.len - 1], name[prefix.len..] }), fix);
    };
    const fix = try near.fix(diags.arena) orelse "declare it in `c.h`, or `#include` there the header that declares it";
    try report(diags, src, at.start, if (body == null) "unknown-type" else "unknown-name", try diags.print("`c.h` declares no {s}`{s}`, and nothing it includes does", .{ if (body == null) "type " else "", name }), fix);
}

/// The declaration whose types are being read where a `c::` name can't stand in all of them
/// (design/c-abi.md, Being called from C).
pub const Exposed = struct {
    /// As an error names it, `make`, and the part read, "its signature".
    name: []const u8,
    part: []const u8,
    /// Written `pub`: in a module other packages import, it names no `c::` type.
    public: bool,
    /// Of an `export fn` the library's header shows, the header's file name: it names no
    /// `c::` type, `pub` or not, since the header can't include `c.h`.
    header: ?[]const u8,
};

/// `c::name`, written where a type is in a file of `file`: a typedef or an enum of `c.h`, of
/// the number type it is here; a typedef of a pointer, C's pointer under its name, `?Ptr<T>`
/// (`c::gzFile`, null included); a C struct (`c_structs.zig`), by a typedef's name or
/// `struct_x`, made in `types`, one not built only pointed to (`written_types.zig`'s `cNamed`
/// refuses it anywhere else); where `exposed`, if any, allows one. `.err` after an error.
pub fn written(diags: *diag.List, src: *const diag.Source, file: *const FileScope, types: *Types, name: ast.Name, exposed: ?Exposed) !Type {
    const h = file.c orelse {
        if (file.rejectedImport("c") != null) return .err;
        try file.missingImport(diags, src, name.start, "`c` is not imported in this file", null);
        return .err;
    };
    const t = &h.table.?;
    const bare: ast.Name = .{ .text = name.text["c::".len..], .start = name.start + @as(u32, "c::".len) };
    if (c_structs.spellingOf(t, bare.text)) |spelling| {
        const ty = try c_structs.recordType(types, h, spelling, src);
        const x = exposed orelse return ty;
        if (x.header) |shown| {
            try report(diags, src, name.start, "c-in-export", try diags.print("`{s}` is an `export fn` of a public module, which {s} declares, and {s} names `{s}`, a C struct of this package's `c.h`, which {s} can't include: the header is one file for every target", .{ x.name, shown, x.part, name.text, shown }), try diags.print("declare an `export struct` of the fields C's callers need, and copy them from the `{s}`", .{name.text}));
            return ty;
        }
        if (x.public) if (types.packages.get(src.package)) |p| if (p.exports(src.module)) {
            try report(diags, src, name.start, "c-in-pub", try diags.print("`{s}` has `pub` in a module other packages import, and {s} names `{s}`, a C struct of this package's `c.h`: `c::` names stay inside the package, so its API is the same on every target", .{ x.name, x.part, name.text }), "remove `pub`, or hold the fields other packages need in a struct of this package's own");
        };
        return ty;
    }
    const ct: ?CType = if (t.typedefs.get(bare.text)) |td|
        td.type
    else if (std.mem.startsWith(u8, bare.text, "enum_"))
        if (t.enums.get(try diags.print("enum {s}", .{bare.text["enum_".len..]}))) |e| e.type else null
    else
        null;
    const ty = try typeHere(diags, src, types, h, bare, bare.text, ct orelse {
        if (basicType(t.target, bare.text)) |here| {
            try diags.addEdit(src, name.start, "c-habit", try diags.print("`{s}` is no name of `c.h`: C's `{s}` is `{s}` here, the integer or float of its width and sign", .{ name.text, bare.text, here }), try diags.print("write `{s}`, or the name of a typedef the library declares for it", .{here}), try diags.arena.dupe(diag.Piece, &.{.{ .start = name.start, .end = @intCast(name.start + name.text.len), .text = here }}));
            return .err;
        }
        try notFound(diags, src, bare, t, null, null);
        return .err;
    }) orelse return .err;
    if (t.typedefs.contains(bare.text)) try types.useCName(h, bare.text, true);
    const x = exposed orelse return ty;
    if (x.header) |shown| {
        try inExport(diags, src, types, name, ty, try diags.print("`{s}` is an `export fn` of a public module, which {s} declares, and {s} names `{s}`", .{ x.name, shown, x.part, name.text }), shown, false);
        return ty;
    }
    if (x.public) if (types.packages.get(src.package)) |p| if (p.exports(src.module)) {
        const fix = if (ty.isNumber())
            try diags.print("write `{s}`, the type it is on this target, or remove `pub`", .{@tagName(ty)})
        else
            "remove `pub`, or keep the C type behind a type of the package";
        try report(diags, src, name.start, "c-in-pub", try diags.print("`{s}` has `pub` in a module other packages import, and {s} names `{s}`, a type of this package's `c.h`: `c::` names stay inside the package, so its API is the same on every target", .{ x.name, x.part, name.text }), fix);
    };
    return ty;
}

/// Reports C struct `shown`, named at `at`, that isn't built yet: `why` says why.
pub fn unbuiltRecord(diags: *diag.List, src: *const diag.Source, at: u32, why: []const u8, shown: []const u8) !void {
    try report(diags, src, at, "not-built", try diags.print("{s} not built yet", .{why}), try diags.print("until it is, hold the pointer C hands over, `?Ptr<{s}>`, or wrap it in C: a function of the package's C sources, declared in `c.h`, that takes and gives the numbers of its fields", .{shown}));
}

/// The type here of C's basic type `name`, a reserved word in C that no header declares, on
/// `target`: `i32` for `int`; null for another name.
fn basicType(target: @import("../target.zig").Target, name: []const u8) ?[]const u8 {
    const long: []const u8 = if (target.cDataModel().long_bits == 64) "i64" else "i32";
    const table = [_][2][]const u8{ .{ "int", "i32" }, .{ "long", long }, .{ "short", "i16" }, .{ "char", "u8" }, .{ "float", "f32" }, .{ "double", "f64" }, .{ "unsigned", "u32" }, .{ "signed", "i32" } };
    for (table) |row| if (std.mem.eql(u8, row[0], name)) return row[1];
    return null;
}

/// The type here of `ct`, a C type that `name`, written at `at`, takes, gives or stands
/// for: `typeAllowed`'s, and a C pointer, `?Ptr<T>` (see `pointerHere`). Null after the error
/// that says why not.
fn typeHere(diags: *diag.List, src: *const diag.Source, types: *Types, h: *c_header.Header, at: ast.Name, name: []const u8, ct: CType) !?Type {
    if (ct == .pointer) if (try pointerHere(types, h, src, ct.pointer)) |t| return t;
    return typeAllowed(diags, src, at, name, ct);
}

/// The type here of a C value of the pointer type `p` (design/c-abi.md, Calling C): `?Ptr<T>`,
/// `T` what it points to here: a number, `void`, a C struct (`c_structs.zig`, made in
/// `types` for `src`, built or only pointed to), or a pointer, `?Ptr<T>` again; `const` or not,
/// as no raw pointer here says read-only; to a function, C's function pointer
/// (`c_callbacks.zig`). Null for a pointer to an unsupported C type.
pub fn pointerHere(types: *Types, h: *c_header.Header, src: *const diag.Source, p: CType.Pointer) error{OutOfMemory}!?Type {
    const to: Type = switch (p.to.*) {
        .void => .void,
        .function => |f| try c_callbacks.fnType(types, h, f, src),
        .record => |r| try c_structs.recordType(types, h, r, src),
        .pointer => |q| try pointerHere(types, h, src, q) orelse return null,
        else => |to| typeOf(to) orelse return null,
    };
    return (try types.pointer(to)).optional();
}

/// Reports `c::` name `name`, of type `t`, which `what` says stands in what the library's
/// header `header` shows (`c-in-export`): for a number, the fix, an edit, writes `t`; for a C
/// struct, an `export struct` to copy it into.
pub fn inExport(diags: *diag.List, src: *const diag.Source, types: *const Types, name: ast.Name, t: Type, what: []const u8, header: []const u8, field: bool) !void {
    const message = try diags.print("{s}, a name of this package's `c.h`, which {s} can't include: the header is one file for every target", .{ what, header });
    // A C struct: no type of the language's stands for it.
    if (t.namedIndex() != null) return report(diags, src, name.start, "c-in-export", message, try diags.print("declare an `export struct` of the fields C's callers need, and copy them from the `{s}`", .{name.text}));
    if (!t.isNumber()) {
        // A function pointer's typedef: the `export fn` type of its signature, if one has it.
        if (c_callbacks.cFunction(types.typeSlice(), t)) |ft| {
            if (field) return report(diags, src, name.start, "c-in-export", message, "an `export struct` holds no function pointer yet: keep the struct C reads to numbers, and take the callback as a parameter of an `export fn`, of an `export fn` type");
            const written_for = try @import("fn_pointers.zig").writtenFor(diags.arena, ft, types.target.cDataModel()) orelse
                return report(diags, src, name.start, "c-in-export", message, try diags.print("an `export fn` type has no form yet for `{s}`, `{s}`: keep the pointer inside the package, set by an `export fn` C passes it to in a form it has", .{ name.text, ft.spelling }));
            const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = written_for }});
            return diags.addEdit(src, name.start, "c-in-export", message, try diags.print("`{s}` is `{s}`: write the `export fn` type of that signature, `{s}`, which the header writes out", .{ name.text, ft.spelling, written_for }), edit);
        }
        try report(diags, src, name.start, "c-in-export", message, "keep the C pointer inside the package: hold it in a struct of the package's, which the header shows as a handle");
        return;
    }
    const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = @tagName(t) }});
    try diags.addEdit(src, name.start, "c-in-export", message, try diags.print("`{s}` is `{s}` on this target: write `{s}`", .{ name.text, @tagName(t), @tagName(t) }), edit);
}

/// `ct`, a type of a C function of `h` the program calls, as lowering sees it; a
/// C struct is in `ts` by now.
fn externType(ts: *Types, h: *c_header.Header, src: *const diag.Source, ct: CType) !C.ExternType {
    return switch (ct) {
        .pointer => |ptr| .{ .pointer = .{ .read_only = ptr.@"const" } },
        .record => |r| .{ .value = try c_structs.recordType(ts, h, r, src) },
        .int => |i| .{ .int = i },
        else => .{ .value = typeOf(ct) orelse .err },
    };
}

/// The headers needed by C interop (see `C.CHeader`): those of `files` with a name used, or
/// an `export fn` passed as a callback.
pub fn headers(arena: Allocator, files: []const FileScope, ts: *Types, link: ?[]const []const u8) ![]const C.CHeader {
    var seen: std.ArrayList(*const c_header.Header) = .empty;
    var out: std.ArrayList(C.CHeader) = .empty;
    for (files) |f| {
        const h = f.c orelse continue;
        if (link) |modules| if (f.src.in_std and !@import("helpers.zig").isOneOf(f.src.module, modules)) continue;
        if (std.mem.indexOfScalar(*const c_header.Header, seen.items, h) != null or (h.used.count() == 0 and h.macro_fields.items.len == 0 and h.callbacks.items.len == 0 and h.pointer_calls.items.len == 0)) continue;
        try seen.append(arena, h);
        const t = &h.table.?;
        var externs: std.ArrayList(C.Extern) = .empty;
        for (h.used.keys(), h.used.values()) |name, declares| {
            if (!declares) continue;
            const fun = t.functions.getPtr(name) orelse continue;
            const params = try arena.alloc(C.ExternType, fun.params.len);
            for (params, fun.params) |*p, q| p.* = try externType(ts, h, f.src, q);
            const x = try externName(arena, h, name);
            // A function defined in the header is called through the side file's wrapper,
            // whose symbol is the checked wrapper name.
            try externs.append(arena, .{ .name = x, .symbol = if (fun.defined) x else fun.symbol, .params = params, .ret = try externType(ts, h, f.src, fun.result), .variadic = fun.variadic, .wraps = if (fun.defined) name else null, .declaration = .{ .package = h.prefix, .header = if (std.mem.eql(u8, h.prefix, "std")) h.shown else "c.h", .name = name, .prototype = fun } });
        }
        const lc = f.src.lineCol(f.c_import.?);
        const asked: c_header.Where = .{ .file = f.src.name, .line = lc.line, .col = lc.col, .text = f.src.lineText(lc.line) };
        try out.append(arena, .{ .path = h.path, .shown = h.shown, .dep = h.dep, .in_std = std.mem.eql(u8, h.prefix, "std"), .asked = asked, .table = t, .names = h.used.keys(), .externs = externs.items, .macro_fields = h.macro_fields.items, .callbacks = h.callbacks.items, .pointer_calls = h.pointer_calls.items });
    }
    return out.items;
}
