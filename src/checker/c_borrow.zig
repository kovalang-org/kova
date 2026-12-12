//! The arguments of a call of a C function (design/c-abi.md, Calling C):
//! a number or a C struct by value, and for a pointer parameter, what C borrows for the
//! call. With `x`, C borrows a number, a C struct or an `export struct` to read, through a
//! `const T*`; with `mut x`, a
//! place to change, through a `T*`; of a slice, a `List` or an array, its first item,
//! its length a separate argument; of a string literal, named constant or `ptr::CString`,
//! its NUL-terminated bytes. `null` passes for any
//! pointer. `void*` takes any of these. A variadic function's arguments past its last
//! parameter are numbers, which C promotes, or any of these but `x` of a number, which is
//! its value. One value borrowed with `mut` and passed again, or moved by a later argument,
//! has the errors of any call (`givenTwice`, `laterUse`).
//!
//! A raw pointer, `Ptr<T>` or `?Ptr<T>`, passes as it is, for a pointer to what it points to, and for
//! `void*` any; `?AnyPtr` for no other. A pointer to a pointer, as `strtol`'s `char **end`,
//! takes a place that holds one, `mut end` of a `?Ptr<u8>`; a pointer to a C struct, a C struct
//! borrowed as a number is, `mut ts` for `struct timespec *`, or a pointer, `?Ptr<c::FILE>`, the only
//! one for a struct that isn't built. A C function pointer takes a named callback or a
//! value with a matching C signature. A pointer result is `c_names.zig`'s.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Signature = @import("tables.zig").Signature;
const Given = @import("views.zig").Given;
const Borrowing = @import("views.zig").Borrowing;
const How = @import("views.zig").How;
const stripParens = @import("helpers.zig").stripParens;
const needsContext = @import("helpers.zig").needsContext;
const fromC = @import("helpers.zig").fromC;
const converts = @import("operators.zig").converts;
const c_callbacks = @import("c_callbacks.zig");
const fn_pointers = @import("fn_pointers.zig");
const optionalHandle = @import("exports.zig").optionalHandle;

/// What a parameter of a C function takes here.
pub const Param = union(enum) {
    number: Type,
    /// A C struct, by value.
    record: Type,
    pointer: Pointer,
    /// An argument a variadic function takes past its last parameter.
    extra,
};

pub const Pointer = struct {
    /// C's `const T*`: C only reads through it.
    read_only: bool,
    to: To,
    /// The parameter's C type, as C writes it: `const char *`.
    c_type: []const u8,
    /// To C's plain `char`: a C string, or a buffer of them, never one `u8`.
    chars: bool = false,

    pub const To = union(enum) {
        /// `void`: any value C can borrow, and any raw pointer.
        any,
        /// Of this type here: a number or a `bool`; a raw pointer, `?Ptr<u8>` for a `char **`;
        /// a C struct, `c::struct_timespec`, `c::FILE` for a `FILE *`; or a C function, whose
        /// pointer is C's function pointer (`c_callbacks.zig`).
        value: Type,
    };
};

/// An argument checked: what C receives, its type, and the place C borrows with `mut`.
const Checked = struct { arg: C.CArg, type: Type, borrowing: ?Borrowing = null };

/// The arguments `written` of the call `e` of C function `callee`, `c::name` or a function
/// pointer `ptr::call` calls, which takes `params`, one for each argument, checked; null
/// after an error.
pub fn args(c: *Checker, e: *const ast.Expr, callee: []const u8, params: []const Param, written: []const *ast.Expr) !?[]const C.CArg {
    // The call as the checks of any call read it: its name, for their messages.
    const sig: Signature = .{ .name = callee, .short = if (std.mem.startsWith(u8, callee, "c::")) callee[3..] else callee, .owner = null, .owner_text = null, .on_value = false, .src = c.src, .name_start = e.start, .line = 0, .in_test_file = false, .params = &.{}, .ret = null };
    const mark = c.views.borrowed_log.items.len;
    var borrowed: std.ArrayList(Borrowing) = .empty;
    defer for (borrowed.items) |l| c.endBorrowed(l);
    const given = try c.arena.alloc(Given, written.len);
    for (given, written, params, 0..) |*g, a, p, k| {
        const with_mut = a.kind == .borrow_mut;
        // An argument in the wrong mode has its error, and takes no part in the checks.
        const hold: @FieldType(Given, "hold") = switch (p) {
            .number, .record => if (with_mut) .none else .read,
            .pointer => |ptr| if (ptr.read_only == with_mut) .none else if (with_mut) .write else .read,
            .extra => if (with_mut) .write else .read,
        };
        g.* = .{ .expr = if (with_mut) a.kind.borrow_mut else a, .at = a.start, .param = .{ .name = "", .type = .err }, .hold = if (stripParens(a).kind == .null) .none else hold, .receiver = false, .label = try c.print("for its {s} value", .{ordinal(k)}) };
    }
    if (try c.givenTwice(e, sig, given)) {
        for (written) |a| try c.argAlone(a);
        return null;
    }
    const errors = c.diags.items.items.len;
    const out = try c.arena.alloc(C.CArg, written.len);
    var ok = true;
    for (written, params, out, given, 0..) |a, p, *o, *g, k| {
        const r = try arg(c, e, callee, k, a, p) orelse {
            ok = false;
            g.hold = .none;
            continue;
        };
        o.* = r.arg;
        g.type = r.type;
        // Items C borrows lie where they are found, not copied, even a primitive's.
        g.view = r.arg == .items;
        if (r.borrowing) |l| try borrowed.append(c.arena, l);
    }
    // Start the call's borrows after evaluating its arguments.
    for (borrowed.items) |l| try c.borrowedChange(l);
    if (!ok) return null;
    if (c.diags.items.items.len == errors and try c.givenTwice(e, sig, given)) return null;
    for (given) |g| if (g.hold == .write or (g.hold == .read and (g.view or !c.primitive(g.type.?)))) {
        if (try c.laterUse(e, g, mark, .call)) return null;
    };
    for (borrowed.items) |l| if (try c.borrowedNarrowed(e, null, written, l, .call)) return null;
    return out;
}

/// "first", "second", …, for argument `k`.
pub fn ordinal(k: usize) []const u8 {
    const words = [_][]const u8{ "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth" };
    return if (k < words.len) words[k] else "next";
}

/// Argument `k`, `a`, of the call `e` of `callee`, for `p`; null after an error.
fn arg(c: *Checker, e: *const ast.Expr, callee: []const u8, k: usize, a: *const ast.Expr, p: Param) !?Checked {
    const what = try c.print("its {s} value", .{ordinal(k)});
    switch (p) {
        .number => |t| {
            if (a.kind == .borrow_mut) {
                try c.argAlone(a.kind.borrow_mut);
                try c.report(a.start, "extra-mut", try c.print("`{s}` takes {f} for {s}, a number C is given by value, so it is passed without `mut`: with `mut`, C borrows a place through a pointer", .{ callee, diag.an(try c.tn(t)), what }), try c.print("write `{s}`", .{try c.inCall(e, a, c.source(a.kind.borrow_mut))}));
                return null;
            }
            const v = try c.expr(a, t);
            if (v.type == .err) return null;
            if (v.type != t) {
                const fix = if (converts(v.type, t)) try c.print("convert it, as in `{s}`", .{try c.converted(t, a)}) else try c.print("pass {f}", .{diag.an(try c.tn(t))});
                try c.report(a.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but this is {f}", .{ callee, diag.an(try c.tn(t)), what, diag.an(try c.tn(v.type)) }), fix);
                return null;
            }
            return .{ .arg = .{ .value = v }, .type = t };
        },
        .record => |t| {
            if (a.kind == .borrow_mut) {
                try c.argAlone(a.kind.borrow_mut);
                try c.report(a.start, "extra-mut", try c.print("`{s}` takes {f} for {s}, a C struct C is given a copy of, so it is passed without `mut`: with `mut`, C borrows a place through a pointer", .{ callee, diag.an(try c.tn(t)), what }), try c.print("write `{s}`", .{try c.inCall(e, a, c.source(a.kind.borrow_mut))}));
                return null;
            }
            const v = try c.expr(a, t);
            if (v.type == .err) return null;
            if (v.type != t) {
                try c.report(a.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but this is {f}", .{ callee, diag.an(try c.tn(t)), what, diag.an(try c.tn(v.type)) }), try c.print("pass {f}, as `{s}.zero()` makes", .{ diag.an(try c.tn(t)), try c.tn(t) }));
                return null;
            }
            return .{ .arg = .{ .value = v }, .type = t };
        },
        .pointer => |ptr| {
            if (stripParens(a).kind == .null) return .{ .arg = .null, .type = .err };
            if (ptr.to == .any) switch (try context(c, e, callee, what, a, ptr)) {
                .none => {},
                .err => return null,
                .borrowed => |r| return r,
            };
            if (a.kind == .borrow_mut) return borrowPlace(c, e, callee, what, a, ptr);
            const inner = stripParens(a);
            if ((inner.kind == .int or inner.kind == .float) and !(ptr.to == .value and ptr.to.value.isNumber())) {
                const pointer = if (ptr.to == .value) try c.tn((try c.table.list.pointer(ptr.to.value)).optional()) else "?AnyPtr";
                try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a pointer, `{s}`, and `{s}` is a number", .{ callee, ptr.c_type, what, pointer, c.source(inner) }), try c.print("pass a `{s}`, or `null` for none", .{pointer}));
                return null;
            }
            // A handle's pointer is used in place here (design/c-abi.md, A C handle).
            const v = try c.exprInPlace(a, try wanted(c, ptr, a));
            if (v.type == .err) return null;
            if (rawPointer(c, v.type)) |to| return pointerValue(c, callee, what, a, v, to, ptr);
            if (!ptr.read_only) return writeOnly(c, e, callee, what, a, v, ptr);
            return readValue(c, callee, what, a, v, ptr.to, ptr.c_type, ptr.chars);
        },
        .extra => {
            const inner = stripParens(a);
            if (inner.kind == .null) return .{ .arg = .null, .type = .err };
            // Of C's `...`, any pointer.
            const any: Pointer = .{ .read_only = false, .to = .any, .c_type = "..." };
            if (a.kind == .borrow_mut) return borrowPlace(c, e, callee, what, a, any);
            // A function, which no parameter gives a C type either.
            if (c_callbacks.namedFn(c, inner)) |i| {
                const name = c.source(inner);
                const fix = if (try c_callbacks.typedefFor(c, c.table.sigAt(i).*)) |td|
                    try c.print("write its C type, `c::{s}({s})`", .{ td, name })
                else
                    try c.print("write its C type, a typedef of `c.h` of the function pointer the documentation names, as `c::name_fn({s})`", .{name});
                try c.report(a.start, "c-callback", try c.print("`{s}` is passed to `{s}` among its variable arguments, where no parameter says the type of function pointer C reads", .{ name, callee }), fix);
                return null;
            }
            // No parameter gives a literal its type, nor a number of `c.h`, and C reads the
            // width its documentation says, which nothing checks: the call writes it. A
            // float literal is an `f64`, a `double`, as C promotes a float there.
            if (needsContext(inner) and try c.literalDefault(inner) == null) {
                try untypedExtra(c, callee, a);
                return null;
            }
            const v = try c.exprInPlace(a, null);
            if (v.type == .err) return null;
            // C promotes a small integer to an `int`, and an `f32` to a `double`.
            if (v.type.isNumber()) return .{ .arg = .{ .value = v }, .type = v.type };
            if (rawPointer(c, v.type)) |to| return pointerValue(c, callee, what, a, v, to, any);
            if (v.type == .string or isCString(c, v.type) or c.table.list.itemsOf(v.type) != null) return readValue(c, callee, what, a, v, .any, "...", true);
            const x = c.source(inner);
            // A field that is a number, which `%` reads by value.
            const number_field: ?[]const u8 = if (v.type.namedIndex()) |s| for (c.table.typeAt(s).fields) |f| {
                if (f.type.isNumber()) break f.name;
            } else null else null;
            const fix = if (converts(v.type, .i32))
                try c.print("convert it to the number `%` reads, as in `{s}`", .{try c.converted(.i32, a)})
            else if (number_field) |f|
                try c.print("pass a number `%` reads, as its field `{s}.{s}`; a C string for `%s`; or a place C writes through, with `mut`, as `sscanf` takes", .{ x, f })
            else
                "pass a number `%` reads; a C string for `%s`; or a place C writes through, with `mut`, as `sscanf` takes";
            try c.report(a.start, "type-mismatch", try c.print("`{s}` is {f}, passed to `{s}` among its variable arguments, which C's `%` conversions can't take: they take numbers, C strings and pointers", .{ x, diag.an(try c.tn(v.type)), callee }), fix);
            return null;
        },
    }
}

/// What `context` makes of an argument for a `void *`.
const Context = union(enum) { none, err, borrowed: Checked };

/// `a`, given to `callee` in the call `e` for `ptr`, a `void *`, where it is one of our
/// structs or enums, or a list of values C can't read directly: borrowed
/// as the context of an `export fn` passed by name in the call that takes its type in that
/// mode, `x` to read, `mut x` to change, with `const` or without, and with `mut` never to a
/// `const` one (`borrowPlace`'s `extra-mut`); else `c-context`, as anything else of ours
/// C borrows is. `none` leaves other arguments to ordinary C argument checking.
fn context(c: *Checker, e: *const ast.Expr, callee: []const u8, what: []const u8, a: *const ast.Expr, ptr: Pointer) !Context {
    const with_mut = a.kind == .borrow_mut;
    const place = if (with_mut) a.kind.borrow_mut else a;
    if (with_mut and ptr.read_only) return .none;
    const t = try pathType(c, stripParens(place)) orelse return .none;
    const types = c.table.types();
    const ours = optionalHandle(types, t) != null and !t.isOptional();
    const list = if (c.table.list.listOf(t)) |l| l.item else null;
    if (!ours and (list == null or readable(c, list.?))) return .none;
    const written = c.source(a);
    var found: ?u32 = null;
    const taker = c_callbacks.contextTaker(c, e.kind.path_call.args, t, with_mut, &found);
    if (ours) if (taker != null) {
        if (!with_mut) {
            // Its own place, not a copy: nothing changes it while C borrows it, and C may
            // keep the pointer.
            const v = try c.expr(place, t);
            if (v.type == .err) return .err;
            return .{ .borrowed = .{ .arg = .{ .context = v }, .type = v.type } };
        }
        const how: How = .{ .arrow = false, .callee = callee, .param = what, .short = callee, .want = t };
        if (!try c.borrowable(place, how, null)) return .err;
        try c.enterInPlace(place);
        const v = try c.placeExpr(place);
        c.leaveInPlace();
        if (v.type == .err) return .err;
        const borrow = try c.borrowedRef(place, v, v.type, how) orelse return .err;
        return .{ .borrowed = .{ .arg = .{ .borrowed = borrow.value }, .type = v.type, .borrowing = borrow.borrowing } };
    };
    try c.argAlone(place);
    const shown = try c.tn(t);
    const mode: []const u8 = if (with_mut) "mut " else "";
    if (found) |i| {
        const sig = c.table.sigAt(i).*;
        const param = if (sig.params.len > 0) sig.params[0] else null;
        const existing_name = if (param) |p| p.name else "";
        const name = if (existing_name.len != 0 and lexer.wordTag(existing_name) == .ident) existing_name else "_";
        if (!ours) {
            try c.report(a.start, "c-context", try c.print("C borrows the first item of `{s}`, {f}, as a buffer, and the `export fn` passed beside it can't take a list", .{ written, diag.an(shown) }), try c.print("hold the list in a struct such as `struct ListContext {{ items: {s} }}`, pass a value of that type as `{s}list_context`, and declare the callback parameter as `{s}: {s}ListContext`", .{ shown, mode, name, mode }));
            return .err;
        }
        const takes = if (param) |p| try c.print(" (`{s}` takes `{s}: {s}{s}`)", .{ sig.short, p.name, if (p.mut) "mut " else if (p.own) "own " else "", try c.tn(p.type) }) else "";
        try c.report(a.start, "c-context", try c.print("`{s}` borrows `{s}`, {f}, for {s}, a `{s}`, and no `export fn` passed in this call takes `{s}{s}`{s}: our layout is the compiler's, so one of our types goes to C only as a callback's own", .{ callee, written, diag.an(shown), what, ptr.c_type, mode, shown, takes }), try c.print("declare the callback on what it gets, `export fn {s}({s}: {s}{s}, …)`; if C keeps the address past this call, pass `ptr::of({s})`", .{ sig.short, name, mode, shown, written }));
        return .err;
    }
    if (!ours) return .none;
    try c.report(a.start, "c-context", try c.print("`{s}` borrows `{s}`, {f}, for {s}, a `{s}`, and its layout is the compiler's, which C can't read: one of our types goes to C only as the context of a callback passed beside it, an `export fn` that takes `{s}{s}`", .{ callee, written, diag.an(shown), what, ptr.c_type, mode, shown }), "pass a number, a `bool`, an `export struct` or a C struct, whose layout is C's, or a list, an array or a slice of them; or pass, in this call, the `export fn` C hands it to");
    return .err;
}

/// Whether C can read a value of type `t`: a number, a `bool`, an `export struct` or a C
/// struct (see `fits`).
fn readable(c: *Checker, t: Type) bool {
    if (t.isNumber() or t == .bool) return true;
    const k = t.namedIndex() orelse return false;
    return c.table.typeAt(k).exported or c.table.typeAt(k).c_record != null;
}

/// Reports `a`, a literal expression passed to `callee` among its variable arguments (see
/// `arg`), with no float literal, which is an `f64`. Its fix gives a number of `c.h` C's
/// type, an edit; a literal, the types C may read.
fn untypedExtra(c: *Checker, callee: []const u8, a: *const ast.Expr) !void {
    const x = try c.text(a);
    const message = try c.print("`{s}` is passed to `{s}` among its variable arguments, where no parameter gives it a type, and C reads it as the function's documentation says; nothing checks it", .{ x, callee });
    if (fromC(a)) |k| if (k.type) |t| {
        return c.reportEdit(a.start, "untyped-literal", message, .{ .start = a.start, .end = a.end, .text = try c.print("{s}({s})", .{ t, x }), .lead = try c.print("C's type for `{s}` is `{s}`: write ", .{ k.name, k.c_type }) });
    };
    // The callee is of `c.h`, so the file imports it.
    const long: []const u8 = if (c.file.c.?.table.?.target.cDataModel().long_bits == 64) "i64" else "i32";
    try c.report(a.start, "untyped-literal", message, try c.print("write its type: `i32({s})` for an `int`, `{s}({s})` for a `long` on this target, `f64({s})` for a `double`", .{ x, long, x, x }));
}

/// The type `a`, given for `ptr` with no `mut`, is checked for: a literal, the number `ptr`
/// points to; a `c::` call or an inline `ptr::cast` (for its diagnostic), `ptr`'s own pointer type; else
/// none.
fn wanted(c: *Checker, ptr: Pointer, a: *const ast.Expr) !?Type {
    const inner = stripParens(a);
    if (inner.kind == .path_call) {
        const call = inner.kind.path_call;
        const cast = std.mem.eql(u8, call.module.text, "ptr") and std.mem.eql(u8, call.name.text, "cast");
        if (std.mem.eql(u8, call.module.text, "c") or cast)
            return (try c.table.list.pointer(if (ptr.to == .any) .void else ptr.to.value)).optional();
    }
    // A C function pointer: an `export fn` is named, which it checks (`c_callbacks.value`).
    if (ptr.to == .value and c_callbacks.function(c.table.types(), ptr.to.value) != null) return (try c.table.list.pointer(ptr.to.value)).optional();
    return switch (inner.kind) {
        .string, .interp => null,
        else => if (ptr.to == .value and ptr.to.value.isNumber()) ptr.to.value else null,
    };
}

/// What a raw pointer of type `t`, `Ptr<T>` or `?Ptr<T>`, points to; null for any other type.
fn rawPointer(c: *Checker, t: Type) ?Type {
    if (c.table.list.pointee(t)) |to| return to;
    if (t.isOptional() and t.depth() == 1) return c.table.list.pointee(t.item());
    return null;
}

/// `v`, the raw pointer `a`, which points to `to`, given to `callee` for `ptr`: the pointer
/// as it is, where `ptr` points to `to` or to `void`, or the value has an `export fn`
/// type with the C signature `ptr` takes. A `AnyPtr` needs an explicit cast to any
/// other data pointer type.
fn pointerValue(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, v: *C.Expr, to: Type, ptr: Pointer) !?Checked {
    const want = switch (ptr.to) {
        .any => return changed(c, callee, what, a, v, ptr),
        .value => |t| t,
    };
    if (to == want) return changed(c, callee, what, a, v, ptr);
    const x = c.source(stripParens(a));
    const pointer = try c.tn((try c.table.list.pointer(want)).optional());
    const types = c.table.types();
    if (fn_pointers.ours(types, v.type) != null) if (c_callbacks.function(types, want)) |wf| {
        // Only a named callback gets an adapter. A value needs the exact C signature.
        const vf = c_callbacks.function(types, to).?;
        if (fn_pointers.one(wf, vf)) return changed(c, callee, what, a, v, ptr);
        const fix = if (wf.variadic or wf.convention)
            try c.print("pass a `{s}`", .{pointer})
        else if (c_callbacks.pointeeRankFix(wf, c.model())) |wrap|
            try c.print("pass a `{s}` from C, or {s}", .{ pointer, wrap })
        else
            try c.print("pass a `{s}`, or declare an `export fn` as C calls it and pass that function by name", .{pointer});
        const signature = if (std.mem.eql(u8, ptr.c_type, wf.spelling)) "" else try c.print(" (`{s}`)", .{wf.spelling});
        try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}`{s} for {s}, but `{s}` has the C signature `{s}`", .{ callee, ptr.c_type, signature, what, x, vf.spelling }), fix);
        return null;
    };
    if (to == .void and c_callbacks.function(types, want) == null) {
        const bare = try c.table.list.pointer(want);
        try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a `{s}`, and `{s}` is {f}, which points to something the program can't name, and is never taken for a pointer to something else", .{ callee, ptr.c_type, what, pointer, x, diag.an(try c.tn(v.type)) }), try c.voidFix(a, if (v.type.isOptional()) bare.optional() else bare, false));
        return null;
    }
    try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a `{s}`, and `{s}` is {f}", .{ callee, ptr.c_type, what, pointer, x, diag.an(try c.tn(v.type)) }), try c.print("pass a `{s}`", .{pointer}));
    return null;
}

/// `v`, the raw pointer `a`, given to `callee` for `ptr`, as it is: where `ptr` has no
/// `const`, a change of the handle whose pointer it is (see `pointers.changes`).
fn changed(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, v: *C.Expr, ptr: Pointer) !?Checked {
    if (!ptr.read_only) {
        const x = c.source(stripParens(a));
        const how = if (std.mem.eql(u8, ptr.c_type, "..."))
            try c.print("`{s}` takes `{s}` among its variable arguments, where nothing says C only reads what it points to", .{ callee, x })
        else
            try c.print("`{s}` takes `{s}` for {s}, with no `const`: C may change what `{s}` points to", .{ callee, ptr.c_type, what, x });
        if (!try c.cChanges(a, v, how)) return null;
    }
    return .{ .arg = .{ .pointer = v }, .type = v.type };
}

/// `x` for a `T*`, `ptr`, which C may write through, checked as `v`: an error, whose fix
/// passes it with `mut`.
fn writeOnly(c: *Checker, e: *const ast.Expr, callee: []const u8, what: []const u8, a: *const ast.Expr, v: *C.Expr, ptr: Pointer) !?Checked {
    // `&x`, which the parse read as `x`, has its error, which names the fix.
    if (a.start > 0 and c.src.text[a.start - 1] == '&') return null;
    if (v.type == .string) {
        try stringBytes(c, a, try c.print("`{s}` takes `{s}` for {s}, which C may write through, and the bytes of a `String` can't change", .{ callee, ptr.c_type, what }));
        return null;
    }
    const root = (try c.pathOf(a)).local;
    const fix: Checker.Fix = if (root) |i|
        try c.mutArgFix(a, i, try c.inCall(e, a, try c.print("mut {s}", .{c.source(a)})))
    else
        .{ .text = try c.print("with `mut`, C borrows a place: hold the value in a `var` first, as in `var {s} = {s}`, and pass `mut {s}`", .{ try c.freshName(), c.source(a), try c.freshName() }) };
    try c.reportFix(a.start, "missing-mut", try c.print("`{s}` takes `{s}` for {s}, which C may write through, so the call borrows it with `mut`", .{ callee, ptr.c_type, what }), fix);
    return null;
}

/// Reports a mutable borrow of a `String`'s bytes. The provisional rule requires a
/// `List<u8>` or an array for a writable buffer.
fn stringBytes(c: *Checker, a: *const ast.Expr, message: []const u8) !void {
    const x = c.source(stripParens(a));
    try c.report(a.start, "string-bytes", message, try c.print("pass a buffer C can write: a `List<u8>` or an array, as `var buf = [64]u8.filled(0)`, with `mut buf`; `String.over(buf[0..<n]).clone()` makes a string of the `n` bytes C wrote; or copy the bytes, `var bytes = List<u8>.from({s})`, and pass `mut bytes`", .{x}));
}

/// `mut place`, `a`, for `ptr`, which C may write through: the place borrowed, or the first
/// of its items.
fn borrowPlace(c: *Checker, e: *const ast.Expr, callee: []const u8, what: []const u8, a: *const ast.Expr, ptr: Pointer) !?Checked {
    const place = a.kind.borrow_mut;
    if (ptr.read_only) {
        try c.argAlone(place);
        try c.report(a.start, "extra-mut", try c.print("`{s}` takes `{s}` for {s}, which C only reads through, so it is passed without `mut`: `mut` marks a value the call may change", .{ callee, ptr.c_type, what }), try c.print("write `{s}`", .{try c.inCall(e, a, c.source(place))}));
        return null;
    }
    const want: Type = if (ptr.to == .value) ptr.to.value else .i32;
    const how: How = .{ .arrow = false, .callee = callee, .param = what, .short = callee, .want = want };
    const inner = stripParens(place);
    const whole = if (inner.kind == .slice) inner.kind.slice.object else inner;
    const mark = c.views.borrowed_log.items.len;
    // A `String`'s bytes never change, wherever it lies: that error first, whose fix
    // holds wherever the place is.
    if (try pathType(c, whole) == .string) {
        try c.argAlone(place);
        try stringBytes(c, place, try c.print("the bytes of a `String` can't change, so `{s}` can't be borrowed with `mut` by `{s}`", .{ c.source(inner), callee }));
        return null;
    }
    // A raw pointer of what `ptr` points to, borrowed: the address of the pointer.
    if (try pathType(c, whole)) |t| if (rawPointer(c, t)) |to| if (inner.kind != .slice and (ptr.to == .any or (ptr.to == .value and ptr.to.value == to))) {
        try c.argAlone(place);
        try c.reportEdit(a.start, "extra-mut", try c.print("`{s}` takes `{s}` for {s}, the pointer itself, and `mut {s}` passes the address of `{s}`", .{ callee, ptr.c_type, what, c.source(inner), c.source(inner) }), .of(a, c.source(inner)));
        return null;
    };
    if (!try c.borrowable(whole, how, null)) return null;
    // A handle's pointer field borrowed, `mut db.raw` for `sqlite3 **`, is used in place: C
    // writes the pointer into the field, as `=` does (design/c-abi.md, A C handle).
    try c.enterInPlace(whole);
    const v = try c.placeExpr(whole);
    c.leaveInPlace();
    if (v.type == .err) return null;
    if (v.type.base() == .string) {
        try stringBytes(c, place, try c.print("the bytes of a `String` can't change, so `{s}` can't be borrowed with `mut` by `{s}`", .{ c.source(inner), callee }));
        return null;
    }
    if (c.table.list.itemsOf(v.type)) |item| {
        if (!try fits(c, callee, what, inner, item, true, ptr.to, ptr.c_type)) return null;
        const borrow = try c.borrowedRef(whole, v, v.type, how) orelse return null;
        if (try @import("c_structs.zig").itemsOff(c, whole, borrow.value)) return null;
        const items = if (inner.kind == .slice)
            try c.sliceOf(inner, v, mark)
        else if (c.table.list.isSlice(v.type))
            v
        else if (c.table.list.arrayOf(v.type) != null)
            try c.arraySlice(v)
        else
            try c.new(try c.table.list.slice(item), .{ .as_slice = v });
        if (items.type == .err) return null;
        const address = try c.madeFor(borrow.value, items);
        // Both read and writable item addresses use the same C carrier.
        if (c.table.export_facts) try @import("facts.zig").noteWritableItems(c, address, c.scratchAlloc());
        return .{ .arg = .{ .items = address }, .type = v.type, .borrowing = borrow.borrowing };
    }
    // Not a list: the slice has its error.
    if (inner.kind == .slice) {
        _ = try c.sliceOf(inner, v, mark);
        return null;
    }
    if (ptr.chars) return oneChar(c, callee, what, inner, v.type, ptr.c_type, true);
    if (!try fits(c, callee, what, inner, v.type, false, ptr.to, ptr.c_type)) return null;
    const borrow = try c.borrowedRef(whole, v, v.type, how) orelse return null;
    return .{ .arg = .{ .borrowed = borrow.value }, .type = v.type, .borrowing = borrow.borrowing };
}

/// The type of the place `e` names, a local or a field of one, as declared (of an enum, a
/// field of the variant its arm narrows it to); null for another expression.
pub fn pathType(c: *Checker, e: *const ast.Expr) !?Type {
    const p = try c.pathOf(stripParens(e));
    var t = c.locals.items[p.local orelse return null].type;
    for (p.fields, 0..) |name, j| {
        const k = t.base().namedIndex() orelse return null;
        const info = c.table.typeAt(k).*;
        const r = if (info.isEnum()) r: {
            const subject: @import("flow.zig").Path = .{ .local = p.local, .fields = p.fields[0..j], .text = p.text };
            const note = @import("flow.zig").lastVariant(c.flow.notes.items, subject) orelse return null;
            break :r info.variantRecord(note.variant.?.index);
        } else info.record();
        t = r.fields[r.field(name) orelse return null].type;
    }
    return t.base();
}

/// `v`, the value of `a`, checked, for `to`, which C only reads through: to `chars` when
/// C's plain `char`.
fn readValue(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, v: *C.Expr, to: Pointer.To, c_type: []const u8, chars: bool) !?Checked {
    if (chars and isCString(c, v.type)) {
        if (v.type.isOptional()) {
            if (try c.notNarrowed(a, v.type)) return null;
            try c.report(a.start, "optional-use", "this `?ptr::CString` may be null", try c.guardFix(a, .{ "pass `", "`" }));
            return null;
        }
        const text = try c.new(.string, .{ .field = .{ .object = v, .index = 0 } });
        return .{ .arg = .{ .string = text }, .type = v.type };
    }
    if (v.type == .string) {
        const bytes = switch (to) {
            .any => true,
            .value => |t| t == .u8 or t == .i8,
        };
        if (!bytes) {
            try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, and `{s}` is a `String`, whose bytes are `u8`s", .{ callee, c_type, what, c.source(stripParens(a)) }), try c.print("pass {f}, or a list, an array or a slice of them", .{diag.an(try c.tn(to.value))}));
            return null;
        }
        if (!try cString(c, callee, what, a, v, chars)) return null;
        return .{ .arg = .{ .string = v }, .type = .string };
    }
    if (c.table.list.itemsOf(v.type)) |item| {
        if (!try fits(c, callee, what, a, item, true, to, c_type)) return null;
        // A slice as it is: `s.bytes()` too, which says something here, as `s` would be a C
        // string (above), so `wholeSlice`'s `whole-bytes` isn't for it.
        const items = if (c.table.list.isSlice(v.type)) v else try c.wholeSlice(a, v, try c.table.list.slice(item));
        return .{ .arg = .{ .items = items }, .type = items.type };
    }
    if (chars) return oneChar(c, callee, what, a, v.type, c_type, false);
    if (!try fits(c, callee, what, a, v.type, false, to, c_type)) return null;
    return .{ .arg = .{ .read = v }, .type = v.type };
}

/// Reports `a`, of type `t`, not a list, given to `callee` for a pointer to C's plain
/// `char`, `c_type`, which takes a C string or a buffer: never one byte. Returns null.
fn oneChar(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, t: Type, c_type: []const u8, borrowed: bool) !?Checked {
    const pass = if (borrowed) "pass a buffer, a list or an array of `u8`s, or a part of one, with `mut`" else "pass a C string (literal, string constant or `ptr::CString`), or a list, an array or a slice of `u8`s";
    try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, {s}, and `{s}` is {f}", .{ callee, c_type, what, if (borrowed) "a buffer of bytes" else "a C string or a buffer of bytes", c.source(stripParens(a)), diag.an(try c.tn(t)) }), pass);
    return null;
}

fn isCString(c: *Checker, t: Type) bool {
    const i = (if (t.isOptional() and t.depth() == 1) t.item() else t).namedIndex() orelse return false;
    const info = c.table.typeAt(i).*;
    return info.src.in_std and std.mem.eql(u8, info.src.module, "std::ptr") and std.mem.eql(u8, info.name, "ptr::CString");
}

/// Only static text or a checked `ptr::CString` may be borrowed as a C string.
fn cString(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, v: *const C.Expr, chars: bool) !bool {
    const inner = stripParens(a);
    const x = c.source(inner);
    if (v.kind == .string and (inner.kind == .string or inner.kind == .name or inner.kind == .path_call)) {
        if (std.mem.indexOfScalar(u8, v.kind.string, 0) == null) return true;
        try c.report(a.start, "c-string-nul", try c.print("`{s}` takes a C string for {s}, but `{s}` contains a NUL byte where C would stop", .{ callee, what, x }), "remove the NUL if it isn't part of the text; otherwise pass bytes and a separate length to an API that takes both");
        return false;
    }
    const message = try c.print("`{s}` takes a C string for {s}, and `{s}` is a `String` not known to be free of NUL bytes", .{ callee, what, x });
    // A clone of a NUL-free literal can just be passed as the literal.
    if (inner.kind == .method_call) {
        const m = inner.kind.method_call;
        const literal = stripParens(m.object);
        if (std.mem.eql(u8, m.name.text, "clone") and m.args.len == 0 and literal.kind == .string and std.mem.indexOfScalar(u8, literal.kind.string, 0) == null) {
            try c.reportEdit(a.start, "c-string", message, .of(a, c.source(literal)));
            return false;
        }
    }
    const receiver = if (inner.kind == .binary) try c.print("({s})", .{x}) else x;
    const bytes = if (@import("operators.zig").stringOverOf(inner)) |b| c.source(stripParens(b)) else try c.print("{s}.bytes()", .{receiver});
    const fix = if (chars) blk: {
        const path = try c.pathOf(inner);
        const owns_local = if (path.local) |i| blk2: {
            const l = c.locals.items[i];
            break :blk2 path.fields.len == 0 and !l.param and l.loop.item == null;
        } else false;
        const view = c.viewIn(inner, .string) != null;
        const into = if (v.kind == .clone or (v.kind == .call and !view))
            x
        else if (owns_local and !view)
            try c.print("own {s}", .{x})
        else
            try c.print("{s}.clone()", .{receiver});
        const name = try c.freshNamed("c_text");
        break :blk try c.print("with `import std::ptr`, write `let {s} = ptr::CString.from({s})` and test for null before passing `{s}`; if C takes the length too, pass `{s}` and its length instead", .{ name, into, name, bytes });
    } else try c.print("pass `{s}` and its length to an API that takes both, or use a `const char*` API with `ptr::CString.from({s}.clone())` and a null test", .{ bytes, receiver });
    try c.report(a.start, "c-string", message, fix);
    return false;
}

/// Whether a value of type `t`, or the items of `a` of that type when `items`, can be borrowed
/// for `to`, a pointer `c_type` of `callee` for `what`: a number, a `bool` or a C struct of
/// the type it points to, or for `void *`, a number, a `bool`, an `export struct` or a C
/// struct, whose layout is C's. Reports one that can't.
fn fits(c: *Checker, callee: []const u8, what: []const u8, a: *const ast.Expr, t: Type, items: bool, to: Pointer.To, c_type: []const u8) !bool {
    const x = c.source(stripParens(a));
    const is = if (items) try c.print("`{s}` holds {s}", .{ x, try plural(c, t) }) else try c.print("`{s}` is {f}", .{ x, diag.an(try c.tn(t)) });
    switch (to) {
        .value => |n| {
            if (t == n) return true;
            if (n.namedIndex()) |k| if (c.table.typeAt(k).c_record) |r| {
                if (r.unbuilt == null) {
                    try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a pointer to {f}, and {s}", .{ callee, c_type, what, diag.an(try c.tn(n)), is }), try c.print("pass {f}, as `{s}.zero()` makes, or a list, an array or a slice of them; or pass a `{s}`", .{ diag.an(try c.tn(n)), try c.tn(n), try c.tn((try c.table.list.pointer(n)).optional()) }));
                    return false;
                }
                try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a pointer to {f}, which only C makes, and {s}", .{ callee, c_type, what, diag.an(try c.tn(n)), is }), try c.print("pass the `{s}` C handed over", .{try c.tn((try c.table.list.pointer(n)).optional())}));
                return false;
            };
            // A pointer to a pointer, which C writes a pointer into.
            if (rawPointer(c, n)) |held| if (!items) {
                if (held == .void and rawPointer(c, t) != null) {
                    try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}: C writes a `void*` here, and `{s}` is {f}", .{ callee, c_type, what, x, diag.an(try c.tn(t)) }), try c.print("declare `var {s}: ?AnyPtr` if it is only passed on, or give `c.h` a `static inline` function that returns the pointer", .{x}));
                    return false;
                }
                try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, where C writes a pointer, {f}, and {s}", .{ callee, c_type, what, diag.an(try c.tn(n)), is }), try c.print("pass a place that holds one, as `var {s}: {s} = null`", .{ try c.freshName(), try c.tn(n) }));
                return false;
            };
            const fix = if (!items and converts(t, n))
                try c.print("pass {f}: convert it into a `var` first, as in `var {s}: {s} = {s}`", .{ diag.an(try c.tn(n)), try c.freshName(), try c.tn(n), try c.converted(n, a) })
            else
                try c.print("pass {f}, or a list, an array or a slice of them", .{diag.an(try c.tn(n))});
            try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, a pointer to {f}, and {s}", .{ callee, c_type, what, diag.an(try c.tn(n)), is }), fix);
            return false;
        },
        .any => {
            if (readable(c, t)) return true;
            try c.report(a.start, "type-mismatch", try c.print("`{s}` takes `{s}` for {s}, and {s}, whose layout is the compiler's, which C can't read", .{ callee, c_type, what, is }), "pass a number, a `bool`, an `export struct` or a C struct, whose layout is C's, or a list, an array or a slice of them");
            return false;
        },
    }
}

/// "`i32`s", "`Point`s".
fn plural(c: *Checker, t: Type) ![]const u8 {
    return c.print("`{s}`s", .{try c.tn(t)});
}
