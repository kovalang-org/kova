//! Type arguments written after a function's name (design/generics.md, Interfaces and generics): a
//! function with a type parameter of its own that no parameter's type holds (`unheld`) is named
//! with every one of its own, in order, called or as a value: `json::deserialize<Order>(text)`,
//! `let read = make<Order>`, `Pair<u32, u8>.make<Order>()`. Any other function never is:
//! `max<u32>(a, b)` is `type-argument-call`, whose fix drops them. Nothing is worked out from
//! where the value goes, as a `let`'s type (`inferred-type-arguments`). A written type argument
//! fills the table the arguments fill (`seed`), so a body stays checked once for any type.
//!
//! The parser reads them where spelling says (design/modules.md, Names, calls and modules); `typed_value` holds a
//! function value's, which `funcValue` takes from `c.call.written`.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const tables = @import("tables.zig");
const Signature = tables.Signature;
const calls = @import("calls.zig");
const stripParens = @import("helpers.zig").stripParens;

/// The type arguments written after the name call `e` calls, or null.
pub fn ofCall(e: *const ast.Expr) ?*const ast.TypeArgs {
    return switch (e.kind) {
        .call => |x| x.type_args,
        .method_call => |x| x.type_args,
        .path_call => |x| x.type_args,
        else => null,
    };
}

/// The first type parameter of `sig`'s own, past those of the type it is attached to, that
/// no parameter's type holds, or null. Such a function is named with its type arguments. A
/// parameter whose type had its error, as `r: T!E` (`result-place`), may hold any: its fix
/// keeps the type parameter, as `r: T`.
pub fn unheld(c: *Checker, sig: *const Signature) ?Type {
    for (sig.params) |p| if (p.type == .err) return null;
    for (sig.type_params[sig.owner_type_params..]) |tp| {
        for (sig.params) |p| {
            if (c.table.list.mentions(p.type, tp)) break;
        } else return tp;
    }
    return null;
}

/// The fix that removes `start..end` from the code at `whole`: "write" it without them, as
/// an edit, through `fixOf`, which writes it as the formatter does where it is a `let`'s
/// value (`let a = u32<u8>(3)` is `let a: u32 = 3`). Code of more than a line is cut alone.
fn cut(c: *Checker, whole: [2]u32, start: u32, end: u32) !Checker.Fix {
    const all = c.src.text;
    const text = try c.print("{s}{s}", .{ all[whole[0]..start], all[end..whole[1]] });
    if (std.mem.indexOfScalar(u8, text, '\n') == null) return c.fixOf(.{ .start = whole[0], .end = whole[1], .text = text });
    const piece = try c.arena.alloc(@import("../diag.zig").Piece, 1);
    piece[0] = .{ .start = start, .end = end, .text = "" };
    return .{ .text = try c.print("write `{s}`", .{text}), .edit = piece };
}

/// The end of the name call `e` calls: where its type arguments go.
fn nameEnd(e: *const ast.Expr) u32 {
    const n: ast.Name = switch (e.kind) {
        .call => |x| x.callee,
        .method_call => |x| x.name,
        .path_call => |x| x.name,
        else => return e.end,
    };
    return n.start + @as(u32, @intCast(n.text.len));
}

/// `<T, U>`: the own type parameters of `sig` as `args` gives them, the name of each it
/// doesn't.
fn listOf(c: *Checker, sig: *const Signature, args: []const ?Type) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.arena, '<');
    for (sig.type_params[sig.owner_type_params..], args[sig.owner_type_params..], 0..) |tp, a, k| {
        if (k > 0) try out.appendSlice(c.arena, ", ");
        try out.appendSlice(c.arena, try c.tn(a orelse tp));
    }
    try out.append(c.arena, '>');
    return out.items;
}

/// The own type parameters of `sig`, for a message: "`T`", "`K` and `V`".
fn paramNames(c: *Checker, sig: *const Signature) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const own = sig.type_params[sig.owner_type_params..];
    for (own, 0..) |tp, k| {
        const sep = if (k == 0) "" else if (k + 1 == own.len) " and " else ", ";
        try out.print(c.arena, "{s}`{s}`", .{ sep, try c.tn(tp) });
    }
    return out.items;
}

/// Checks the type arguments written at call `e` of `sig`, or their absence, and puts each
/// in `bound` after the ones the type before the dot gives. `on_value`: the call is made on
/// a value, its first argument. False after an error that leaves the call unchecked, its
/// arguments then checked for their own errors, once: of a function named with them, a list
/// missing, of the wrong length, or one with its own error. Written for any other function,
/// they are reported and taken as written where they fit, so the rest is checked as the call
/// means it.
pub fn seed(c: *Checker, e: *const ast.Expr, sig: *const Signature, on_value: bool, bound: []?Type) !bool {
    const written = ofCall(e);
    if (written) |w| try claim(c, w);
    const callee = c.src.text[e.start..nameEnd(e)];
    const free = unheld(c, sig);
    const ta = written orelse {
        const t = free orelse return true;
        try missing(c, e, sig, callee, t, on_value, bound);
        return false;
    };
    if (free == null) {
        try unwanted(c, e, sig, callee, ta, bound);
        return true;
    }
    if (ta.colons) try colons(c, .{ e.start, e.end }, ta);
    if (try fill(c, sig, callee, ta, bound, .call)) return true;
    for (argsOf(e)) |a| try c.argAlone(a);
    return false;
}

/// The arguments of call `e`, the value it is made on not among them.
fn argsOf(e: *const ast.Expr) []const *ast.Expr {
    return switch (e.kind) {
        inline .call, .method_call, .path_call => |x| x.args,
        else => &.{},
    };
}

/// The call `e` of `sig` as a fix writes it up to its `(`: the module, or the type or value
/// before the dot or arrow, the arrow as `sig` declares it on a value (`on_value`), its name,
/// and the type arguments written, as `json::deserialize<Line>` or `r->next<Order>`. What
/// is no call by name, as an operator, is the function's name.
pub fn head(c: *Checker, e: *const ast.Expr, sig: *const Signature, on_value: bool) ![]const u8 {
    switch (e.kind) {
        .call, .method_call, .path_call => {},
        else => return c.named(sig.*),
    }
    const written = if (ofCall(e)) |w| w.text else "";
    if (on_value and e.kind == .method_call) {
        const m = e.kind.method_call;
        return c.print("{s}{s}{s}{s}", .{ c.source(m.object), if (sig.arrow()) "->" else ".", m.name.text, written });
    }
    return c.print("{s}{s}", .{ c.src.text[e.start..nameEnd(e)], written });
}

/// Rust's `::<…>` on `ta`, written in `whole`: reported, its fix removing the `::`.
fn colons(c: *Checker, whole: [2]u32, ta: *const ast.TypeArgs) !void {
    try c.reportFix(ta.start, "type-argument-call", "type arguments follow a function's name directly: `::<…>` is Rust's spelling", try cut(c, whole, ta.start, ta.start + 2));
}

/// Marks `ta` taken by a check of what it is written after, which says whether it belongs.
fn claim(c: *Checker, ta: *const ast.TypeArgs) !void {
    try c.call.claimed.put(c.arena, ta, {});
}

/// Reports the type arguments written at call `e` that no check took, as after a conversion,
/// `u32<u8>(x)`, or a function of a built-in type, `s.len<u8>()`: what takes none. Not after
/// an error since `errors`, which may be why none took them.
pub fn unclaimed(c: *Checker, e: *const ast.Expr, errors: usize) !void {
    const ta = ofCall(e) orelse return;
    if (c.call.claimed.contains(ta) or c.diags.items.items.len != errors) return;
    const callee = c.src.text[e.start..nameEnd(e)];
    try c.reportFix(ta.start, "type-argument-call", try c.print("`{s}` takes no type arguments, so `{s}` is never written after it: a call writes type arguments only for a type parameter no parameter holds", .{ callee, c.src.text[ta.start..ta.end] }), try cut(c, .{ e.start, e.end }, nameEnd(e), ta.end));
}

/// `seed` for `e`, a function value of `sig` named with `written` or without: as `make<Order>`.
/// False after an error.
pub fn seedValue(c: *Checker, e: *const ast.Expr, sig: *const Signature, bound: []?Type, written: ?*const ast.TypeArgs) !bool {
    const callee = c.source(e);
    const free = unheld(c, sig);
    if (written) |w| try claim(c, w);
    const ta = written orelse {
        const t = free orelse return true;
        // A function type wanted names every type it takes and returns, but a call of the
        // value is still one of the function, named with its type arguments.
        var guess = try c.arena.dupe(?Type, bound);
        if (c.type_hint) |w| if (c.table.list.funcOf(w)) |f| if (f.params.len == sig.params.len) {
            for (sig.params, f.params) |p, wp| c.unify(sig.type_params, guess, p.type, wp);
            if (sig.ret) |r| if (f.ret) |wr| c.unify(sig.type_params, guess, r, wr);
        };
        const message = try c.print("no parameter of `{s}` holds `{s}`, so it is named with its type arguments, {s}, as a value too: a function type wanted here doesn't give them", .{ callee, try c.tn(t), try paramNames(c, sig) });
        if (std.mem.indexOfScalar(?Type, guess[sig.owner_type_params..], null) == null) {
            try c.reportEdit(e.start, "type-arguments", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}{s}", .{ callee, try listOf(c, sig, guess) }) });
        } else try c.report(e.start, "type-arguments", message, try c.print("write them after its name, `{s}{s}`, with a type for each", .{ callee, try listOf(c, sig, guess) }));
        return false;
    };
    if (free == null) {
        try c.reportFix(ta.start, "type-argument-call", try c.print("`{s}` takes its type arguments from the function type wanted where it goes, so `{s}` is never written after it: a type argument is written only for a type parameter no parameter holds", .{ callee, c.src.text[ta.start..ta.end] }), try cut(c, .{ e.start, ta.end }, e.end, ta.end));
        return false;
    }
    if (ta.colons) try colons(c, .{ e.start, ta.end }, ta);
    return fill(c, sig, callee, ta, bound, .value);
}

/// Puts the type arguments `ta`, written after `callee`, of `sig`, in `bound`, each checked
/// where it is written: its count, its constraints and whether it has values.
fn fill(c: *Checker, sig: *const Signature, callee: []const u8, ta: *const ast.TypeArgs, bound: []?Type, use: calls.GenericUse) !bool {
    const own = sig.type_params[sig.owner_type_params..];
    if (ta.list.len != own.len) {
        const given = if (ta.list.len == 1) "is given 1" else try c.print("is given {d}", .{ta.list.len});
        try c.report(ta.start, "type-arguments", try c.print("`{s}` takes {d} type argument{s}, {s}, and {s}: a call writes every one, in the order the function declares them", .{ callee, own.len, if (own.len == 1) "" else "s", try paramNames(c, sig), given }), try lengthFix(c, sig, callee, ta, use));
        return false;
    }
    const name = try c.named(sig.*);
    var ok = true;
    for (ta.list, own, sig.owner_type_params..) |w, tp, k| {
        const t = try c.resolveType(w);
        if (t == .err) {
            ok = false;
            continue;
        }
        const one = try c.arena.alloc(Type, sig.type_params.len);
        @memset(one, .err);
        one[k] = t;
        if (!try calls.valuelessMet(c, w.start, sig, one, use)) {
            ok = false;
            continue;
        }
        if (!try c.constraintsMet(w.start, name, &.{tp}, &.{t}, use)) {
            ok = false;
            continue;
        }
        bound[k] = t;
    }
    return ok;
}

/// The fix for `ta`, written after `callee`, of the wrong length for `sig`'s own type
/// parameters: the ones written kept in place, as far as they go, then the name of each
/// missing one, "write `converted<u8, V>(…)`, with a type for `V`", or without those past
/// the last.
fn lengthFix(c: *Checker, sig: *const Signature, callee: []const u8, ta: *const ast.TypeArgs, use: calls.GenericUse) ![]const u8 {
    const own = sig.type_params[sig.owner_type_params..];
    var list: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    for (own, 0..) |tp, k| {
        if (k > 0) try list.appendSlice(c.arena, ", ");
        const name = if (k < ta.list.len) ta.list[k].text else try c.tn(tp);
        try list.appendSlice(c.arena, name);
        if (k < ta.list.len) continue;
        const sep = if (k == ta.list.len) "" else if (k + 1 == own.len) " and " else ", ";
        try names.print(c.arena, "{s}`{s}`", .{ sep, name });
    }
    const call = try c.print("{s}<{s}>{s}", .{ callee, list.items, if (use == .call) "(…)" else "" });
    if (names.items.len > 0) return c.print("write `{s}`, with a type for {s}", .{ call, names.items });
    var extra: std.ArrayList(u8) = .empty;
    for (ta.list[own.len..], own.len..) |w, k| {
        const sep = if (k == own.len) "" else if (k + 1 == ta.list.len) " and " else ", ";
        try extra.print(c.arena, "{s}`{s}`", .{ sep, w.text });
    }
    return c.print("write `{s}`, without {s}", .{ call, extra.items });
}

/// Reports type arguments `ta` written at call `e` of `sig`, whose parameters hold each of its
/// type parameters: the arguments give them. The fix drops them, and gives the first number
/// literal the number type named, which it took from them. Each that fits goes in `bound`, so
/// the call is checked as it means it.
fn unwanted(c: *Checker, e: *const ast.Expr, sig: *const Signature, callee: []const u8, ta: *const ast.TypeArgs, bound: []?Type) !void {
    const args = argsOf(e);
    const number = if (ta.list.len == 1) Type.fromName(ta.list[0].text) else null;
    var fixed: std.ArrayList(u8) = .empty;
    try fixed.appendSlice(c.arena, c.src.text[e.start..nameEnd(e)]);
    var from = ta.end;
    if (number != null) for (args) |a| {
        if (a.kind != .int and a.kind != .float) continue;
        try fixed.print(c.arena, "{s}{s}({s})", .{ c.src.text[from..a.start], ta.list[0].text, c.source(a) });
        from = a.end;
        break;
    };
    try fixed.appendSlice(c.arena, c.src.text[from..e.end]);
    const why = if (sig.type_params.len == sig.owner_type_params)
        try c.print("`{s}` has no type parameters of its own", .{callee})
    else
        try c.print("`{s}` works out its type parameters from its arguments", .{callee});
    const written = c.src.text[ta.start..ta.end];
    const piece = try c.arena.alloc(@import("../diag.zig").Piece, 1);
    piece[0] = .{ .start = e.start, .end = e.end, .text = fixed.items };
    const words = if (std.mem.indexOfScalar(u8, fixed.items, '\n') == null) try c.print("write `{s}`", .{fixed.items}) else try c.print("remove `{s}` after `{s}`", .{ written, callee });
    try c.reportFix(ta.start, "type-argument-call", try c.print("{s}, so `{s}` is never written after it: a call writes type arguments only for a type parameter no parameter holds", .{ why, written }), .{ .text = words, .edit = piece });
    // Taken as written, where they fit, so the call has no second error for what they gave.
    const own = sig.type_params[sig.owner_type_params..];
    if (ta.list.len != own.len) return;
    const errors = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(errors);
    for (ta.list, sig.owner_type_params..) |w, k| {
        const t = try c.resolveType(w);
        if (t != .err and t != .void) bound[k] = t;
    }
}

/// Reports call `e` of `sig`, which has `t`, a type parameter no parameter holds, and is
/// written without type arguments. Where the type wanted, as a `let`'s, and the arguments give
/// every one, the fix writes them: nothing is worked out from where a value goes
/// (`inferred-type-arguments`). The arguments are checked for their own errors.
fn missing(c: *Checker, e: *const ast.Expr, sig: *const Signature, callee: []const u8, t: Type, on_value: bool, bound: []const ?Type) !void {
    const args = argsOf(e);
    var guess = try c.arena.dupe(?Type, bound);
    // The value it is called on is checked already.
    const skip = @intFromBool(on_value);
    var last: Type = .err;
    for (args, 0..) |a, k| {
        const at = try c.argAloneType(a);
        if (k + skip < sig.params.len) c.unify(sig.type_params, guess, sig.params[k + skip].type, at);
        last = at;
    }
    if (args.len + skip == sig.params.len + 1 and try readerGiven(c, e, sig, callee, t, args, last, null)) return;
    const message = try c.print("no parameter of `{s}` holds `{s}`, so a call names its type arguments, {s}, after the function's name", .{ callee, try c.tn(t), try paramNames(c, sig) });
    const tried: ?Type = if (c.call.tried) |x| if (x.call == e) x.want else null else null;
    if (c.call.want orelse tried) |w| if (sig.ret) |r| if (w != .err) {
        const before = try c.arena.dupe(?Type, guess);
        // `let order: Order = try read()`: the value side of what `try` passes up.
        const gives = if (r.isUnion() and !w.isUnion()) r.unionValue() else r;
        // `let n: ?u32 = zero()`: the value is wrapped, so `zero<u32>()`, as a literal is.
        c.unify(sig.type_params, guess, gives, if (w.isOptional() and !gives.isOptional()) w.item() else w);
        if (std.mem.indexOfScalar(?Type, guess[sig.owner_type_params..], null) == null) {
            const gave = !std.mem.eql(?Type, before, guess);
            const text = try c.print("{s}{s}{s}", .{ callee, try listOf(c, sig, guess), c.src.text[nameEnd(e)..e.end] });
            if (gave) {
                try c.reportEdit(e.start, "inferred-type-arguments", try c.print("{s}: they are never worked out from where its value goes, as a `let`'s type", .{message}), .{ .start = e.start, .end = e.end, .text = text });
            } else try c.reportEdit(e.start, "type-arguments", message, .{ .start = e.start, .end = e.end, .text = text });
            return;
        }
    };
    try c.report(e.start, "type-arguments", message, try c.print("write them, in the order it declares them: `{s}{s}(…)`, with a type for each", .{ callee, try listOf(c, sig, guess) }));
}

/// The interface that constrains `t`, a type parameter, with a function on the type, and
/// that function: `serde::Deserialize` and its `deserialize`. Null for none.
fn readerSlot(c: *Checker, t: Type, name: ?[]const u8) ?struct { iface: u32, slot: tables.Iface.Slot } {
    const info = c.table.typeAt(t.namedIndex().?).*;
    for (info.constraints) |k| {
        for (c.table.typeAt(k).iface.?.statics) |slot| {
            if (name == null or std.mem.eql(u8, slot.decl.name.text, name.?)) return .{ .iface = k, .slot = slot };
        }
    }
    return null;
}

/// Reports call `e` of `sig`, given one argument more than it takes, the last a function, when
/// `t`, its one type parameter of its own, which no parameter holds, is constrained by an
/// interface with a function on the type: the form before type arguments on a call, which
/// passed that function, `json::deserialize(own text, Order.deserialize)`, or `x.read(own
/// text, Order.deserialize)` on a value. Its fix names the type, `json::deserialize<Order>(own
/// text)`, where the function is that type's own. `named`: the type the call names for `t`,
/// in the form half moved to them, `json::deserialize<Order>(own text, Order.deserialize)`,
/// an `argument-count` whose fix drops the function where it is that type's own. True when
/// reported. `reader_type` is the last argument's type, checked.
fn readerGiven(c: *Checker, e: *const ast.Expr, sig: *const Signature, callee: []const u8, t: Type, args: []const *ast.Expr, reader_type: Type, named: ?Type) !bool {
    if (sig.type_params.len != sig.owner_type_params + 1) return false;
    const reader = args[args.len - 1];
    const func = c.table.list.funcOf(reader_type) orelse return false;
    // The interface, and its function on the type, the reader would be.
    const r = readerSlot(c, t, null) orelse return false;
    const iface = r.iface;
    const static = r.slot.decl.name.text;
    const iface_name = try c.named(c.table.typeAt(iface).*);
    var rest: std.ArrayList(u8) = .empty;
    for (args[0 .. args.len - 1], 0..) |a, k| try rest.print(c.arena, "{s}{s}", .{ if (k == 0) "" else ", ", c.source(a) });
    const written = c.source(reader);
    const read_type: ?Type = if (func.ret) |ret| if (ret.isUnion()) ret.unionValue() else ret else null;
    const owner = try ownedBy(c, reader, static);
    const shape = c.table.sigAt(r.slot.sig).params;
    const reads = func.params.len == shape.len and for (func.params, func.modes, shape) |p, m, q| {
        if (p != q.type or (m == .mut) != q.mut) break false;
    } else true;
    // A function that isn't a type's own reads through a struct around what it reads.
    const around: ?[]const u8 = if (reads and read_type != null and !(owner != null and owner.? == read_type.?))
        try c.print("a function that isn't a type's own `{s}` is called by a struct around what it reads: `struct Read implements {s} {{ value: {s} }}`, whose `{s}` calls `{s}`, and `{s}<Read>({s})`", .{ static, iface_name, try c.tn(read_type.?), static, written, callee, rest.items })
    else
        null;
    if (named) |w| {
        const type_name = try c.tn(w);
        const message = try c.print("`{s}` takes no `{s}` function: it calls `{s}.{s}`, the `{s}` of the type named after its name, which `{s}` requires", .{ callee, static, type_name, static, static, iface_name });
        if (owner != null and owner.? == w) {
            // Dropped with the `, ` before it.
            const from = if (args.len > 1) args[args.len - 2].end else reader.start;
            try c.reportFix(e.start, "argument-count", message, try cut(c, .{ e.start, e.end }, from, reader.end));
        } else try c.report(e.start, "argument-count", message, around orelse try c.print("remove `{s}`: `{s}({s})` calls `{s}.{s}`", .{ written, try head(c, e, sig, false), rest.items, type_name, static }));
        return true;
    }
    const message = try c.print("`{s}` takes no `{s}` function: the call names the type after the function's name, and it calls that type's own `{s}`, which `{s}` requires", .{ callee, static, static, iface_name });
    // `Order.deserialize`, a type's own: the call names that type.
    if (owner) |o| if (read_type != null and read_type.? == o) {
        const call = try c.print("{s}<{s}>({s})", .{ callee, c.source(reader.kind.field.object), rest.items });
        if (!c.table.list.satisfies(o, iface)) {
            try c.report(e.start, "type-arguments", message, try c.print("add `{s}` to what `{s}` implements, whose `{s}` it has, and write `{s}`", .{ iface_name, try c.tn(o), static, call }));
        } else try c.reportEdit(e.start, "type-arguments", message, .{ .start = e.start, .end = e.end, .text = call, .lead = "write " });
        return true;
    };
    // Any other function: a type that implements the interface is named, and a reader of
    // another kind becomes that type's function, on a struct around what it reads.
    const known: ?[]const u8 = if (read_type) |rt| if (c.table.list.satisfies(rt, iface)) try c.tn(rt) else null else null;
    const fix = if (around) |x|
        x
    else if (known) |k|
        try c.print("name the type after the function's name, as `{s}<{s}>({s})`, which calls `{s}.{s}`", .{ callee, k, rest.items, k, static })
    else
        try c.print("name the type after the function's name, `{s}<…>({s})`, one that implements `{s}`", .{ callee, rest.items, iface_name });
    try c.report(e.start, "type-arguments", message, fix);
    return true;
}

/// Reports call `e` of `sig`, given `args`, one more than `params`, its parameters past the
/// value it is made on, with its type arguments written, `bound` holding them: the form half
/// moved to them, `json::deserialize<Line>(own text, Line.deserialize)` (see `readerGiven`).
/// The arguments of a call of that shape are checked for their own errors here. True when
/// reported.
pub fn readerWritten(c: *Checker, e: *const ast.Expr, sig: *const Signature, params: []const Signature.Param, args: []const *ast.Expr, bound: []const ?Type) !bool {
    _ = ofCall(e) orelse return false;
    if (args.len != params.len + 1 or sig.type_params.len != sig.owner_type_params + 1) return false;
    const t = unheld(c, sig) orelse return false;
    const named = bound[sig.owner_type_params] orelse return false;
    // A function type last is a callback's, with the arguments beside it (`argumentsBeside`).
    if (params.len > 0 and c.table.list.funcOf(params[params.len - 1].type) != null) return false;
    if (readerSlot(c, t, null) == null) return false;
    var last: Type = .err;
    for (args) |a| last = try c.argAloneType(a);
    return readerGiven(c, e, sig, c.src.text[e.start..nameEnd(e)], t, args, last, named);
}

/// Reports call `e` of `sig`, given `args`, one more than `params`, its parameters past the
/// value it is made on, one of them `X.f`, where `f` is the function on the type of an
/// interface that constrains `T`, a type parameter of its own that a parameter holds: a
/// reader passed beside the value it reads, `testing::expect_wire(order, Order.deserialize,
/// text)`. `T` comes from the value, and the call calls its type's own `f`: the fix drops the
/// function where it is that type's. `bound`: the type arguments given so far. The arguments
/// are checked for their own errors here. True when reported.
pub fn readerBeside(c: *Checker, e: *const ast.Expr, sig: *const Signature, params: []const Signature.Param, args: []const *ast.Expr, bound: []const ?Type) !bool {
    if (args.len != params.len + 1) return false;
    for (args, 0..) |reader, j| {
        const field = stripParens(reader);
        if (field.kind != .field) continue;
        const static = field.kind.field.name.text;
        for (sig.type_params[sig.owner_type_params..], sig.owner_type_params..) |tp, n| {
            const r = readerSlot(c, tp, static) orelse continue;
            const holder = for (params) |p| {
                if (c.table.list.mentions(p.type, tp)) break p;
            } else continue;
            const owner = try ownedBy(c, field, static) orelse continue;
            if (!c.table.list.satisfies(owner, r.iface)) continue;
            // `T` from the arguments beside the reader, each in its parameter's place.
            const guess = try c.arena.dupe(?Type, bound);
            const actual = try c.arena.alloc(Type, params.len);
            const errors = c.diags.items.items.len;
            var rest: std.ArrayList(u8) = .empty;
            var k: usize = 0;
            for (args, 0..) |a, m| {
                if (m == j) continue;
                actual[k] = try c.argAloneType(a);
                if (actual[k] != .err) c.unify(sig.type_params, guess, params[k].type, actual[k]);
                try rest.print(c.arena, "{s}{s}", .{ if (k == 0) "" else ", ", c.source(a) });
                k += 1;
            }
            const held = guess[n];
            const held_name = try c.tn(held orelse tp);
            const callee = c.src.text[e.start..nameEnd(e)];
            const iface_name = try c.named(c.table.typeAt(r.iface).*);
            const of = if (holder.type == tp) try c.print("of `{s}`'s type", .{holder.name}) else try c.print("of `{s}`, worked out from `{s}`", .{ try c.tn(tp), holder.name });
            const wire_test = sig.src.in_std and std.mem.eql(u8, sig.name, "testing::expect_wire");
            const message = try c.print("`{s}` takes no `{s}` function: {s} `{s}.{s}`, the `{s}` {s}{s}", .{ callee, static, if (wire_test) "it calls" else try c.print("`{s}` requires", .{iface_name}), held_name, static, static, of, if (wire_test) try c.print(", which `{s}` requires", .{iface_name}) else "" });
            const same = held != null and owner == held.?;
            // Only make the cut an edit where the other arguments already fit. Mode changes
            // and conversions belong to the ordinary call check, not to a guess by this fix.
            const fits = c.diags.items.items.len == errors and for (params, actual, 0..) |p, a, i| {
                const arg = args[if (i < j) i else i + 1];
                if (a == .err or p.mut != (arg.kind == .borrow_mut) or (p.own and !c.isPlain(a))) break false;
                if ((try calls.applied(c, sig.type_params, guess, p.type)) != a) break false;
            } else true;
            const complete = fits and for (guess) |g| {
                if (g == null) break false;
            } else true;
            const valid = if (complete) valid: {
                const types = try c.arena.alloc(Type, guess.len);
                for (types, guess) |*t, g| t.* = g.?;
                defer c.diags.items.shrinkRetainingCapacity(errors);
                break :valid try calls.constraintsMet(c, e.start, callee, sig.type_params, types, .call);
            } else false;
            if (same and valid) {
                // Dropped with the `, ` before it, or after it where it is first.
                const cut_at: [2]u32 = if (j > 0) .{ args[j - 1].end, reader.end } else .{ reader.start, args[1].start };
                try c.reportFix(e.start, "argument-count", message, try cut(c, .{ e.start, e.end }, cut_at[0], cut_at[1]));
            } else if (held != null and c.table.list.satisfies(held.?, r.iface)) {
                const fix = if (valid and wire_test)
                    try c.print("remove `{s}`: `{s}({s})` calls `{s}.{s}`", .{ c.source(reader), try head(c, e, sig, sig.on_value), rest.items, held_name, static })
                else if (valid)
                    try c.print("remove `{s}`: write `{s}({s})`", .{ c.source(reader), try head(c, e, sig, sig.on_value), rest.items })
                else
                    try c.print("remove `{s}` and make the other arguments fit the call", .{c.source(reader)});
                try c.report(e.start, "argument-count", message, fix);
            } else try c.report(e.start, "argument-count", try c.print("`{s}` takes no `{s}` function: `{s}` requires one on the type worked out from `{s}`", .{ callee, static, iface_name, holder.name }), try c.print("remove `{s}` and pass a value that implements `{s}`", .{ c.source(reader), iface_name }));
            return true;
        }
    }
    return false;
}

/// The type `reader` names its function `static` on, as `Order` in `Order.deserialize`; null
/// for any other expression. Errors resolving it again are reported already.
fn ownedBy(c: *Checker, reader: *const ast.Expr, static: []const u8) !?Type {
    if (reader.kind != .field or !std.mem.eql(u8, reader.kind.field.name.text, static)) return null;
    const errors = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(errors);
    const object = stripParens(reader.kind.field.object);
    if (try c.typeNamed(object)) |t| return if (t == .err) null else t;
    if (object.kind != .name or c.findLocal(object.kind.name) != null) return null;
    const name = object.kind.name;
    const builtin = if (std.mem.eql(u8, name, "String")) Type.string else Type.fromName(name) orelse return null;
    return if (calls.stdOnBuiltin(c, builtin, static) != null) builtin else null;
}

/// Gives `bound` the types an anonymous function `arg` writes for `generic`, the function type
/// of its parameter, which hold type parameters of `params` that nothing else gave.
/// For example, `make(fn() u32 { return 7 })`.
pub fn anonGives(c: *Checker, params: []const Type, bound: []?Type, generic: Type, arg: *const ast.Expr) !void {
    const f = c.table.list.funcOf(generic) orelse return;
    const a = stripParens(arg).kind.anon;
    // Only the header check reports errors. Don't search unrelated declarations
    // for spelling suggestions that this inference pass throws away.
    const resolve = @import("written_types.zig").resolveLocalType;
    const errors = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(errors);
    for (a.params, 0..) |q, k| {
        if (k >= f.params.len or q.type_name.text.len == 0) continue;
        const t = try resolve(c, q.type_name, .{ .name_diagnostics = .speculative });
        if (t != .err) c.unify(params, bound, f.params[k], t);
    }
    if (a.ret) |r| if (f.ret) |want| {
        const t = try resolve(c, r, .{ .name_diagnostics = .speculative });
        if (t != .err) c.unify(params, bound, want, t);
    };
}

/// Reports a call of a value held by a local, `e`, with type arguments written: of a
/// function, `holds_function`, its type gives every type. Of anything else the call has its
/// own error, which names what the local holds (`not-a-function`), and they are taken.
pub fn onLocal(c: *Checker, e: *const ast.Expr, holds_function: bool) !void {
    const ta = ofCall(e) orelse return;
    try claim(c, ta);
    if (!holds_function) return;
    const callee = c.src.text[e.start..nameEnd(e)];
    try c.reportFix(ta.start, "type-argument-call", try c.print("`{s}` is a local, whose function type gives every type, so `{s}` is never written after it", .{ callee, c.src.text[ta.start..ta.end] }), try cut(c, .{ e.start, e.end }, nameEnd(e), ta.end));
}

/// `typed_value` `e`, `make<Order>`: its value, checked with its type arguments for
/// `funcValue` to take. What takes none, as a local, has its error here.
pub fn value(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    const tv = e.kind.typed_value;
    const outer = c.call.written;
    defer c.call.written = outer;
    c.call.written = .{ .value = tv.value, .args = tv.type_args };
    const v = try c.expr(tv.value, want);
    if (c.call.written == null or v.type == .err) return v;
    const x = c.source(tv.value);
    try c.reportEdit(tv.type_args.start, "type-argument-call", try c.print("`{s}` is no generic function, so `{s}` is never written after it", .{ x, c.src.text[tv.type_args.start..tv.type_args.end] }), .{ .start = e.start, .end = e.end, .text = x });
    return c.err_expr;
}

/// Rust's `s.parse::<u32>()`, `parse::<u32>(s)` and `str::parse::<u32>(s)`, or with `<u32>`
/// alone, at `e`, where nothing of that name takes type arguments: `parse` is a function on
/// the number type, `u32.parse(s)`, and `given` the text. Its arguments are checked for their
/// own errors, unless `checked`. True when reported.
pub fn parseHabit(c: *Checker, e: *const ast.Expr, given: ?*const ast.Expr, checked: bool) !bool {
    const ta = ofCall(e) orelse return false;
    const name, const args = switch (e.kind) {
        inline .call, .method_call, .path_call => |x, tag| .{ if (tag == .call) x.callee.text else x.name.text, x.args },
        else => return false,
    };
    if (!std.mem.eql(u8, name, "parse") or ta.list.len != 1) return false;
    const text = given orelse if (args.len == 1) args[0] else return false;
    const n = ta.list[0].text;
    const number = Type.fromName(n) orelse return false;
    const x = c.source(text);
    if (number == .bool) {
        try c.report(ta.start, "type-argument-call", "`parse` is a function on the number type, not one that takes it as a type argument, and `bool` has none: text that spells `true` or `false` is compared", try c.print("compare the text, as in `{s} == \"true\"`", .{x}));
    } else if (number.isNumber()) {
        try c.reportEdit(ta.start, "type-argument-call", try c.print("`parse` is a function on the number type, not one that takes it as a type argument: text becomes {s} `{s}` through `{s}.parse(text)`", .{ if (n[0] == 'u') "a" else "an", n, n }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}.parse({s})", .{ n, x }), .lead = "write " });
    } else return false;
    if (!checked) for (args) |a| try c.argAlone(a);
    return true;
}
