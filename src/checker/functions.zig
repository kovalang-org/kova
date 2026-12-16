//! Function values: a function as a value, anonymous functions, callbacks.
//!
//! A function type, `fn(T, mut U) R`, is an instance of a generic declaration of the
//! compiler's, one for each shape: the modes of the parameters and whether it returns a value
//! (see `TypeInfo.func`), so a type parameter in one is replaced as in any instance. A
//! function's name, as `less`, `Point.len` or `ascii::is_digit`, is a value of the type its
//! signature gives (`funcValue`), and a call through a local of a function type is checked
//! against a signature made from the type (`callThrough`). A function that borrows a
//! parameter stands where the type takes it with `own` (`standsFor`): its value is then a
//! thunk, which calls it and drops the value (`C.Module.thunks`). `own` on plain data drops
//! from a function type (`Types.function`), so one that takes a type argument's plain data
//! with `own` matches a type that borrows it (`matchValue`), through a thunk too.
//!
//! An anonymous function, `fn(a: u32, b: u32) bool { … }`, is only an argument for a
//! parameter of a function type, whose header it writes (`anonArg`, `headerDiffers`). Its body is checked with the body it
//! is written in, by an inner `Checker` whose first locals are copies of this one's, each a
//! capture, read-only (`anonFunction`): what it reads of them is read where it is
//! evaluated, and the call neither borrows it with `mut` nor takes it (`capturedTwice`). It reads no
//! capability, and one that only passes its parameters on is a declared function's name
//! (`passesOn`). There are no packs: a callback gets no arguments passed beside it
//! (`argumentsBeside`). A parameter of a function type may hold one, so it is only called
//! and passed on (`callbackUse`); one taken with `own` holds a declared function, which the
//! body may keep, so it is given neither an anonymous function nor a read-only parameter
//! (`callbackKept`).

const std = @import("std");
const ast = @import("../ast.zig");
const written_types = @import("written_types.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Path = @import("flow.zig").Path;
const RawIo = @import("habits/io.zig").RawIo;
const stripParens = @import("helpers.zig").stripParens;
const moves = @import("moves.zig");
const Move = moves.Move;
const moveKey = moves.moveKey;
const Signature = @import("tables.zig").Signature;
const modeSaid = @import("tables.zig").modeSaid;
const modeWord = @import("tables.zig").modeWord;
const partsApart = @import("tables.zig").partsApart;
const Capability = @import("types.zig").Capability;
const Types = @import("types.zig").Types;
const slice_decl = @import("types.zig").slice_decl;
const Given = @import("views.zig").Given;
const Within = @import("views.zig").Within;

/// What a `Checker.LocalDecl` holds about a local an anonymous function reads, or its parameter:
/// `l.anon`.
pub const LocalState = struct {
    /// A parameter of a function type, borrowed: it may hold an anonymous function,
    /// whose context is the caller's, so it is only called and passed on where a
    /// function type is taken (see `callbackUse`).
    callback: bool = false,
    /// A parameter of an anonymous function, whose type and mode come from the
    /// function type it is passed for, not from its own text (see `callbackKept`).
    param: bool = false,
    /// In the body of an anonymous function: a local of the body it is written in,
    /// which it reads borrowed for the call it is passed to (see `anonFunction`).
    capture: bool = false,
};

/// Ends the message of an error at a read, in an anonymous function, of a local of the body
/// it is made in, before the line it is made on.
pub const anon_read = "; the anonymous function reads it where the function is made, on line ";

/// The value of function `i`, named at `e`, as `less` or `Point.len`: its address, of
/// the function type its signature gives, the value it is declared on first. `on` is
/// the type it is named on, which gives a function of a generic type its type
/// arguments. The expected function type supplies any remaining ones. A function that
/// returns a view has no value.
pub fn funcValue(c: *Checker, e: *const ast.Expr, i: u32, on: ?Type) !*C.Expr {
    const sig = c.table.sigAt(i).*;
    if (!c.visible(i)) {
        try c.report(e.start, "test-only", try c.print("`{s}` is declared in the test file {s}, and an ordinary file can't use what a test file declares", .{ try c.named(sig), sig.src.name }), try c.print("move `{s}` to an ordinary file of the module", .{try c.named(sig)}));
        return c.err_expr;
    }
    const cap = internalCapabilityMethod(c, sig);
    // Name the public replacement for raw I/O before the generic privacy error.
    if (cap == .io) if (RawIo.named(sig.short)) |raw| {
        try reportRawIoValue(c, e, sig, raw);
        return c.err_expr;
    };
    if (!c.reaches(i)) {
        try c.privateFn(e.start, i);
        return c.err_expr;
    }
    // An iterator is no function to hold: it gives its items to a `for`.
    if (sig.iterator) {
        const on_value = sig.on_value and !sig.misdeclared;
        const name = if (on_value) try c.print("{s}.{s}", .{ sig.params[0].name, sig.short }) else c.source(e);
        const args = if (sig.params.len > @intFromBool(on_value)) "…" else "";
        const text = try c.print("{s}({s})", .{ name, args });
        if (!try @import("habits.zig").iteratorValue(c, e.start, sig, text, &.{})) try c.iteratorCall(e.start, sig, text);
        return c.err_expr;
    }
    if (cap) |kind| {
        try reportInternalCapabilityMethod(c, e.start, c.source(e), sig.short, kind);
        return c.err_expr;
    }
    try c.calls.append(c.arena, i);
    if (sig.view) |k| {
        try c.report(e.start, "view-value", try c.print("`{s}` returns a view, `{s} in {s}`, so it can't be a function value yet: a function type has no parameter names for `in` to name", .{ try c.named(sig), try c.tn(sig.ret.?), sig.params[k].name }), try c.print("pass a function that returns an owner in its place: one that returns what `{s}` gives, with `.clone()`", .{try c.named(sig)}));
        return c.err_expr;
    }
    const bound = if (on) |t| try c.boundBy(i, t, false) else try c.unbound(i);
    // The type arguments written after this value, and not after a value inside it.
    const written_args = if (c.call.written) |w| if (w.value == e) w.args else null else null;
    if (written_args != null) c.call.written = null;
    if (!try @import("type_args.zig").seedValue(c, e, &sig, bound, written_args)) return c.err_expr;
    if (std.mem.indexOfScalar(?Type, bound, null) != null) {
        if (c.type_hint == .err) return c.err_expr;
        if (c.type_hint) |wanted| if (c.table.list.funcOf(wanted)) |f| {
            var interface_param: ?usize = null;
            if (!try matchValue(c, sig, bound, f, &interface_param)) {
                // The type before the dot is already fixed, even when the function's
                // own parameters can't be inferred.
                const args = if (sig.owner_type_params == 0) sig.type_params else args: {
                    const types = try c.arena.dupe(Type, sig.type_params);
                    for (types[0..sig.owner_type_params], bound[0..sig.owner_type_params]) |*a, b| a.* = b orelse a.*;
                    break :args types;
                };
                const written = try c.sigType(sig, args);
                if (written == .err) return c.err_expr;
                const receiver = if (sig.on_value and f.params.len > 0) c.table.list.funcOf(written).?.params[0] else null;
                const fix = if (interface_param != null and std.mem.indexOfScalar(?Type, bound, null) == null) fix: {
                    // Before suggesting a signature change, check that the inferred
                    // instance could otherwise be used at this site.
                    const inferred = try c.arena.alloc(Type, bound.len);
                    for (inferred, bound) |*t, b| t.* = b.?;
                    const calls = @import("calls.zig");
                    const name = if (on != null) c.source(e) else try c.named(sig);
                    if (!try calls.constraintsMet(c, e.start, name, sig.type_params, inferred, .value)) return c.err_expr;
                    if (!try calls.valuelessMet(c, e.start, &sig, inferred, .value)) return c.err_expr;
                    break :fix try concreteParameterFix(c, sig, interface_param.?, f.params[interface_param.?]);
                } else if (receiver != null and receiver.? != f.params[0])
                    try c.print("use `{s}` as the first parameter of the wanted function type, or pass a function that takes `{s}`", .{ try c.tn(receiver.?), try c.tn(f.params[0]) })
                else
                    try c.print("declare `fn adapt{s}` that calls `{s}`, adjusting the arguments or converting the result as needed; use `adapt` here", .{ (try c.fnExample(wanted))[4..], c.source(e) });
                try c.report(e.start, "type-mismatch", try c.print("`{s}` has signature {f}, which can't match the wanted function type {f}", .{ c.source(e), try written_types.signatureType(c, written, sig), try written_types.typeAt(c, wanted, c.src, null) }), fix);
                return c.err_expr;
            }
        };
    }
    const type_args = try c.arena.alloc(Type, bound.len);
    for (sig.type_params, bound, type_args) |p, b, *t| t.* = b orelse {
        try c.report(e.start, "generic-value", try c.print("`{s}` is generic: the function type wanted here must tell which type `{s}` is", .{ c.source(e), try c.tn(p) }), try genericValueFix(c, e, sig, bound));
        return c.err_expr;
    };
    if (type_args.len > 0) {
        const calls = @import("calls.zig");
        if (!try calls.constraintsMet(c, e.start, if (on != null) c.source(e) else try c.named(sig), sig.type_params, type_args, .value)) return c.err_expr;
        if (!try calls.valuelessMet(c, e.start, &sig, type_args, .value)) return c.err_expr;
    }
    const t = try c.sigType(sig, type_args);
    if (t == .err) return c.err_expr;
    // A value of a function type may be given an anonymous function for a parameter of
    // a function type, which a parameter that is a type parameter may store.
    const ft = c.table.list.funcOf(t).?;
    for (sig.params, ft.params, ft.modes) |p, given, mode| {
        if (!callbackLayoutChanges(c.table.list, p, given, mode)) continue;
        try c.report(e.start, "callback-value", try c.print("`{s}` can't be a function value: the value would take `{s}` as {f}, which may be given an anonymous function, but `{s}` takes `{s}` as `{s}`, which it may store", .{ c.source(e), p.name, diag.an(try c.tn(given)), try c.named(sig), p.name, try c.tn(p.type) }), try c.print("call `{s}(…)` by its name, with a declared function for `{s}`", .{ c.source(e), p.name }));
        return c.err_expr;
    }
    const callback = sig.single_type_params.len != 0 and c.standsFor(t, c.type_hint orelse .err);
    try c.genericUse(i, type_args, callback);
    if (!c.diags.trial and i < c.table.function_values.len) {
        if (c.table.list.job) |job| try job.function_values.append(job.scratch, i) else c.table.function_values[i] = true;
    }
    return c.new(t, .{ .func = .{ .func = i, .type_args = type_args } });
}

/// A parameter of a type parameter (unlike an explicit `fn` parameter) receives
/// declared function values only, even when substitution gives it a function type: a
/// value of the function whose type borrows it there, `mode`, could be given an anonymous
/// one. Taken with `own` or `mut`, as `fn(own fn(u32) u32)`, the value's parameter holds
/// a declared function too.
pub fn callbackLayoutChanges(types: *const Types, declared: Signature.Param, concrete: Type, mode: C.Mode) bool {
    return mode == .borrow and !declared.mut and types.funcOf(declared.type) == null and types.funcOf(concrete) != null;
}

/// Whether the call rule hides a method, including an inherited dispatch slot. A
/// function on the type itself, like `testing::World.new`, is not a method.
pub fn internalCapabilityMethod(c: *Checker, sig: Signature) ?Capability {
    if (c.src.in_std or !sig.on_value) return null;
    const cap = c.table.list.capability(Type.ofNamed(sig.owner orelse return null)) orelse return null;
    return if (cap.publicMethod(sig.short) and narrowingExample(cap, sig.short) == null) null else cap;
}

/// Reports a raw `std::Io` function named as a value, with its public replacement.
fn reportRawIoValue(c: *Checker, e: *const ast.Expr, sig: Signature, r: RawIo) !void {
    // `std::Io`'s function takes `io` first and the module's last: each call of the
    // value given more than `io` changes too, so that fix is words.
    const swapped = sig.params.len > 1;
    try c.reportFix(e.start, "not-built", try c.print("`{s}` is a function of `std::Io` that only `std` calls: a program does I/O through the functions of a module, which take `io`", .{c.source(e)}), try c.fixIf(!swapped, .{ .start = e.start, .end = e.end, .text = r.value, .lead = "name ", .note = try c.print(", of type `{s}`{s}", .{ r.type, if (swapped) ", which takes `io` last: each call passes it after the rest" else "" }), .import = r.module }));
}

/// Narrowings have no function value: only the direct method call records the world it borrows.
fn narrowingExample(cap: Capability, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "until")) return switch (cap) {
        .io => "io.until(stop)",
        .cpu => "cpu.until(stop)",
        .capability => null,
    };
    if (cap == .io and std.mem.eql(u8, name, "within")) return "io.within(limit)";
    if (cap == .io and std.mem.eql(u8, name, "cpu")) return "let cpu = io.cpu()";
    return null;
}

/// Do not suggest calling an internal method on a value when it is named on the type.
pub fn reportInternalCapabilityMethod(c: *Checker, at: u32, written: []const u8, name: []const u8, cap: Capability) !void {
    if (narrowingExample(cap, name)) |example| return c.report(at, "capability-place", "a narrowing must be called on its capability, not named as a function", try c.print("write `{s}` so the checker can track the borrowed world", .{example}));
    const raw = if (cap == .io) RawIo.named(name) else null;
    const fix = if (raw) |r|
        try c.print("use `{s}` instead, with `io` last{s}", .{ r.value, try c.file.importIt(c.arena, c.file.modules.find(r.module).?) })
    else
        try c.print("pass `{s}` where a function takes it, or use `taskgroup ({s}) {{ … }}` to run tasks", .{ cap.word(), cap.word() });
    try c.report(at, "not-built", try c.print("`{s}` is an internal requirement of `{s}` that only `std` calls", .{ written, cap.typeName() }), fix);
}

/// Show a typed binding when the remaining arguments are known to admit a number.
fn genericValueFix(c: *Checker, e: *const ast.Expr, sig: Signature, bound: []const ?Type) ![]const u8 {
    const fallback = "write a matching function type on the binding, or give the enclosing call a typed argument that determines it";
    const args = try c.arena.alloc(Type, bound.len);
    for (sig.type_params, bound, args) |p, b, *a| {
        const info = c.table.typeAt(p.namedIndex().?).*;
        a.* = b orelse if (info.numeric.count() != 0) @import("numeric.zig").exampleType(info.numeric) orelse return fallback else return fallback;
    }
    const errors = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(errors);
    if (!try @import("calls.zig").constraintsMet(c, e.start, c.source(e), sig.type_params, args, .value)) return fallback;
    const sample = try c.sigType(sig, args);
    if (sample == .err) return fallback;
    return c.print("give it a type before using it, as in `let callback: {s} = {s}`", .{ try c.tn(sample), c.source(e) });
}

/// Match a declared function against the expected signature. Top-level modes follow
/// the same rule as for any named function value (`standsFor`); nested types are exact.
/// A parameter taken with `own` matches a borrow of plain data, where `own` means nothing
/// (see `Types.function`).
fn matchValue(c: *Checker, sig: Signature, bound: []?Type, wanted: Types.FuncType, interface_param: ?*?usize) !bool {
    if (sig.params.len != wanted.params.len or (sig.ret == null) != (wanted.ret == null)) return false;
    var mismatch: ?usize = null;
    for (sig.params, wanted.params, wanted.modes, 0..) |p, t, mode, k| {
        if (mode != .own and p.mut != (mode == .mut)) return false;
        if (mode == .borrow and p.own and !try c.table.list.ownMeansNothing(t)) return false;
        if (matchType(c, sig.type_params, bound, p.type, t)) continue;
        if (interface_param == null or mismatch != null or mode != (if (p.mut) C.Mode.mut else .borrow) or !concreteFor(c.table.list, p.type, t)) return false;
        mismatch = k;
    }
    if (sig.ret) |r| if (!matchType(c, sig.type_params, bound, r, wanted.ret.?)) return false;
    if (interface_param) |out| out.* = mismatch;
    return mismatch == null;
}

fn concreteFor(types: *const Types, iface: Type, concrete: Type) bool {
    return types.iface(iface) != null and types.iface(concrete) == null and !types.isOpen(concrete) and types.satisfies(concrete, iface.namedIndex().?);
}

fn concreteParameterFix(c: *Checker, sig: Signature, k: usize, concrete: Type) ![]const u8 {
    const p = sig.params[k];
    const typ = try c.table.typeName(c.arena, concrete, sig.src);
    return c.print("declare `{s}: {s}{s}` in `{s}` to match the callback type, or pass a wrapper with this exact function type if other uses need the interface parameter; implementing the interface does not make the function types match", .{ p.name, if (p.mut) "mut " else "", typ, try c.named(sig) });
}

/// The fix for a named callback whose only mismatch is an interface in place of the
/// concrete type the caller passes. The signatures still have to match.
pub fn callbackInterfaceFix(c: *Checker, value: *const C.Expr, wanted: Type) !?[]const u8 {
    if (value.kind != .func) return null;
    const types = c.table.list;
    const from = types.funcOf(value.type) orelse return null;
    const to = types.funcOf(if (wanted.isOptional()) wanted.item() else wanted) orelse return null;
    if (from.ret != to.ret or !std.mem.eql(C.Mode, from.modes, to.modes)) return null;
    var mismatch: ?usize = null;
    for (from.params, to.params, 0..) |a, b, k| {
        if (a == b) continue;
        if (mismatch != null or !concreteFor(types, a, b)) return null;
        mismatch = k;
    }
    const k = mismatch orelse return null;
    return try concreteParameterFix(c, c.table.sigAt(value.kind.func.func).*, k, to.params[k]);
}

/// Unlike call arguments, the parts of a function type don't wrap or convert.
fn matchType(c: *Checker, params: []const Type, bound: []?Type, written: Type, wanted: Type) bool {
    if (written == .err or wanted == .err) return false;
    if (written.isOptional()) return wanted.isOptional() and matchType(c, params, bound, written.item(), wanted.item());
    if (written.isUnion()) return wanted.isUnion() and
        matchType(c, params, bound, written.unionValue(), wanted.unionValue()) and
        matchType(c, params, bound, written.unionError(), wanted.unionError());
    if (wanted.isUnion()) return false;
    if (std.mem.indexOfScalar(Type, params, written)) |k| {
        if (bound[k]) |b| return b == wanted;
        bound[k] = wanted;
        return true;
    }
    if (wanted.isOptional()) return false;
    const p = c.table.typeAt(written.namedIndex() orelse return written == wanted).*;
    const a = c.table.typeAt(wanted.namedIndex() orelse return false).*;
    if (p.generic == null) return written == wanted;
    if (p.generic != a.generic) return false;
    // An `AnyPtr` is no `Ptr<T>` (`calls.unify`).
    if (p.pointer and a.args[0] == .void) return false;
    for (p.args, a.args) |x, y| if (!matchType(c, params, bound, x, y)) return false;
    return true;
}

// Anonymous functions. `fn(a: u32, b: u32) bool { … }` is only an argument for a
// parameter of a function type, whose header it writes (see `anonArg`). Its body is checked here, with
// the body it is written in: an inner `Checker` whose first locals are copies of this
// body's, each a capture, then its parameters (see `anonFunction`). A capture is read
// borrowed for the call: never assigned, borrowed with `mut` or `->`, or moved, and the call
// neither borrows it with `mut` nor takes it (see `capturedTwice`). A parameter of a function type may
// hold one, so it is only called and passed on (see `callbackUse`); a function value
// stored anywhere names a function.

/// Reports `e`, a read of local `i`, a parameter of a function type, other than its
/// call or its passing to a parameter of a function type.
pub fn callbackUse(c: *Checker, e: *const ast.Expr, i: u32) !void {
    const l = c.locals.items[i];
    c.locals.items[i].reads += 1;
    const t = try c.tn(l.type);
    // A function's own parameter may be taken with `own`, which keeps a declared function.
    const keep = if (l.anon.param)
        "to store a function, store a declared function by its name"
    else
        try c.print("to keep the function it is given, take it with `own`, `{s}: own {s}`, which holds a declared function only", .{ l.name, t });
    try c.report(e.start, "callback-escape", try c.print("`{s}` is a parameter of the function type `{s}`, which may hold an anonymous function that borrows its caller's locals for the call, so it is only called or passed on: never bound to a local, stored or returned", .{ l.name, t }), try c.print("call it, as `{s}(…)`, or pass it where `{s}` is taken; {s}", .{ l.name, t, keep }));
}

/// Reports `arg` when it names a parameter of a function type that borrows, given to
/// `callee` for `param`, which takes it with `own` and may keep it. True when reported.
pub fn callbackKept(c: *Checker, arg: *const ast.Expr, callee: []const u8, param: []const u8) !bool {
    const x = stripParens(arg);
    if (x.kind != .name) return false;
    const i = c.findLocal(x.kind.name) orelse return false;
    const l = c.locals.items[i];
    if (!l.anon.callback) return false;
    c.locals.items[i].reads += 1;
    const t = try c.tn(l.type);
    const fix = if (l.anon.param)
        try c.print("`{s}` is a parameter of this anonymous function, whose header is the one the function type it is passed for asks for: write `own {s}` in both, in place of `{s}`, so a declared function is passed for it", .{ l.name, t, t })
    else
        try c.print("take `{s}` with `own` too, `{s}: own {s}`, so its callers pass a declared function", .{ l.name, l.name, t });
    try c.report(x.start, "callback-escape", try c.print("`{s}` is a parameter of the function type `{s}`, which may hold an anonymous function that borrows its caller's locals for the call, and `{s}` takes {s} with `own`, so it may keep it", .{ l.name, t, callee, param }), fix);
    return true;
}

/// Counts a read of local `i` that keeps it (see `ownKept`): anything but its call or its
/// passing to a parameter that borrows a function.
pub fn ownRead(c: *Checker, i: u32) void {
    if (!c.callback_ok) ownKept(c, i);
}

/// Counts local `i` as kept, when it is an `own` parameter of a function type, or a
/// capture that may be one, as for `unused-own` a move of any other `own` parameter does:
/// a read that keeps it (`ownRead`), or its copy into a task, which a `spawn` makes even of
/// an argument its function borrows. A capture's count is the outer local's (see
/// `anonFunction`).
pub fn ownKept(c: *Checker, i: u32) void {
    const l = &c.locals.items[i];
    if ((l.own_param or l.anon.capture) and c.table.list.funcOf(l.type) != null) l.moves += 1;
}

/// Reports `e`, an anonymous function anywhere but as an argument. One that reads the
/// body around it is written as the argument itself; a declared function, which is a
/// value, reads only its parameters.
pub fn anonPlace(c: *Checker, e: *const ast.Expr) !void {
    const a = e.kind.anon;
    // Written in another language's form, it has had its error.
    if (a.reported != null) return;
    const message = "an anonymous function is only an argument for a parameter of a function type: it borrows the locals it reads for that call, so it can't be bound to a local, stored or returned";
    if (anonReads(c, a)) |name| {
        try c.report(e.start, "anonymous-place", message, try c.print("it reads `{s}` of the body around it, which only an argument may: write it as the argument itself, where the function is passed; a declared function, a value that can be stored, reads only its parameters", .{name}));
        return;
    }
    try c.report(e.start, "anonymous-place", message, try c.print("declare it at the top level, as `{s} {{ … }}`, and use its name, a value that can be stored", .{try namedHeader(c, a)}));
}

/// The header of anonymous function `a` as a declaration's, `fn name(x: u32) u32`, with
/// `T` for a type left out.
fn namedHeader(c: *Checker, a: ast.Anon) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.arena, "fn name(");
    for (a.params, 0..) |q, k| try out.print(c.arena, "{s}{f}", .{ if (k > 0) ", " else "", if (q.type_name.text.len > 0) q else ast.Param{ .name = q.name, .mode = q.mode, .type_name = .{ .text = "T", .start = q.name.start } } });
    try out.append(c.arena, ')');
    if (a.ret) |r| try out.print(c.arena, " {s}", .{r.text});
    return out.items;
}

/// The first name of the body around it that anonymous function `a` reads, or null when
/// it reads none. Its parsed body is walked, so a word in a string or a comment, a field
/// or a pattern's binding is no read.
fn anonReads(c: *Checker, a: ast.Anon) ?[]const u8 {
    const Walk = struct {
        c: *Checker,
        params: []const ast.Param,
        found: ?[]const u8 = null,

        fn name(w: *@This(), n: []const u8) void {
            for (w.params) |q| if (std.mem.eql(u8, q.name.text, n)) return;
            if (w.c.findLocal(n) != null) w.found = n;
        }

        pub fn expr(w: *@This(), e: *const ast.Expr) void {
            if (w.found != null) return;
            switch (e.kind) {
                .name => |n| return w.name(n),
                // A local that holds a function value is read by its call.
                .call => |x| w.name(x.callee.text),
                else => {},
            }
            e.children(w);
        }
    };
    var w: Walk = .{ .c = c, .params = a.params };
    ast.walk(a.body, &w);
    return w.found;
}

/// Reports a change, `what`, of `name` at `at`, a capture of the anonymous function
/// being checked.
pub fn captureChange(c: *Checker, at: u32, name: []const u8, what: []const u8) !void {
    try c.report(at, "capture-change", try c.print("`{s}` is a local of the body this anonymous function is written in, which it borrows read-only for the call, so it can't {s}", .{ name, what }), "change it outside the anonymous function, before or after the call: an anonymous function changes only its own locals and the `mut` parameters its function type gives it");
}

/// Checks `arg`, an anonymous function, for `declared`, the parameter `param` of a call
/// of `sig`, whose type is `want`, or null when a type parameter in it is not known: an
/// anonymous function's header is checked against the parameter's type, and fixes no
/// type parameter, so the others give them (provisional). Null after an
/// error.
pub fn anonArg(c: *Checker, call: *const ast.Expr, sig: *const Signature, arg: *const ast.Expr, want: ?Type, declared: Signature.Param, param: []const u8, bound: []const ?Type) !?*C.Expr {
    const generic = declared.type;
    // Its header as a declared function's, for a fix that declares one.
    const named = try namedHeader(c, stripParens(arg).kind.anon);
    // A place borrowed with `mut` may be given a function value, which is stored.
    if (declared.mut and c.table.list.funcOf(generic) != null) {
        try c.report(arg.start, "anonymous-place", try c.print("`{s}` borrows {s} with `mut`, a place it may give a new function, and an anonymous function is only an argument for a parameter of a function type, which it reads for the call", .{ try c.named(sig), param }), try c.print("declare a function at the top level, as `{s} {{ … }}`, and pass a `var` that holds it: `var f = name`, then `mut f`", .{named}));
        return null;
    }
    // An `own` function type holds a declared function, which the callee may keep.
    if (declared.own and c.table.list.funcOf(generic) != null) {
        try c.report(arg.start, "anonymous-place", try c.print("`{s}` takes {s} with `own`, so it may keep the function, and an anonymous function can't be kept: it borrows the locals it reads for the call alone", .{ try c.named(sig), param }), try c.print("declare a function at the top level, as `{s} {{ … }}`, and pass its name", .{named}));
        return null;
    }
    const t = want orelse {
        const of = c.table.typeAt(c.table.list.firstUnbound(sig.type_params, bound, generic).?.namedIndex().?).name;
        try c.report(arg.start, "type-argument-unknown", try c.print("`{s}` can't work out `{s}` from its arguments: the types this anonymous function writes fill in its parameter's type, `{s}`, and don't have its shape", .{ try c.named(sig), of, try c.tn(generic) }), try c.print("write its header in the shape of `{s}`, with the type `{s}` stands for in its place", .{ try c.tn(generic), of }));
        return null;
    };
    if (t == .err) return null;
    // A type parameter that a function type is given for may be stored.
    const func_type = c.table.list.funcOf(generic) != null;
    const f = (if (func_type) c.table.list.funcOf(t) else null) orelse {
        const optional = t.isOptional() and c.table.list.funcOf(t.item()) != null;
        const fix = if (optional)
            try c.print("an optional function holds one named by its declaration: declare a function at the top level, as `{s} {{ … }}`, and pass its name", .{named})
        else
            try c.print("declare a function at the top level, as `{s} {{ … }}`, and pass its name", .{named});
        try c.report(arg.start, "anonymous-place", try c.print("`{s}` takes {f} for {s}, and an anonymous function is only an argument for a parameter of a function type", .{ try c.named(sig), diag.an(try c.tn(generic)), param }), fix);
        return null;
    };
    const a = stripParens(arg).kind.anon;
    const header = try anonHeader(c, a, f);
    if (a.reported) |r| {
        // Another language's form, or a type left out: the parser's error, whose fix
        // has the parameter's types now.
        try amendAnonFix(c, a, r, header);
        if (a.params.len != f.params.len) return null;
    } else if (try headerDiffers(c, a, f, t, try c.named(sig), param, header)) return null;
    const v = try anonFunction(c, call, arg, t, f, try c.named(sig)) orelse return null;
    if (try passesOn(c, call, if (sig.on_value) sig.short else try c.named(sig), param, arg, t, c.anons.items[v.kind.anon])) return null;
    return v;
}

/// The header of anonymous function `a` that the function type `f` asks for, with the
/// names `a` gives its parameters: `fn(a: u32, b: u32) bool`.
fn anonHeader(c: *Checker, a: ast.Anon, f: Types.FuncType) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.arena, "fn(");
    var taken: std.ArrayList([]const u8) = .empty;
    for (a.params) |q| try taken.append(c.arena, q.name.text);
    for (f.params, f.modes, 0..) |pt, m, k| {
        const name = if (k < a.params.len) a.params[k].name.text else try paramName(c, pt, &taken);
        try out.print(c.arena, "{s}{s}: {s}{s}", .{ if (k > 0) ", " else "", name, modeWord(m), try c.tn(pt) });
    }
    try out.append(c.arena, ')');
    if (f.ret) |r| try out.print(c.arena, " {s}", .{try c.tn(r)});
    return out.items;
}

/// A name for a parameter of type `t` that a header leaves out, free here and not in
/// `taken`, which it joins: the type's name in snake case, as `user` for a `User`, else
/// the first free letter from `a`.
fn paramName(c: *Checker, t: Type, taken: *std.ArrayList([]const u8)) ![]const u8 {
    const of_type: ?[]const u8 = if (t.base().namedIndex()) |i| blk: {
        const info = c.table.typeAt(i).*;
        if (info.param or info.func != null or info.array != null or std.mem.eql(u8, info.name, slice_decl)) break :blk null;
        const tail = if (std.mem.lastIndexOf(u8, info.name, "::")) |k| info.name[k + 2 ..] else info.name;
        const bare = tail[0 .. std.mem.indexOfScalar(u8, tail, '<') orelse tail.len];
        if (bare.len == 0 or !std.ascii.isUpper(bare[0])) break :blk null;
        var snake: std.ArrayList(u8) = .empty;
        for (bare, 0..) |ch, k| {
            if (std.ascii.isUpper(ch) and k > 0) try snake.append(c.arena, '_');
            try snake.append(c.arena, std.ascii.toLower(ch));
        }
        break :blk snake.items;
    } else null;
    const name = if (of_type != null and c.nameFree(of_type.?, taken.items)) of_type.? else for ("abcdefghijklmnopqrstuvwxyz") |ch| {
        const letter = try c.print("{c}", .{ch});
        if (c.nameFree(letter, taken.items)) break letter;
    } else try c.freshAvoiding("arg", taken.items);
    try taken.append(c.arena, name);
    return name;
}

/// `header` with the body of `a`, as a fix writes it: `{ return value }` for a body
/// that is a value, else `{ … }`.
fn anonWritten(c: *Checker, a: ast.Anon, header: []const u8) ![]const u8 {
    const s = if (a.body.stmts.len == 1) a.body.stmts[0] else return c.print("{s} {{ … }}", .{header});
    if (s == .ret and s.ret.value != null and s.ret.start == a.body.start) return c.print("{s} {{ return {s} }}", .{ header, c.source(s.ret.value.?) });
    return c.print("{s} {{ … }}", .{header});
}

/// Gives the parser's error `r` of anonymous function `a` the fix with `header`, the
/// one the parameter it is passed for asks for (see `ast.File.anon_errors`).
fn amendAnonFix(c: *Checker, a: ast.Anon, r: *ast.Anon.Reported, header: []const u8) !void {
    r.fix = try c.print("write `{s}`", .{try anonWritten(c, a, header)});
}

/// Reports anonymous function `a`, passed for `param` of `callee`, of the function type
/// `t`, which `f` gives the parts of, when its header differs from `header`, the one `t`
/// asks for: in the number of its parameters, a type, a mode or its result. One error,
/// at the first difference. True when it differs, or a type in it is no type, which has
/// had its error.
fn headerDiffers(c: *Checker, a: ast.Anon, f: Types.FuncType, t: Type, callee: []const u8, param: []const u8, header: []const u8) !bool {
    const fix = try c.print("write `{s} {{ … }}`", .{header});
    const takes = try c.print("`{s}` takes `{s}` for {s}", .{ callee, try c.tn(t), param });
    if (a.params.len != f.params.len) {
        const at = if (a.params.len > f.params.len) a.params[f.params.len].name.start else a.body.start;
        try c.report(at, "anonymous-header", try c.print("{s}, a function of {d} value{s}, and this anonymous function takes {d}", .{ takes, f.params.len, if (f.params.len == 1) "" else "s", a.params.len }), fix);
        return true;
    }
    for (a.params, f.params, f.modes, 1..) |q, pt, m, k| {
        const written = try c.resolveType(q.type_name);
        if (written == .err) return true;
        const mode: C.Mode = if (q.mode) |w| (if (w.kind == .mut) .mut else .own) else .borrow;
        if (written != pt) {
            try c.report(q.type_name.start, "anonymous-header", try c.print("{s}, whose parameter {d} is {f}, and this anonymous function's `{s}` is {f}", .{ takes, k, diag.an(try c.tn(pt)), q.name.text, diag.an(try c.tn(written)) }), fix);
            return true;
        }
        if (mode != m) {
            try c.report(if (q.mode) |w| w.start else q.type_name.start, "anonymous-header", try c.print("{s}, which takes its parameter {d} {s}, and this anonymous function takes `{s}` {s}", .{ takes, k, modeSaid(m), q.name.text, modeSaid(mode) }), fix);
            return true;
        }
    }
    const ret: ?Type = if (a.ret) |r| try c.resolveType(r) else null;
    if (ret != null and ret.? == .err) return true;
    if ((ret == null) != (f.ret == null) or (ret != null and ret.? != f.ret.?)) {
        const gives = if (f.ret) |r| try c.print("returns {f}", .{diag.an(try c.tn(r))}) else "returns nothing";
        const this = if (ret) |r| try c.print("returns {f}", .{diag.an(try c.tn(r))}) else "returns nothing";
        try c.report(if (a.ret) |r| r.start else a.body.start, "anonymous-header", try c.print("{s}, which {s}, and this anonymous function {s}", .{ takes, gives, this }), fix);
        return true;
    }
    return false;
}

/// Reports `arg`, an anonymous function of type `t`, given in `call`, when its whole
/// body is one call that passes its parameters on, in order, to a declared function
/// that stands where `t` is taken, or to a parameter or local of type `t`, as
/// `fn(a: User, b: User) bool { return a.younger_than(b) }`: the function's name is the
/// argument. `callee` takes it for `param`;
/// `anon` is its checked body. A function whose type the name cannot give is left
/// as it is.
fn passesOn(c: *Checker, call: *const ast.Expr, callee: []const u8, param: []const u8, arg: *const ast.Expr, t: Type, anon: C.Anon) !bool {
    const a = stripParens(arg).kind.anon;
    if (a.body.stmts.len != 1 or a.params.len == 0) return false;
    // `g(…)`, `return g(…)`, or either with `try`.
    var body = switch (a.body.stmts[0]) {
        .expr => |x| x,
        .ret => |r| r.value orelse return false,
        else => return false,
    };
    if (body.kind == .@"try") body = body.kind.@"try";
    const NameArgs = struct { name: ?[]const u8, args: []const *ast.Expr };
    // A function named with its type arguments is passed with them: `json::deserialize<Order>`.
    const to: NameArgs = switch (body.kind) {
        .call => |x| .{ .name = if (x.type_args) |w| c.src.text[body.start..w.end] else x.callee.text, .args = x.args },
        .path_call => |x| if (x.value) return false else .{ .name = c.src.text[body.start..if (x.type_args) |w| w.end else x.name.start + x.name.text.len], .args = x.args },
        .method_call => |x| blk: {
            // On the first parameter, `a.f(b)`: the name comes from its type.
            if (x.object.kind == .name and std.mem.eql(u8, x.object.kind.name, a.params[0].name.text)) {
                const args = try c.arena.alloc(*ast.Expr, x.args.len + 1);
                args[0] = x.object;
                @memcpy(args[1..], x.args);
                break :blk .{ .name = null, .args = args };
            }
            // On a type, `User.cmp(a, b)`.
            break :blk .{ .name = c.src.text[x.object.start..if (x.type_args) |w| w.end else x.name.start + x.name.text.len], .args = x.args };
        },
        else => return false,
    };
    if (to.args.len != a.params.len) return false;
    for (to.args, a.params) |x, n| {
        // `mut x` passes on a `mut` parameter, `own x` an `own` one.
        const inner = switch (x.kind) {
            .borrow_mut => |y| y,
            .give => |y| if (n.mode != null and n.mode.?.kind == .own) y else x,
            else => x,
        };
        if (inner.kind != .name or !std.mem.eql(u8, inner.kind.name, n.name.text) or std.mem.eql(u8, n.name.text, "_")) return false;
    }
    // A parameter or local of the body around it, of the function type taken: its name
    // is the argument. A function value of another type is no argument here: only a
    // declared function's name stands for a function type that differs (`standsFor`).
    if (body.kind == .call) if (c.findLocal(body.kind.call.callee.text)) |i| {
        if (c.locals.items[i].type != t) return false;
        try reportForward(c, call, callee, param, arg, t, body.kind.call.callee.text, false);
        return true;
    };
    // The function the checked body calls, and its type arguments.
    const only = if (anon.body.stmts.len == 1) anon.body.stmts[0] else return false;
    var x = switch (only) {
        .call => |k| return passesOnTo(c, call, callee, param, arg, t, to.name, k),
        .ret => |r| r.value orelse return false,
        .eval => |r| r,
        else => return false,
    };
    // A value returned as a `T!E` is wrapped; `try` passes up the error of its call.
    while (true) switch (x.kind) {
        .ok => |inner| x = inner orelse return false,
        .@"try" => |inner| x = inner.operand,
        else => break,
    };
    if (x.kind != .call) return false;
    return passesOnTo(c, call, callee, param, arg, t, to.name, x.kind.call);
}

/// `passesOn` for the checked call `k`, which the anonymous function `arg` of type `t`,
/// given in `call`, makes: reports it when the function `k` calls has a value that
/// stands for `t`, named `name`, or after the type of its first parameter when null.
fn passesOnTo(c: *Checker, call: *const ast.Expr, callee: []const u8, param: []const u8, arg: *const ast.Expr, t: Type, name: ?[]const u8, k: C.Call) !bool {
    if (k.through != null) return false;
    const sig = c.table.sigAt(k.func).*;
    if (sig.view != null or sig.kind != .declared) return false;
    const inferred = sig.type_params.len > sig.owner_type_params;
    if (inferred) {
        // The expected type must select the very instance the wrapper calls, keeping
        // whatever type arguments the attached type already fixes.
        const bound = try c.unbound(k.func);
        for (bound[0..sig.owner_type_params], k.type_args[0..sig.owner_type_params]) |*b, a| b.* = a;
        if (!try matchValue(c, sig, bound, c.table.list.funcOf(t).?, null)) return false;
        for (bound, k.type_args) |b, a| if (b != a) return false;
    }
    const value = try c.sigType(sig, k.type_args);
    if (value == .err or !c.standsFor(value, t)) return false;
    // A parameter of a type parameter given a function type has no value (see `funcValue`).
    const ft = c.table.list.funcOf(value).?;
    for (sig.params, ft.params, ft.modes) |p, given, mode| {
        if (callbackLayoutChanges(c.table.list, p, given, mode)) return false;
    }
    const named = name orelse blk: {
        const owner = sig.owner_type orelse return false;
        // The receiver's header can name this type through an imported alias;
        // its declaration's module need not be imported here.
        const qualifier = if (inferred) stripParens(arg).kind.anon.params[0].type_name.text else try c.tn(try c.table.list.subst(owner, sig.type_params, k.type_args));
        break :blk try c.print("{s}.{s}", .{ qualifier, sig.short });
    };
    try reportForward(c, call, callee, param, arg, t, named, inferred);
    return true;
}

/// Reports the anonymous function `arg` of type `t`, given in `call` for `param` of
/// `callee`, which only passes its parameters on to the function `named` names.
fn reportForward(c: *Checker, call: *const ast.Expr, callee: []const u8, param: []const u8, arg: *const ast.Expr, t: Type, named: []const u8, inferred: bool) !void {
    const a = stripParens(arg).kind.anon;
    const names = std.mem.trimEnd(u8, c.src.text[stripParens(arg).start..a.body.start], " \t\r\n");
    const message = try c.print("`{s} {{ … }}` only passes its parameters on to `{s}`, a function of the type `{s}` takes for {s}, `{s}`", .{ names, named, callee, param, try c.tn(t) });
    const before = c.src.text[call.start..arg.start];
    const after = c.src.text[arg.end..call.end];
    // Removing a multiline callback can also change the call's layout. Offer a
    // replacement of the argument alone only when the rest of the call is on one line.
    if (inferred and std.mem.indexOfScalar(u8, before, '\n') == null and std.mem.indexOfScalar(u8, after, '\n') == null) {
        try c.reportEdit(arg.start, "anonymous-forward", message, .{ .start = arg.start, .end = arg.end, .text = named, .lead = "pass its name: " });
    } else if (inferred) {
        try c.report(arg.start, "anonymous-forward", message, try c.print("replace the anonymous function with `{s}`", .{named}));
    } else {
        try c.report(arg.start, "anonymous-forward", message, try c.print("pass its name: `{s}{s}{s}`", .{ before, named, after }));
    }
}

/// Checks `arg`, an anonymous function, as a value of the function type `t`, which `f`
/// gives the parts of: its body, in an inner `Checker` whose first locals are copies of
/// this body's, borrowed and read-only, and whose parameters take the types and modes of
/// `f`. What it reads of this body is read here, where it is evaluated.
fn anonFunction(c: *Checker, call: *const ast.Expr, arg: *const ast.Expr, t: Type, f: Types.FuncType, callee: []const u8) !?*C.Expr {
    const expr = stripParens(arg);
    const a = expr.kind.anon;
    const params = try c.arena.alloc(Signature.Param, f.params.len);
    for (params, a.params, f.params, f.modes) |*p, n, pt, m| p.* = .{ .name = n.name.text, .type = pt, .mut = m == .mut, .own = m == .own };
    const names = std.mem.trimEnd(u8, c.src.text[expr.start..a.body.start], " \t\r\n");
    const sig: Signature = .{
        .name = try c.print("{s} {{ … }}", .{names}),
        .short = names,
        .owner = null,
        .owner_text = null,
        .on_value = false,
        .src = c.src,
        .name_start = arg.start,
        .line = c.src.lineCol(arg.start).line,
        .in_test_file = c.file.is_test_file,
        .params = params,
        .ret = f.ret,
        .type_params = if (c.sig) |s| s.type_params else &.{},
        .scope = c.typeScope(),
    };
    const outer: u32 = @intCast(c.locals.items.len);
    const receipt = c.table.receipt;
    const span = .{ expr.start, @as(u32, @intCast(@min(expr.end, c.src.text.len))) };
    const enclosing = if (receipt) |l| l.closure_parent else null;
    if (receipt) |l| l.closure_parent = try l.closureOrigin(c.table, c.facts_key.root, if (c.anon) enclosing else null, c.anons.items, span);
    defer if (receipt) |l| {
        l.closure_parent = enclosing;
    };
    const warnings_before = if (receipt != null) c.warnings.items.items.len else 0;
    const typed_before = if (receipt != null and c.file.typed != null) c.file.typed.?.entries.items.len else 0;
    var inner: Checker = .{ .arena = c.arena, .body_scratch = c.body_scratch, .facts_rows = c.facts_rows, .diags = c.diags, .warnings = c.warnings, .src = c.src, .file = c.file, .table = c.table, .sig = &sig, .err_expr = c.err_expr, .anon = true, .iter = .{ .in_anon = c.iter.sig != null or c.iter.in_anon }, .statement = .{ .body = a.body.stmts, .text = c.statement.text, .first_param = outer, .enclosing = c } };
    if (c.table.export_facts or receipt != null)
        inner.facts_key = try c.facts_key.nested(c.arena, @intCast(c.anons.items.len));
    for (c.locals.items) |l| {
        var x = l;
        x.anon.capture = true;
        x.param = true;
        x.mutable = false;
        x.mut_param = false;
        x.own_param = false;
        x.once = false;
        x.once_failed = false;
        x.flow = .{};
        x.reads = 0;
        x.writes = 0;
        x.indirect_writes = 0;
        x.moves = 0;
        x.parts = &.{};
        x.binding = null;
        x.loop.item = null;
        x.loop.counter = null;
        x.views.outlives = null;
        x.read_error = null;
        x.var_start = null;
        x.views.holds = &.{};
        x.first_use = null;
        try inner.appendLocal(x);
    }
    try inner.flow.notes.appendSlice(c.arena, c.flow.notes.items);
    inner.block_start = outer;
    for (a.params, params) |n, p| try inner.declareParam(n.name, p);
    var out: std.ArrayList(C.Stmt) = .empty;
    // The words it judges are its outer body's to check (`ownsJudged`).
    inner.ownership.judged = c.ownership.judged;
    const body_errors = inner.diags.items.items.len;
    _ = try inner.statements(a.body.stmts, &out);
    try inner.requireCMark(null);
    c.ownership.judged = inner.ownership.judged;
    if (inner.ownership.met_err) c.ownership.met_err = true;
    try inner.unfinished(0, a.body.end, .end);
    try inner.bodyEnd(&sig, a.body.stmts, a.body.end, &out);
    try inner.neverAssigned();
    inner.outlivesFixes();
    try @import("operators.zig").completeNeverNullFixes(&inner, body_errors);
    try inner.warnUnused();
    try @import("habits/digests.zig").check(&inner, a.body.stmts, body_errors);
    if (receipt) |l| {
        const edits = try std.mem.concat(c.scratchAlloc(), diag.Diagnostic, &.{ inner.diags.items.items[body_errors..], inner.warnings.items.items[warnings_before..] });
        try l.closureEdits(c.table, inner.facts_key, edits, if (c.file.typed) |typed| .{ .list = typed, .from = typed_before } else null);
    }
    try c.calls.appendSlice(c.arena, inner.calls.items);
    try c.types.appendSlice(c.arena, inner.types.items);
    try c.consts.appendSlice(c.arena, inner.consts.items);
    try c.formats.appendSlice(c.arena, inner.formats.items);
    try c.names.appendSlice(c.arena, inner.names.items);
    // It reads no capability: the call it is passed to shows none (design/effects.md, Effects).
    // One that a body around this one declares has its error there.
    for (inner.locals.items[0..outer], c.locals.items[0..outer]) |x, l| {
        if (x.reads == 0 or l.anon.capture) continue;
        const cap = c.table.list.capability(l.type) orelse continue;
        var with: std.ArrayList(u8) = .empty;
        try with.appendSlice(c.arena, "fn(");
        for (f.params, f.modes) |pt, m| try with.print(c.arena, "{s}{s}, ", .{ modeWord(m), try c.tn(pt) });
        try with.print(c.arena, "{s})", .{cap.typeName()});
        if (f.ret) |r| try with.print(c.arena, " {s}", .{try c.tn(r)});
        try c.report(x.first_use orelse arg.start, "anonymous-capability", try c.print("an anonymous function reads no capability, and `{s}` is {f}: `{s}` would reach what `{s}` reaches through a call that shows no `{s}`", .{ l.name, diag.an(try c.tn(l.type)), callee, l.name, l.name }), try c.print("have `{s}` take `{s}: {s}` and hand it to the function as a parameter, `{s}`; or write the loop in place, where `{s}` is read as anywhere", .{ callee, l.name, cap.typeName(), with.items, l.name }));
        return null;
    }
    // Each local of this body that it reads is read here, whole.
    var captures: std.ArrayList(C.Anon.Capture) = .empty;
    const invalid_body = inner.erredSince(body_errors);
    for (inner.locals.items[0..outer], 0..) |x, k| {
        if (x.reads == 0 and x.writes == 0 and x.moves == 0) continue;
        const i: u32 = @intCast(k);
        const l = c.locals.items[i];
        c.locals.items[i].reads += 1;
        // Captures are read-only, but a shared mutex's data may be changed
        // under a lock, including by another anonymous function inside this one.
        if (x.indirect_writes != 0) c.noteIndirectWrite(i);
        // A function it keeps is kept here (see `ownRead`).
        if (c.table.list.funcOf(l.type) != null) c.locals.items[i].moves += x.moves;
        const errors = c.diags.items.items.len;
        const at = x.first_use orelse arg.start;
        const described_capture = blk: {
            if (x.moves != 0 or x.writes != 0 or invalid_body) {
                try c.usePart(i, at, &.{}, false);
                break :blk false;
            }
            // A nested function contributes one capture, not one read, to `x.reads`.
            // A writable owner may have a live writable view of the field at the insertion point.
            const read: moves.CaptureRead = if (l.flow.parts.len != 0 and !l.mutable and x.reads == 1 and
                inner.anons.items.len == 0 and c.loop.flows.items.len == 0 and simpleCaptureCall(c, call, arg))
                .{ .edit_call = call }
            else
                .words;
            break :blk try moves.useCapture(c, i, at, read);
        };
        const first_without_context = if (described_capture) c.diags.items.items.len else errors;
        if (!c.flow.dead) {
            const p: Path = .{ .local = i, .text = l.name };
            _ = try c.borrowMet(p, x.first_use orelse arg.start, null);
            // What a writable name lies in is read here, while the name may be in use.
            try c.heldRead(i, x.first_use orelse arg.start, &.{});
            if (c.loop.flows.items.len > 0) try c.spawn.change_log.append(c.arena, .{ .path = p, .at = x.first_use orelse arg.start, .how = null });
        }
        // For other errors at the read, say where the capture happens.
        for (c.diags.items.items[first_without_context..]) |*d| {
            d.message = try c.print("{s}{s}{d}", .{ d.message, anon_read, c.lineOf(arg.start) });
        }
        try captures.append(c.arena, .{ .local = i, .value = try c.new(l.type, .{ .local = i }) });
    }
    var body: C.Body = .{ .locals = try inner.checkedLocals(), .stmts = out.items, .end = inner.loc(a.body.end), .formats = inner.formats.items, .anons = inner.anons.items, .calls_c = inner.c_call != null, .foreign_call = inner.foreign_call };
    if (inner.table.export_facts and !inner.erredSince(body_errors) and !inner.ownership.met_err) {
        if (inner.table.facts_census) |count| try count.expect(inner.facts_key);
        try @import("facts.zig").seal(&inner, &body, @intCast(f.params.len));
        if (inner.table.facts_census) |count| count.body(body, false) catch @panic("invalid checked body facts");
    }
    const admission = if (receipt) |l| try l.admitClosure() else null;
    try c.anons.append(c.arena, .{
        .body = body,
        .span = span,
        .first_param = outer,
        .params = @intCast(f.params.len),
        .ret = f.ret,
        .captures = captures.items,
        .file = c.src.name,
        .in_std = c.src.in_std,
        .own_lines = c.src.own_lines,
    });
    if (receipt) |l| try l.observe(admission, .published, null);
    try c.generic_uses.appendSlice(c.arena, inner.generic_uses.items);
    return c.new(t, .{ .anon = @intCast(c.anons.items.len - 1) });
}

/// An edit can put a field binding before a standalone call or a call that is
/// the whole value of a `return` or a local, if the other arguments are inert.
fn simpleCaptureCall(c: *Checker, call: *const ast.Expr, arg: *const ast.Expr) bool {
    if (call.kind != .call) return false;
    const value = switch (c.statement.current orelse return false) {
        .expr => |e| e,
        .ret => |r| r.value orelse return false,
        .local => |l| l.value orelse return false,
        else => return false,
    };
    if (stripParens(value) != call) return false;
    for (call.kind.call.args) |a| {
        if (stripParens(a) == stripParens(arg)) continue;
        switch (stripParens(a).kind) {
            .int, .float, .span, .bool, .string, .char => {},
            else => return false,
        }
    }
    return true;
}

/// A place an anonymous function holds borrowed for the call it is passed to: a local
/// of the body it is written in that it reads, `capture`, or for one that is a view or
/// a writable `let`, the place it lies in.
const Held = struct { capture: u32, path: Path };

/// The places `anon` holds for the call it is passed to (see `Held`).
pub fn anonHeld(c: *Checker, anon: C.Anon) ![]const Held {
    var out: std.ArrayList(Held) = .empty;
    for (anon.captures) |x| {
        const l = c.locals.items[x.local];
        try out.append(c.arena, .{ .capture = x.local, .path = .{ .local = x.local, .text = l.name } });
        // A view, or a writable `let`, holds what it lies in.
        // A late-bound `let` holds only the views reaching this call, not ones it
        // was given on other paths or at earlier assignments.
        const within = c.viewsHere(x.local);
        const holds = if (l.once and l.views.within.len != 0) within else l.views.holds;
        for ([_][]const Within{ within, holds }) |ws| for (ws) |w| if (w == .place) if (w.place.local != null) try out.append(c.arena, .{ .capture = x.local, .path = w.place });
    }
    return out.items;
}

/// `capture` as the anonymous function reads it, for a message: "`v`", or for a view
/// of `p`, "`v`, a view of `p`".
fn heldText(c: *Checker, h: Held) ![]const u8 {
    const name = c.locals.items[h.capture].name;
    if (h.path.local == h.capture) return c.print("`{s}`", .{name});
    return c.print("`{s}`, a view of `{s}`", .{ name, h.path.text });
}

/// Reports a call of `sig`, with the arguments `given`, if it borrows with `mut` or
/// `->`, or takes with `own`, a place that `anon`, an anonymous function among them for
/// `param`, at `at`, holds: the call would change it, or have given it away, while the
/// function reads it. Returns whether it reported one.
pub fn capturedTwice(c: *Checker, sig: Signature, given: []const Given, anon: C.Anon, param: []const u8, at: u32) !bool {
    const held = try anonHeld(c, anon);
    for (given) |g| {
        if (g.hold != .write and g.hold != .own) continue;
        for (try c.heldPaths(g)) |p| if (p.local) |i| for (held) |h| {
            // A name for a place in another value, `let s = mut xs[0]` or a
            // `for x in mut xs` item, changes what it lies in, as `mut xs` would.
            const in = if (h.path.local == i) null else c.placeHeld(p, .{ .local = h.path.local, .text = h.path.text }) orelse continue;
            const name = try heldText(c, h);
            const for_g = if (g.receiver) "as the value it is called on" else try c.print("for `{s}`", .{g.param.name});
            // A name for a place is never given away: its move has the error.
            if (g.hold == .own and in != null) continue;
            if (g.hold == .own) {
                // Given away before it: its read had the error.
                if (!c.moves(c.locals.items[i].type) or g.at < at) continue;
                try c.report(g.at, "same-value", try c.print("`{s}` takes `{s}` with `own` {s}, and the anonymous function for {s} reads {s}: the call would read a value it had given away", .{ try c.named(sig), p.text, for_g, param, name }), if (try c.copyOf(c.source(g.expr), c.pathType(p))) |copy| try c.print("pass a copy: `{s}`", .{copy}) else try c.print("give it away after the call: {s}", .{(try c.noCopy(c.pathType(p).?)).?}));
                return true;
            }
            const borrows = if (g.receiver) "`->`" else try c.print("`mut` {s}", .{for_g});
            if (in) |w| {
                // On a line before the call, the name is in use too: the read comes before
                // the name is bound.
                const l = c.locals.items[i];
                const before = if (l.binding) |b| try c.print("{s} on line {d}", .{ b.binderLine(), c.lineOf(b.match_at) }) else "the loop";
                try c.report(g.at, "same-value", try c.print("`{s}` borrows `{s}`, a place in `{s}`, with {s}, and the anonymous function for {s} reads {s}: the call would change it while the function reads it", .{ try c.named(sig), p.text, w, borrows, param, name }), try c.print("bind what the anonymous function needs of `{s}` with `let` before {s}, and read that in it", .{ c.locals.items[h.capture].name, before }));
                return true;
            }
            // What it reads lies in another part of the local the call borrows a part of:
            // it holds the local whole (provisional).
            const why = if (partsApart(h.path.text, p.text))
                try c.print("an anonymous function holds the whole of what a name it reads lies in, `{s}`, for the call, and the call changes a part of it", .{c.locals.items[i].name})
            else
                "the call would change it while the function reads it";
            try c.report(g.at, "same-value", try c.print("`{s}` borrows `{s}` with {s}, and the anonymous function for {s} reads {s}: {s}", .{ try c.named(sig), p.text, borrows, param, name, why }), try c.print("bind what the anonymous function needs of `{s}` with `let` before the call, and read that in it", .{c.locals.items[h.capture].name}));
            return true;
        };
    }
    return false;
}

/// Reports the call `e` if an argument after `anon`, an anonymous function for `param`
/// that ends at `end`, moves or borrows with `mut` or `->` a place it holds, as
/// `keep(name)` in `run(fn() { … name … }, keep(name))`: the function reads what it holds
/// when the call runs, after every argument, so the move would have freed it and the
/// change would be lost to it. `mark` is the length of `borrowed_log` before the arguments
/// were evaluated. Returns whether it reported one.
pub fn capturedLater(c: *Checker, e: *const ast.Expr, anon: C.Anon, param: []const u8, end: u32, mark: usize) !bool {
    if (c.flow.dead) return false;
    for (try anonHeld(c, anon)) |h| {
        const i = h.path.local.?;
        const l = c.locals.items[i];
        const name = try heldText(c, h);
        const found_move: ?Move, const moved: []const u8, const t: Type = found: {
            if (l.flow.moved) |m| if (m.at >= end and m.at < e.end) break :found .{ m, try c.print("`{s}`", .{l.name}), l.type };
            for (l.flow.parts) |part| if (part.move.at >= end and part.move.at < e.end) break :found .{ part.move, part.text, part.type };
            break :found .{ null, "", .err };
        };
        if (found_move) |m| {
            try c.ownership.reported_moves.append(c.arena, moveKey(i, m.at));
            try c.report(m.at, "moved", try c.print("{s} is moved {s} by a later argument, and the anonymous function for {s}, which the call runs once every argument is evaluated, reads {s}", .{ moved, m.into, param, name }), try c.keepCopyFix(moved, moved, null, m, t));
            return true;
        }
        for (c.views.borrowed_log.items[mark..]) |x| {
            if (x.at < end or x.at >= e.end or x.path.local != i) continue;
            try c.report(x.at, "same-value", try c.print("`{s}` is borrowed with {s} by `{s}` in a later argument, and the anonymous function for {s}, which the call runs once every argument is evaluated, reads {s}: it holds it borrowed for the call", .{ x.written.text, if (x.arrow) "`->`" else "`mut`", x.callee, param, name }), try c.print("make the change on a line before the call: bind what `{s}` gives with `let`, and pass that", .{x.callee}));
            return true;
        }
    }
    return false;
}
