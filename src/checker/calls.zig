//! Calls: calls and their arguments, method calls, module paths, `std::ptr` and `std::mem`.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const written_types = @import("written_types.zig");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const views = @import("views.zig");
const expect = @import("expect.zig");
const twins = @import("twins.zig");
const c_structs = @import("c_structs.zig");
const canImport = @import("declarations.zig").canImport;
const foreignModule = @import("declarations.zig").foreignModule;
const constant = @import("exprs.zig").constant;
const sameBits = @import("exprs.zig").sameBits;
const habits = @import("habits.zig");
const math_habits = @import("habits/math.zig");
const net_habits = @import("habits/net.zig");
const isRandomModule = @import("habits/io.zig").isRandomModule;
const streamField = @import("habits/io.zig").streamField;
const random_modules = @import("habits/io.zig").random_modules;
const nearModuleTypes = @import("habits/types.zig").nearModuleTypes;
const Nearest = @import("helpers.zig").Nearest;
const arrayExample = @import("helpers.zig").arrayExample;
const exampleType = @import("helpers.zig").exampleType;
const fromC = @import("helpers.zig").fromC;
const isOneOf = @import("helpers.zig").isOneOf;
const needsContext = @import("helpers.zig").needsContext;
const pointerInstance = @import("helpers.zig").pointerInstance;
const stripParens = @import("helpers.zig").stripParens;
const ownMark = @import("helpers.zig").ownMark;
const pastOwn = @import("helpers.zig").pastOwn;
const bytesAsString = @import("operators.zig").bytesAsString;
const searchArgFix = @import("habits/containers.zig").searchArgFix;
const takeOver = @import("operators.zig").takeOver;
const takesType = @import("helpers.zig").takesType;
const valueName = @import("helpers.zig").valueName;
const StdIface = @import("interfaces.zig").StdIface;
const numeric = @import("numeric.zig");
const isPtrForm = @import("pointers.zig").isForm;
const stdUnmetFix = @import("interfaces.zig").stdUnmetFix;
const Ender = @import("moves.zig").Ender;
const Sink = @import("moves.zig").Sink;
const convertVerb = @import("operators.zig").convertVerb;
const converts = @import("operators.zig").converts;
const isNull = @import("operators.zig").isNull;
const Modules = @import("tables.zig").Modules;
const lastName = @import("tables.zig").lastName;
const os_path = @import("types.zig").os_path;
const stdOnlyOf = @import("types.zig").stdOnlyOf;
const Signature = @import("tables.zig").Signature;
const Types = @import("types.zig").Types;
const modeWord = @import("tables.zig").modeWord;
const Capability = @import("types.zig").Capability;
const TypeInfo = @import("types.zig").TypeInfo;
const How = @import("views.zig").How;
const Borrowing = @import("views.zig").Borrowing;
const Waiting = @import("views.zig").Waiting;
const narrowestFit = @import("views.zig").narrowestFit;
const typeHabit = @import("written_types.zig").typeHabit;
const c_callbacks = @import("c_callbacks.zig");
const written_args = @import("type_args.zig");

/// Whether `sig` is `List<T>.from`, which a list already made is no argument of.
pub fn isListFrom(types: Infos, sig: Signature) bool {
    return isListFunction(types, sig, "from");
}

pub fn isListFunction(types: Infos, sig: Signature, name: []const u8) bool {
    const owner = sig.owner orelse return false;
    return std.mem.eql(u8, infoAt(types, owner).name, "List") and std.mem.eql(u8, sig.short, name);
}

/// Checks a call of a function of the module. Returns null after an error.
pub fn checkCall(c: *Checker, e: *const ast.Expr) !?C.Call {
    const call = e.kind.call;
    const name = call.callee.text;
    // A local's name is no function's, so the call is of the function value it holds.
    if (c.findLocal(name) != null) return callThrough(c, e);
    const i = c.findFn(name) orelse {
        // A function whose declaration failed to parse: that error is the call's.
        if (c.file.erred(name)) {
            for (call.args) |a| try c.argAlone(a);
            return null;
        }
        if (try written_args.parseHabit(c, e, null, false)) return null;
        var shape = habits.Shape.bare(e);
        shape.want = c.call.want;
        c.call.want = null;
        if (try habits.call(c, shape)) return null;
        // Another module's function, called bare, as Python's `from … import` or Rust's
        // `use` lets a call: `expect(x)` for `testing::expect(x)`.
        if (otherModule(c, name, .function)) |m| {
            for (call.args) |a| try c.argAlone(a);
            const ret = c.table.sigAt(moduleFn(c, m, name).?).ret orelse .void;
            try c.reportFix(call.callee.start, "unknown-function", try c.print("there is no function `{s}` in this module, and `{s}` has one", .{ name, c.file.modules.path(m) }), try c.callFix(.{ .start = e.start, .end = e.end, .text = try c.print("{s}::{s}", .{ c.file.modules.last(m), c.source(e) }), .import = c.file.modules.path(m) }, ret));
            return null;
        }
        if (std.mem.eql(u8, name, "string") and call.args.len == 1) {
            const a = try argsAlone(c, call.args);
            if (try stringBytesCall(c, e, name, call.callee.start, call.args[0], a.texts[0], a.types[0])) return null;
        }
        const fix = if (try similarFunction(c, name)) |s|
            s
        else
            try c.print("to convert, name a number type, as in `u32(x)`; to call a function, declare it, as in `fn {s}(…) {{`", .{name});
        try c.report(call.callee.start, "unknown-function", try c.print("there is no function `{s}`", .{name}), fix);
        return null;
    };
    return checkArgs(c, i, e, call.callee.start, null, null, call.args, try unbound(c, i));
}

/// Checks `f(args)`, where `f` is a local: a call of the function value it holds, whose
/// type gives the modes and the types of the parameters. The value is read before the
/// arguments are evaluated; type arguments written after it are reported by what it holds
/// (`type_args.onLocal`). Returns null after an error.
fn callThrough(c: *Checker, e: *const ast.Expr) !?C.Call {
    const call = e.kind.call;
    const name = call.callee.text;
    const callee = try c.arena.create(ast.Expr);
    callee.* = .{ .start = call.callee.start, .end = call.callee.start + @as(u32, @intCast(name.len)), .kind = .{ .name = name } };
    // A parameter of a function type is called as any function value is.
    const outer = c.callback_ok;
    c.callback_ok = true;
    const v = try c.expr(callee, null);
    c.callback_ok = outer;
    try written_args.onLocal(c, e, c_callbacks.cFunction(c.table.types(), v.type) != null or c.table.list.funcOf(v.type) != null);
    if (c_callbacks.cFunction(c.table.types(), v.type) != null) return c_callbacks.called(c, e, call.callee.start, name, v.type, call.args);
    const f = c.table.list.funcOf(v.type) orelse {
        for (call.args) |a| try c.argAlone(a);
        if (v.type == .err) return null;
        if (v.type.isOptional() and c.table.list.funcOf(v.type.item()) != null) {
            try c.report(call.callee.start, "optional-call", try c.print("`{s}` is {f}, which may be null, so it can't be called", .{ name, diag.an(try c.tn(v.type)) }), try c.print("call it where a test shows it holds a function: `if {s} != null {{ {s}(…) }}`", .{ name, name }));
        } else {
            try c.report(call.callee.start, "not-a-function", try c.print("`{s}` is {f}, not a function, so it can't be called", .{ name, diag.an(try c.tn(v.type)) }), "call a function by its name, or a local whose type is a function type, as `f` in `let f: fn(u32) u32 = double`");
        }
        return null;
    };
    const params = try c.arena.alloc(Signature.Param, f.params.len);
    for (params, f.params, f.modes) |*p, t, m| p.* = .{ .name = "_", .type = t, .mut = m == .mut, .own = m == .own };
    const sig: Signature = .{
        .name = name,
        .short = name,
        .owner = null,
        .owner_text = null,
        .on_value = false,
        .src = c.src,
        .name_start = call.callee.start,
        .line = 0,
        .in_test_file = c.file.is_test_file,
        .params = params,
        .ret = f.ret,
    };
    return checkArgsOf(c, &sig, .{ .value = v }, e, null, null, call.args, try c.arena.alloc(?Type, 0));
}

/// No type argument yet for each type parameter of function `i`.
pub fn unbound(c: *Checker, i: u32) ![]?Type {
    const out = try c.arena.alloc(?Type, c.table.sigAt(i).type_params.len);
    @memset(out, null);
    return out;
}

/// The type arguments of function `i` that the type `on` gives, which a call is made on:
/// the type before the dot, for one declared on the type, or the value's.
pub fn boundBy(c: *Checker, i: u32, on: Type, on_value: bool) ![]?Type {
    const out = try unbound(c, i);
    const sig = c.table.sigAt(i).*;
    if (out.len == 0) return out;
    const written = if (on_value) sig.params[0].type else sig.owner_type orelse return out;
    unify(c, sig.type_params, out, written, on);
    return out;
}

/// Gives each type parameter of `params` in `pattern` that `bound` doesn't hold yet the
/// type `actual` has in its place, as `u32` for `T` from `?T` and `?u32`, or from `T`
/// and `u32`. A `?T` given a `u32` takes `u32` for `T`: the call wraps the value.
pub fn unify(c: *Checker, params: []const Type, bound: []?Type, written: Type, actual: Type) void {
    if (written == .err or actual == .err) return;
    const pb = written.base();
    // A `T!E` gives both sides, as `u8!ParseError` does.
    if (pb.isUnion() or actual.base().isUnion()) {
        if (!pb.isUnion() or !actual.isUnion() or written.depth() != actual.depth()) return;
        unify(c, params, bound, pb.unionValue(), actual.base().unionValue());
        unify(c, params, bound, pb.unionError(), actual.base().unionError());
        return;
    }
    if (std.mem.indexOfScalar(Type, params, pb)) |k| {
        if (bound[k] != null) return;
        var a = actual;
        for (0..written.depth()) |_| a = if (a.isOptional()) a.item() else a;
        bound[k] = a;
        return;
    }
    if (written.isOptional()) return unify(c, params, bound, written.item(), if (actual.isOptional()) actual.item() else actual);
    const pi = pb.namedIndex() orelse return;
    const ai = actual.namedIndex() orelse return;
    const p = c.table.typeAt(pi).*;
    const a = c.table.typeAt(ai).*;
    // A function that borrows stands where a function type takes with `own`, so the
    // modes of two function types needn't agree here (see `standsFor`).
    const funcs = p.func != null and a.func != null and p.args.len == a.args.len and p.func.?.ret == a.func.?.ret;
    if (!funcs and (p.generic == null or p.generic != a.generic)) return;
    // An `AnyPtr` is no `Ptr<T>`: what it points to is no type to give `T`.
    if (p.pointer and a.args[0] == .void) return;
    for (p.args, a.args) |x, y| unify(c, params, bound, x, y);
}

/// `t`, of the signature of a function with type parameters `params`, with each type
/// argument of `bound` in place of its type parameter; null when it holds one that
/// `bound` doesn't give yet.
pub fn applied(c: *Checker, params: []const Type, bound: []const ?Type, t: Type) !?Type {
    if (params.len == 0) return t;
    const args = try c.arena.alloc(Type, params.len);
    for (params, bound, args) |p, b, *a| {
        if (b == null and c.table.list.mentions(t, p)) return null;
        a.* = b orelse p;
    }
    return try c.table.list.subst(t, params, args);
}

/// The name of what `call`, written `e`, calls, for a message: the function's, or the
/// local's that holds a function value.
pub fn calleeName(c: *Checker, e: *const ast.Expr, call: C.Call) ![]const u8 {
    if (call.through != null) return stripParens(e).kind.call.callee.text;
    if (expect.writtenCallee(c, call.func, e)) |written| return written;
    return c.named(c.table.sigAt(call.func).*);
}

/// The return type of the function `call` names, for its type arguments.
pub fn callRet(c: *Checker, call: C.Call) !?Type {
    if (call.through) |v| return c.table.list.funcOf(v.type).?.ret;
    const sig = c.table.sigAt(call.func).*;
    const r = sig.ret orelse return null;
    if (call.type_args.len == 0) return r;
    return try c.table.list.subst(r, sig.type_params, call.type_args);
}

/// Go's `string(b)` of bytes and its `String(b)` counterpart. Copy into an owner,
/// which fits even where a view can't, or take over a list that's no longer used.
fn stringBytesCall(c: *Checker, e: *const ast.Expr, name: []const u8, at: u32, arg: *const ast.Expr, x: []const u8, ty: Type) !bool {
    if (ty == .string or c.table.list.itemsOf(ty) != .u8) return false;
    const copy = try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("String.over({s}).clone()", .{x}), .lead = "copy them into a `String` that owns them: ", .note = try c.print("; or, where a view does, as a `let` or a `String` parameter, `String.over({s})`", .{x}) });
    const fix = if (ty == try c.byteList()) try takeOver(c, arg, e, copy, false) orelse copy else copy;
    try c.reportFix(at, "string-call", try c.print("`{s}(x)` makes no string: bytes are read as a `String` with `String.over({s})`, a view of them, with no copy", .{ name, x }), fix);
    return true;
}

/// Reports `Name(args)`, `e`, at `at`, where no type or function is `Name`: a capitalised
/// name is a type's, so the fix declares a struct and makes its value with a literal,
/// whose fields are the arguments' names when each is a name.
pub fn unknownTypeCall(c: *Checker, e: *const ast.Expr, name: []const u8, at: u32, args: []const *ast.Expr) !void {
    const a = try argsAlone(c, args);
    if (std.mem.eql(u8, name, "String") and args.len == 1) {
        if (try stringBytesCall(c, e, name, at, args[0], a.texts[0], a.types[0])) return;
        // JavaScript's `String(x)`: text is made from a value by interpolation.
        try c.report(at, "string-call", "`String(x)` makes no string: text is made from a value by interpolation", try c.print("write `\"${{{s}}}\"`", .{a.texts[0]}));
        return;
    }
    // Another language's name for a type, as `HashMap()` or `Vector<u32>()`.
    const written = name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len];
    if (try typeHabit(c.diags, c.src, .{ .text = written, .start = at }, c.file.imported(Modules.root))) return;
    const ty = try ast.toTypeName(c.arena, name);
    var decl: std.ArrayList(u8) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    const named = for (args, a.types) |arg, t| {
        if (stripParens(arg).kind != .name or t == .err) break false;
    } else args.len > 0;
    if (named) {
        for (args, a.texts, a.types, 0..) |arg, x, t, k| {
            const sep = if (k == 0) "" else ", ";
            try decl.print(c.arena, "{s}{s}: {s}", .{ sep, stripParens(arg).kind.name, try c.tn(t) });
            try lit.print(c.arena, "{s}{s}: {s}", .{ sep, stripParens(arg).kind.name, x });
        }
    } else {
        try decl.appendSlice(c.arena, "…");
        try lit.appendSlice(c.arena, "field: value, …");
    }
    try c.report(at, "unknown-type", try c.print("there is no type `{s}`: a capitalised name is a type's, and a struct is made with a literal, not called", .{name}), try c.print("declare it, as in `struct {s} {{ {s} }}`, and write `{s}{{ {s} }}`", .{ ty, decl.items, ty, lit.items }));
}

/// Checks the arguments of a call of function `i`, at `e`, whose name is at `name_start`.
/// `receiver` is the value a function attached to a type is called on, already checked:
/// it is the first argument, and `receiver_borrowed` is set when it is borrowed with `->`. An
/// argument for a `mut` parameter is borrowed with `mut`. Every argument is evaluated before
/// the call borrows any, so the narrowings a borrowed place ends end after the last one.
/// Returns null after an error.
/// Of a generic function, `bound` holds the type argument for each type parameter that
/// the call gives already, from the type it is made on. Each other comes from the first
/// argument whose parameter's type holds it, in order, but a literal's: a literal, as
/// `1` or `null`, takes its type from its parameter, so it is checked last.
pub fn checkArgs(c: *Checker, i: u32, e: *const ast.Expr, name_start: u32, receiver: ?*C.Expr, receiver_borrowed: ?Borrowing, args: []const *ast.Expr, bound: []?Type) !?C.Call {
    if (prepared(c, e)) |p| if (p.args) |a| {
        const want = c.call.want;
        c.call.want = null;
        return switch (a) {
            .done => |r| r,
            .pending => |state| checkArguments(c, state, want, .resume_literals),
        };
    };
    return startCall(c, i, e, name_start, receiver, receiver_borrowed, args, bound, false);
}

fn startCall(c: *Checker, i: u32, e: *const ast.Expr, name_start: u32, receiver: ?*C.Expr, receiver_borrowed: ?Borrowing, args: []const *ast.Expr, bound: []?Type, scan: bool) !?C.Call {
    try c.calls.append(c.arena, i);
    if (!c.visible(i)) {
        const sig = c.table.sigAt(i).*;
        try c.report(name_start, "test-only", try c.print("`{s}` is declared in the test file {s}, and an ordinary file can't use what a test file declares", .{ try c.named(sig), sig.src.name }), try c.print("move `{s}` to an ordinary file of the module", .{try c.named(sig)}));
        return null;
    }
    if (!c.reaches(i)) {
        for (args) |a| try c.argAlone(a);
        try c.privateFn(name_start, i);
        return null;
    }
    if (receiver == null and !scan) if (expect.comparison(c, i, args)) |x| return expect.check(c, i, e, x);
    const probing = c.expect.probe;
    defer c.expect.probe = probing;
    if (receiver == null) c.expect.probe = expect.probe(c, i, args);
    const sig = c.table.sigAt(i);
    if (!try iteratorInLoop(c, e, name_start, sig.*, args)) return null;
    if (!try written_args.seed(c, e, sig, receiver != null, bound)) return null;
    return startArgs(c, sig, .{ .func = i }, e, receiver, receiver_borrowed, args, bound, scan);
}

fn takeReceiver(c: *Checker, e: *const ast.Expr, sig: Signature, name: []const u8, receiver: *C.Expr) !void {
    // The value it is called on, given to an `own` value, moves before the arguments
    // are evaluated.
    if (sig.params[0].own) {
        const ended: ?Ender = if (c.usedUpOf(sig.params[0].type)) |u| for (u.ends) |x| {
            if (std.mem.eql(u8, x, sig.short)) break .{ .name = x, .bare = sig.params.len == 1 };
        } else null else null;
        const object = e.kind.method_call.object;
        // `own draft.finish(io)`: the word is before the call, and belongs before the value.
        const own_call = if (c.ownership.own_call) |g| stripParens(g) == e else false;
        if (own_call) try ownCall(c, c.ownership.own_call.?, object, name);
        // Called with `->`, the call has had `extra-arrow`, whose fix writes the word.
        const marked = own_call or e.kind.method_call.arrow;
        try c.moveOut(object, receiver, .{ .into = try c.print("into `{s}`", .{name}), .span = .{ e.start, e.end }, .ended = ended, .marked = marked, .receiver = true });
    } else if (ownMark(e.kind.method_call.object)) |g| {
        const object = e.kind.method_call.object;
        const x = c.source(g.kind.give);
        try c.judge(g);
        try c.reportEdit(g.start, "own-param", try c.print("`{s}` borrows the value it is called on, so `{s}` is not given away: `own` stands only where a value is taken", .{ name, x }), .{ .start = object.start, .end = object.end, .text = x, .lead = "remove `own` and the parentheses: " });
    }
}

/// An iterator is called only after `in` of a `for`, not in its arguments.
fn iteratorInLoop(c: *Checker, e: *const ast.Expr, at: u32, sig: Signature, args: []const *ast.Expr) !bool {
    if (!sig.iterator) return true;
    if (c.loop.form) |f| if (f.call == e) return true;
    for (args) |a| try c.argAlone(a);
    const text = if (e.kind == .method_call and e.kind.method_call.arrow != sig.arrow()) try c.fixedCall(e, sig) else c.source(e);
    if (!try habits.iteratorValue(c, at, sig, text, args)) try c.iteratorCall(at, sig, text);
    return false;
}

/// Whether `arg` is the value of a call of `json`'s, `http::Response.json(status, value)` or
/// `http::ClientRequest.json(method, url, value)`, which writes a value as JSON.
fn jsonValueArg(sig: *const Signature, args: []const *ast.Expr, arg: *const ast.Expr) bool {
    const arity: usize = if (std.mem.eql(u8, sig.name, "http::Response.json")) 2 else if (std.mem.eql(u8, sig.name, "http::ClientRequest.json")) 3 else return false;
    return sig.src.in_std and args.len == arity and args[arity - 1] == arg;
}

/// The fix for a `json` call (`jsonValueArg`) given a `String`, JSON text made by hand or by
/// `json::serialize`: `json` writes a value, and text goes as it is through `bytes`, the
/// arguments before it kept, as `http::ClientRequest.bytes(method, url, "application/json", text)`.
/// `maybe`: the text is a `?String`, tested for null before it goes.
fn jsonTextFix(c: *Checker, e: *const ast.Expr, args: []const *ast.Expr, arg: *const ast.Expr, maybe: bool) ![]const u8 {
    const head = c.src.text[e.start..args[0].start]; // `http::Response.json(`
    const owner = head[0 .. std.mem.lastIndexOf(u8, head, "json") orelse 0];
    var before: []const u8 = c.source(args[0]);
    for (args[1 .. args.len - 1]) |a| before = try c.print("{s}, {s}", .{ before, c.source(a) });
    // `bytes` borrows its bytes: an `own text` of the old form goes bare.
    const text = try c.text(if (arg.kind == .give) arg.kind.give else arg);
    const bytes = try c.print("{s}bytes({s}, \"application/json\", {s})", .{ owner, before, text });
    return c.print("pass the value itself, which `json` writes, as `{s}`; JSON text made elsewhere goes as it is{s}: `{s}`", .{ try c.inCall(e, arg, "item"), if (maybe) ", once tested for null" else "", bytes });
}

/// The fix for `json::deserialize<T>(req.body)`, `e`, where `req` is an `http::Request`:
/// `req->read_json<T>(limit, io)`; `response.body` of an `http::ClientResponse`, its own.
fn readJsonArg(c: *Checker, e: *const ast.Expr, sig: Signature, arg: *const ast.Expr, t: Type, want: Type) !?[]const u8 {
    if (!c.bodyForText(want, t) or !std.mem.eql(u8, sig.name, "json::deserialize")) return null;
    const field = switch (stripParens(arg).kind) {
        .field => |f| f,
        else => return null,
    };
    if (net_habits.requestNamed(c, field.object)) |req| return try net_habits.readJsonFix(c, c.source(e), req, null);
    // A client's response: `response->read_json<T>(limit, io)`, a client wait.
    const response = net_habits.localOf(c, field.object, "http::ClientResponse") orelse return null;
    const call = c.source(e);
    const paren = std.mem.indexOfScalar(u8, call, '(') orelse call.len;
    const lt = std.mem.indexOfScalar(u8, call[0..paren], '<');
    const types = if (lt) |i| call[i..paren] else "<T>";
    return try c.print("read it with `try {s}->read_json{s}(1024 * 1024, io_request)`, in place of `json::deserialize`, through an `io` with a time limit: `std::IoError.TooLarge` past the limit, `BadResponse` for a document `{s}` can't read", .{ response, types, types[1 .. types.len - 1] });
}

/// What a call calls: a function of the module, by index, or a function value, already
/// checked, whose signature the caller makes from its type.
const Callee = union(enum) { func: u32, value: *C.Expr };

/// `checkArgs` for a call of `callee`, whose signature is `sig`.
pub fn checkArgsOf(c: *Checker, sig: *const Signature, callee: Callee, e: *const ast.Expr, receiver: ?*C.Expr, receiver_borrowed: ?Borrowing, args: []const *ast.Expr, bound: []?Type) !?C.Call {
    return startArgs(c, sig, callee, e, receiver, receiver_borrowed, args, bound, false);
}

fn startArgs(c: *Checker, sig: *const Signature, callee: Callee, e: *const ast.Expr, receiver: ?*C.Expr, receiver_borrowed: ?Borrowing, args: []const *ast.Expr, bound: []?Type, scan: bool) !?C.Call {
    const prepared_at = c.call.prepared.items.len;
    defer if (!scan) c.call.prepared.shrinkRetainingCapacity(prepared_at);
    const want = c.call.want;
    c.call.want = null;
    const name = try c.named(sig);
    const mark = c.views.borrowed_log.items.len;
    var borrowed: std.ArrayList(Borrowing) = .empty;
    if (receiver_borrowed) |r| try borrowed.append(c.arena, r);
    defer for (borrowed.items) |l| c.endBorrowed(l);
    const skip: usize = @intFromBool(receiver != null);
    const params = sig.params[skip..];
    if (try keywordArgs(c, e, name, params, args)) return null;
    if (try habits.args(c, .{ .e = e, .sig = sig.*, .args = args, .receiver = receiver })) return null;
    if (args.len != params.len) {
        if (try written_args.readerWritten(c, e, sig, params, args, bound)) return null;
        if (try written_args.readerBeside(c, e, sig, params, args, bound)) return null;
        if (try argumentsBeside(c, e, sig.*, receiver != null, params, args)) return null;
        // `fs::FileWriter.open(path, io)`: the capability is there, and the ordinary
        // parameter before it is left out.
        const last_given: ?Capability = if (args.len == 0) null else if (c.findLocal(c.source(args[args.len - 1]))) |l| c.table.list.capability(c.locals.items[l].type) else null;
        if (args.len + 1 == params.len and last_given != null and params.len >= 2 and c.table.list.capability(params[params.len - 1].type) != null) {
            const p = params[params.len - 2];
            var written: std.ArrayList(u8) = .empty;
            try written.print(c.arena, "{s}(", .{try written_args.head(c, e, sig, receiver != null)});
            for (args[0 .. args.len - 1]) |a| try written.print(c.arena, "{s}, ", .{c.source(a)});
            try written.print(c.arena, "{s}, {s})", .{ p.name, c.source(args[args.len - 1]) });
            // An enum of variants with no fields: each is a value to pass.
            var values: std.ArrayList(u8) = .empty;
            if (p.type.namedIndex()) |k| if (c.table.typeAt(k).variants) |vs| {
                const t = c.table.typeAt(k).*;
                for (vs, 0..) |v, n| {
                    if (v.fields.len > 0) {
                        values.clearRetainingCapacity();
                        break;
                    }
                    try values.print(c.arena, "{s}`{s}`", .{ if (n == 0) "" else if (n + 1 == vs.len) " or " else ", ", try c.named(t.variantRecord(@intCast(n))) });
                }
            };
            const with = if (values.items.len > 0) try c.print(", with {s} for `{s}`", .{ values.items, p.name }) else try c.print(", with {f} for `{s}`", .{ diag.an(try c.tn(p.type)), p.name });
            try c.report(e.start, "argument-count", try c.print("`{s}` takes `{s}: {s}` before `{s}`, and is given none", .{ name, p.name, try c.tn(p.type), c.source(args[args.len - 1]) }), try c.print("write `{s}`{s}", .{ written.items, with }));
            return null;
        }
        // `stdout::print(text)`: the capability it takes last is left out.
        if (args.len + 1 == params.len) if (c.table.list.capability(params[params.len - 1].type)) |cap| {
            // Insert in the call as written, not the normalized argument list. In
            // particular, checking a `spawn` unwraps the `own` on its arguments.
            const last = if (args.len > 0) args[args.len - 1].end else e.end - 1;
            const written = try c.print("{s}{s}{s}{s}", .{ c.src.text[e.start..last], if (args.len > 0) ", " else "", cap.word(), c.src.text[last..e.end] });
            try c.reportFix(e.start, "argument-count", try c.print("`{s}` takes `{s}` as its last argument, and is given none: a call that {s} shows `{s}` among its arguments", .{ name, cap.param(), if (cap == .io) "does I/O" else "runs tasks", cap.word() }), try c.callFix(.{ .start = e.start, .end = e.end, .text = written, .io = cap == .io, .cpu = cap == .cpu }, sig.ret orelse .void));
            return null;
        };
        var example: std.ArrayList(u8) = .empty;
        // A parameter named `_` has no name to show.
        for (params, 0..) |p, n| try example.print(c.arena, "{s}{s}{s}", .{ if (n > 0) ", " else "", if (p.mut) "mut " else if (p.own and !c.isPlain(p.type)) "own " else "", if (std.mem.eql(u8, p.name, "_")) "…" else p.name });
        const count = params.len;
        const values = if (count == 1) "value" else "values";
        if (receiver != null) {
            const object = c.source(e.kind.method_call.object);
            const takes = if (count == 0) "no values" else try c.print("{d} {s}", .{ count, values });
            // `client.send(request, 5s, io)`: a time limit is the `io`'s.
            if (std.mem.eql(u8, sig.name, "http::Client.send") and args.len == 3 and c.isStdType(try c.argAloneType(args[1]), "std::Duration")) {
                try c.argAlone(args[0]);
                try c.argAlone(args[2]);
                try c.reportEdit(e.start, "argument-count", try c.print("`{s}` takes the request and an `io` with a time limit, and is given {d} values: a time limit is the `io`'s, so every wait of the call, its body's reads included, is held to it", .{ name, args.len }), .of(e, try c.print("{s}.send({s}, {s}.within({s}))", .{ object, c.source(args[0]), c.source(args[2]), c.source(args[1]) })));
                return null;
            }
            try c.report(e.start, "argument-count", try c.print("`{s}` takes {s} besides the `{s}` it is called on, but is given {d}", .{ name, takes, try c.tn(sig.params[0].type), args.len }), try c.print("write `{s}({s})`", .{ try written_args.head(c, e, sig, true), example.items }));
        } else {
            try c.report(e.start, "argument-count", try c.print("`{s}` takes {d} {s}, but is given {d}", .{ name, count, values, args.len }), try c.print("write `{s}({s})`", .{ try written_args.head(c, e, sig, false), example.items }));
        }
        return null;
    }
    if (sig.src.in_std and params.len != 0 and c.table.list.capability(params[params.len - 1].type) == .capability)
        try c.noteComputeUse(args[args.len - 1]);
    const out = try c.arena.alloc(*C.Expr, sig.params.len);
    if (receiver) |r| out[0] = r;
    // One value given away or borrowed, and passed again in the same call, has its error,
    // and the arguments are checked for theirs alone.
    const given = try c.givenOf(e, sig.*, receiver != null, receiver_borrowed != null, args);
    if (try c.givenTwice(e, sig.*, given)) {
        for (args) |a| try c.argAlone(a);
        return null;
    }
    if (receiver) |r| try takeReceiver(c, e, sig.*, name, r);
    var state: Arguments = .{
        .sig = sig,
        .callee = callee,
        .e = e,
        .receiver = receiver,
        .args = args,
        .bound = bound,
        .name = name,
        .mark = mark,
        .given = given,
        .out = out,
        .errors = c.diags.items.items.len,
        .initial_borrows = borrowed,
        .deferred = if (sig.type_params.len > 0) try c.arena.alloc(bool, args.len) else &.{},
    };
    // From here the argument checker owns the receiver's borrow too.
    borrowed = .empty;
    return checkArguments(c, &state, want, if (scan) .scan else .whole);
}

/// Reports `e`, a call of `name` given Python's keyword arguments, as `f(x = 1)`, when it
/// is one, and checks `args`. A value written `x = 1` goes to the parameter `x`, any other
/// to the one in its place; with each parameter given once, the fix writes the values in the
/// order of `params` (`exprs.orderedFix`), else names what is left. True when it did.
fn keywordArgs(c: *Checker, e: *const ast.Expr, name: []const u8, params: []const Signature.Param, args: []const *ast.Expr) !bool {
    const first = for (args) |a| {
        if (a.kind == .named_arg) break a.kind.named_arg;
    } else return false;
    // A local that names no parameter is C's assignment in a call, as `expect(a = b)`,
    // which the argument's own check reports.
    for (args) |a| if (a.kind == .named_arg and c.findLocal(a.kind.named_arg.name.text) != null) {
        for (params) |p| {
            if (std.mem.eql(u8, p.name, a.kind.named_arg.name.text)) break;
        } else return false;
    };
    const values = try c.arena.alloc(*const ast.Expr, args.len);
    for (values, args) |*v, a| v.* = if (a.kind == .named_arg) a.kind.named_arg.value else a;
    for (values) |v| try c.argAlone(v);
    // `taken[k]`: the argument parameter `k` gets.
    const taken = try c.arena.alloc(?usize, params.len);
    @memset(taken, null);
    // The first name that places nothing: of no parameter, or given twice.
    var unplaced: ?struct { name: []const u8, twice: bool } = null;
    var left: std.ArrayList(u8) = .empty;
    var lefts: usize = 0;
    for (args, values, 0..) |a, v, i| {
        const k = if (a.kind == .named_arg) for (params, 0..) |p, k| {
            if (std.mem.eql(u8, p.name, a.kind.named_arg.name.text)) break k;
        } else params.len else i;
        if (k >= params.len or taken[k] != null) {
            if (a.kind == .named_arg and unplaced == null) unplaced = .{ .name = a.kind.named_arg.name.text, .twice = k < params.len };
            try left.print(c.arena, "{s}`{s}`", .{ if (lefts == 0) "" else ", ", c.source(v) });
            lefts += 1;
            continue;
        }
        taken[k] = i;
    }
    const sure = lefts == 0 and args.len == params.len;
    var list: std.ArrayList(u8) = .empty;
    for (params, taken, 0..) |p, t, k| try list.print(c.arena, "{s}{s}", .{ if (k == 0) "" else ", ", if (t) |i| c.source(values[i]) else if (std.mem.eql(u8, p.name, "_")) "…" else p.name });
    const last = args[args.len - 1];
    const call = try c.print("{s}{s}{s}", .{ c.src.text[e.start..args[0].start], list.items, c.src.text[last.end..e.end] });
    const message = try c.print("`{s}` takes its arguments by position: there are no keyword arguments, as `{s} = …`", .{ name, first.name.text });
    if (sure) {
        try c.reportFix(e.start, "named-argument", message, try @import("exprs.zig").orderedFix(c, e, call, values, taken, "a call evaluates its arguments in the order written"));
        return true;
    }
    const why = if (unplaced) |u|
        (if (u.twice) try c.print("`{s}` is given twice", .{u.name}) else try c.print("`{s}` has no parameter `{s}`", .{ name, u.name }))
    else
        "a call passes each argument in the place of its parameter";
    const with = if (lefts == 0) "" else try c.print(", with {s} in the place of the parameter {s}", .{ left.items, if (lefts == 1) "it is for" else "each is for" });
    try c.report(e.start, "named-argument", message, try c.print("write `{s}`{s}: {s}", .{ call, with, why }));
    return true;
}

const Arguments = struct {
    sig: *const Signature,
    callee: Callee,
    e: *const ast.Expr,
    receiver: ?*C.Expr,
    args: []const *ast.Expr,
    bound: []?Type,
    name: []const u8,
    mark: usize,
    given: []views.Given,
    out: []*C.Expr,
    errors: usize,
    initial_borrows: std.ArrayList(Borrowing),
    deferred: []bool,
    inlines: std.ArrayList(LetBorrow) = .empty,
    ok: bool = true,
    failed: bool = false,
};

const AnonArg = struct { anon: u32, param: []const u8, at: u32, end: u32 };

fn checkArguments(c: *Checker, state: *const Arguments, want: ?Type, pass: enum { whole, scan, resume_literals }) !?C.Call {
    const sig = state.sig;
    const e = state.e;
    const receiver = state.receiver;
    const args = state.args;
    const name = state.name;
    const bound = state.bound;
    const given = state.given;
    const out = state.out;
    const errors = state.errors;
    const deferred = state.deferred;
    const skip: usize = @intFromBool(receiver != null);
    const params = sig.params[skip..];
    const generic = sig.type_params.len > 0;
    var ok = state.ok;
    var failed = state.failed;
    var inlines = state.inlines;
    var borrowed = state.initial_borrows;
    // Places stay narrowed until all arguments have been evaluated, including on errors.
    defer for (borrowed.items) |l| c.endBorrowed(l);
    var unknown = false;
    // A narrowed optional's mutable borrow waits for the other arguments to choose its type.
    var waiting: std.ArrayList(Waiting) = .empty;
    var anons: std.ArrayList(AnonArg) = .empty;
    var unknown_anons: std.ArrayList(struct { arg: *const ast.Expr, declared: Signature.Param, param: []const u8 }) = .empty;
    var pending_result: ?Type = null;
    check: for ([_]bool{ false, true }) |literals| {
        if (pass == .resume_literals and !literals) continue;
        if (literals and pass == .scan) pending_result = resultWaiting(c, state);
        // A type parameter only literals fix is the type wanted, as a bare literal's is
        // (`literalCall`): an error type silences the literals' own errors.
        // An anonymous function's written types give the type parameters its parameter's
        // type holds that no argument before the literals gave (design/generics.md, Interfaces and generics).
        if (literals and generic) for (args, params) |arg, p| {
            if (stripParens(arg).kind == .anon) try written_args.anonGives(c, sig.type_params, bound, p.type, arg);
        };
        if (literals and pending_result == null) if (sig.ret) |r| if (std.mem.indexOfScalar(Type, sig.type_params, r)) |k| if (bound[k] == null and literalArgs(c, r, params, args)) {
            const contextual = want orelse if (e.kind == .method_call and @import("helpers.zig").floatDefault(e)) Type.f64 else null;
            if (contextual) |wanted| {
                // As for a number literal, take the type an optional or a result holds.
                const v = if (wanted.isUnion() and wanted.unionValue() != .void) wanted.unionValue() else wanted;
                const w = if (v.isOptional() and v.item().isNumber()) v.item() else v;
                // A type its numeric constraints don't admit is the call's error, not each literal's.
                const info = c.table.typeAt(r.namedIndex().?).*;
                if (w != .err and info.numeric.count() > 0 and !numeric.meetsAll(c.table.types(), info.numeric, w)) {
                    const u = try numeric.unmet(c.diags, c.table.types(), info.numeric, name, try c.named(info), w, try c.tn(w), try c.print("the `{s}` wanted here isn't", .{try c.tn(w)}));
                    try c.report(e.start, "unmet-constraint", u.message, try c.print("{s}, and convert the result, as `{s}(…)`", .{ try typedCallFix(c, e, args, params, r), try c.tn(w) }));
                    bound[k] = .err;
                } else bound[k] = w;
            } else if (e.kind == .method_call and !failed and c.diags.items.items.len == errors) {
                const decl = if (c.statement.untyped_let) |u| if (u.value == e) u.decl else null else null;
                try c.untypedCall(e, decl);
                bound[k] = .err;
                ok = false;
            }
        };
        // A float literal nothing else gives a type is an `f64`, and gives its type parameter
        // one where no other argument has, as in `middle(1.0, 2.0)` of `fn middle<T: std::Float>(a: T, b: T) T`.
        if (literals and generic) for (args, params, deferred) |arg, p, later| {
            if (pass == .resume_literals and !later) continue;
            if (pending_result) |r| if (c.table.list.mentions(p.type, r)) continue;
            if (try c.literalDefault(arg)) |d| unify(c, sig.type_params, bound, p.type, d);
        };
        if (literals) for (waiting.items) |n| {
            const k = std.mem.indexOfScalar(Type, sig.type_params, n.param).?;
            // Another argument gave the type parameter a type the place can't be borrowed as.
            if (bound[k]) |b| if (std.mem.indexOfScalar(Type, n.borrowed.levels, b) == null) {
                ok = false;
                n.out.* = c.err_expr;
                if (b != .err) try c.narrowedMismatch(e, sig.*, params, args, n, b);
                continue;
            };
            if (bound[k] == null) bound[k] = narrowestFit(n.borrowed.levels, n.param, params, args, waiting.items);
            var how = n.borrowed.how;
            how.want = bound[k].?;
            const r = try c.borrowedRef(n.borrowed.place, n.borrowed.value, how.want, how) orelse {
                ok = false;
                n.out.* = c.err_expr;
                continue;
            };
            n.out.* = r.value;
            try borrowed.append(c.arena, r.borrowing);
        };
        for (args, params, out[skip..], 1 + skip..) |arg, generic_p, *o, position| {
            // Function values that need a signature wait, as literals do.
            const generic_value = generic and !generic_p.mut and namesGenericValue(c, arg);
            if (generic) {
                const k = position - 1 - skip;
                if (!literals) {
                    deferred[k] = generic_value or literalOnly(arg) or stripParens(arg).kind == .anon or try scanLiteral(c, arg);
                    if (deferred[k]) o.* = c.err_expr;
                }
                if (literals != deferred[k]) continue;
                if (literals) if (pending_result) |r| {
                    // Save only the arguments waiting for the result's type. In particular,
                    // a callback needs its signature and captures checked in this flow.
                    if (c.table.list.mentions(generic_p.type, r)) continue;
                    deferred[k] = false;
                };
            } else if (literals) continue;
            var p = generic_p;
            const known = try applied(c, sig.type_params, bound, p.type);
            if (known) |t| p.type = t;
            const param = if (std.mem.eql(u8, p.name, "_")) try c.print("its parameter {d}", .{position}) else try c.print("`{s}`", .{p.name});
            if (stripParens(arg).kind == .anon) {
                if (known == null) {
                    ok = false;
                    o.* = c.err_expr;
                    try unknown_anons.append(c.arena, .{ .arg = arg, .declared = generic_p, .param = param });
                    continue;
                }
                o.* = try c.anonArg(e, sig, arg, known, generic_p, param, bound) orelse {
                    ok = false;
                    o.* = c.err_expr;
                    continue;
                };
                try anons.append(c.arena, .{ .anon = o.*.kind.anon, .param = param, .at = arg.start, .end = arg.end });
                continue;
            }
            // `own x` on a `spawn` line: the task keeps the value, which moves in as to an
            // `own` parameter, and `f` borrows it from the task as `p` takes it.
            if (try c.borrowedByPointer(sig, arg, p, param)) {
                ok = false;
                o.* = c.err_expr;
                continue;
            }
            const own_x = c.isGiven(arg);
            // Borrowed, an `indirect` field of a `c::` type passes its address (`pointers.wholeRead`).
            const borrows = !p.own and !own_x;
            if (borrows) try c.pointers.borrowed.append(c.arena, stripParens(if (arg.kind == .borrow_mut) arg.kind.borrow_mut else arg));
            defer if (borrows) {
                _ = c.pointers.borrowed.pop();
            };
            if (own_x) if (try c.givenWrong(arg, p)) {
                // `null` alone has no type, and nothing else to check.
                if (stripParens(arg).kind != .null) try c.argAlone(arg);
                ok = false;
                o.* = c.err_expr;
                continue;
            };
            if ((p.mut and !own_x) or arg.kind == .borrow_mut) {
                switch (try c.borrowArg(e, sig.*, arg, p, param, if (known == null) bound else null)) {
                    .failed => {
                        ok = false;
                        o.* = c.err_expr;
                    },
                    .borrow => |r| {
                        o.* = r.value;
                        try borrowed.append(c.arena, r.borrowing);
                    },
                    .narrowed => |n| {
                        o.* = c.err_expr;
                        try waiting.append(c.arena, .{ .borrowed = n, .param = p.type, .out = o });
                    },
                }
                continue;
            }
            if (known == null and literals) {
                ok = false;
                o.* = c.err_expr;
                if (generic_value) {
                    // No number or null to type here; the name has its own diagnostic.
                    const earlier = unknown or failed or c.diags.items.items.len > errors;
                    _ = try c.expr(arg, if (earlier) .err else null);
                    continue;
                }
                _ = try c.expr(arg, .err);
                // An earlier error may be what left the type parameter unknown.
                if (unknown or failed or c.diags.items.items.len > errors) continue;
                unknown = true;
                const x = c.source(stripParens(arg));
                if (p.type.isUnion()) {
                    try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes a value or an error, {f}, for {s}, and `{s}` is a literal", .{ name, try written_types.typeAt(c, p.type, sig.src, p.start), param, x }), try c.mayFail(e, arg));
                    continue;
                }
                // A number or an array is no `Wrap<T>`, and `null` no value of a type that
                // isn't optional: the literal doesn't have the parameter's shape.
                const kind = stripParens(arg).kind;
                const b = p.type.base();
                const bare = if (b.namedIndex()) |k| c.table.typeAt(k).param else false;
                const items = c.table.list.sliceItem(b) != null or c.table.list.itemsOf(b) != null;
                const fills = bare or (kind == .null and p.type.isOptional()) or (kind == .array_lit and items);
                if (!fills) {
                    const what = switch (kind) {
                        .null => "a value only of an optional",
                        .array_lit => "an array",
                        else => "a number",
                    };
                    try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but `{s}` is {s}", .{ name, (try written_types.typeAt(c, p.type, sig.src, p.start)).withArticle(), param, x, what }), try c.shapeFix(p.type, null));
                    continue;
                }
                const info = c.table.typeAt(c.table.list.firstUnbound(sig.type_params, bound, p.type).?.namedIndex().?).*;
                const of = info.name;
                const fix = if (kind == .null)
                    try c.print("bind it with its type first, as in `let {s}: ?u32 = null`, and pass `{s}`", .{ try c.freshName(), try c.freshName() })
                else if (literalCallee(c, arg)) |f|
                    try typedCallFix(c, stripParens(arg), f.args, f.params, f.result)
                else if (kind == .int and bare and stripParens(arg).kind.int.c == null and info.numeric.contains(.float))
                    try c.print("give it a float type, as in `f64({s})`", .{x})
                else
                    try c.print("give it a type, as in `{s}({s})`", .{ if (kind == .array_lit) try arrayExample(c.arena, arg) else exampleType(stripParens(arg)), x });
                try c.report(arg.start, "type-argument-unknown", try c.print("`{s}` can't work out `{s}` from its arguments: `{s}` takes its type from where it goes, and has none of its own", .{ name, of, x }), fix);
                continue;
            }
            // A rotation's amount: the fix converts it to rotate as in the language it
            // comes from.
            const rotation = generic and sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::math");
            if ((rotation and try math_habits.rotationAmount(c, e, sig.short, args, position - 1 - skip, p.type, null)) or
                try literalArg(c, arg, p.type, name, try c.print(" for {s}", .{param})))
            {
                ok = false;
                o.* = c.err_expr;
                continue;
            }
            const sink: Sink = .{ .into = if (own_x) c.spawn.give.?.into else try c.print("into `{s}`", .{name}), .span = .{ e.start, e.end }, .could_borrow = !own_x and !sig.src.in_std, .given_own = own_x and p.own };
            const own = p.own or own_x;
            // A value or an error, `T!E`, is checked as one only for a parameter that takes
            // one, which only `std`'s source declares.
            const any = p.type.isUnion();
            const takes_func = c.table.list.funcOf(generic_p.type) != null;
            if (p.own and takes_func and try c.callbackKept(arg, name, param)) {
                ok = false;
                o.* = c.err_expr;
                continue;
            }
            // A parameter of a function type is passed on where a function type is taken,
            // and only borrowed: one taken with `own` may be kept (see `ownRead`).
            const outer_ok = c.callback_ok;
            c.callback_ok = takes_func and !p.own and stripParens(arg).kind == .name;
            defer c.callback_ok = outer_ok;
            const items = p.own and c.table.list.isSlice(generic_p.type);
            // The task keeps the list or array; the worker borrows it as a slice.
            const task_slice = own_x and c.table.list.isSlice(p.type);
            if (known == null) {
                // The argument gives the type parameters in its parameter's type, and is
                // moved once its type is known to fit it, as are the sides of a `??`. An
                // earlier argument that failed may be what left them unknown, as a place
                // whose type had an error: then nothing is moved.
                var to = sink;
                to.none = !ok;
                to.generic = .{ .params = sig.type_params, .bound = bound, .type = p.type };
                const inner = stripParens(arg);
                const v = if (items)
                    try ownItems(c, e, sig.*, arg, null, to)
                else if (task_slice)
                    try asSlice(c, try c.moveValue(arg, null, to), p.type)
                else if (own)
                    try c.moveValue(arg, null, to)
                else if (inner.kind == .binary and inner.kind.binary.op == .default)
                    try asSlice(c, try c.coalesce(inner, null, .{ .into = "into the value of `??`", .span = .{ inner.start, inner.end }, .none = to.none, .generic = to.generic, .sides = true }), p.type)
                else if (any)
                    try c.exprAny(arg, null)
                else
                    try asSlice(c, try borrowedArg(c, e, arg, p.type, null, name, &inlines), p.type);
                if (v.type == .err) failed = true;
                unify(c, sig.type_params, bound, p.type, v.type);
                p.type = try applied(c, sig.type_params, bound, p.type) orelse {
                    // The argument doesn't have the parameter's shape, as a `u8` for a `T!E`.
                    if (v.type != .err) try c.shapeMismatch(e, arg, v, p.type, try written_types.typeAt(c, p.type, sig.src, p.start), name, param);
                    ok = false;
                    o.* = c.err_expr;
                    continue;
                };
                o.* = try c.coerce(v, p.type);
            } else {
                // A type argument an earlier argument gave that misses its constraints
                // is the mistake: nothing of its type is moved.
                var to = sink;
                to.none = generic and try c.unmet(sig.type_params, bound, generic_p.type);
                o.* = if (items)
                    try ownItems(c, e, sig.*, arg, p.type, to)
                else if (task_slice)
                    try c.coerce(try asSlice(c, try c.moveValue(arg, null, to), p.type), p.type)
                else if (own)
                    try c.moveValue(arg, p.type, to)
                else if (any)
                    try c.coerce(try c.exprAny(arg, p.type), p.type)
                else
                    try c.coerce(try borrowedSlice(c, arg, try borrowedArg(c, e, arg, p.type, p.type, name, &inlines), p.type), p.type);
            }
            const t = o.*.type;
            if (t == .err or p.type == .err) {
                ok = false;
                continue;
            }
            if (own_x and c.isPlain(t)) {
                try c.givenPlain(arg, t);
                ok = false;
                continue;
            }
            // A `String` is a `serde::Serialize`, written as one JSON string: text given to
            // `json`, which writes a value, is JSON made elsewhere far more often; a
            // `?String` too, or `null`. A `T` of a generic body isn't
            // known here, and is written as what it is.
            const passed: Type = if (o.*.kind == .dyn) o.*.kind.dyn.operand.type else .err;
            const maybe = passed.isOptional() and passed.item() == .string;
            if ((passed == .string or maybe) and jsonValueArg(sig, args, arg)) {
                try c.report(arg.start, "json-text", try c.print("`{s}` writes {s} as JSON, and this is {s}, which it would write as one JSON string, in quotes{s}", .{ name, param, if (maybe) "a `?String`" else "a `String`", if (maybe) ", or `null`" else "" }), try jsonTextFix(c, e, args, arg, maybe));
                ok = false;
                continue;
            }
            if (t == p.type) continue;
            ok = false;
            if (args.len == 1 and try habits.encodings.integerHex(c, e, sig.*, arg, t)) continue;
            if (rotation and try math_habits.rotationAmount(c, e, sig.short, args, position - 1 - skip, p.type, t)) continue;
            // `math::sin(n)` of an integer or of an `f32`: the fix of the whole call, which
            // checks the arguments after this one.
            if (p.type == .f64 and (t.isNumber() or t.isVector()) and !generic and sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::math")) {
                try math_habits.mismatch(c, e, sig.*, args, out[skip..], position - 1 - skip, t);
                break :check;
            }
            // An optional of what is taken, or of a type borrowed as the interface taken, as
            // the `?E` of `r.error` where `std::Error` is.
            // Not a `??T` where the walk's interface is, whose item is no fix (`Types.unmetLine`).
            const nested = t.depth() > 1 and if (p.type.namedIndex()) |k| c.table.list.walkIface(k) else false;
            const holds = !nested and t.isOptional() and (t.item() == p.type or c.borrowedAs(t.item(), p.type) != null);
            if (holds and try c.notNarrowed(arg, t)) continue;
            if (try c.voidBack(arg, t, p.type)) continue;
            const wanted = (try written_types.typeAt(c, p.type, sig.src, p.start)).withArticle();
            const actual = (try written_types.valueType(c, o.*)).withArticle();
            // Two arguments in each other's places, a number literal one of them.
            if (p.type.isNumber()) if (try swapped(c, e, args, params, position - 1 - skip, t)) |f| {
                try c.reportFix(arg.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but this is {f}", .{ name, wanted, param, actual }), f);
                continue;
            };
            if (try c.defaultedFix(arg, p.type) orelse try bytesAsString(c, arg, t, p.type, own) orelse try searchArgFix(c, e, sig.*, arg, t, p.type)) |f| {
                try c.reportFix(arg.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}, but this is {f}", .{ name, wanted, param, actual }), f);
                continue;
            }
            const fix = if (c.table.list.capability(t) == .io and c.table.list.capability(p.type) == .cpu)
                try c.print("derive `let {s} = {s}.cpu()` before the call and pass `{s}`", .{ try c.freshCpu(), c.source(arg), try c.freshCpu() })
            else if (holds and t.item() != p.type)
                try c.guardFix(arg, .{ "pass `", "`" })
            else if (holds)
                try c.print("{s}; or pass a default: `{s} ?? …`", .{ try c.guardFix(arg, .{ "pass `", "`" }), try c.defaultSide(arg) })
            else if (try c.implementFix(t, p.type)) |f|
                f
            else if (try readJsonArg(c, e, sig.*, arg, t, p.type)) |f|
                f
            else if (c.bodyForText(p.type, t))
                try c.print("the body is still on the wire: read it whole, as in `{s}`, through an `io` with a time limit", .{try c.inCall(e, arg, try c.print("try {s}->read_all(1024 * 1024, io_request)", .{try c.text(arg)}))})
            else if (p.type == .u8 and stripParens(arg).kind == .bool)
                // A `u8` is a byte more often than a count, so `true` gets no `1`.
                try c.print("pass a `u8`: a byte, as in `{s}`, or a number from 0 to 255", .{try c.inCall(e, arg, "','")})
            else if (converts(t, p.type))
                try c.print("{s}, as in `{s}`", .{ convertVerb(arg, "it"), try c.inCall(e, arg, try c.converted(p.type, arg)) })
            else if (p.type == .bool and (t.isNumber() or t.isOptional()))
                try c.print("compare it, as in `{s}`", .{try c.inCall(e, arg, try c.boolOf(arg, t))})
            else if (p.type == .u8 and t == .string)
                try c.print("pass a byte of it, as in `{s}`", .{try c.inCall(e, arg, try c.print("{s}[i]", .{try c.text(arg)}))})
            else if (p.type.isNumber())
                try c.print("pass {f}, as in `{s}`; there is no conversion from `{s}`", .{ diag.an(try c.tn(p.type)), try c.inCall(e, arg, if (p.type.isFloat()) "0.0" else "0"), try c.tn(t) })
            else if (t.isInt() and c.isStdType(p.type, "std::Duration"))
                try c.print("a span of time is never a bare number, so its unit shows: pass `i64({s}) * 1ms` for milliseconds, or the unit it counts", .{try c.text(arg)})
            else if (@import("fn_pointers.zig").distinctExports(c.table.types(), t, p.type))
                try c.print("pass a callback of type `{s}`; `export fn` signatures must match, including modes and `?`", .{try c.tn(p.type)})
            else if (try @import("functions.zig").callbackInterfaceFix(c, o.*, p.type)) |f|
                f
            else if (c.table.list.funcOf(p.type) != null)
                try c.print("pass a function of that type, as `{s}`; there is no conversion from `{s}`", .{ try c.literalExample(p.type), try c.tn(t) })
            else if (c.table.list.sliceItem(p.type) != null and c.table.list.itemsOf(t) != null)
                try c.print("a list, an array or a slice is borrowed as a slice of its own items, and `{s}` holds `{s}`s: pass a list, an array or a slice of `{s}`s", .{ try c.text(arg), try c.tn(c.table.list.itemsOf(t).?), try c.tn(c.table.list.sliceItem(p.type).?) })
            else if (p.type.namedIndex() != null and c.table.typeAt(p.type.namedIndex().?).iface == null and !c.table.typeAt(p.type.namedIndex().?).param)
                try c.print("pass {f}, as in `{s}`; there is no conversion from `{s}`", .{ diag.an(try c.tn(p.type)), try c.literalExample(p.type), try c.tn(t) })
            else
                try c.print("pass {f}; there is no conversion from `{s}`", .{ diag.an(try c.tn(p.type)), try c.tn(t) });
            // Of a type parameter, the type the call gives it.
            var fixed: std.ArrayList(u8) = .empty;
            for (sig.type_params, bound) |tp, b| if (b) |x| if (c.table.list.mentions(generic_p.type, tp)) {
                try fixed.print(c.arena, "{s} `{s}` is {f}", .{ if (fixed.items.len == 0) " in this call, where" else " and", try c.tn(tp), diag.an(try c.tn(x)) });
            };
            try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes {f} for {s}{s}, but this is {f}", .{ name, wanted, param, fixed.items, actual }), fix);
        }
    }
    for (unknown_anons.items) |x| {
        if (unknown or c.diags.items.items.len > errors) break;
        unknown = true;
        _ = try c.anonArg(e, sig, x.arg, null, x.declared, x.param, bound);
    }
    // Start the call's borrows after evaluating its arguments.
    for (borrowed.items) |l| try c.borrowedChange(l);
    if (pending_result != null) {
        // Finish captures and borrows in the call's own flow, before later operands run.
        // The remaining arguments are literals or contextual calls already checked for flow.
        if (ok and !try argumentFlow(c, state, borrowed.items, anons.items)) ok = false;
        const pending = try c.arena.create(Arguments);
        pending.* = state.*;
        pending.initial_borrows = .empty;
        pending.inlines = inlines;
        pending.ok = ok;
        pending.failed = failed;
        setPreparedArgs(c, e, .{ .pending = pending });
        return null;
    }
    // An error in the original `let` may have made its name check as an error type.
    // The edit still applies, provided the rest of the call leaves its parts unchanged.
    for (inlines.items) |ll| {
        const view = if (sig.view) |k| stripParens(given[k].expr) == ll.use and try mayReturnView(c, sig.*, bound) else false;
        try borrowLet(c, e, ll, view);
    }
    if (!ok) {
        try swappedPrint(c, sig, e, args, out[skip..], errors);
        return null;
    }
    if (receiver != null and sig.src.in_std and std.mem.eql(u8, sig.name, "String.count") and
        try @import("habits/strings.zig").emptyCountPart(c, e, args[0], out[1])) return null;
    if (try @import("habits/io.zig").checkedRandomBound(c, sig.*, args, out[skip..])) return null;
    // A client wait through an `io` known to have no time limit panics every time.
    try c.untimedWait(e, sig.*, args);
    // A signal `std::Stop.on` can't hold, written in its list or given to `sim.signal`.
    if (sig.src.in_std) try c.refusedSignals(sig.name, args, out[skip..]);
    if (pass != .resume_literals and !try argumentFlow(c, state, borrowed.items, anons.items)) return null;
    const type_args = try c.arena.alloc(Type, bound.len);
    for (bound, type_args) |b, *t| t.* = b orelse return null;
    // `math::sqrt(n)` of an integer, `math::abs(n)` of an unsigned one: the fix of the call.
    if (receiver == null and sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::math") and try math_habits.unmet(c, e, sig.*, args, out, type_args)) return null;
    // `simd::sqrt(x)` of a number, `simd::abs(v)` of an unsigned vector: the fix of the call.
    if (receiver == null and sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::simd") and try @import("habits/simd.zig").unmet(c, e, sig.*, args, out, type_args)) return null;
    if (!try constraintsMet(c, e.start, name, sig.type_params, type_args, .call)) return null;
    if (!try valuelessMet(c, e.start, sig, type_args, .call)) return null;
    const loc = try c.loc(e.start).save(c.arena);
    const call: C.Call = switch (state.callee) {
        .func => |i| .{ .func = i, .args = out, .type_args = type_args, .loc = loc },
        .value => |v| .{ .func = 0, .args = out, .loc = loc, .through = v },
    };
    const ret = try callRet(c, call);
    // A return type past `Type.max_depth`, reported: the instance can't be made.
    if (ret == .err and sig.ret != null and sig.ret.? != .err) return null;
    // A package's generic type made with a raw pointer for a type argument by the call,
    // which no type written here names (`Types.pointerArgText`).
    if (!c.src.in_std and type_args.len > 0) if (ret) |r| if (pointerInstance(c.table.types(), r)) |x| {
        const t = try c.table.list.pointerArgText(x.decl, x.param, x.arg, .{ .name = name, .gives = x.instance }, c.src);
        try c.report(e.start, "pointer-argument", t.message, t.fix);
        return null;
    };
    if (sig.view) |k| if (ret) |r| {
        const ws = try views.withinOfValue(c, given[k].expr, out[k]);
        // The copy is written back as the call returns: a place in it is used too late.
        if (sig.place != .none) if (views.copyOrigin(ws)) |field| {
            try views.offAlignmentCall(c, e, name, field);
            return null;
        };
        if (c.viewType(r) or sig.place != .none or views.copyOrigin(ws) != null)
            try c.views.within.put(c.arena, e, ws)
        else if (c.primitive(r))
            try c.views.turn_within.put(c.arena, e, .{ .lies = ws, .type = r });
    };
    // `?mut V` of an optional `V`, `?mut ?u32`: not supported, including when written directly.
    if (sig.place == .maybe) if (ret) |r| if (r.depth() > 1) {
        try c.report(e.start, "not-built", try c.print("`{s}` hands out `{s}`, and here it is `?mut {s}`: a place that may be absent and holds an optional is not built", .{ name, try c.resultText(sig.*), try c.tn(r.item()) }), "keep values that aren't optional in the container, or hand out the optional's place by a function that returns `mut V in m`, which the caller tests and sets");
        return null;
    };
    // The place handed out lies somewhere in its `in` argument: that argument's path.
    if (sig.place != .none and !sig.iterator) try c.places.called.put(c.arena, e, if (sig.view) |k| backing: {
        var x = stripParens(given[k].expr);
        while (x.kind == .slice) x = stripParens(x.kind.slice.object);
        break :backing try c.pathOf(x);
    } else .{ .local = null, .text = c.source(e) });
    if (call.through == null) try c.genericUse(call.func, call.type_args, false);
    return call;
}

/// Checks the call's captures and borrows.
fn argumentFlow(c: *Checker, state: *const Arguments, borrowed: []const Borrowing, anons: []const AnonArg) !bool {
    const sig = state.sig;
    const e = state.e;
    const given = state.given;
    const out = state.out;
    const mark = state.mark;
    const receiver = state.receiver;
    const args = state.args;
    const errors = state.errors;
    for (anons) |x| {
        if (try c.capturedTwice(sig.*, given, c.anons.items[x.anon], x.param, x.at)) return false;
        if (try c.capturedLater(e, c.anons.items[x.anon], x.param, x.end, mark)) return false;
    }
    // An argument that is a view holds the place it lies in, as an argument that names
    // the place does, as `s.trim()` in `s->push(s.trim())`.
    for (given, out) |*g, v| g.type = v.type;
    if (c.diags.items.items.len == errors and try c.givenTwice(e, sig.*, given)) return false;
    for (given, out) |g, v| {
        // A raw pointer `ptr::call` gives C where it lies is copied at its turn (`givenTwice`).
        const in_place = std.mem.indexOfScalar(*const ast.Expr, c.pointers.in_place.items, stripParens(g.expr)) != null;
        if (g.hold == .write or (g.hold == .read and (g.view or (!c.primitive(v.type) and !in_place)))) {
            if (try c.laterUse(e, g, mark, .call)) return false;
        } else if (g.hold == .read and c.table.export_facts and v != c.err_expr and
            (g.copied_at_turn or try c.laterChanges(e, g, mark)))
            // The call goes only because the value is copied at its turn.
            v.intent.copied_at_turn = true;
    }
    const object = if (receiver != null and e.kind == .method_call) e.kind.method_call.object else null;
    for (borrowed) |l| if (try c.borrowedNarrowed(e, object, args, l, .call)) return false;
    return true;
}

/// Whether an argument names a function with type parameters of its own, with no
/// evaluation to move out of order. The expression checker still resolves and checks it.
fn namesGenericValue(c: *Checker, arg: *const ast.Expr) bool {
    const i = switch (stripParens(arg).kind) {
        .name => |n| if (c.findLocal(n) == null and c.findConst(n) == null) c.findFn(n) else null,
        .path_call => |p| blk: {
            if (!p.value or std.mem.eql(u8, p.module.text, "c")) return false;
            const m = c.file.lookup(p.module.text) orelse c.file.modules.find(p.module.text) orelse return false;
            if (c.moduleConst(m, p.name.text) != null) return false;
            break :blk moduleFn(c, m, p.name.text);
        },
        .field => |f| blk: {
            const owner = stripParens(f.object);
            if (owner.kind != .name or c.findLocal(owner.kind.name) != null) return false;
            // Look up the declaration, not the instance: resolving type arguments can
            // have diagnostics, and belongs to the actual check of the expression.
            const written = owner.kind.name;
            const base = written[0 .. std.mem.indexOfScalar(u8, written, '<') orelse written.len];
            for (c.typeScope()) |p| if (std.mem.eql(u8, p.name, base)) return false;
            const decl = c.table.findType(c.file, base) orelse return false;
            const s = if (c.table.typeAt(decl).alias) |a| a.target.namedIndex() orelse return false else decl;
            if (c.table.typeAt(s).variant(f.name.text) != null) return false;
            break :blk c.table.findAttached(s, f.name.text);
        },
        else => null,
    } orelse return false;
    const sig = c.table.sigAt(i).*;
    return sig.type_params.len > sig.owner_type_params;
}

/// Reports the call `e` of `sig` when it passes a callback its arguments beside it, as
/// `retry(3, http::get, url, io)`: more `args` than `params`, the arguments past the
/// value it is called on, with a function value for the last parameter, of a function
/// type, that takes the rest after it besides what the function type gives it. There are
/// no packs. The fix writes an anonymous function that calls it with
/// them, where one can: each argument beside it read-only, for a parameter that borrows.
/// Returns false for any other count, as a callback of the type taken followed by one
/// argument too many.
fn argumentsBeside(c: *Checker, e: *const ast.Expr, sig: Signature, on_value: bool, params: []const Signature.Param, args: []const *ast.Expr) !bool {
    if (args.len <= params.len or params.len == 0) return false;
    const want = c.table.list.funcOf(params[params.len - 1].type) orelse return false;
    const cb = args[params.len - 1];
    switch (stripParens(cb).kind) {
        .name, .field => {},
        .path_call => |x| if (!x.value) return false,
        else => return false,
    }
    const errors = c.diags.items.items.len;
    const outer = c.callback_ok;
    c.callback_ok = true;
    const v = try c.expr(cb, null);
    c.callback_ok = outer;
    if (c.diags.items.items.len > errors) {
        for (args) |a| if (a != cb) try c.argAlone(a);
        return true;
    }
    const extra = args[params.len..];
    const f = c.table.list.funcOf(v.type) orelse return false;
    if (f.params.len != want.params.len + extra.len) return false;
    for (args) |a| if (a != cb) try c.argAlone(a);
    const count = params.len;
    const takes = try c.print("{d} value{s}", .{ count, if (count == 1) "" else "s" });
    const besides = if (on_value) try c.print(" besides the `{s}` it is called on", .{try c.tn(sig.params[0].type)}) else "";
    const message = try c.print("`{s}` takes {s}{s}, and is given {d}: `{s}` is followed by its arguments, and there are no packs: a callback gets no arguments passed beside it, so a call always shows the call that runs", .{ try c.named(sig), takes, besides, args.len, c.source(cb) });
    // The anonymous function: the parameters `want` gives, named as the function's
    // own, then the arguments beside it, each for a parameter that borrows.
    const named: ?Signature = if (v.kind == .func) c.table.sigAt(v.kind.func.func).* else null;
    const fits = std.mem.eql(C.Mode, f.modes[0..want.modes.len], want.modes) and for (f.modes[want.modes.len..], extra) |m, x| {
        if (m != .borrow or x.kind == .borrow_mut) break false;
    } else true;
    if (!fits) {
        // One borrowed with `mut`: an anonymous function cannot change captured values.
        const borrowed = for (extra) |x| {
            if (x.kind == .borrow_mut) break c.source(x);
        } else null;
        try c.report(cb.start, "pack", message, if (borrowed) |x| try c.print("write a `for` loop in place, where `{s}` may be passed to a call as anywhere else: an anonymous function changes nothing around it", .{x}) else ast.pack_fix);
        return true;
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (want.modes, 0..) |_, k| {
        const base = if (named) |s| s.params[k].name else "x";
        try names.append(c.arena, try c.freshAvoiding(if (std.mem.eql(u8, base, "_")) "x" else base, names.items));
    }
    var call: std.ArrayList(u8) = .empty;
    var first: usize = 0;
    if (named != null and named.?.on_value and names.items.len > 0) {
        try call.print(c.arena, "{s}{s}{s}(", .{ names.items[0], if (named.?.arrow()) "->" else ".", named.?.short });
        first = 1;
    } else try call.print(c.arena, "{s}(", .{c.source(cb)});
    for (names.items[first..], want.modes[first..], 0..) |n, m, k| try call.print(c.arena, "{s}{s}{s}", .{ if (k > 0) ", " else "", if (m == .mut) "mut " else "", n });
    for (extra, 0..) |x, k| try call.print(c.arena, "{s}{s}", .{ if (k + names.items.len > first) ", " else "", c.source(x) });
    try call.append(c.arena, ')');
    var params_text: std.ArrayList(u8) = .empty;
    for (names.items, want.params, want.modes, 0..) |n, pt, m, k| try params_text.print(c.arena, "{s}{s}: {s}{s}", .{ if (k > 0) ", " else "", n, modeWord(m), try c.tn(pt) });
    const result = if (want.ret) |r| try c.print(" {s}", .{try c.tn(r)}) else "";
    // A result that may fail is passed up with `try`, as any call's is.
    const ret = if (want.ret) |r| (if (r.isUnion()) "return try " else "return ") else "";
    const anon = try c.print("fn({s}){s} {{ {s}{s} }}", .{ params_text.items, result, ret, call.items });
    try c.report(cb.start, "pack", message, try c.print("pass an anonymous function that calls it with them: `{s}{s})`; or write a `for` loop in place", .{ c.src.text[e.start..cb.start], anon }));
    return true;
}

/// `arg`, given to `call` of `sig` where `own []T` takes items, `want` when the call
/// knows `T`: an array or a `List`, moved, whose items the callee takes; a slice of
/// primitives, which are copied; or the body's own `own []T` parameter, passed on. Any
/// other value as it is, whose type the caller reports.
fn ownItems(c: *Checker, call: *const ast.Expr, sig: Signature, arg: *const ast.Expr, want: ?Type, sink: Sink) !*C.Expr {
    const ts = c.table.list;
    const want_item = if (want) |w| ts.sliceItem(w) else null;
    // A literal that isn't an array's is one item.
    const one = takesType(arg) and stripParens(arg).kind != .array_lit;
    const v = try stringBytes(c, try c.expr(pastOwn(arg), if (one) want_item else want), want);
    if (v.type == .err) return v;
    if (want) |w| try bytesBorrowed(c, arg, v, w);
    const x = try c.text(pastOwn(arg));
    const from = isListFrom(c.table.types(), sig);
    if (want_item != null and v.type == want_item.?) {
        // The item is taken where the fix gives it: `xs->push(own x)`.
        const given = try c.givenText(arg, v.type);
        const fix = if (std.mem.eql(u8, sig.short, "append") and call.kind == .method_call)
            try c.print("one item is added with `push`: `{s}->push({s})`", .{ c.source(call.kind.method_call.object), given })
        else
            try c.print("give it in an array: `{s}`", .{try c.inCall(call, arg, try c.print("[{s}]", .{given}))});
        try c.report(arg.start, "type-mismatch", try c.print("`{s}` takes the items of an array, a list or a slice for `{s}`, and `{s}` is one `{s}`", .{ try c.named(sig), sig.params[sig.params.len - 1].name, x, try c.tn(v.type) }), fix);
        return c.err_expr;
    }
    var items_sink = sink;
    items_sink.items = true;
    // Of a type that doesn't fit, nothing is moved, as in `moveValueOf`.
    if (try c.misfit(v, want, sink)) items_sink.none = true;
    if (ts.sliceItem(v.type)) |item| {
        // The body's own items, passed on.
        if (v.kind == .local and c.locals.items[v.kind.local].own_param) {
            if (!items_sink.none) {
                const errors = c.diags.items.items.len;
                try c.move(v.kind.local, stripParens(arg), items_sink, v);
                try c.checkMark(arg, v, items_sink, errors);
                v.intent.items = .forward;
            }
            return v;
        }
        if (!c.moves(item)) {
            // Its items are copied: nothing is given up.
            if (ownMark(arg)) |g| try c.ownNothing(g, .view);
            return v;
        }
        // Its error is the word's.
        if (ownMark(arg)) |g| try c.judge(g);
        const copy = try c.copyOf(x, v.type);
        const fix = if (copy == null)
            try c.print("give the items away where they are owned: {s}", .{(try c.noCopy(v.type)).?})
        else if (from)
            try c.print("write `{s}`, a list of a clone of each item, in place of `{s}`", .{ copy.?, c.source(call) })
        else
            try c.print("give clones: `{s}`", .{try c.inCall(call, arg, copy.?)});
        try c.report(arg.start, "own-view", try c.print("`{s}` is a view of `{s}`s, and `{s}` takes its items with `own`: a view can't give away items another value owns", .{ x, try c.tn(item), try c.named(sig) }), fix);
        return c.err_expr;
    }
    if (ts.arrayOf(v.type)) |a| {
        try c.moveOut(arg, v, items_sink);
        const run = try c.new(try ts.slice(a.item), .{ .own_items = v });
        run.intent.items = .array;
        return run;
    }
    if (ts.listOf(v.type)) |l| {
        if (from) {
            const fix = if (stripParens(arg).kind == .name)
                if (try c.copyOf(x, v.type)) |copy| try c.print("to move it, `let ys = own {s}`; to copy it, `{s}`", .{ x, copy }) else try c.print("to move it, `let ys = own {s}`", .{x})
            else
                try c.print("write `{s}` in place of `{s}`", .{ x, c.source(call) });
            try c.report(arg.start, "list-from", try c.print("`{s}` is {f} already, and `{s}` makes a list of the items of an array", .{ x, diag.an(try c.tn(v.type)), try c.named(sig) }), fix);
            return c.err_expr;
        }
        try c.moveOut(arg, v, items_sink);
        const run = try c.new(try ts.slice(l.item), .{ .own_items = v });
        run.intent.items = .list;
        return run;
    }
    return v;
}

/// `arg`, an argument of `call` for a read-only parameter of type `param`, checked where
/// `want` is taken: the call borrows what a literal is made of (see `Checker.borrowedLiteral`), an
/// array's where `param` takes an array, as a slice, an array or a type parameter, or an
/// optional of one; but not on a `spawn`'s line, whose task outlives the literal.
fn borrowedArg(c: *Checker, call: *const ast.Expr, arg: *const ast.Expr, param: Type, want: ?Type, name: []const u8, inlines: *std.ArrayList(LetBorrow)) !*C.Expr {
    if (c.spawn.call != call) {
        // `own x` for a parameter that borrows it: nothing is given away. A `??`'s value is
        // a new one, which has its own error.
        if (ownMark(arg)) |g| if (!isDefault(stripParens(arg))) {
            const x = c.source(g.kind.give);
            try c.judge(g);
            try c.reportEdit(g.start, "own-param", try c.print("`{s}` borrows `{s}`, so `{s}` is not given away: `own` stands only where a value is taken", .{ name, x, x }), .{ .start = g.start, .end = g.end, .text = x, .lead = "remove `own`: " });
            return c.expr(g.kind.give, want);
        };
        if (partsBorrowable(c, arg, param)) if (try c.borrowedLiteral(arg, want)) |v| return v;
        if (letBorrowOf(c, arg)) |ll| if (partsBorrowable(c, ll.literal, param)) try inlines.append(c.arena, ll);
    }
    return c.expr(arg, want);
}

/// A move of a read-only parameter or part of one can trigger inlining. A moved view
/// shares the fix but doesn't trigger it on its own.
fn borrowFixKind(code: []const u8) ?enum { move, view } {
    if (isOneOf(code, &.{ "move-parameter", "move-field" })) return .move;
    if (std.mem.eql(u8, code, "view-store")) return .view;
    return null;
}

/// For local `i`, bound by `l`, a `let` of a literal whose value reported the errors from
/// `errors_at` on: where an error moves a read-only parameter, or a part of one, into the
/// literal, and the rest of the block reads `i` once, records that read, so that a call
/// that would borrow the literal there fixes each error by writing it in the call (see
/// `borrowLet`). A view moved into the same literal shares that edit. A `let` keeps
/// owning what it is given, as `let t = s` does. Only a literal of literals and of names that can't
/// change, which reads
/// the same at that use; and not one whose type keeps owning its parts (see
/// `members.fieldsBorrowable`).
pub fn letBorrow(c: *Checker, i: u32, l: ast.Local, errors_at: usize) !void {
    const lit = stripParens(l.value.?);
    if (lit.kind != .array_lit and lit.kind != .struct_lit) return;
    if (lit.kind == .struct_lit) {
        const v = c.locals.items[i].bound.?.value;
        const info = c.table.typeAt(v.type.namedIndex() orelse return).*;
        const r = switch (v.kind) {
            .struct_lit => info.record(),
            .variant => |x| info.variantRecord(x.index),
            else => return,
        };
        if (!@import("members.zig").fieldsBorrowable(info, r)) return;
    }
    const first = c.src.lineCol(lit.start);
    if (!unchanging(c, lit) or c.src.lineCol(l.start).line != first.line) return;
    const last = c.src.lineCol(lit.end);
    var found: std.ArrayList(usize) = .empty;
    var has_move = false;
    for (c.diags.items.items[errors_at..], errors_at..) |d, k| {
        const kind = borrowFixKind(d.name) orelse continue;
        if (!std.mem.eql(u8, d.file, c.src.name)) continue;
        const after_first = d.line > first.line or (d.line == first.line and d.col >= first.col);
        const before_last = d.line < last.line or (d.line == last.line and d.col < last.col);
        if (after_first and before_last) {
            try found.append(c.arena, k);
            has_move = has_move or kind == .move;
        }
    }
    if (!has_move) return;
    const use = soleUse(c.statement.after, l.name.text) orelse return;
    const text = c.src.text;
    const start = c.src.line_starts[first.line - 1];
    const end: u32 = if (std.mem.indexOfScalarPos(u8, text, lit.end, '\n')) |nl| @intCast(nl + 1) else @intCast(text.len);
    c.locals.items[i].views.borrow = .{ .use = use, .literal = lit, .diags = found.items, .line = .{ .start = start, .end = end, .text = "" } };
}

/// Whether `e`, a part of a literal, reads the same wherever it is read in its scope: a
/// literal, a constant, a name that can't change, a field of one, or a literal of those.
fn unchanging(c: *Checker, e: *const ast.Expr) bool {
    const x = stripParens(e);
    return switch (x.kind) {
        .string, .int, .float, .bool, .null, .char => true,
        .name => |n| if (c.findLocal(n)) |i| stableLocal(c.locals.items[i], x.start) else c.constOf(x) != null,
        .field => |f| unchanging(c, f.object),
        .array_lit => |items| for (items) |y| {
            if (!unchanging(c, y)) break false;
        } else true,
        .struct_lit => |lit| for (lit.fields) |f| {
            if (!unchanging(c, f.value)) break false;
        } else true,
        else => false,
    };
}

/// A `let` name can't be assigned, but its value can still move or be a view of a place
/// that changes. Check this again at the call, where the literal would read it instead.
fn stableLocal(l: Checker.LocalDecl, at: u32) bool {
    return l.start < at and !l.mutable and !Checker.writable(l) and
        l.flow.unset == null and l.flow.moved == null and l.flow.parts.len == 0 and l.flow.changed.len == 0;
}

/// The one use of `name` in `stmts`, null where there are none or more.
fn soleUse(stmts: []const ast.Stmt, name: []const u8) ?*const ast.Expr {
    const uses = NameUses.in(stmts, name);
    return if (uses.count == 1) uses.first else null;
}

const NameUses = struct {
    name: []const u8,
    first: ?*const ast.Expr = null,
    count: usize = 0,

    fn in(stmts: []const ast.Stmt, name: []const u8) NameUses {
        var uses: NameUses = .{ .name = name };
        ast.walk(stmts, &uses);
        return uses;
    }

    pub fn expr(u: *NameUses, x: *const ast.Expr) void {
        if (namesUse(x, u.name)) {
            if (u.first == null or x.start < u.first.?.start) u.first = x;
            u.count += 1;
        }
        x.children(u);
    }
};

/// The AST stores a function value called by name on the call, not in a child `.name`.
pub fn namesUse(x: *const ast.Expr, name: []const u8) bool {
    return std.mem.eql(u8, name, switch (x.kind) {
        .name => |n| n,
        .call => |call| call.callee.text,
        else => return false,
    });
}

/// The `let` of a literal that `x`, a name, is the one read of (see `letBorrow`), or null.
const LetBorrow = @import("views.zig").LetBorrow;

fn letBorrowOf(c: *Checker, x: *const ast.Expr) ?LetBorrow {
    const inner = stripParens(x);
    if (inner.kind != .name) return null;
    const i = c.findLocal(inner.kind.name) orelse return null;
    const ll = c.locals.items[i].views.borrow orelse return null;
    return if (ll.use == inner and unchanging(c, ll.literal)) ll else null;
}

/// A generic result may still be unknown after the initializer's error. If so,
/// assume the `in` parameter supplies a view, unless the result always copies.
fn mayReturnView(c: *Checker, sig: Signature, bound: []const ?Type) !bool {
    const r = sig.ret orelse return false;
    const t = if (bound.len > 0) try applied(c, sig.type_params, bound, r) orelse r else r;
    return c.viewType(t) or sig.place != .none;
}

/// From a value kept by the statement, follow expressions that can pass a view
/// through. Stop at consumers, even in a `let` or `return`, e.g. `pick(xs).len()`.
/// The bad initializer may have stopped call resolution, so use the signature
/// where known and err on the side of keeping the original ownership advice.
fn keepsView(c: *Checker, e: *const ast.Expr, call: *const ast.Expr) bool {
    if (e == call) return true;
    if (!inside(e, call)) return false;
    switch (e.kind) {
        .interp => return false,
        .binary => |b| if (b.op != .default) return false,
        .field => |f| if (std.mem.eql(u8, f.name.text, "error")) return false,
        .index => |x| return keepsView(c, x.object, call),
        .slice => |x| return keepsView(c, x.object, call),
        .call => |x| {
            // A function held in a local can't have an `in` result.
            if (c.findLocal(x.callee.text) != null) return false;
            if (c.findFn(x.callee.text)) |i| return keepsArgView(c, c.table.sigAt(i).*, x.args, call);
        },
        .path_call => |x| if (c.file.lookup(x.module.text)) |m| {
            if (moduleFn(c, m, x.name.text)) |i| return keepsArgView(c, c.table.sigAt(i).*, x.args, call);
        },
        .method_call => |x| {
            // Built-in `String.over(bytes)` borrows the bytes without copying.
            if (@import("operators.zig").stringOverOf(e)) |bytes| return keepsView(c, bytes, call);
            const on_receiver = inside(x.object, call);
            const arg = if (on_receiver) null else for (x.args, 0..) |a, i| {
                if (inside(a, call)) break i;
            } else return false;
            // Built-in `String.bytes()` also returns a view of its receiver.
            if (on_receiver and std.mem.eql(u8, x.name.text, "bytes")) return keepsView(c, x.object, call);
            // Without the receiver's type, consider every signature it could call.
            for (0..c.table.sigScanEnd()) |candidate| {
                const s = c.table.sigAt(candidate).*;
                const p = s.view orelse continue;
                if (!std.mem.eql(u8, s.short, x.name.text) or !viewResult(c, s)) continue;
                if (arg) |i| {
                    if (p == i + @intFromBool(s.on_value)) return keepsView(c, x.args[i], call);
                } else if (s.on_value and p == 0) return keepsView(c, x.object, call);
            }
            return false;
        },
        else => {},
    }
    var walker: struct {
        c: *Checker,
        call: *const ast.Expr,
        kept: bool = false,

        pub fn expr(w: *@This(), child: *const ast.Expr) void {
            if (!w.kept) w.kept = keepsView(w.c, child, w.call);
        }
    } = .{ .c = c, .call = call };
    e.children(&walker);
    return walker.kept;
}

fn inside(parent: *const ast.Expr, child: *const ast.Expr) bool {
    return parent.start <= child.start and child.end <= parent.end;
}

fn keepsArgView(c: *Checker, sig: Signature, args: []const *ast.Expr, call: *const ast.Expr) bool {
    const p = sig.view orelse return false;
    const skip: usize = @intFromBool(sig.on_value);
    return p >= skip and p - skip < args.len and viewResult(c, sig) and keepsView(c, args[p - skip], call);
}

fn viewResult(c: *Checker, sig: Signature) bool {
    return if (sig.ret) |r| c.viewType(r) or sig.place != .none else false;
}

/// `ll`'s use is in `call`, which would borrow its literal there: each of its errors gets the fix
/// that writes the literal there and removes the `let`'s line.
fn borrowLet(c: *Checker, call: *const ast.Expr, ll: LetBorrow, view: bool) !void {
    // Later arguments can change a place the inlined literal would still borrow.
    if (!unchanging(c, ll.literal)) return;
    // A view into an inlined array would lie in a temporary, not in the `let`.
    if (view and ll.literal.kind == .array_lit) if (c.statement.value) |kept| {
        const discard = if (c.statement.current) |s| s == .local and std.mem.eql(u8, s.local.name.text, "_") else false;
        if (!discard and keepsView(c, kept, call)) return;
    };
    const text = c.src.text;
    const written = try c.print("{s}{s}{s}", .{ text[call.start..ll.use.start], c.source(ll.literal), text[ll.use.end..call.end] });
    const also = try c.arena.dupe(diag.Piece, &.{ll.line});
    const f = try c.fixOf(.{ .start = call.start, .end = call.end, .text = written, .also = also, .lead = "write the literal in the call that borrows it, ", .note = try c.print(" on line {d}, and remove this line", .{c.src.lineCol(call.start).line}) });
    const ds = c.diags.items.items;
    for (ll.diags) |k| if (k < ds.len and borrowFixKind(ds[k].name) != null) {
        ds[k].fix = f.text;
        ds[k].edit = f.edit;
    };
}

/// Whether the call may borrow what `arg`, given where a read-only parameter of type `param`
/// takes it, is made of: a struct's or a variant's literal anywhere, an array literal
/// where an array is taken.
fn partsBorrowable(c: *Checker, arg: *const ast.Expr, param: Type) bool {
    const t = if (param.isOptional()) param.item() else param;
    return switch (stripParens(arg).kind) {
        .struct_lit => true,
        .array_lit => c.table.list.isSlice(t) or c.table.list.arrayOf(t) != null or c.isParam(t),
        else => false,
    };
}

/// `v`, the value of `e`, a whole list or array where `want`, a slice of its items or
/// an optional of one, is expected, as a `let` with the type written or a `return`: a
/// view of all its items, which lies where `e` does, as one a call borrows does. Any
/// other value as it is.
pub fn wholeSlice(c: *Checker, e: *const ast.Expr, v: *C.Expr, want: ?Type) !*C.Expr {
    const w = want orelse return v;
    try bytesBorrowed(c, e, v, w);
    const s = try asSlice(c, v, w);
    if (s == v) return v;
    const ws = try views.withinOfValue(c, e, v);
    try c.views.within.put(c.arena, stripParens(e), ws);
    return s;
}

/// `v`, a `List` or an array, borrowed where `want`, a slice of its items or an
/// optional of one, is taken: a view of all of them; a `String` where a `[]u8` is, a
/// view of its bytes (`stringBytes`). Any other value as it is.
pub fn asSlice(c: *Checker, v: *C.Expr, want_: Type) !*C.Expr {
    const want = if (want_.isOptional()) want_.item() else want_;
    if (v.type == .string) return stringBytes(c, v, want);
    if (v.type == .err or !c.table.list.isSlice(want) or c.table.list.isSlice(v.type)) return v;
    if (c.table.list.arrayOf(v.type)) |a| {
        const t = try c.table.list.slice(a.item);
        if (!c.table.list.isOpen(want) and t != want) return v;
        return c.new(t, .{ .array_slice = v });
    }
    const l = c.table.list.listOf(v.type) orelse return v;
    const t = try c.table.list.slice(l.item);
    // Of other items, the error names the list as it is.
    if (!c.table.list.isOpen(want) and t != want) return v;
    return c.new(t, .{ .as_slice = v });
}

/// `asSlice` of `v`, the value of `e`, an argument, after `bytesBorrowed`.
fn borrowedSlice(c: *Checker, e: *const ast.Expr, v: *C.Expr, want: Type) !*C.Expr {
    try bytesBorrowed(c, e, v, want);
    return asSlice(c, v, want);
}

/// `v`, a `String`, borrowed where `want`, a `[]u8`, is taken, read-only or with `own` (plain
/// data, copied): a view of its bytes, as `v.bytes()` gives (design/strings.md, What a `String` does). Any other
/// value, or where another type is taken, as it is: a `[]T` of a type parameter takes no
/// string, whose `T` would come from the type of the place.
fn stringBytes(c: *Checker, v: *C.Expr, want: ?Type) !*C.Expr {
    if (v.type != .string) return v;
    const bytes = try c.table.list.slice(.u8);
    if (want != bytes) return v;
    return c.new(bytes, .{ .str_bytes = v });
}

/// Reports `e`, whose value is `v`, where it is `s.bytes()` of a `String` going where
/// `want`, a `[]u8` or an optional of one, is taken: there `s` is borrowed as its bytes itself
/// (`stringBytes`), and the fix removes `.bytes()`, as `whole-slice`'s gives `xs` for
/// `xs[..]`. The value stays as it is, a view of the bytes.
fn bytesBorrowed(c: *Checker, e: *const ast.Expr, v: *C.Expr, want: Type) !void {
    if (v.kind != .str_bytes) return;
    const w = if (want.isOptional()) want.item() else want;
    if (w != try c.table.list.slice(.u8)) return;
    const inner = stripParens(e);
    if (inner.kind != .method_call or !std.mem.eql(u8, inner.kind.method_call.name.text, "bytes")) return;
    const x = c.source(inner.kind.method_call.object);
    try c.reportEdit(inner.kind.method_call.name.start, "whole-bytes", try c.print("`{s}.bytes()` says what `{s}` says here: a `String` is borrowed as its bytes wherever a read-only `[]u8` is taken", .{ x, x }), .{ .start = inner.start, .end = inner.end, .text = x });
}

/// Whether no type argument of `args`, of `sig`'s type parameters, called at `at`, is a
/// C struct reached only through a pointer where `sig` takes its parameter behind a raw
/// pointer, as `?Ptr<T>`: the body is checked once for any `T`, and may hold, return or
/// copy a value of it (a `?T` local, a `List<T>`, a call that returns `?T`), which it
/// doesn't have (design/generics.md, Interfaces and generics). Reports the first. A
/// signature with no `?Ptr<T>` is left alone: `T` there comes from a value. An `AnyPtr`
/// gives no `T` (`unify`).
pub fn valuelessMet(c: *Checker, at: u32, sig: *const Signature, args: []const Type, use: GenericUse) !bool {
    const name = try c.named(sig);
    for (sig.type_params, args) |p, a| {
        if (c_structs.unbuilt(c.table.types(), a) == null) continue;
        const behind = pointerTo(c.table.list, sig, p) orelse continue;
        const param = c.table.typeAt(p.namedIndex().?).name;
        const shown = try c.tn(a);
        const what = try c.print("`{s}`, a C struct reached only through a pointer here, with no value of its own", .{shown});
        const fix = if (use == .value)
            try c.print("declare a function that uses `{s}` directly instead of a type parameter, and pass its name here", .{try c.tn(try c.table.list.subst(behind, sig.type_params, args))})
        else fix: {
            // The pointer as the program names it: `c::handle`, not `?Ptr<c::struct_handle_s>`.
            const pointer = c.table.typeAt(a.namedIndex().?).c_record.?.pointer_shown orelse try c.print("?Ptr<{s}>", .{shown});
            break :fix try c.print("write a function that takes the pointer itself, `{s}`, and passes it back to C, not `{s}`", .{ pointer, name });
        };
        try c.report(at, "valueless-argument", try c.print("`{s}` takes a type parameter `{s}`, and this {s} makes it {s}: `{s}` takes `{s}` behind a pointer, in `{s}`, and its body, checked once for any `{s}`, may hold, return or copy a value of it", .{ name, param, use.text(), what, name, param, try c.tn(behind), param }), fix);
        return false;
    }
    return true;
}

/// The first type of `sig`, its result's, then its parameters', that names the type
/// parameter `p` behind a raw pointer (`Types.mentionsBehind`).
fn pointerTo(ts: *const Types, sig: *const Signature, p: Type) ?Type {
    if (sig.ret) |r| if (ts.mentionsBehind(r, p)) return r;
    for (sig.params) |x| if (ts.mentionsBehind(x.type, p)) return x.type;
    return null;
}

pub const GenericUse = enum {
    call,
    value,

    fn text(use: GenericUse) []const u8 {
        return if (use == .call) "call" else "function type";
    }
};

/// Whether each type argument of `args` meets the constraints of its type parameter of
/// `params`, of `name`, used at `at`. Reports the first that doesn't, and an
/// interface given as one.
pub fn constraintsMet(c: *Checker, at: u32, name: []const u8, params: []const Type, args: []const Type, use: GenericUse) !bool {
    for (params, args) |p, a| {
        if (a == .err) continue;
        const info = c.table.typeAt(p.namedIndex().?).*;
        if (if (c.src.in_std) null else c.table.list.capabilityIn(a)) |cap| {
            try c.report(at, "capability-place", try c.print("`{s}` takes a type parameter `{s}`, which this {s} makes {f}: `{s}` is a capability, which only a parameter or a local holds, and a type argument may be kept or returned", .{ name, try c.named(info), use.text(), diag.an(try c.tn(a)), cap.typeName() }), try c.print("have `{s}` take `{s}` as a parameter of its own, its last", .{ name, cap.param() }));
            return false;
        }
        if (c.table.list.ifaceIn(a)) |i| {
            const iface = try c.named(c.table.typeAt(i).*);
            try c.report(at, "interface-place", try c.print("`{s}` takes a type parameter `{s}`, which this {s} makes {f}: an interface value is a borrow of a value of any type that implements `{s}`, and a type argument is one type", .{ name, try c.named(info), use.text(), diag.an(try c.tn(a)), iface }), try c.print("pass a value of the type that implements `{s}`; or have `{s}` take the interface itself as the parameter's type", .{ iface, name }));
            return false;
        }
        // A body may keep, return or clone a value of `T` as an owner, which a slice
        // isn't: as written, a slice is no type argument (`view-place`).
        if (c.table.list.sliceIn(a)) |of| {
            const item = try c.tn(of);
            try c.report(at, "view-place", try c.print("`{s}` takes a type parameter `{s}`, which this {s} makes {f}: a slice is a view of items another value holds, and `{s}` may keep {f}, or return it, as an owner", .{ name, try c.named(info), use.text(), diag.an(try c.tn(a)), name, diag.an(try c.named(info)) }), try c.print("pass an owner, `.clone()` of the slice, a `List<{s}>`; or have `{s}` take a slice, `[]{s}`, where it takes {f}", .{ item, name, try c.named(info), diag.an(try c.named(info)) }));
            return false;
        }
        // A type parameter under `std::simd`'s constraint that admits no more: of a function
        // of `std`, or of a program's, whose constraint has had its error (`std-constraint`).
        const under = if (a.namedIndex()) |k| c.table.typeAt(k).lanes else null;
        if (info.lanes) |l| if (!l.meets(a) and !(if (under) |h| l.implied(h) else false)) {
            const vectors = @import("vectors.zig");
            try c.report(at, "unmet-constraint", try c.print("`{s}` takes {s} for `{s}`, and {s}", .{ name, l.admitted(), try c.named(info), try typeArgIs(c, try c.named(info), a, use) }), try c.print("pass {s}, as {s}", .{ l.admitted(), try vectors.admittedList(c, l) }));
            return false;
        };
        if (info.numeric.count() > 0 and !numeric.meetsAll(c.table.types(), info.numeric, a)) {
            const u = try numeric.unmet(c.diags, c.table.types(), info.numeric, name, try c.named(info), a, try c.tn(a), try typeArgIs(c, try c.named(info), a, use));
            const is_param = if (a.namedIndex()) |i| c.table.typeAt(i).param else false;
            const example = numeric.exampleType(info.numeric);
            const fix = if (use == .value and !is_param and example != null)
                try c.print("use `{s}` in the wanted function type in place of `{s}`; if the type must stay, declare a function that calls `{s}` with conversions as needed", .{ try c.tn(example.?), try c.tn(a), name })
            else
                u.fix;
            try c.report(at, "unmet-constraint", u.message, fix);
            return false;
        }
        const missing = for (info.constraints) |k| {
            if (!c.table.list.satisfies(a, k)) break k;
        } else null;
        if (missing) |k| {
            try c.report(at, "unmet-constraint", try c.print("`{s}` takes {f} that implements `{s}`, and {s}, which doesn't", .{ name, diag.an(try c.named(info)), try c.named(c.table.typeAt(k).*), try typeArgIs(c, try c.named(info), a, use) }), (try headerFix(c, a, try c.named(c.table.typeAt(k).*))) orelse try c.unmetFix(a, k));
            return false;
        }
        for (std.enums.values(StdIface)) |s| if (info.std_ifaces.contains(s)) if (try stdUnmetFix(c.diags, c.table.list, a, s, c.src)) |u| {
            const message = try c.print("`{s}` takes {f} that {s}, and {s}, which doesn't{s}", .{ name, diag.an(try c.named(info)), s.meeting(), try typeArgIs(c, try c.named(info), a, use), u.why });
            const clone_fix = if (s == .clone) try @import("members.zig").cloneBoundFix(c, c.table.list.cloneBlocker(a, &.{}).?) else null;
            const fix: Checker.Fix = if (s == .ord and use == .call and std.mem.eql(u8, name, "[]T.sort"))
                .{ .text = "use `->sort_by(less)` and pass a function that returns true when its first item comes before its second" }
            else
                clone_fix orelse .{ .text = (try headerFix(c, a, s.name())) orelse u.fix };
            try c.reportFix(at, "unmet-constraint", message, fix);
            return false;
        };
        if (info.is_error and !(a.namedIndex() != null and c.table.typeAt(a.namedIndex().?).is_error)) {
            try c.report(at, "unmet-constraint", try c.print("`{s}` takes {f} that implements `std::Error`, and {s}, which doesn't", .{ name, diag.an(try c.named(info)), try typeArgIs(c, try c.named(info), a, use) }), "pass an error type, an enum or a struct that declares `implements std::Error`");
            return false;
        }
    }
    return true;
}

/// What a call makes type parameter `param`, the type argument `a`, for a message: "`T`
/// is a `Point` in this call", or, when `a` is the caller's own type parameter, which may
/// share the name, "this call gives `T` the caller's type parameter `T`".
/// The fix of `a`, a type parameter of the generic type the function being checked is
/// attached to, that lacks interface `iface`: the constraint on this function's header, as
/// `fn (t: Tree<T: serde::Serialize>)`; on the type's line it would hold for every instance.
/// Null for any other `a`.
fn headerFix(c: *Checker, a: Type, iface: []const u8) !?[]const u8 {
    const sig = c.sig orelse return null;
    const owner = sig.attachedTo() orelse return null;
    const own = sig.type_params[0..sig.owner_type_params];
    if (std.mem.indexOfScalar(Type, own, a) == null) return null;
    var head: std.ArrayList(u8) = .empty;
    for (own, 0..) |p, k| {
        try head.print(c.arena, "{s}{s}", .{ if (k == 0) "<" else ", ", try c.tn(p) });
        if (p == a) try head.print(c.arena, ": {s}", .{iface});
    }
    return try c.print("constrain `{s}` by it on this function's header, `{s}{s}>`, as each function of a type states what its own body needs", .{ try c.tn(a), @import("written_types.zig").ownName(c.table.typeAt(owner).*), head.items });
}

fn typeArgIs(c: *Checker, param: []const u8, a: Type, use: GenericUse) ![]const u8 {
    if (a.namedIndex()) |k| if (c.table.typeAt(k).param) return c.print("this {s} gives `{s}` the caller's type parameter `{s}`", .{ use.text(), param, try c.tn(a) });
    return c.print("`{s}` is {f} in this {s}", .{ param, diag.an(try c.tn(a)), use.text() });
}

/// Reports `arg`, an integer literal given for a parameter of type `t`, an integer or an
/// optional of one, of `callee`, when it doesn't fit. The type is fixed by the signature,
/// so the fix gives the values it holds, not a wider type. `param` names the parameter
/// in the fix, as in " for `n`". Returns whether it reported one.
fn literalArg(c: *Checker, arg: *const ast.Expr, t: Type, callee: []const u8, param: []const u8) !bool {
    const lit = stripParens(arg);
    if (lit.kind != .int) return false;
    const n = if (t.isOptional()) t.item() else t;
    if (!n.isInt()) return false;
    const v: i128 = if (lit.kind.int.negative) -@as(i128, lit.kind.int.magnitude) else lit.kind.int.magnitude;
    if (v >= n.min() and v <= n.max()) return false;
    // A number of `c.h` that is a bit pattern of the width keeps its bits through `wrap`.
    const values = (if (lit.kind.int.c != null) try sameBits(c, lit, n, v) else null) orelse try c.print("pass a value from {d} to {d}", .{ n.min(), n.max() });
    try c.report(lit.start, "literal-range", try c.doesntFit(lit, n), try c.print("`{s}` takes {f}{s}: {s}", .{ callee, diag.an(try c.tn(n)), param, values }));
    return true;
}

/// What `object.name(args)` is: a call of a function of the module, or the value of a
/// function `std` gives, as `s.len()`.
pub const Method = union(enum) { call: C.Call, value: *C.Expr };

/// Checks `object.name(args)`: a call of a function attached to a struct, on a value of
/// it or, when `object` names the struct, on the type, or a function on a `String`.
/// Returns null after an error.
pub fn methodCall(c: *Checker, e: *const ast.Expr) !?Method {
    const call = e.kind.method_call;
    const object = stripParens(call.object);
    const local = object.kind == .name and c.findLocal(object.kind.name) != null;
    const inline_let = if (!twins.taken(c, e) and c.spawn.call != e) letBorrowOf(c, object) else null;
    const ready = prepared(c, e);
    const mark = if (ready) |p| p.errors else c.diags.items.items.len;
    const want = c.call.want;
    c.call.want = null;
    const resolved = if (ready) |p| p.resolved.? else try methodCallAs(c, e, want);
    const r: ?Method = if (resolved.target) |t| result: {
        c.call.want = want;
        const outer = c.views.append_use;
        defer c.views.append_use = outer;
        const append = t.borrowing != null and call.args.len == 1 and
            stripParens(call.args[0]).kind == .interp and c.table.findBuiltin(.string, "append") == t.func;
        const use: views.AppendUse = if (append) .{
            .outer = outer,
            .out = t.borrowing.?.path,
            .argument = call.args[0],
        } else undefined;
        if (append) c.views.append_use = &use;
        const checked = try checkArgs(c, t.func, e, call.name.start, t.receiver, t.borrowing, call.args, t.bound) orelse break :result null;
        if (!append) {
            const sig = c.table.sigAt(t.func).*;
            if (sig.src.in_std and std.mem.eql(u8, sig.name, "std::Receiver<T>.receive")) try c.heldSender(e);
            if (call.arrow and object.kind == .name and isListFunction(c.table.types(), sig, "clear")) if (c.findLocal(object.kind.name)) |i| {
                const l = &c.locals.items[i];
                l.flow.cleared = l.writes + l.indirect_writes;
            };
            if (!c.src.in_std and !c.diags.trial and object.kind == .name and call.arrow and call.args.len == 1 and checked.args.len == 2) {
                const arg = checked.args[1];
                const from_text = stripParens(call.args[0]).kind == .char or
                    (arg.kind == .list_index and arg.kind.list_index.object.kind == .str_bytes);
                if ((arg.kind == .str_bytes and isListFunction(c.table.types(), sig, "append")) or
                    (from_text and isListFunction(c.table.types(), sig, "push")))
                {
                    try c.call.text_writes.put(c.arena, e, {});
                }
            }
            break :result .{ .call = checked };
        }
        // Keep the ordinary call's receiver and argument checks; only the successful
        // call writes the checked pieces directly instead of making a String to pass.
        return .{ .value = try c.new(.void, .{ .interp = .{ .out = checked.args[0], .pieces = checked.args[1].kind.interp.pieces } }) };
    } else resolved.builtin;
    if (r == null and local and c.file.bindsName(object.kind.name)) try moduleOnLocal(c, e, mark);
    if (inline_let) |ll| if (borrowedReceiver(c, ll.literal, call.name.text)) {
        // An array receiver checks as a slice, but its erroneous `let` may have no type.
        const view = view: {
            if (ll.literal.kind != .array_lit) break :view false;
            if (r) |checked| if (checked == .call) {
                const sig = c.table.sigAt(checked.call.func).*;
                const ret = try callRet(c, checked.call) orelse break :view false;
                break :view sig.view == 0 and (c.viewType(ret) or sig.place != .none);
            };
            const s = c.table.stdType(@import("types.zig").slice_decl) orelse break :view false;
            const i = c.table.findAttached(s, call.name.text) orelse break :view false;
            const sig = c.table.sigAt(i).*;
            break :view sig.view == 0 and viewResult(c, sig);
        };
        try borrowLet(c, e, ll, view);
    };
    return builtinOwn(c, e, r);
}

/// `r`, the value of the call `e`, after reporting `(own x).f()` where `f` is one the
/// compiler works out, as `s.len()` of a `String`: it borrows `x`. A declared function has
/// had its word checked with its signature (`checkArgsOf`).
fn builtinOwn(c: *Checker, e: *const ast.Expr, r: ?Method) !?Method {
    const m = r orelse return r;
    if (m != .value) return r;
    const object = e.kind.method_call.object;
    const g = ownMark(object) orelse return r;
    const x = c.source(g.kind.give);
    try c.judge(g);
    try c.reportEdit(g.start, "own-param", try c.print("`{s}` borrows the value it is called on, so `{s}` is not given away: `own` stands only where a value is taken", .{ e.kind.method_call.name.text, x }), .{ .start = object.start, .end = object.end, .text = x, .lead = "remove `own` and the parentheses: " });
    return r;
}

/// Gives the module's fix to the error of `q.name(args)`, `e`, reported since `mark`, where
/// local `q` has the name of a module its file imports, as `path` or `stdout`, and its type
/// lacks `name`, which the module has, or a habit of the module's catches: `path.join(dir,
/// name)` of a `path: String` is Node's call of the module, as it is where no local takes the
/// name (design/modules.md, Names, calls and modules). The error
/// keeps the type's words: `q` is the local. An error that has a fix of its own keeps it.
fn moduleOnLocal(c: *Checker, e: *const ast.Expr, mark: usize) !void {
    const call = e.kind.method_call;
    const q = stripParens(call.object).kind.name;
    const new = c.diags.items.items[mark..];
    if (new.len != 1 or new[0].edit.len > 0 or !isOneOf(new[0].name, &.{ "unknown-function", "no-function" })) return;
    const lc = c.src.lineCol(call.name.start);
    if (new[0].line != lc.line or new[0].col != lc.col) return;
    const m = c.file.lookup(q) orelse return;
    // The call as written where `q` names the module alone, checked apart: its errors go.
    const shape: habits.Shape = .{ .form = .dot, .qualifier = q, .name = call.name.text, .args = call.args, .e = e, .at = e.start, .name_at = call.name.start, .module = m };
    const scratch = c.diags.items.items.len;
    defer c.diags.items.shrinkRetainingCapacity(scratch);
    if (!try receiverFirst(c, e, m) and !try habits.call(c, shape) and !(moduleFn(c, m, call.name.text) != null and try moduleDot(c, e))) return;
    // The call's own error comes last, after its arguments'.
    if (c.diags.items.items.len == scratch) return;
    const module = c.diags.items.items[c.diags.items.items.len - 1];
    if (module.fix == null) return;
    const d = &c.diags.items.items[mark];
    d.message = try c.print("{s}; here `{s}` is a local, and `{s}::` the module `{s}`", .{ d.message, q, c.file.binds[m] orelse q, c.file.modules.path(m) });
    d.fix = module.fix;
    d.edit = module.edit;
}

/// Reports `q.name(args)`, `e`, for `moduleOnLocal`'s fix, where function `name` of module
/// `m` takes one value more than `args`, the first of the type of local `q`: `q` is that
/// value, as a method's is, so `time.sleep(io)` of a `time: std::Duration` is
/// `time::sleep(time, io)` and `path.within(dir)` is `path::within(path, dir)`. Returns
/// whether it did.
fn receiverFirst(c: *Checker, e: *const ast.Expr, m: u32) !bool {
    const call = e.kind.method_call;
    const q = stripParens(call.object).kind.name;
    const sig = c.table.sigAt(moduleFn(c, m, call.name.text) orelse return false).*;
    if (sig.params.len != call.args.len + 1 or sig.params[0].type != c.locals.items[c.findLocal(q).?].type) return false;
    _ = try argsAlone(c, call.args);
    // `name(`, as written, then `q` and the arguments.
    const open = std.mem.indexOfScalarPos(u8, c.src.text, call.name.start, '(').? + 1;
    const text = try c.print("{s}::{s}{s}{s}{s}", .{ c.file.modules.last(m), c.src.text[call.name.start..open], q, if (call.args.len > 0) ", " else "", c.src.text[open..e.end] });
    try c.reportFix(call.name.start, "unknown-function", "", try c.callFix(.{ .start = e.start, .end = e.end, .text = text, .import = c.file.modules.path(m) }, sig.ret orelse .void));
    return true;
}

/// A declared function on a built-in type, excluding operations the compiler checks
/// itself even when `std` declares an implementation for them.
pub fn stdOnBuiltin(c: *const Checker, t: Type, name: []const u8) ?u32 {
    // The compiler supplies all lane methods (see `runtimeBody`); `#compiler` headers on String are not in the table.
    return if (t.isLanes() or ((t.isNumber() or t == .bool) and @import("operators.zig").numberTypeOp(name) != null)) null else c.table.findBuiltin(t, name);
}

/// The call's receiver and signature, ready to check with the wanted result type, or
/// a built-in call already checked by its own rules. Neither requires reading it again.
const ResolvedMethod = struct {
    const Target = struct {
        func: u32,
        receiver: ?*C.Expr,
        borrowing: ?Borrowing = null,
        bound: []?Type,
    };

    target: ?Target = null,
    builtin: ?Method = null,
};

fn callOnValue(c: *Checker, e: *const ast.Expr, sig: Signature) !void {
    const call = e.kind.method_call;
    const name = call.name.text;
    const written = if (call.type_args) |t| t.text else "";
    const fix: Checker.Fix = if (call.args.len > 0)
        try c.fixOf(.of(e, try c.valueCall(sig, written, call.args[0], call.args[1..])))
    else
        .{ .text = try c.print("call it on {f}, as in `{s}{s}{s}{s}()`", .{ diag.an(try c.tn(sig.params[0].type)), valueName(sig.params[0].name, try c.tn(sig.params[0].type)), if (sig.arrow()) "->" else ".", name, written }) };
    try c.reportFix(call.name.start, "call-on-value", try c.print("`{s}` is declared on a value, `{s}({s})`, so it is called on a value, not on the type", .{ try c.named(sig), try c.table.head(c.arena, sig), if (sig.params.len > 1) "…" else "" }), fix);
}

fn primitiveTypeCall(c: *Checker, e: *const ast.Expr, t: Type) !ResolvedMethod {
    const call = e.kind.method_call;
    if (stdOnBuiltin(c, t, call.name.text)) |i| {
        const sig = c.table.sigAt(i).*;
        if (sig.on_value) {
            try callOnValue(c, e, sig);
            return .{};
        }
        if (call.arrow) {
            for (call.args) |a| try c.argAlone(a);
            const message = try c.print("`{s}` is called on the type, with `.`: `->` borrows a value it may change", .{call.name.text});
            const start = call.object.end;
            const end = call.name.start;
            if (std.mem.eql(u8, c.src.text[start..end], "->")) {
                try c.reportEdit(call.name.start, "extra-arrow", message, .{ .start = start, .end = end, .text = "." });
            } else {
                try c.report(call.name.start, "extra-arrow", message, "replace `->` with `.`");
            }
            return .{};
        }
        return .{ .target = .{ .func = i, .receiver = null, .bound = try boundBy(c, i, t, false) } };
    }
    if (try c.operatorCall(e, null, t)) return .{};
    return .{ .builtin = if (t == .string) try c.stringTypeCall(e) else if (t.isLanes()) try c.lanesTypeCall(e, t) else try c.numberTypeCall(e, t) };
}

/// Whether type `written`, as `Pair<u32, u8>`, a struct or an enum this file names, has a
/// function `name` this body reaches, as resolving the type would find; false where that
/// takes resolving it: a type parameter, an alias.
fn typeHasFunction(c: *Checker, written: []const u8, name: []const u8) bool {
    const base = written[0 .. std.mem.indexOfScalar(u8, written, '<') orelse written.len];
    for (@import("written_types.zig").typeScope(c)) |p| if (std.mem.eql(u8, p.name, base)) return false;
    const s = c.table.findType(c.file, base) orelse return false;
    if (c.table.typeAt(s).alias != null) return false;
    const i = c.table.findAttached(s, name) orelse return false;
    return c.reaches(i);
}

fn methodCallAs(c: *Checker, e: *const ast.Expr, want: ?Type) !ResolvedMethod {
    if (c.groupNamed(e.kind.method_call.object)) |k| {
        try c.noWaitAll(e, k);
        return .{};
    }
    const call = e.kind.method_call;
    if (@import("c_structs.zig").namesCType(c, call.object)) return .{ .builtin = try @import("c_structs.zig").typeCall(c, e) };
    const name = call.name.text;
    const object = stripParens(call.object);
    const on_type = object.kind == .name and c.findLocal(object.kind.name) == null;
    // `out.finish(io)` or `out.discard()` on a local that may hold a buffered writer and
    // isn't narrowed to it here has an error of its own: the local's exit gets no second.
    if (object.kind == .name and isOneOf(name, &.{ "finish", "discard" })) if (c.findLocal(object.kind.name)) |i| {
        if (c.locals.items[i].unfinished.wraps > c.narrowings(.{ .local = i, .text = object.kind.name })) c.writerEnded(object);
    };
    if (on_type and c.table.isRejected(object.kind.name, name)) return .{};
    if (try habits.encodings.bufferString(c, e) or try habits.utf8.chain(c, e, want)) return .{};
    if (try @import("habits/net.zig").httpHeaderChain(c, e)) return .{};
    if (try habits.byte_order.dataView(c, e, want)) return .{};
    // `T.name(…)` of a type that has the function names one: no habit's.
    if (!(on_type and typeHasFunction(c, object.kind.name, name))) if (habits.Shape.dot(c, e)) |dot| {
        var shape = dot;
        shape.want = want;
        if (try habits.call(c, shape)) return .{};
    };
    // `std::String` is reported as the type is resolved, then checked as `String`.
    if (on_type and std.mem.eql(u8, object.kind.name, "std::String")) return .{ .builtin = try c.stringTypeCall(e) };
    if (on_type and std.mem.eql(u8, object.kind.name, "String") and !c.namesType("String")) return primitiveTypeCall(c, e, .string);
    if (on_type) if (Type.fromName(object.kind.name)) |t| return primitiveTypeCall(c, e, t);
    if (on_type and (std.mem.eql(u8, name, "checked") or std.mem.eql(u8, name, "wrap"))) if (numeric.paramNamed(c, object.kind.name)) |t| return .{ .builtin = try numeric.typeCall(c, e, t) };
    if (on_type) if (try c.typeNamed(object)) |ty| {
        if (ty == .err) {
            for (call.args) |a| try c.argAlone(a);
            return .{};
        }
        if (ty.isNumber() or ty.isLanes() or ty == .bool or ty == .string) return primitiveTypeCall(c, e, ty);
        if (c.table.list.arrayOf(ty) != null) return .{ .builtin = try c.arrayTypeCall(e, ty) };
        const s = ty.namedIndex() orelse {
            for (call.args) |a| try c.argAlone(a);
            try c.report(call.name.start, "unknown-function", try c.print("`{s}` has no function `{s}` called on the type", .{ try c.tn(ty), name }), "call a function on a value of the type, or pass the value to a plain function");
            return .{};
        };
        if (call.args.len == 0 and std.mem.eql(u8, name, "standard") and c.isStdType(ty, "http::Limits")) {
            try c.reportEdit(call.name.start, "limits-standard", "`http::Limits` now declares its defaults on its fields and has no `standard()`", .of(e, try c.print("{s}{{ .. }}", .{c.source(object)})));
            return .{};
        }
        if (c.table.typeAt(s).variant(name)) |v| {
            const written = try c.print("{s}.{s}", .{ object.kind.name, name });
            try @import("exprs.zig").variantCalled(c, e, call.name.start, written, written, c.table.typeAt(s).variantRecord(v), call.args);
            return .{};
        }
        if (c.table.findAttached(s, name) == null and !c.ifaceFunction(ty, name)) if (try c.operatorCall(e, null, ty)) return .{};
        const i = try c.attached(e, s, call.object, call.name, call.args, true) orelse return .{};
        const sig = c.table.sigAt(i).*;
        if (call.arrow and !(sig.on_value and !sig.misdeclared)) {
            for (call.args) |a| try c.argAlone(a);
            try c.reportEdit(call.name.start, "extra-arrow", try c.print("`{s}` is called on the type, with `.`: with `->`, the call borrows a value it may change, and a type is not one", .{try c.named(sig)}), .of(e, try c.fixedCall(e, sig)));
            return .{};
        }
        if (sig.on_value and !sig.misdeclared) {
            try callOnValue(c, e, sig);
            return .{};
        }
        // A function with the `attach` error is checked as written, its value included.
        return .{ .target = .{ .func = i, .receiver = null, .bound = try boundBy(c, i, ty, false) } };
    };
    if (on_type and try moduleDot(c, e)) return .{};
    if (try @import("habits/reductions.zig").iterChain(c, e)) return .{};
    // The value a function is called on is evaluated before the arguments. Borrowed with
    // `->`, it is read as a place, and becomes its address once the function is known.
    const form = if (c.loop.form) |cf| cf.call == e else false;
    // The call borrows what a literal called on with `.` is made of, as it does an argument's
    // for a read-only parameter (see `borrowedArg`).
    // In a twin's body, a call of a pair on a returned path is taken with `->` (`twins.taken`).
    const arrow = twins.taken(c, e);
    const borrows = !arrow and c.spawn.call != e;
    const borrowed = borrows and borrowedReceiver(c, object, name);
    // `(own draft).finish(io)`: the word is checked with the function's signature.
    const receiver_e = pastOwn(call.object);
    const as_place = arrow or (form and c.loop.form.?.mut and isOneOf(name, &.{ "chunks", "reversed" }));
    const run = receiver_e.stripParens();
    const receiver = if (as_place)
        try c.placeExpr(receiver_e)
    else if (form and isOneOf(name, &.{ "reversed", "reverse", "rev", "toReversed" }) and run.kind == .array_lit)
        try @import("members.zig").loopArrayLiteral(c, run, .{ .at = c.loop.form.?.at, .array = run })
    else if (borrowed)
        try c.borrowedLiteral(object, null) orelse try c.expr(receiver_e, null)
    else
        try c.expr(receiver_e, null);
    const resolved = try methodOnValue(c, e, receiver, form, want);
    // Some calls are refused without a new diagnostic (e.g. an extension whose
    // declaration already had one). No receiver borrow will make the hidden local.
    if (as_place and resolved.target == null and resolved.builtin == null) {
        @import("places.zig").abandonBorrowed(c, receiver_e);
    }
    return resolved;
}

fn methodOnValue(c: *Checker, e: *const ast.Expr, value: *C.Expr, form: bool, want: ?Type) !ResolvedMethod {
    var receiver = value;
    const call = e.kind.method_call;
    const name = call.name.text;
    if (receiver.type == .err) return .{};
    if (c.loop.range_end) |r| {
        // The tempting unparenthesised spelling is ambiguous with an ordinary
        // method on the upper bound. Only an integer receiver is a range habit.
        if (r.end.stripParens() == e and std.mem.eql(u8, name, "reversed") and call.args.len == 0 and @import("loops.zig").counts(c, receiver.type)) {
            try c.reportEdit(call.name.start, "reverse-loop", "`.reversed()` goes on the whole range, not its end", .{ .start = r.start.start, .end = r.end.end, .text = try c.print("({s}{s}{s}).reversed()", .{ try c.boundText(r.start), if (r.inclusive) "..=" else "..<", try c.boundText(call.object) }) });
            return .{ .builtin = .{ .value = receiver } };
        }
    }
    if (try habits.byte_order.jsBuffer(c, e, receiver.type, want)) return .{};
    if (c.table.list.listOf(receiver.type) != null or c.table.list.arrayOf(receiver.type) != null) {
        if (std.mem.eql(u8, name, "chunks")) return .{ .builtin = try c.chunksForm(e, receiver, form) };
        if (std.mem.eql(u8, name, "reversed") or (form and isOneOf(name, &.{ "rev", "reverse", "toReversed" })))
            return .{ .builtin = try @import("members.zig").reversedForm(c, e, receiver, form) };
    }
    // An array is called on as a slice of all its items, but for its own `format` and `hash`.
    // The place a list or an array is read from, when it is called on as a slice: a
    // function with `mut` borrows it.
    var whole: ?*C.Expr = null;
    if (c.table.list.arrayOf(receiver.type) != null and !std.mem.eql(u8, name, "format") and !std.mem.eql(u8, name, "hash")) {
        whole = receiver;
        receiver = try c.arrayReceiver(e, receiver) orelse return .{};
    } else if (try c.listAsSlice(receiver, name)) |v| {
        whole = receiver;
        receiver = v;
    }
    const named = receiver.type.namedIndex();
    const attached = if (named) |s| c.table.findAttached(s, name) else null;
    const has_member = if (named) |s|
        attached != null or c.table.typeAt(s).field(name) != null or c.ifaceFunction(receiver.type, name)
    else
        false;
    if (!has_member and try c.operatorCall(e, value.type, null)) return .{};
    // A function the type has, which the call reaches, is no habit but for the rows that
    // catch one given another language's arguments.
    if (try habits.value(c, e, receiver.type, if (attached) |i| c.reaches(i) else false)) return .{};
    // `r.on_full(args)`, where `on_full` is a field that holds a C function pointer.
    if (receiver.type.namedIndex()) |s| if (c.table.typeAt(s).field(name)) |k| {
        const ft = c.table.typeAt(s).fields[k].type;
        if (c_callbacks.cFunction(c.table.types(), ft) != null and c.table.findAttached(s, name) == null) {
            try c_callbacks.argsAlone(c, call.args);
            // The field as it is read here, narrowed where a test narrows it.
            const read = try c.arena.create(ast.Expr);
            read.* = .{ .start = call.object.start, .end = call.name.start + @as(u32, @intCast(name.len)), .kind = .{ .field = .{ .object = call.object, .name = call.name } } };
            const now = try c.argAloneType(read);
            try c_callbacks.pointerCall(c, e, call.name.start, try c.print("{s}.{s}", .{ c.source(call.object), name }), if (now == .err) ft else now, call.args);
            return .{};
        }
    };
    if (std.mem.eql(u8, name, "format") and try c.recursiveFormat(call.object, call.name.start, .call)) {
        for (call.args) |a| try c.argAlone(a);
        return .{};
    }
    if (std.mem.eql(u8, name, "format") and !c.ownFormat(receiver.type)) return .{ .builtin = try c.formatCall(e, receiver) };
    if (receiver.type.isOptional()) {
        try c.optionalCall(call.object, receiver.type, call.name, call.args, call.arrow);
        return .{};
    }
    if (std.mem.eql(u8, name, "hash")) if (c.compilerHashes(receiver.type)) return .{ .builtin = try c.hashCall(e, receiver) };
    switch (c.table.list.capability(receiver.type) orelse .capability) {
        .io => {
            if (std.mem.eql(u8, name, "cpu")) return .{ .builtin = try c.narrowCall(e, receiver, .cpu) };
        },
        .cpu => {
            if (std.mem.eql(u8, name, "until")) return .{ .builtin = try c.narrowCall(e, receiver, .cpu_until) };
            if (std.mem.eql(u8, name, "within")) {
                for (call.args) |arg| try c.argAlone(arg);
                try c.report(call.name.start, "cpu-within", "`std::Cpu` has no `.within()`: a time limit needs an `io` clock", "start the deadline in the caller with `let cpu = io.within(limit).cpu()`, or take a `std::Stop` and narrow with `cpu.until(stop)`");
                return .{};
            }
        },
        .capability => {},
    }
    if (receiver.type == .string) {
        // A function `std` attaches to `String`, as `trim`, is called as one attached to a
        // struct is.
        return valueCall(c, e, c.table.findBuiltin(.string, name) orelse return .{ .builtin = try c.stringMethod(e, receiver) }, receiver, null, want);
    }
    // A function `std` attaches to a vector or a mask, as `v.sum()` (`std/vectors/vectors.kova`).
    // `v.min(w)`, of two vectors, is another language's `simd::min(v, w)`.
    if (receiver.type.isLanes()) {
        const pair = receiver.type.isVector() and call.args.len > 0 and (std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max"));
        return valueCall(c, e, (if (pair) null else c.table.findBuiltin(receiver.type, name)) orelse return .{ .builtin = try c.lanesMethod(e, receiver) }, receiver, null, want);
    }
    // A function `std` attaches to a number type or `bool` beside its line, as
    // `n.serialize(mut s)` (`std/builtin.kova`), as `String`'s.
    if (receiver.type.isNumber() or receiver.type == .bool) if (c.table.findBuiltin(receiver.type, name)) |i| return valueCall(c, e, i, receiver, null, want);
    // One of an interface another built-in type's line names and this one's doesn't, as
    // `serialize` of a `u8`, which is bytes: why it has none.
    if (receiver.type.isNumber() or receiver.type == .bool) if (try lineFunction(c, e, receiver.type, "no-function")) return .{};
    // A function value has no functions attached to it.
    const s = (if (c.table.list.funcOf(receiver.type) != null) null else receiver.type.namedIndex()) orelse {
        if (c.table.isRejected(try c.tn(receiver.type), name)) return .{};
        for (call.args) |a| try c.argAlone(a);
        const x = try c.text(call.object);
        // A function of a module of that name.
        const modules = c.file.modules;
        const module_fn: ?u32 = for (2..modules.paths.len) |m| {
            if (moduleFn(c, @intCast(m), name)) |i| break i;
        } else null;
        var args: std.ArrayList(u8) = .empty;
        for (call.args) |a| try args.print(c.arena, ", {s}", .{c.source(a)});
        const fix: Checker.Fix = if (c.findFn(name) != null)
            try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}{s})", .{ name, x, args.items }), .lead = "pass it to the function instead: " })
        else if (module_fn) |i| fix: {
            const sig = c.table.sigAt(i).*;
            break :fix try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}{s})", .{ try c.named(sig), x, args.items }), .import = sig.src.module });
        } else .{ .text = try c.print("pass it to a function instead: declare one, as in `fn {s}(x: {s}{s}) …`, and call it `{s}({s}{s})`", .{ name, try c.tn(receiver.type), if (call.args.len > 0) ", …" else "", name, x, args.items }) };
        try noFunctions(c, call, x, receiver.type, fix);
        return .{};
    };
    // `h.less(a, b)` where `less` is a field that holds a function: a call on a value
    // always names a function attached to its type.
    if (c.table.typeAt(s).field(name)) |k| if (c.table.list.funcOf(c.table.typeAt(s).fields[k].type.base()) != null and c.table.findAttached(s, name) == null) {
        for (call.args) |a| try c.argAlone(a);
        var args: std.ArrayList(u8) = .empty;
        for (call.args, 0..) |a, n| try args.print(c.arena, "{s}{s}", .{ if (n > 0) ", " else "", c.source(a) });
        const local = try c.freshNamed(name);
        try c.report(call.name.start, "field-call", try c.print("`{s}.{s}` is a field that holds a function, and `{s}.{s}(…)` calls a function attached to {f}", .{ c.source(call.object), name, c.source(call.object), name, diag.an(try c.tn(receiver.type)) }), try c.print("read the field into a local, then call that: `let {s} = {s}.{s}`, then `{s}({s})`", .{ local, c.source(call.object), name, local, args.items }));
        return .{};
    };
    return valueCall(c, e, try c.attached(e, s, call.object, call.name, call.args, false) orelse return .{}, receiver, whole, want);
}

/// Whether function `name` borrows `object`, a literal called on with `.` for it: an
/// array literal, as a slice, but to `chunks` and `format`, which take the array itself;
/// a struct's or a variant's literal, to a function attached to its type that takes it
/// read-only.
fn borrowedReceiver(c: *Checker, object: *const ast.Expr, name: []const u8) bool {
    switch (object.kind) {
        .array_lit => return !isOneOf(name, &.{ "chunks", "format", "reversed" }),
        .struct_lit => |lit| {
            // A generic type's functions are its declaration's, as `Crate<T>`'s for `Crate<u8>`.
            const written = lit.type_name.text;
            const id = c.table.findType(c.file, written[0 .. std.mem.indexOfScalar(u8, written, '<') orelse written.len]) orelse return false;
            const s = if (c.table.typeAt(id).alias) |a| a.target.namedIndex() orelse return false else id;
            const i = c.table.findAttached(s, name) orelse return false;
            const sig = c.table.sigAt(i).*;
            return sig.on_value and !sig.misdeclared and !sig.params[0].own and !sig.params[0].mut;
        },
        else => return false,
    }
}

/// What frees `object`, a value of type `t` that a call would free by hand, as
/// `x->cleanup()` or Rust's `drop(x)`: `when`, what follows "when `x` goes out of scope",
/// and the fix that removes the call; `held` for a value held only for its drop, let go at
/// the `}` of the `hold` that holds it.
pub fn freedBy(c: *Checker, object: *const ast.Expr, t: Type) !struct { when: []const u8, fix: []const u8, held: bool = false } {
    const x = c.source(object);
    const p = try c.pathOf(object);
    const root: ?Checker.LocalDecl = if (p.local) |l| c.locals.items[l] else null;
    // A local the function owns goes out of scope here; a `mut` parameter, a field
    // or an item is freed with what holds it. A `let` is never given a new value.
    const owned = if (root) |l| p.fields.len == 0 and !l.param else false;
    const assignable = if (root) |l| l.mutable else true;
    // A type with no `new`, as a file, is given a new value by what made it.
    const has_new = if (t.namedIndex()) |k| c.table.findAttached(k, "new") != null else false;
    const sooner = if (assignable and has_new) try c.print("; to free it sooner, give it a new value, as in `{s} = {s}.new()`", .{ x, try c.tn(t) }) else "";
    // One held only for its drop lets go at the `}` of the `hold` that holds it.
    if (c.heldOnly(if (t.isUnion()) t.unionValue() else t)) {
        // The writer meant to let it go here: it isn't dropped unheld too.
        if (owned) c.locals.items[p.local.?].moves += 1;
        return .{ .when = "", .held = true, .fix = try c.print("remove the call, and hold it by a block around the lines that need it: `{s}", .{try c.holdOf(x, "hold try … { … }`")}) };
    }
    const fix = if (owned)
        try c.print("remove the call, and let `{s}` go out of scope{s}", .{ x, sooner })
    else if (root != null and root.?.param and p.fields.len == 0)
        try c.print("remove the call: `{s}` is borrowed from the caller, which frees it when it goes out of scope there{s}", .{ x, sooner })
    else
        try c.print("remove the call: `{s}` is freed when what holds it goes out of scope or is given a new value{s}", .{ x, sooner });
    return .{ .when = if (assignable) " or is given a new value" else "", .fix = fix };
}

/// Checks `object.name(args)`, `e`, a call of function `i` on `receiver`, the value of
/// `object`; or of the slice of all the items of `whole`, a list or an array.
fn valueCall(c: *Checker, e: *const ast.Expr, written: u32, receiver: *C.Expr, whole: ?*C.Expr, hint: ?Type) !ResolvedMethod {
    const call = e.kind.method_call;
    // Of a pair, `.f` and its twin `->f`, the one the call's mark names.
    const i = try twins.chosen(c, e, written);
    const arrow = twins.taken(c, e) and c.table.sigAt(i).arrow() or call.arrow;
    const sig = c.table.sigAt(i).*;
    if (!arrow and sig.on_value and call.args.len == 1 and c.table.list.isIo(receiver.type) and isOneOf(sig.short, &.{ "within", "until" }))
        try @import("flow.zig").recordNarrowing(c, e, call.object);
    if (!arrow and sig.view == 0 and c.table.list.isTestingWorld(receiver.type) and c.table.list.isIo(sig.ret orelse .err))
        try c.flow.sim_root.put(c.arena, e, {});
    if (!try iteratorInLoop(c, e, call.name.start, sig, call.args)) return .{};
    if (sig.drops()) {
        for (call.args) |a| try c.argAlone(a);
        const x = c.source(call.object);
        const freed = try freedBy(c, call.object, receiver.type);
        try c.report(call.name.start, "cleanup-call", try c.print("`cleanup` frees what `{s}` holds, and is called once, by the compiler, when `{s}` goes out of scope{s}", .{ x, x, freed.when }), freed.fix);
        return .{};
    }
    if (!sig.on_value) {
        var args: std.ArrayList(u8) = .empty;
        for (call.args, 0..) |a, k| try args.print(c.arena, "{s}{s}", .{ if (k > 0) ", " else "", c.source(a) });
        try c.report(call.name.start, "call-on-type", try c.print("`{s}` is declared on the type, so it is called on the type, not on a value", .{try c.named(sig)}), try c.print("write `{s}({s})`", .{ try c.named(sig), args.items }));
        return .{};
    }
    // The call is written as the function is declared: with `->` on a `mut` value.
    if (arrow != sig.arrow() and !sig.anyShape()) {
        const object_text = c.source(call.object);
        if (sig.arrow()) {
            try c.report(call.name.start, "missing-arrow", try c.print("`{s}` is declared on a `mut` value, `{s}({s})`, so it is called with `->`, which shows that the call may change `{s}`", .{ try c.named(sig), try c.table.head(c.arena, sig), if (sig.params.len > 1) "…" else "", object_text }), try c.print("write `{s}`{s}", .{ try c.fixedCall(e, sig), if ((try c.pathOf(call.object)).local) |root| try c.borrowFirst(root) else "" }));
        } else if (sig.params[0].own) {
            c.writerEnded(call.object);
            try c.report(call.name.start, "extra-arrow", try c.print("`{s}` is declared on an `own` value, `{s}({s})`, which the call gives away, so it is called with `.`: `->` marks a call that borrows the value it is called on, to change it", .{ try c.named(sig), try c.table.head(c.arena, sig), if (sig.params.len > 1) "…" else "" }), try c.print("write `{s}`", .{try c.fixedCall(e, sig)}));
        } else if (!try twins.unmarked(c, e, sig)) {
            const message = try c.print("`{s}` is declared on a read-only value, `{s}({s})`, so it is called with `.`: `->` marks a call that may change the value it is called on", .{ try c.named(sig), try c.table.head(c.arena, sig), if (sig.params.len > 1) "…" else "" });
            const fixed = try c.fixedCall(e, sig);
            if (sig.iterator) {
                try c.reportEdit(call.name.start, "extra-arrow", message, .of(e, fixed));
            } else {
                try c.report(call.name.start, "extra-arrow", message, try c.print("write `{s}`", .{fixed}));
            }
        }
        c.call.want = hint orelse .err;
        _ = try checkArgs(c, i, e, call.name.start, receiver, null, call.args, try boundBy(c, i, receiver.type, true));
        return .{};
    }
    // The type arguments of a function of a generic type are the value's.
    const bound = try boundBy(c, i, receiver.type, true);
    if (!sig.params[0].mut) return .{ .target = .{ .func = i, .receiver = receiver, .bound = bound } };
    const want = try applied(c, sig.type_params, bound, sig.params[0].type) orelse .err;
    const how: How = .{ .arrow = true, .callee = try c.named(sig), .param = try c.print("`{s}`", .{sig.params[0].name}), .short = sig.short, .want = want };
    // A list or an array borrowed with `->` as a slice of all its items, as `borrowSlice` borrows
    // one for a `mut []T` parameter.
    if (whole) |w| {
        if (!try c.borrowable(call.object, how, w)) {
            c.call.want = hint orelse .err;
            _ = try checkArgs(c, i, e, call.name.start, receiver, null, call.args, bound);
            return .{};
        }
        const r = try c.borrowedRef(call.object, w, w.type, how) orelse return .{};
        return .{ .target = .{ .func = i, .receiver = try c.madeFor(r.value, try c.new(want, .{ .borrowed_slice = receiver })), .borrowing = r.borrowing, .bound = bound } };
    }
    // A part of a list, an array or a slice borrowed with `->`, as `borrowSlice` borrows
    // `mut xs[a..<b]`: the place it is a part of is borrowed.
    if (stripParens(call.object).kind == .slice and receiver.kind == .list_slice) {
        const place = stripParens(call.object).kind.slice.object;
        const o = receiver.kind.list_slice.object;
        const w = if (o.kind == .array_slice) o.kind.array_slice else o;
        if (!try c.borrowable(place, how, w)) {
            c.call.want = hint orelse .err;
            _ = try checkArgs(c, i, e, call.name.start, receiver, null, call.args, bound);
            return .{};
        }
        const r = try c.borrowedRef(place, w, w.type, how) orelse return .{};
        return .{ .target = .{ .func = i, .receiver = try c.madeFor(r.value, try c.new(want, .{ .borrowed_slice = receiver })), .borrowing = r.borrowing, .bound = bound } };
    }
    if (!try c.borrowable(call.object, how, receiver)) {
        c.call.want = hint orelse .err;
        _ = try checkArgs(c, i, e, call.name.start, receiver, null, call.args, bound);
        return .{};
    }
    const r = try c.borrowedRef(call.object, receiver, want, how) orelse return .{};
    return .{ .target = .{ .func = i, .receiver = r.value, .borrowing = r.borrowing, .bound = bound } };
}

/// Reports `x.name(…)` or `T.name(…)`, `e`, on `t`, a number type or `bool`, where `name`
/// is a function of an interface another built-in type's line names and `t`'s doesn't, as
/// `serialize` of a `u8`, which is bytes: a `u8` alone is written as a `u64` and read by
/// `serde::read_u8`, the fix. `code`: `no-function` on a value, `unknown-function` on
/// the type. False for any other name.
fn lineIface(c: *Checker, t: Type, name: []const u8) ?u32 {
    for (c.table.list.lines) |l| for (l.implements) |k| {
        const it = c.table.typeAt(k).iface.?;
        for ([_][]const @import("tables.zig").Iface.Slot{ it.slots, it.statics }) |list| for (list) |x| {
            if (!x.format and std.mem.eql(u8, x.decl.name.text, name) and !c.table.list.satisfies(t, k)) return k;
        };
    };
    return null;
}

pub fn lineFunction(c: *Checker, e: *const ast.Expr, t: Type, code: []const u8) !bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    const types = c.table.types();
    const k = lineIface(c, t, name) orelse return false;
    const on_value = std.mem.eql(u8, code, "no-function");
    const what = if (on_value) try c.print("`{s}` is {f}, which has", .{ try c.text(call.object), diag.an(try c.tn(t)) }) else try c.print("`{s}` has", .{try c.tn(t)});
    const message = try c.print("{s} no function `{s}`: it is `{s}`'s, and `{s}` doesn't implement it", .{ what, name, try c.named(infoAt(types, k).*), try c.tn(t) });
    // `write_field` gives the writer parameter type to check before offering a writer edit.
    const own: ?[]const u8 = if (t != .u8 or call.arrow or call.type_args != null) null else if (on_value and std.mem.eql(u8, name, "serialize")) "write_field" else if (!on_value and std.mem.eql(u8, name, "deserialize")) "read_u8" else null;
    if (own != null and call.args.len == 1 and call.args[0].kind == .borrow_mut) if (stdFn(c, "std::serde", own.?)) |i| {
        const sig = c.table.sigAt(i).*;
        const p = sig.params[0];
        const a = call.args[0];
        switch (try c.borrowArg(e, sig, a, p, try c.print("`{s}`", .{p.name}), null)) {
            .borrow => |b| {
                c.endBorrowed(b.borrowing);
                if (on_value) {
                    const replacement = try c.print("{s}->write_uint(u64({s}))", .{ c.source(a.kind.borrow_mut), c.source(call.object) });
                    var edit: Checker.Edit = .of(e, replacement);
                    edit.lead = "`List<u8>` is bytes on the wire; to write one `u8` as a number, write ";
                    try c.reportEdit(call.name.start, code, message, edit);
                    return true;
                }
                var edit: Checker.Edit = .of(e, try c.print("{s}::{s}({s})", .{ lastName(sig.src.module), sig.short, c.source(a) }));
                edit.import = sig.src.module;
                edit.lead = "`u8` is bytes, so that a `List<u8>` is bytes on the wire, and one `u8` a number through `std::serde`'s function for it: write ";
                try c.reportEdit(call.name.start, code, message, edit);
                return true;
            },
            .failed => {},
            .narrowed => unreachable,
        }
    } else try c.argAlone(call.args[0]) else for (call.args) |a| try c.argAlone(a);
    try c.report(call.name.start, code, message, try c.unmetFix(t, k));
    return true;
}

/// Reports `x.name(…)`, `call`, on `x` of type `t`, which has no functions attached to it.
pub fn noFunctions(c: *Checker, call: @FieldType(ast.Expr.Kind, "method_call"), x: []const u8, t: Type, fix: Checker.Fix) !void {
    const orders = try habits.byte_order.ways(c, t);
    try c.reportFix(call.name.start, "no-function", try c.print("`{s}` is {f}, which has no functions attached to it: a struct, an enum and the types of `std` do{s}", .{ x, diag.an(try c.tn(t)), orders }), fix);
}

/// The module, not this body's, whose free function or constant `name` this body could
/// reach through an import, for a fix: one the file imports first.
pub fn otherModule(c: *Checker, name: []const u8, what: enum { function, constant }) ?u32 {
    const modules = c.file.modules;
    var found: ?u32 = null;
    for (0..modules.paths.len) |k| {
        const m: u32 = @intCast(k);
        if (modules.stdOnly(m) or modules.ofFile(c.src) == m or !canImport(c.src, modules, m)) continue;
        const reachable = switch (what) {
            .function => if (moduleFn(c, m, name)) |i| c.table.sigAt(i).owner == null and c.table.sigAt(i).kind == .declared and c.reaches(i) else false,
            .constant => if (moduleConst(c, m, name)) |i| c.table.consts.at(i).public and c.constVisible(i) else false,
        };
        if (!reachable) continue;
        if (c.file.imported(m)) return m;
        if (found == null) found = m;
    }
    return found;
}

/// The fix naming the functions of this module this body can call near `name` (see
/// `Nearest`), or null when none is.
pub fn similarFunction(c: *Checker, name: []const u8) !?[]const u8 {
    var near: Nearest = .{ .name = name };
    for (c.table.sigRuns(), [_]usize{ 0, c.table.written.start }) |rows, offset| for (rows, offset..) |s, i| if (s.owner == null and s.src.in_std == c.src.in_std and std.mem.eql(u8, s.src.module, c.src.module) and c.visible(@intCast(i))) near.add(s.short, s.short);
    return near.fix(c.arena);
}

/// Checks a `module::name(args)` call on a line of its own: of `std::ptr`, or of a
/// function of a module of `std`'s source, whose result is dropped as any call's is.
/// Returns null after an error.
pub fn checkPathCall(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    if (std.mem.eql(u8, e.kind.path_call.module.text, "c")) return c.cStmt(e);
    const m = try pathModule(c, e) orelse return null;
    if (m == Modules.ptr) return ptrStmt(c, e);
    const checked = try moduleCall(c, e, m) orelse return null;
    if (try c.dropsResult(e, checked)) return null;
    return .{ .call = try @import("statements.zig").discardedCall(c, checked) };
}

/// Whether module `m` declares a function, a constant or a type `name`.
pub fn moduleHas(c: *Checker, m: u32, name: []const u8) bool {
    if (moduleFn(c, m, name) != null or moduleConst(c, m, name) != null) return true;
    const prefix = c.file.modules.prefixes[m];
    if (prefix.len == 0) return c.table.type_by_name.get(name) != null;
    var buf: [256]u8 = undefined;
    return c.table.type_by_name.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, name }) catch return false) != null;
}

/// The function `name` of module `m`, by index in the table.
pub fn moduleFn(c: *Checker, m: u32, name: []const u8) ?u32 {
    const prefix = c.file.modules.prefixes[m];
    if (prefix.len == 0) return c.table.find(name);
    var buf: [256]u8 = undefined;
    return c.table.find(std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, name }) catch return null);
}

/// The constant `name` of module `m`, by index in the table's constants.
pub fn moduleConst(c: *Checker, m: u32, name: []const u8) ?u32 {
    const prefix = c.file.modules.prefixes[m];
    if (prefix.len == 0) return c.table.consts.by_name.get(name);
    var buf: [256]u8 = undefined;
    return c.table.consts.by_name.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, name }) catch return null);
}

/// The function `name` of the module of `std`'s source whose path is `path`, as
/// `std::mem`, by index in the table, for a fix that names it. Null when `std` has none.
pub fn stdFn(c: *Checker, path: []const u8, name: []const u8) ?u32 {
    return moduleFn(c, c.file.modules.find(path) orelse return null, name);
}

/// What function `name` of module `path` of `std`, which has it, returns, for a fix that
/// calls it (see `callFix`). `void` where the build doesn't reach the module: the fix is an
/// error's, and a build with one is checked again with all of `std` (`driver/std_units.zig`'s `StdUnits`).
pub fn stdRet(c: *Checker, path: []const u8, name: []const u8) Type {
    const i = stdFn(c, path, name) orelse return .void;
    return c.table.sigAt(i).ret orelse .void;
}

/// Reports `q.name(args)` or `q->name(args)`, `e`, where `q` names a module and nothing
/// else: a module's function is called with `::`, as Zig's `stdout.print(…)` and Go's
/// `random.Seed(…)` aren't. A module the file doesn't import counts only when it has the
/// function: else `q` is more likely a local not declared. Returns whether it did; the
/// arguments are checked then.
fn moduleDot(c: *Checker, e: *const ast.Expr) !bool {
    const call = e.kind.method_call;
    const object = stripParens(call.object);
    if (object.kind != .name) return false;
    const q = object.kind.name;
    // A constant or a function of the module of that name is a value.
    if (c.findConst(q) != null or c.findFn(q) != null) return false;
    const m = c.file.lookup(q) orelse return false;
    if (m == Modules.root) return false;
    // A module only `std` calls, as `std::os`, is another language's to a program: Python's
    // `os.stat(p)` is a habit, never `os::stat`.
    if (!c.src.in_std and c.file.modules.stdOnly(m)) return false;
    const name = call.name.text;
    const has = moduleFn(c, m, name) != null;
    if (!has and !c.file.imported(m)) return false;
    const given = try argsAlone(c, call.args);
    const path = c.file.modules.path(m);
    const message = try c.print("`{s}` is a module, `{s}`, and no value: a module's function is called with `::`, not `{s}`", .{ q, path, if (call.arrow) "->" else "." });
    // Python's `math.ceil(a / b)`: the fix is chosen from the types, as for any other
    // spelling of a call of `std::math`.
    if (has and std.mem.eql(u8, path, "std::math")) {
        const xs = try c.arena.alloc(math_habits.Arg, call.args.len);
        for (call.args, given.types, xs) |a, t, *x| x.* = .{ .e = a, .t = if (needsContext(a)) null else t };
        const f = try math_habits.callFix(c, e, name, xs);
        try c.reportFix(object.start, "module-dot", if (f.why.len > 0) try c.print("{s}; {s}", .{ message, f.why }) else message, f.fix);
        return true;
    }
    if (has) {
        const ret = c.table.sigAt(moduleFn(c, m, name).?).ret orelse .void;
        try c.reportFix(object.start, "module-dot", message, try c.callFix(.{ .start = e.start, .end = e.end, .text = try c.print("{s}::{s}", .{ c.file.modules.last(m), c.src.text[call.name.start..e.end] }), .import = path }, ret));
        return true;
    }
    try c.report(object.start, "module-dot", try c.print("{s}; and `{s}` has no function `{s}`", .{ message, path, name }), try missingFix(c, m, name));
    return true;
}

/// Reports `q.name`, `e`, where `q` names a module and nothing else, as in
/// `fs.FileReader.stdin(io)`: what a module holds is named with `::`, as `moduleDot`'s call is.
/// A module the file doesn't import counts only when it has `name`; else, as where `q`
/// names no module, `q.name` may be another language's standard stream, as Go's
/// `os.Stdout`. The one hook of a `q.name` read where `q` names no value or type. Returns
/// whether it did.
pub fn moduleDotName(c: *Checker, e: *const ast.Expr) !bool {
    const f = e.kind.field;
    const object = stripParens(f.object);
    if (object.kind != .name) return false;
    const q = object.kind.name;
    if (c.findLocal(q) != null or c.findConst(q) != null or c.findFn(q) != null) return false;
    if (try c.selfFieldHabit(e)) return true;
    const m = c.file.lookup(q) orelse {
        if (std.mem.eql(u8, q, "filepath") and std.mem.eql(u8, f.name.text, "SkipDir")) {
            try habits.paths.skipDirName(c, e.start, c.source(e));
            return true;
        }
        return streamField(c, e);
    };
    if (m == Modules.root) return false;
    const name = f.name.text;
    const path = c.file.modules.path(m);
    const what: ?[]const u8 = if (c.namesType(try c.print("{s}::{s}", .{ path, name })))
        "type"
    else if (moduleConst(c, m, name) != null)
        "constant"
    else if (moduleFn(c, m, name) != null)
        "function"
    else
        null;
    if (what == null and std.mem.eql(u8, path, "std::fs") and std.mem.eql(u8, name, "SkipDir")) {
        try habits.paths.skipDirName(c, e.start, c.source(e));
        return true;
    }
    if (what == null and !c.file.imported(m)) return streamField(c, e);
    const message = try c.print("`{s}` is a module, `{s}`, and no value: a module's {s} is named with `::`, not `.`", .{ q, path, what orelse "type, constant or function" });
    if (what != null) {
        try c.reportEdit(object.start, "module-dot", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}::{s}", .{ c.file.modules.last(m), name }), .import = path });
        return true;
    }
    var near: Nearest = .{ .name = name };
    try nearModuleTypes(c.arena, &near, &c.table.type_by_name, c.table.types(), c.file, m);
    try nearFunctions(c, &near, m);
    try c.report(object.start, "module-dot", try c.print("{s}; and `{s}` has no `{s}`", .{ message, path, name }), try near.fix(c.arena));
    return true;
}

/// The fix of a call of function `name`, which module `m` of `std`'s source lacks, written
/// with `::` or `.`: the nearest functions it has; of a module that draws, the modules
/// that draw.
fn missingFix(c: *Checker, m: u32, name: []const u8) !?[]const u8 {
    var near: Nearest = .{ .name = name };
    try nearFunctions(c, &near, m);
    return try near.fix(c.arena) orelse if (isRandomModule(c.file.modules.path(m))) @as([]const u8, random_modules) else null;
}

/// Checks `module::name(args)`, `e`, a call of a function of module `m` of `std`'s
/// source. Returns null after an error.
pub fn moduleCall(c: *Checker, e: *const ast.Expr, m: u32) !?C.Call {
    const call = e.kind.path_call;
    const i = moduleFn(c, m, call.name.text) orelse {
        try moduleUnknown(c, e, m);
        return null;
    };
    const sig = c.table.sigAt(i).*;
    const clamp = sig.src.in_std and std.mem.eql(u8, sig.src.module, "std::math") and std.mem.eql(u8, sig.short, "clamp") and call.args.len == 3;
    // Of literals alone, which give `T` no type, the bounds before the type.
    if (clamp) if (literalKnown(call.args[0])) |x| if (literalKnown(call.args[1])) |lo| if (literalKnown(call.args[2])) |hi| {
        if (std.meta.activeTag(x) == std.meta.activeTag(lo) and std.meta.activeTag(lo) == std.meta.activeTag(hi) and !try clampBounds(c, e, x, lo, hi)) return null;
    };
    const checked = try checkArgs(c, i, e, e.start, null, null, call.args, try unbound(c, i)) orelse return null;
    if (clamp) if (knownValue(checked.args[1])) |lo| if (knownValue(checked.args[2])) |hi| if (!try clampBounds(c, e, knownValue(checked.args[0]), lo, hi)) return null;
    return checked;
}

/// The number `e`, a literal, or one negated, is: `-5`, `2.5`.
fn literalKnown(e: *const ast.Expr) ?Known {
    const inner = stripParens(e);
    if (inner.kind == .float) {
        const f = inner.kind.float;
        const x = std.fmt.parseFloat(f64, f.digits) catch return null;
        return .{ .float = if (f.negative) -x else x };
    }
    if (inner.kind == .unary and inner.kind.unary.op == .neg) return switch (literalKnown(inner.kind.unary.operand) orelse return null) {
        .int => |x| .{ .int = -x },
        .float => |x| .{ .float = -x },
    };
    if (inner.kind != .int) return null;
    const lit = inner.kind.int;
    return .{ .int = if (lit.negative) -@as(i128, lit.magnitude) else lit.magnitude };
}

/// A number a checked argument is known to be as the program compiles: a literal, a
/// constant, `f64.INF` and the like, or one negated.
const Known = union(enum) { int: i128, float: f64 };

fn knownValue(v: *const C.Expr) ?Known {
    return switch (v.kind) {
        .int => |x| .{ .int = x },
        .float => |x| .{ .float = x },
        .neg => |n| switch (knownValue(n.operand) orelse return null) {
            .int => |x| .{ .int = -x },
            .float => |x| .{ .float = -x },
        },
        else => null,
    };
}

/// Checks `math::clamp(x, lo, hi)`, `e`, whose bounds are `lo` and `hi`, known as the
/// program compiles: `hi` before `lo`, or a NaN bound, is a panic on every run, so it doesn't
/// compile (design/expressions.md, `std::math`). The fix swaps the bounds, or with `x` known
/// too gives the value of the call swapped; a NaN bound's names `-f64.INF` or `f64.INF`, for
/// no bound on that side. False after an error.
fn clampBounds(c: *Checker, e: *const ast.Expr, x_known: ?Known, lo: Known, hi: Known) !bool {
    const args = e.kind.path_call.args;
    const lo_text = c.source(args[1]);
    const hi_text = c.source(args[2]);
    const name = e.kind.path_call.name;
    const callee = c.src.text[e.start .. name.start + name.text.len];
    if (lo == .float and (std.math.isNan(lo.float) or std.math.isNan(hi.float))) {
        const both = std.math.isNan(lo.float) and std.math.isNan(hi.float);
        const message = try c.print("`{s}` holds a value between two bounds, and {s} a NaN, which nothing is ordered with: the call would panic every time it runs", .{ callee, if (both) "both are" else if (std.math.isNan(lo.float)) try c.print("`lo`, `{s}`, is", .{lo_text}) else try c.print("`hi`, `{s}`, is", .{hi_text}) });
        if (both) {
            try c.report(e.start, "clamp-bounds", message, "for no bound on a side, write `-f64.INF` for `lo` or `f64.INF` for `hi`");
        } else {
            const nan_lo = std.math.isNan(lo.float);
            const arg = args[if (nan_lo) 1 else 2];
            try c.reportEdit(arg.start, "clamp-bounds", message, .{ .start = arg.start, .end = arg.end, .text = if (nan_lo) "-f64.INF" else "f64.INF", .lead = "for no bound on that side, write " });
        }
        return false;
    }
    const reversed = switch (lo) {
        .int => |a| a > hi.int,
        .float => |a| a > hi.float,
    };
    if (!reversed) return true;
    const message = try c.print("`{s}` holds `x` between `lo` and `hi`, and `hi`, `{s}`, comes before `lo`, `{s}`: the call would panic every time it runs", .{ callee, hi_text, lo_text });
    // With `x` known too, the value of the call with its bounds swapped.
    if (x_known) |x| {
        const below = switch (x) {
            .int => |v| v < hi.int,
            .float => |v| v < hi.float,
        };
        const above = switch (x) {
            .int => |v| lo.int < v,
            .float => |v| lo.float < v,
        };
        try c.reportEdit(e.start, "clamp-bounds", message, .{ .start = e.start, .end = e.end, .text = if (below) hi_text else if (above) lo_text else c.source(args[0]), .lead = "swap the bounds, and with every value known, write the call's value: " });
        return false;
    }
    try c.reportEdit(e.start, "clamp-bounds", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}, {s}, {s})", .{ callee, c.source(args[0]), hi_text, lo_text }), .lead = "swap the bounds: " });
    return false;
}

/// The functions of module `m` of `std`'s source as a call names them, with their
/// parameters, for a fix: "`ascii::is_digit(b: u8) bool`".
pub fn moduleFunctions(c: *Checker, m: u32) ![]const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (c.table.sigRuns(), [_]usize{ 0, c.table.written.start }) |rows, offset| for (rows, offset..) |sig, i| if (sig.owner == null and sig.kind == .declared and std.mem.eql(u8, sig.src.module, c.file.modules.path(m)) and sig.src.in_std == (m < c.file.modules.user) and c.reaches(@intCast(i))) {
        var one: std.ArrayList(u8) = .empty;
        try one.print(c.arena, "`{s}(", .{try c.named(sig)});
        for (sig.params, 0..) |p, k| try one.print(c.arena, "{s}{s}: {s}{s}", .{ if (k == 0) "" else ", ", p.name, if (p.mut) "mut " else if (p.own) "own " else "", try c.tn(p.type) });
        try one.append(c.arena, ')');
        if (sig.ret) |r| try one.print(c.arena, " {s}", .{try c.tn(r)});
        try one.append(c.arena, '`');
        try found.append(c.arena, one.items);
    };
    var out: std.ArrayList(u8) = .empty;
    for (found.items, 0..) |f, k| try out.print(c.arena, "{s}{s}", .{ if (k == 0) "" else if (k + 1 == found.items.len) " and " else ", ", f });
    return out.items;
}

/// Adds to `near` the functions of module `m` this body can call, as `ascii::is_digit`.
pub fn nearFunctions(c: *Checker, near: *Nearest, m: u32) !void {
    for (c.table.sigRuns(), [_]usize{ 0, c.table.written.start }) |rows, offset| for (rows, offset..) |sig, i| if (sig.owner == null and sig.kind == .declared and std.mem.eql(u8, sig.src.module, c.file.modules.path(m)) and sig.src.in_std == (m < c.file.modules.user) and c.reaches(@intCast(i))) near.add(sig.short, try c.named(sig));
}

/// Reports `module::name(args)`, `e`, of a function module `m` of `std`'s source doesn't
/// have, with the one that does the job when there is one. The arguments are checked.
pub fn moduleUnknown(c: *Checker, e: *const ast.Expr, m: u32) !void {
    const call = e.kind.path_call;
    const name = call.name.text;
    // A function or type whose declaration failed to parse: that error is the call's.
    if (c.file.modules.erredIn(m, name)) {
        _ = try argsAlone(c, call.args);
        return;
    }
    if (try habits.call(c, habits.Shape.path(e, m))) return;
    if (try typeCalled(c, e, null)) return;
    _ = try argsAlone(c, call.args);
    const module = c.file.modules.path(m);
    const message = try c.print("`{s}` has no function `{s}`", .{ module, name });
    if (m < c.file.modules.user and std.mem.eql(u8, module, "std::serde")) {
        if (retiredScalarReader(name)) |t| {
            const replacement = try c.print("{s}.deserialize", .{if (t == .string) "String" else @tagName(t)});
            const shadowed = t == .string and (c.namesType("String") or c.findLocal("String") != null);
            if (!shadowed and call.type_args == null and (call.value or call.args.len == 1)) {
                try c.reportEdit(call.name.start, "unknown-function", message, .{ .start = e.start, .end = call.name.start + @as(u32, @intCast(name.len)), .text = replacement });
            } else {
                try c.report(call.name.start, "unknown-function", message, try c.print("use `{s}` as a callback, or call `{s}(mut d)` to read from `d`", .{ replacement, replacement }));
            }
            return;
        }
    }
    try c.report(call.name.start, "unknown-function", message, try missingFix(c, m, name));
}

fn retiredScalarReader(name: []const u8) ?Type {
    if (!std.mem.startsWith(u8, name, "read_")) return null;
    const suffix = name["read_".len..];
    if (std.mem.eql(u8, suffix, "text")) return .string;
    return switch (Type.fromName(suffix) orelse return null) {
        .bool, .f32, .f64, .u16, .u32, .u64, .i8, .i16, .i32, .i64 => |t| t,
        else => null,
    };
}

/// Checks `ptr::name(args)`, `e`, a value. The functions every source calls are
/// `pointers.zig`'s; the rest are the lowest layer of `std`, which its own source alone
/// calls, each named for what it does that a package's can't (design/memory.md, Raw
/// pointers; provisional). `want` is the type wanted, which `ptr::nowhere()`
/// takes.
pub fn ptrCall(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    const call = e.kind.path_call;
    const name = call.name.text;
    if (!c.src.in_std or isPtrForm(name)) return c.packagePtrCall(e, want);
    const args = call.args;
    const Form = struct { name: []const u8, form: []const u8 };
    const forms = [_]Form{
        .{ .name = "nowhere", .form = "ptr::nowhere()" },
        .{ .name = "item", .form = "ptr::item(p, i)" },
        .{ .name = "move_out", .form = "ptr::move_out(p)" },
        .{ .name = "take_run_item", .form = "ptr::take_run_item(ptr::add(items.items, i))" },
        .{ .name = "move_in", .form = "ptr::move_in(p, value)" },
        .{ .name = "resize", .form = "ptr::resize(p, count)" },
        .{ .name = "sub", .form = "ptr::sub(p, i)" },
        .{ .name = "free", .form = "ptr::free(p)" },
        .{ .name = "move_items", .form = "ptr::move_items(to, from, count)" },
        .{ .name = "drops", .form = "ptr::drops(p)" },
        .{ .name = "try_fill_bytes", .form = "ptr::try_fill_bytes(p, count, value)" },
    };
    const form = for (forms) |f| {
        if (std.mem.eql(u8, f.name, name)) break f;
    } else {
        for (args) |a| try c.argAlone(a);
        try c.report(call.name.start, "unknown-function", try c.print("`std::ptr` has no function `{s}`", .{name}), "the functions of `std::ptr` are `read`, `write`, `copy`, `add`, `of`, `read_string`, `read_bytes`, `cast` and `call`, and `std`'s own `nowhere`, `item`, `move_out`, `move_in`, `move_items`, `resize`, `sub`, `free`, `drops` and `try_fill_bytes`");
        return c.err_expr;
    };
    const count: usize = if (std.mem.eql(u8, name, "nowhere")) 0 else if (isOneOf(name, &.{ "move_out", "take_run_item", "free", "drops" })) 1 else if (isOneOf(name, &.{ "move_items", "try_fill_bytes" })) 3 else 2;
    if (args.len != count) {
        for (args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`ptr::{s}` takes {d} value{s}, but is given {d}", .{ name, count, if (count == 1) "" else "s", args.len }), try c.print("write `{s}`", .{form.form}));
        return c.err_expr;
    }
    if (std.mem.eql(u8, name, "nowhere")) {
        const w = want orelse .err;
        if (c.table.list.pointee(w) == null) {
            if (w != .err) try c.report(e.start, "type-mismatch", try c.print("`ptr::nowhere()` is a raw pointer, and {f} is wanted here", .{diag.an(try c.tn(w))}), "give it where a `Ptr<T>` is wanted, as a field of that type");
            return c.err_expr;
        }
        return c.new(w, .ptr_null);
    }
    const p = try pointerArg(c, args[0], name) orelse {
        for (args[1..]) |a| try c.argAlone(a);
        return c.err_expr;
    };
    const to = c.table.list.pointee(p.type).?;
    if (std.mem.eql(u8, name, "take_run_item")) {
        const take = runItem(c, p) orelse {
            try c.report(e.start, "item-run", "a run take needs the next item of an owning slice parameter", "give `ptr::add(items.items, i)` in the run's forward traversal");
            return c.err_expr;
        };
        c.locals.items[take.run].moves += 1;
        const value = try c.new(to, .{ .ptr_read = p });
        value.run_item = take;
        return value;
    }
    if (std.mem.eql(u8, name, "move_out")) {
        if (try movesPlain(c, e, to, "read")) return c.err_expr;
        return c.new(to, .{ .ptr_read = p });
    }
    if (std.mem.eql(u8, name, "drops")) return c.new(.bool, .{ .ptr_drops = to });
    if (isOneOf(name, &.{ "item", "resize", "sub", "try_fill_bytes" })) {
        const n = try c.expr(args[1], .usize);
        const seed = if (args.len == 3) try c.expr(args[2], to) else null;
        if (n.type == .err) return c.err_expr;
        if (n.type != .usize) {
            try c.report(args[1].start, "type-mismatch", try c.print("`ptr::{s}` takes a `usize` after the pointer, and `{s}` is {f}", .{ name, c.source(args[1]), diag.an(try c.tn(n.type)) }), try c.print("write `{s}`", .{form.form}));
            return c.err_expr;
        }
        if (seed) |v| {
            if (v.type == .err) return c.err_expr;
            if (v.type != to) {
                try c.report(args[2].start, "type-mismatch", try c.print("`{s}` points to {f}, and `{s}` is {f}", .{ c.source(args[0]), diag.an(try c.tn(to)), c.source(args[2]), diag.an(try c.tn(v.type)) }), "give a value of the type the pointer points to");
                return c.err_expr;
            }
            return c.new(.bool, .{ .ptr_try_fill_bytes = .{ .ptr = p, .count = n, .seed = v, .loc = c.loc(e.start) } });
        }
        if (std.mem.eql(u8, name, "item")) {
            // A view of memory no place names, as a literal is: nothing ends it.
            try c.views.within.put(c.arena, e, &.{.static});
            return c.new(to, .{ .ptr_at = .{ .ptr = p, .index = n } });
        }
        if (std.mem.eql(u8, name, "sub")) {
            // Use the same wrapping byte offset as a package's ptr::add, negated.
            const zero = try c.new(.usize, .{ .int = 0 });
            const back = try c.new(.usize, .{ .binary = .{ .op = .sub_wrap, .lhs = zero, .rhs = n, .loc = c.loc(e.start) } });
            return c.new(p.type, .{ .ptr_add = .{ .ptr = p, .index = back, .wraps = true } });
        }
        return c.new(p.type, .{ .ptr_resize = .{ .ptr = p, .count = n, .loc = c.loc(e.start) } });
    }
    for (args[1..]) |a| try c.argAlone(a);
    try c.report(e.start, "operand-type", try c.print("`ptr::{s}` gives no value", .{name}), "call it on a line of its own");
    return c.err_expr;
}

/// Decode the operand of the explicitly declared primitive. A raw load is
/// not a take even when its pointer has this same shape.
fn runItem(c: *const Checker, p: *const C.Expr) ?C.Expr.RunItem {
    const offset = switch (p.kind) {
        .ptr_add => |offset| offset,
        else => return null,
    };
    if (offset.wraps or offset.index.kind != .local) return null;
    const field = switch (offset.ptr.kind) {
        .field => |field| field,
        else => return null,
    };
    const id = switch (field.object.kind) {
        .local => |id| id,
        else => return null,
    };
    const local = c.locals.items[id];
    if (!local.own_param or !c.table.list.isSlice(local.type)) return null;
    const buf = c.table.list.listOf(local.type) orelse return null;
    if (field.index != buf.items) return null;
    offset.ptr.intent.run_base = true;
    return .{ .run = id, .index = offset.index.kind.local };
}

fn adoptRun(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    const args = e.kind.path_call.args;
    if (args.len == 2) {
        const dest = try c.expr(args[0], null);
        const run = try c.expr(args[1], null);
        if (dest.type == .err or run.type == .err) return null;
        if (c.sig) |sig| {
            if (std.mem.eql(u8, c.src.name, "std/list.kova") and std.mem.eql(u8, sig.short, "append") and
                dest.kind == .local and dest.kind.local == 0 and run.kind == .local and run.kind.local == 1 and
                c.locals.items[0].mut_param and c.locals.items[1].own_param and
                !c.table.list.isSlice(dest.type) and c.table.list.sliceItem(run.type) != null)
            {
                if (c.table.list.listOf(dest.type)) |list| if (list.item == c.table.list.sliceItem(run.type).?) {
                    c.locals.items[0].writes += 1;
                    c.locals.items[1].moves += 1;
                    return .{ .adopt_run = .{ .destination = 0, .run = 1, .loc = c.loc(e.start) } };
                };
            }
        }
    } else for (args) |arg| try c.argAlone(arg);
    try c.report(e.start, "item-run", "run adoption needs the writable List and owning slice parameters of List.append", "give `ptr::adopt_run(xs, items)` after reserving room");
    return null;
}

/// Reports `ptr::move_out` or `ptr::move_in`, `e`, of `to`, plain data, which a copy
/// moves: the fix is `ptr::{plain}`, a package's. True when it is one.
fn movesPlain(c: *Checker, e: *const ast.Expr, to: Type, plain: []const u8) !bool {
    if (!c.isPlain(to)) return false;
    const call = e.kind.path_call;
    try c.reportEdit(e.start, "pointer-plain", try c.print("`ptr::{s}` moves a value that owns, and {f} is plain data, which `ptr::{s}` copies", .{ call.name.text, diag.an(try c.tn(to)), plain }), .{ .start = call.module.start, .end = call.name.start + @as(u32, @intCast(call.name.text.len)), .text = try c.print("ptr::{s}", .{plain}), .import = "std::ptr" });
    return true;
}

/// The raw pointer `arg`, the first argument of `ptr::name`, checked; null after an
/// error, which is reported.
fn pointerArg(c: *Checker, arg: *const ast.Expr, name: []const u8) !?*C.Expr {
    const p = try c.expr(arg, null);
    if (p.type == .err) return null;
    if (c.table.list.pointee(p.type) == null) {
        try c.report(arg.start, "type-mismatch", try c.print("`ptr::{s}` takes a raw pointer, `Ptr<T>`, and `{s}` is {f}", .{ name, c.source(arg), diag.an(try c.tn(p.type)) }), "give a field of a type `Ptr<T>`, or `ptr::add` of one");
        return null;
    }
    return p;
}

/// Checks `ptr::name(args)`, `e`, on a line of its own: in `std`'s own source `move_in`
/// and `free`, or `move_out`, whose value is dropped at the end of the line, where it lies
/// (an `.eval` of a `.ptr_read`, which lowers to a drop through the pointer, not a copy).
fn ptrStmt(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    const call = e.kind.path_call;
    const name = call.name.text;
    if (!c.src.in_std or isPtrForm(name)) return c.packagePtrStmt(e);
    const is_move = std.mem.eql(u8, name, "move_in");
    if (std.mem.eql(u8, name, "move_items")) return moveItems(c, e);
    if (std.mem.eql(u8, name, "adopt_run")) return adoptRun(c, e);
    if (!is_move and !std.mem.eql(u8, name, "free")) {
        const v = try ptrCall(c, e, null);
        if (v.type == .err) return null;
        if (v.kind == .ptr_read) return .{ .eval = v };
        try c.unusedValue(e);
        return null;
    }
    const args = call.args;
    const count: usize = if (is_move) 2 else 1;
    if (args.len != count) {
        for (args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`ptr::{s}` takes {d} value{s}, but is given {d}", .{ name, count, if (count == 1) "" else "s", args.len }), if (is_move) "write `ptr::move_in(p, value)`" else "write `ptr::free(p)`");
        return null;
    }
    const p = try pointerArg(c, args[0], name) orelse {
        if (is_move) try c.argAlone(args[1]);
        return null;
    };
    if (!is_move) return .{ .ptr_free = p };
    const to = c.table.list.pointee(p.type).?;
    if (try movesPlain(c, e, to, "write")) {
        try c.argAlone(args[1]);
        return null;
    }
    const v = try c.moveValue(args[1], to, .{ .into = try c.print("into the place `{s}` points to", .{c.source(args[0])}), .span = .{ e.start, e.end } });
    if (v.type == .err) return null;
    if (v.type != to) {
        try c.report(args[1].start, "type-mismatch", try c.print("`{s}` points to {f}, and `{s}` is {f}", .{ c.source(args[0]), diag.an(try c.tn(to)), c.source(args[1]), diag.an(try c.tn(v.type)) }), "write a value of the type the pointer points to");
        return null;
    }
    return .{ .ptr_write = .{ .ptr = p, .value = v } };
}

/// Checks `ptr::move_items(to, from, count)`, `e`, on a line of its own: two raw pointers to
/// the same type, and a `usize`.
fn moveItems(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    const args = e.kind.path_call.args;
    if (args.len != 3) {
        for (args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`ptr::move_items` takes 3 values, but is given {d}", .{args.len}), "write `ptr::move_items(to, from, count)`");
        return null;
    }
    const to = try pointerArg(c, args[0], "move_items");
    const from = try pointerArg(c, args[1], "move_items");
    const n = try c.expr(args[2], .usize);
    const p = to orelse return null;
    const q = from orelse return null;
    if (n.type == .err) return null;
    if (q.type != p.type) {
        try c.report(args[1].start, "type-mismatch", try c.print("`{s}` points to {f}, and `{s}` to {f}", .{ c.source(args[0]), diag.an(try c.tn(c.table.list.pointee(p.type).?)), c.source(args[1]), diag.an(try c.tn(c.table.list.pointee(q.type).?)) }), "move between pointers to the same type");
        return null;
    }
    if (n.type != .usize) {
        try c.report(args[2].start, "type-mismatch", try c.print("`ptr::move_items` takes a `usize` count after the pointers, and `{s}` is {f}", .{ c.source(args[2]), diag.an(try c.tn(n.type)) }), "write `ptr::move_items(to, from, count)`");
        return null;
    }
    return .{ .ptr_copy = .{ .to = p, .from = q, .count = n } };
}

/// Reports `e`, `T::name(args)` of a type `T`, whose arguments are checked: `.` follows a
/// type, the one edit where `T` has the function.
pub fn typePath(c: *Checker, e: *const ast.Expr) !void {
    const call = e.kind.path_call;
    for (call.args) |a| try c.argAlone(a);
    const module = call.module.text;
    const name = call.name.text;
    const message = try c.print("`::` follows a module, and `{s}` is a type: `.` follows a type", .{module});
    if (typeHasFunction(c, module, name)) return c.reportEdit(call.name.start - 2, "type-path", message, .of(e, try c.print("{s}.{s}", .{ module, c.src.text[call.name.start..e.end] })));
    try c.report(call.name.start - 2, "type-path", message, try c.print("write `{s}.{s}(…)`", .{ module, name }));
}

/// The module of `e`, a `module::name(args)` call, when it is one with functions:
/// `std::ptr`, or a module of `std`'s source. A module the file doesn't import is
/// reported, and still given, so the call is checked. Null after an error.
pub fn pathModule(c: *Checker, e: *const ast.Expr) !?u32 {
    const want = c.call.want;
    c.call.want = null;
    const call = e.kind.path_call;
    const module = call.module.text;
    const name = call.name.text;
    const modules = c.file.modules;
    // A module whose import was rejected has had its error. The arguments are still
    // checked, so what they use counts as used.
    if (c.file.rejectedImport(module) != null) {
        for (call.args) |a| try c.argAlone(a);
        return null;
    }
    // `std::String(n)`: the error `String(n)` has, whose fix needs no `std`.
    if (std.mem.eql(u8, name, "String") and call.args.len == 1 and c.file.lookup(module) == Modules.root) {
        try unknownTypeCall(c, e, name, call.module.start, call.args);
        return null;
    }
    // `f64::parse(s)` or `u32::parse(s)`, or `float::parse(s)` from a module
    // `std::float` guessed.
    if (std.mem.eql(u8, name, "parse") and (Type.fromName(module) != null or std.mem.eql(u8, module, "float") or std.mem.eql(u8, module, "std::float"))) {
        for (call.args) |a| try c.argAlone(a);
        const given = if (call.args.len == 1) c.source(call.args[0]) else "text";
        const ty = if (Type.fromName(module)) |t| (if (t.isNumber()) module else "f64") else "f64";
        try c.report(call.module.start, "unknown-module", try c.print("`{s}` is not a module: text becomes {f} through `{s}.parse(text)`, a function on the number type", .{ module, diag.an(ty), ty }), try c.print("write `{s}.parse({s})`", .{ ty, given }));
        return null;
    }
    const found = c.file.lookup(module);
    // Recognize the foreign names of these modules before asking for their import:
    // the habit's fix already adds any import it needs.
    const habit = if (found) |m| blk: {
        if (c.src.in_std or moduleFn(c, m, name) != null) break :blk false;
        if (modules.stdOnly(m)) break :blk true;
        const path = modules.path(m);
        if (isRandomModule(path) and std.mem.eql(u8, name, "entropy")) break :blk true;
        break :blk !c.file.imported(m) and (std.mem.eql(u8, path, "std::checksum") or std.mem.eql(u8, path, "std::utf8") or
            (std.mem.eql(u8, path, "std::ascii") and std.mem.eql(u8, name, "valid")));
    } else true;
    if (habit) {
        var shape = habits.Shape.path(e, found);
        shape.want = want;
        if (try habits.call(c, shape)) return null;
    }
    // Rust's `T::name(…)` that no habit names: a module is lowercase, and `.` follows a type.
    if (found == null and ast.isTypeShaped(module)) {
        try typePath(c, e);
        return null;
    }
    // A path of three parts, as Rust's `std::mem::swap(a, b)`: a function of a module is
    // called by the module's last name. One the module doesn't have gets the error a
    // call by that name would.
    if (std.mem.indexOf(u8, module, "::") != null) {
        const m = modules.find(module) orelse {
            for (call.args) |a| try c.argAlone(a);
            try c.report(call.module.start, "unknown-module", try c.print("there is no module `{s}`", .{module}), try modules.near(c.arena, module));
            return null;
        };
        if (try stdOnlyCall(c, e, m)) return null;
        // A dependency's own module, which the file can't import: the fix would add its import.
        if (try foreignModule(c.arena, c.src, modules, m, call.module.start, c.diags)) {
            for (call.args) |a| try c.argAlone(a);
            return null;
        }
        try c.names.append(c.arena, m);
        const i = moduleFn(c, m, name) orelse return m;
        _ = try argsAlone(c, call.args);
        const written = if (call.value) try c.named(c.table.sigAt(i).*) else try c.fixedCall(e, c.table.sigAt(i).*);
        const edit: Checker.Edit = .{ .start = e.start, .end = e.end, .text = written, .import = modules.path(m) };
        try c.reportEdit(call.module.start, "module-path", try c.print("a function of a module is called by the module's last name, as in `{s}`, and not by its whole path", .{try c.named(c.table.sigAt(i).*)}), edit);
        return null;
    }
    // `std` itself has no functions: C++'s `std::swap` and `std::exchange`, and Rust's
    // names for them without `mem::`, get the call that does the job.
    if (std.mem.eql(u8, module, "std")) {
        if (try habits.call(c, habits.Shape.path(e, Modules.root))) return null;
        if (try typeCalled(c, e, want)) return null;
        try stdUnknown(c, e);
        return null;
    }
    if (c.file.lookup(module)) |m| if (m != Modules.root) {
        if (try stdOnlyCall(c, e, m)) return null;
        try c.names.append(c.arena, m);
        // A function of `std::ptr` a package doesn't have gets that error alone.
        const unknown_ptr = m == Modules.ptr and !c.src.in_std and !isPtrForm(name);
        if (!c.file.imported(m) and !unknown_ptr) {
            try c.file.missingImport(c.diags, c.src, call.module.start, try c.print("`{s}` is not imported in this file", .{module}), m);
        }
        return m;
    };
    for (call.args) |a| try c.argAlone(a);
    try c.report(call.module.start, "unknown-module", try c.print("`{s}` is not an imported module", .{module}), try modules.near(c.arena, module));
    return null;
}

/// Reports `e`, a call of a function of `m`, a module only `std` imports (`std::os`,
/// `std::der`), outside `std`, whose arguments are checked: true when it is one.
fn stdOnlyCall(c: *Checker, e: *const ast.Expr, m: u32) !bool {
    if (c.src.in_std or !c.file.modules.stdOnly(m)) return false;
    const call = e.kind.path_call;
    for (call.args) |a| try c.argAlone(a);
    const only = stdOnlyOf(c.file.modules.path(m)).?;
    const os = std.mem.eql(u8, only.path, os_path);
    const fix = if (os and std.mem.eql(u8, call.name.text, "find_byte"))
        (if (call.args.len == 2) try c.print("the position of the first byte equal to `{s}` is `{s}.index_of({s})`, null where there is none", .{ c.source(call.args[1]), c.source(call.args[0]), c.source(call.args[1]) }) else "the position of the first byte equal to `b` is `bytes.index_of(b)`, null where there is none")
    else if (os) "do I/O through a function of a module that takes `io`, as `stdout::print(text, io)`" else only.instead;
    try c.report(call.module.start, "not-built", try c.print("`{s}::` holds {s}, which only `std` {s} so far", .{ lastName(only.path), only.holds, only.verb }), fix);
    return true;
}

/// Reports `module::Name(args)`, `e`, a call of a type the module has, as `geo::Point(1, 2)`
/// or `std::Signal(9)`, as the call of the type written bare is, `Point(1, 2)`; `std::Signal`
/// of a number gets that number's variant where the call's place takes one, `want` (null
/// where not known). Its arguments are checked. Returns whether it was one.
fn typeCalled(c: *Checker, e: *const ast.Expr, want: ?Type) !bool {
    const call = e.kind.path_call;
    const name = call.name.text;
    const written: ast.Name = .{ .text = c.src.text[e.start .. call.name.start + name.len], .start = e.start };
    if (call.value or !ast.isTypeShaped(name) or !c.namesType(written.text)) return false;
    const ty = try c.resolveType(written);
    if (!c.src.in_std and c.isStdType(ty, "std::Signal")) {
        for (call.args) |a| try c.argAlone(a);
        try @import("habits/time.zig").signalOfNumber(c, e, e.start, "enum-call", "`std::Signal` is an enum, which is not called: a program names a signal by its variant, and there is no conversion to one", call.args, ty, want);
        return true;
    }
    _ = try c.structCall(e, ty, written, call.args);
    return true;
}

/// Reports `std::name(args)`, `e`, whose arguments are checked, of a function `std`
/// doesn't have (see `stdFunctionFix`).
fn stdUnknown(c: *Checker, e: *const ast.Expr) !void {
    const call = e.kind.path_call;
    const args = try argsAlone(c, call.args);
    const fix = try stdFunctionFix(c, call.name.text, if (call.value) null else args.types);
    if (!c.file.imported(Modules.root)) {
        try c.report(call.module.start, "unknown-module", "`std` is not an imported module", fix);
        return;
    }
    try c.names.append(c.arena, Modules.root);
    try c.report(call.name.start, "unknown-function", try c.print("`std` has no function `{s}`", .{call.name.text}), fix);
}

/// The fix for `std::name`, a function `std` doesn't have: the module of `std`'s source that
/// has one of that name, or those near it by spelling.
pub fn stdFunctionFix(c: *Checker, name: []const u8, args: ?[]const Type) ![]const u8 {
    const modules = c.file.modules;
    var near: Nearest = .{ .name = name };
    var preferred = near;
    var exact: ?u32 = null;
    for (2..modules.user) |m_| {
        const m: u32 = @intCast(m_);
        if (!c.src.in_std and modules.stdOnly(m)) continue;
        const i = moduleFn(c, m, name) orelse continue;
        if (!c.reaches(i)) continue;
        const sig = c.table.sigAt(i);
        near.addAt(0, sig.name);
        if (exact == null) exact = m;
        if (preferFunction(c, m, sig, args)) {
            preferred.addAt(0, sig.name);
            exact = m;
        }
    }
    if (exact == null) {
        for (0..c.table.sigScanEnd()) |i| {
            const sig = c.table.sigAt(i).*;
            if (!sig.src.in_std or sig.owner != null or sig.kind != .declared or !c.reaches(@intCast(i))) continue;
            const m = modules.find(sig.src.module) orelse continue;
            if (m < 2 or (!c.src.in_std and modules.stdOnly(m))) continue;
            near.add(sig.short, sig.name);
            if (preferFunction(c, m, &sig, args)) preferred.add(sig.short, sig.name);
        }
    }
    // A better type match must not displace a closer spelling.
    if (preferred.len != 0 and preferred.found[0].edits == near.found[0].edits) near = preferred;
    if (exact) |m| if (args != null and near.len == 1) return c.print("`{s}` is in `{s}`: write `{s}(…)`{s}", .{ name, modules.path(m), near.found[0].text, try c.file.importIt(c.arena, m) });
    const why = "`std` holds types only; its functions are in its modules";
    return if (try near.fix(c.arena)) |f| c.print("{s}: {s}", .{ why, f }) else why;
}

/// Break spelling ties by the argument types already checked, or for a function
/// value by which module the file already imports.
fn preferFunction(c: *Checker, m: u32, sig: *const Signature, args: ?[]const Type) bool {
    const types = args orelse return c.file.imported(m);
    if (types.len != sig.params.len) return false;
    for (types, sig.params) |t, p| {
        if (t == .err) return false;
        if (t == p.type) continue;
        // A generic parameter need not equal its argument. Don't try to infer
        // a whole call here; rule out only constraints the argument can't meet.
        if (sig.type_params.len == 0) return false;
        const info = c.table.typeAt(p.type.namedIndex() orelse continue);
        if (info.numeric.count() > 0 and !numeric.meetsAll(c.table.types(), info.numeric, t)) return false;
        if (info.lanes) |l| if (!l.meets(t)) {
            const under = c.table.typeAt(t.namedIndex() orelse return false).lanes orelse return false;
            if (!l.implied(under)) return false;
        };
    }
    return true;
}

/// The value a fix leaves in a place of type `t` when it moves the value out with
/// `mem::replace`: `""` for a `String`, `null` for an optional, the first variant
/// of an enum that has no fields. Null when there is none, as for a struct.
pub fn leaveValue(c: *Checker, t: Type) !?[]const u8 {
    if (t.isOptional()) return "null";
    if (t == .string) return "\"\"";
    if (t == .bool) return "false";
    if (t.isInt()) return "0";
    if (t.isFloat()) return "0.0";
    const s = t.namedIndex() orelse return null;
    for (c.table.typeAt(s).variants orelse return null, 0..) |v, k| {
        if (v.fields.len == 0) return try c.named(c.table.typeAt(s).variantRecord(@intCast(k)));
    }
    return null;
}

/// For argument `k` of the call `e`, of type `t` where a number is taken, given beside a
/// number literal for a parameter of type `t`: the call with the two swapped; null for
/// another.
fn swapped(c: *Checker, e: *const ast.Expr, args: []const *ast.Expr, params: []const Signature.Param, k: usize, t: Type) !?Checker.Fix {
    for (args, params, 0..) |other, q, j| {
        const kind = stripParens(other).kind;
        if (j == k or q.type != t or (kind != .int and kind != .float)) continue;
        const first, const second = if (j < k) .{ other, args[k] } else .{ args[k], other };
        return try c.fixOf(try swapArgs(c, e, first, second));
    }
    return null;
}

fn swapArgs(c: *Checker, e: *const ast.Expr, first: *const ast.Expr, second: *const ast.Expr) !Checker.Edit {
    const all = c.src.text;
    const call = try c.print("{s}{s}{s}{s}{s}", .{ all[e.start..first.start], c.source(second), all[first.end..second.start], c.source(first), all[second.end..e.end] });
    return .{ .start = e.start, .end = e.end, .text = call, .lead = "swap them: " };
}

/// Coalesce only the two argument mismatches of a print call. Use the types already
/// checked, so neither argument is checked again and errors inside them stay as they are.
fn swappedPrint(c: *Checker, sig: *const Signature, e: *const ast.Expr, args: []const *ast.Expr, out: []const *C.Expr, mark: usize) !void {
    if (!sig.src.in_std or !isOneOf(sig.name, &.{ "stdout::print", "stderr::print" })) return;
    const errors = c.diags.items.items[mark..];
    if (errors.len != 2 or args.len != 2) return;
    for (errors, args) |d, a| {
        const pos = c.src.lineCol(a.start);
        if (!std.mem.eql(u8, d.name, "type-mismatch") or d.line != pos.line or d.col != pos.col) return;
    }
    const io = sig.params[1].type;
    if (out[1].type != .string or (out[0].type != io and c.borrowedAs(out[0].type, io) == null)) return;
    c.diags.items.shrinkRetainingCapacity(mark);
    const fix = try c.callFix(try swapArgs(c, e, args[0], args[1]), sig.ret orelse .void);
    try c.reportFix(e.start, "type-mismatch", try c.print("the arguments of `{s}` are swapped: pass the text first, then `io`", .{try c.named(sig.*)}), fix);
}

/// The fix for `e`, a call of `name`, a function another language moves or exchanges
/// values with, called with the values written `args`, the first of type `first`: the call
/// of `mem::swap` or `mem::replace` that does the job, as in "write `mem::replace(mut o,
/// null)`". Null for any other name.
pub fn memFix(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const []const u8, first: Type) !?Checker.Fix {
    const import_it = try c.file.importIt(c.arena, c.file.modules.find("std::mem").?);
    // A local declared with `let` that the call borrows with `mut` is declared with `var`.
    var vars: std.ArrayList(diag.Piece) = .empty;
    var note: std.ArrayList(u8) = .empty;
    // A read-only parameter is taken `mut` in the header, and its callers pass it with `mut`: words.
    var exact = true;
    const borrowed = if (std.mem.eql(u8, name, "swap")) @min(args.len, 2) else @min(args.len, 1);
    for (args[0..borrowed]) |x| if (c.findLocal(x)) |i| {
        const l = c.locals.items[i];
        if (l.param and !l.mutable) {
            exact = false;
            try note.print(c.arena, ", with `{s}` taken as `mut`, `{s}: mut {s}`, which its callers pass with `mut`", .{ x, x, try c.tn(l.type) });
            continue;
        }
        if (l.mutable or l.param or l.start < 4 or !std.mem.eql(u8, c.src.text[l.start - 4 .. l.start], "let ") or c.table.list.isSlice(l.type)) continue;
        try vars.append(c.arena, .{ .start = l.start - 4, .end = l.start - 1, .text = "var" });
        try note.print(c.arena, ", and declare `{s}` with `var`", .{x});
    };
    const code = if (std.mem.eql(u8, name, "swap"))
        if (args.len == 2) try c.print("mem::swap(mut {s}, mut {s})", .{ args[0], args[1] }) else return .{ .text = try c.print("write `mem::swap(mut a, mut b)`{s}", .{import_it}) }
    else if (std.mem.eql(u8, name, "replace") or std.mem.eql(u8, name, "exchange"))
        if (args.len == 2) try c.print("mem::replace(mut {s}, {s})", .{ args[0], args[1] }) else return .{ .text = try c.print("write `mem::replace(mut slot, new)`{s}", .{import_it}) }
    else if (std.mem.eql(u8, name, "take")) {
        const slot = if (args.len == 1) args[0] else "slot";
        const v = try leaveValue(c, first) orelse return .{ .text = try c.print("write `mem::replace(mut {s}, …)`, with a value to leave in its place{s}", .{ slot, import_it }) };
        return try c.fixIf(exact, .{ .start = e.start, .end = e.end, .text = try c.print("mem::replace(mut {s}, {s})", .{ slot, v }), .note = try c.print(", which leaves `{s}` in its place{s}", .{ v, note.items }), .also = vars.items, .import = "std::mem" });
    } else return null;
    return try c.fixIf(exact, .{ .start = e.start, .end = e.end, .text = code, .note = note.items, .also = vars.items, .import = "std::mem" });
}

/// Checks each of `args` alone (see `argAlone`), but `null`, which has nothing to check.
/// Gives their texts, without `mut`, and their types, `.err` for `null`.
pub fn argsAlone(c: *Checker, args: []const *ast.Expr) !struct { texts: []const []const u8, types: []const Type } {
    const texts = try c.arena.alloc([]const u8, args.len);
    const types = try c.arena.alloc(Type, args.len);
    for (args, texts, types) |a, *x, *t| {
        const v = if (a.kind == .borrow_mut) a.kind.borrow_mut else pastOwn(a);
        t.* = if (isNull(v)) .err else (try c.expr(v, if (needsContext(v)) .err else null)).type;
        x.* = c.source(v);
    }
    return .{ .texts = texts, .types = types };
}

/// The types the place `v` can be borrowed as: what it holds, narrowed, first, then each
/// optional out to the type it is declared with (see `borrowedRef`).
pub fn placeLevels(c: *Checker, v: *const C.Expr) ![]const Type {
    var steps: std.ArrayList(C.Step) = .empty;
    var base = v;
    var trailing: u32 = 0;
    var outer = true;
    while (true) switch (base.kind) {
        .payload => |object| {
            try steps.append(c.arena, .payload);
            if (outer) trailing += 1;
            base = object;
        },
        .field => |f| {
            try steps.append(c.arena, f.step());
            outer = false;
            base = f.object;
        },
        .list_index => |x| {
            try steps.append(c.arena, .{ .index = x.at });
            outer = false;
            base = x.object;
        },
        else => break,
    };
    var out: std.ArrayList(Type) = .empty;
    try out.append(c.arena, v.type);
    if (base.kind != .local) return out.items;
    std.mem.reverse(C.Step, steps.items);
    var keep = trailing;
    while (keep > 0) {
        keep -= 1;
        try out.append(c.arena, c.unnarrowed(steps.items, base.kind.local, steps.items.len - (trailing - keep)));
    }
    return out.items;
}

/// Reports the literal expression `e`, which nothing gives a type, with `fix`; C's type
/// after it where `e` holds a number of `c.h`.
pub fn untyped(c: *Checker, e: *const ast.Expr, fix: []const u8) !void {
    if (fromC(e)) |k| return c.report(e.start, "untyped-literal", try untypedC(c, k), try c.print("{s} (C's type is `{s}`)", .{ fix, k.c_type }));
    try c.report(e.start, "untyped-literal", "a number literal needs a type here", fix);
}

/// The message of `untyped` for `k`, a number of `c.h`.
pub fn untypedC(c: *Checker, k: *const ast.FromC) ![]const u8 {
    return c.print("`c::{s}` is a number from `c.h` and takes its type from where it stands; nothing here gives one", .{k.name});
}

/// The function `e` calls, written `f(args)` or `module::f(args)`, where it names one
/// without an error: not a conversion, a struct's name, a local holding a function value, or
/// a module the file doesn't import.
fn calledFn(c: *Checker, e: *const ast.Expr) ?struct { sig: u32, args: []const *ast.Expr } {
    switch (e.kind) {
        .call => |call| {
            const name = call.callee.text;
            if (Type.fromName(name) != null or c.findLocal(name) != null or c.namesType(name)) return null;
            return .{ .sig = c.findFn(name) orelse return null, .args = call.args };
        },
        .path_call => |pc| {
            if (pc.value) return null;
            const m = c.file.lookup(pc.module.text) orelse return null;
            if (!c.file.imported(m)) return null;
            return .{ .sig = c.moduleFn(m, pc.name.text) orelse return null, .args = pc.args };
        },
        else => return null,
    }
}

/// Whether `e` is a call whose type parameter only literals fix: of a function that returns
/// a bare type parameter `T`, given a literal for each parameter whose type holds `T`, as
/// `mid(1.0, 2.0)` of `fn mid<T: std::Float>(a: T, b: T) T`. It is typed where a bare literal
/// would be (design/expressions.md, Numeric constraints): its type is wanted (see
/// `CheckerState.want`), and the literals take it. See `literalLike`.
pub fn literalCall(c: *Checker, e: *const ast.Expr) bool {
    return literalCallee(c, e) != null;
}

const LiteralCallee = struct {
    params: []const Signature.Param,
    args: []const *ast.Expr,
    result: Type,
};

fn literalCallee(c: *Checker, e: *const ast.Expr) ?LiteralCallee {
    const x = stripParens(e);
    const f = literalHead(c, x) orelse return null;
    return if (literalArgs(c, f.result, f.params, f.args)) f else null;
}

fn literalHead(c: *Checker, x: *const ast.Expr) ?LiteralCallee {
    // Type arguments written give the type, whether they belong or not.
    if (written_args.ofCall(x) != null) return null;
    if (prepared(c, x)) |p| return if (p.args != null and p.args.? == .done) null else p.head;
    if (x.kind == .method_call) return null;
    const f = calledFn(c, x) orelse return null;
    return literalSignature(c.table.sigAt(f.sig).*, f.args, false);
}

fn literalSignature(sig: Signature, args: []const *ast.Expr, attached: bool) ?LiteralCallee {
    const r = sig.ret orelse return null;
    const params = sig.params[@intFromBool(attached and sig.on_value)..];
    if (params.len != args.len or std.mem.indexOfScalar(Type, sig.type_params[sig.owner_type_params..], r) == null) return null;
    return .{ .params = params, .args = args, .result = r };
}

/// The forms that can wait for a type without touching a place or running any flow.
pub fn literalOnly(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int, .float, .null => true,
        .paren => |x| literalOnly(x),
        .unary => |u| u.op != .not and literalOnly(u.operand),
        .binary => |b| b.op.isArithmetic() and literalOnly(b.lhs) and literalOnly(b.rhs),
        .array_lit => |items| for (items) |x| {
            if (!literalOnly(x)) break false;
        } else true,
        else => false,
    };
}

fn resultWaiting(c: *Checker, state: *const Arguments) ?Type {
    const f = literalCallee(c, state.e) orelse return null;
    const k = std.mem.indexOfScalar(Type, state.sig.type_params, f.result).?;
    if (state.bound[k] != null) return null;
    for (f.params, state.deferred) |p, deferred| {
        if (c.table.list.mentions(p.type, f.result) and !deferred) return null;
    }
    return f.result;
}

/// `scanLiteral` of `e`, an arithmetic operator, and those down its left side, as a long
/// `a + b + c`: in a loop from the leftmost operand, in the order of a recursion, so the
/// stack doesn't grow with the length of the run. Each operator of a run scans the run
/// below it, so the list is freed after, not kept in the arena.
fn scanRun(c: *Checker, e: *const ast.Expr) error{OutOfMemory}!bool {
    var leftmost = e;
    while (leftmost.kind == .binary) : (leftmost = leftmost.kind.binary.lhs) {
        if (!leftmost.kind.binary.op.isArithmetic()) return false;
    }
    if (!try scanLiteral(c, leftmost)) return false;
    if (e.kind.binary.lhs == leftmost) return scanLiteral(c, e.kind.binary.rhs);
    const a = std.heap.smp_allocator;
    var run: std.ArrayList(*const ast.Expr) = .empty;
    defer run.deinit(a);
    var x = e;
    while (x != leftmost) : (x = x.kind.binary.lhs) try run.append(a, x);
    while (run.pop()) |op| if (!try scanLiteral(c, op.kind.binary.rhs)) return false;
    return true;
}

/// Called at the expression's turn, not by the read-only `literalLike` queries. A
/// deferred call has already checked its receiver and all flow-affecting arguments.
pub fn scanLiteral(c: *Checker, e: *const ast.Expr) error{OutOfMemory}!bool {
    switch (e.kind) {
        .paren => |x| return scanLiteral(c, x),
        .unary => |u| return u.op != .not and try scanLiteral(c, u.operand),
        .binary => return scanRun(c, e),
        .int, .float => return true,
        .call, .path_call, .method_call => {},
        else => return false,
    }
    if (prepared(c, e)) |p| return if (p.args) |a| a == .pending else false;
    if (!mayScanCall(c, e)) return false;

    const want = c.call.want;
    defer c.call.want = want;
    c.call.want = null;
    const errors = c.diags.items.items.len;
    const resolved = if (e.kind == .method_call) try methodCallAs(c, e, null) else null;
    const target = if (resolved) |r| r.target orelse {
        try c.call.prepared.append(c.arena, .{ .expr = e, .resolved = resolved, .errors = errors });
        return false;
    } else ResolvedMethod.Target{ .func = calledFn(c, e).?.sig, .receiver = null, .bound = &.{} };
    const args = switch (e.kind) {
        inline .call, .path_call, .method_call => |f| f.args,
        else => unreachable,
    };
    const head = literalSignature(c.table.sigAt(target.func).*, args, target.receiver != null);
    try c.call.prepared.append(c.arena, .{ .expr = e, .resolved = resolved, .head = head, .errors = errors });
    if (head == null or !mayNeedContext(c, head.?)) return false;
    const at = switch (e.kind) {
        .call => e.kind.call.callee.start,
        .path_call => e.start,
        .method_call => e.kind.method_call.name.start,
        else => unreachable,
    };
    const bound = if (resolved != null) target.bound else try unbound(c, target.func);
    const done = try startCall(c, target.func, e, at, target.receiver, target.borrowing, args, bound, true);
    if (prepared(c, e).?.args != null) return true;
    setPreparedArgs(c, e, .{ .done = done });
    return false;
}

/// A structural filter only. An attached signature is not known until its receiver
/// is checked; an argument that might give a type is resolved in the first pass.
fn mayNeedContext(c: *Checker, f: LiteralCallee) bool {
    var any = false;
    for (f.params, f.args) |p, a| {
        if (!c.table.list.mentions(p.type, f.result)) continue;
        if (!mayTakeContext(c, a)) return false;
        any = true;
    }
    return any;
}

fn mayTakeContext(c: *Checker, e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int, .float => true,
        .paren => |x| mayTakeContext(c, x),
        .unary => |u| u.op != .not and mayTakeContext(c, u.operand),
        .binary => |b| b.op.isArithmetic() and mayTakeContext(c, b.lhs) and mayTakeContext(c, b.rhs),
        .call, .path_call, .method_call => mayScanCall(c, e),
        else => false,
    };
}

fn mayScanCall(c: *Checker, e: *const ast.Expr) bool {
    if (written_args.ofCall(e) != null) return false;
    if (e.kind != .method_call) {
        const f = literalHead(c, e) orelse return false;
        return mayNeedContext(c, f);
    }
    const call = e.kind.method_call;
    if (call.args.len == 0 or @import("helpers.zig").isCopyWord(call.name.text)) return false;
    var view: ?*const @import("tables.zig").Table = c.table;
    while (view) |t| : (view = t.prefix) {
        const candidates = t.context_methods.get(call.name.text) orelse continue;
        for (candidates.items) |i| {
            const f = literalSignature(c.table.sigAt(i).*, call.args, true) orelse continue;
            if (mayNeedContext(c, f)) return true;
        }
    }
    return false;
}

/// Whether scanning the right operand could do work: the left must have its turn first.
pub fn scansCall(c: *Checker, e: *const ast.Expr) bool {
    return switch (e.kind) {
        .paren => |x| scansCall(c, x),
        .unary => |u| u.op != .not and scansCall(c, u.operand),
        .binary => |b| b.op.isArithmetic() and (scansCall(c, b.lhs) or (mayTakeContext(c, b.lhs) and scansCall(c, b.rhs))),
        .call, .path_call, .method_call => mayScanCall(c, e),
        else => false,
    };
}

const PreparedArgs = union(enum) { pending: *Arguments, done: ?C.Call };
const Prepared = struct {
    expr: *const ast.Expr,
    resolved: ?ResolvedMethod,
    head: ?LiteralCallee = null,
    args: ?PreparedArgs = null,
    errors: usize,
};

fn prepared(c: *Checker, e: *const ast.Expr) ?Prepared {
    for (c.call.prepared.items) |p| if (p.expr == e) return p;
    return null;
}

fn setPreparedArgs(c: *Checker, e: *const ast.Expr, args: PreparedArgs) void {
    for (c.call.prepared.items) |*p| if (p.expr == e) {
        p.args = args;
        return;
    };
    unreachable;
}

/// The arguments that give `r` its type are all literals. Once the signature and receiver
/// are resolved we can ask this directly, without looking up the name again.
fn literalArgs(c: *Checker, r: Type, params: []const Signature.Param, args: []const *ast.Expr) bool {
    var any = false;
    for (params, args) |p, a| {
        if (!c.table.list.mentions(p.type, r)) continue;
        if (!literalLike(c, a)) return false;
        any = true;
    }
    return any;
}

/// Whether `e` takes its type from where it goes, as a number literal does: a literal
/// expression (`needsContext`), a call its literals alone type (`literalCall`), or
/// arithmetic on such, however deep, as `mid(1.0, 2.0) * 2.0`.
pub fn literalLike(c: *Checker, e: *const ast.Expr) bool {
    return switch (e.kind) {
        .paren => |inner| literalLike(c, inner),
        .unary => |u| u.op != .not and literalLike(c, u.operand),
        // A loop down the left side, as of a long `a + b + c`; a query, so in any order.
        .binary => {
            var x = e;
            while (x.kind == .binary) : (x = x.kind.binary.lhs) {
                if (!x.kind.binary.op.isArithmetic() or !literalLike(c, x.kind.binary.rhs)) return false;
            }
            return literalLike(c, x);
        },
        else => needsContext(e) or literalCall(c, e),
    };
}

/// What `Checker` holds about calls: `c.call`.
pub const CheckerState = struct {
    /// The type the context asks of the call being checked, which `checkArgsOf` takes as
    /// it starts: a type parameter only literals fix takes it (`literalCall`).
    want: ?Type = null,
    /// Calls already checked for flow, scoped to the argument or operand scan.
    prepared: std.ArrayList(Prepared) = .empty,
    /// The type arguments written on the function value being checked, as `make<Order>`,
    /// which `funcValue` of `value` takes (`type_args.value`).
    written: ?struct { value: *const ast.Expr, args: *const ast.TypeArgs } = null,
    /// The type arguments a check took, which said whether they belong; any other a call
    /// writes is reported (`type_args.unclaimed`).
    claimed: std.AutoArrayHashMapUnmanaged(*const ast.TypeArgs, void) = .empty,
    /// Byte-list writes with evidence of text, for the text builder habit.
    text_writes: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// The call `try` stands before and the type wanted of the `try`, which a call written
    /// without the type arguments it needs names in its fix (`type_args.missing`); `try`
    /// itself checks its call with none wanted.
    tried: ?struct { call: *const ast.Expr, want: Type } = null,

    pub const walk_state = .{
        .want = .unchanged, // set before a call is checked, and taken as it starts
        .prepared = .unchanged, // each ordering scan drops its own entries
        .written = .unchanged, // set for the value's check, and taken as it starts
        .claimed = .grown,
        .text_writes = .grown,
        .tried = .unchanged, // set for the operand's check of `try`, and restored
    };
};

/// The fix of `e`, a call its literals alone type (`literalCall`), where nothing gives it
/// a type: its first literal argument given one, as `mid(f64(1.0), 2.0)`, or a `let`.
fn typedCallFix(c: *Checker, e: *const ast.Expr, args: []const *ast.Expr, params: []const Signature.Param, result: Type) ![]const u8 {
    const set = numeric.setOf(c.table.types(), result);
    for (args, params) |arg, p| {
        // A literal for an unrelated parameter won't fix the result's type argument.
        if (p.type.base() != result) continue;
        const a = stripParens(arg);
        if (a.kind != .int and a.kind != .float) continue;
        const example = Type.fromName(exampleType(a)) orelse continue;
        const t = for ([_]Type{ example, .i64, .u64, .f64 }) |candidate| {
            if (set.count() > 0 and !numeric.admits(set, candidate)) continue;
            if (a.kind == .float and !candidate.isFloat()) continue;
            if (a.kind == .int and candidate.isInt()) {
                const v: i128 = if (a.kind.int.negative) -@as(i128, a.kind.int.magnitude) else a.kind.int.magnitude;
                if (v < candidate.min() or v > candidate.max()) continue;
            }
            break candidate;
        } else continue;
        const all = c.src.text;
        return c.print("give one of its literals a type, as in `{s}{s}({s}){s}`", .{ all[e.start..arg.start], try c.tn(t), all[a.start..a.end], all[arg.end..e.end] });
    }
    return c.print("give an argument a concrete type that fixes `{s}` in `{s}`", .{ try c.tn(result), try c.text(e) });
}

/// Reports `own`, `g`, before a call of `name` that takes the value it is made on,
/// `object`, with `own`: the word belongs before that value, in parentheses, as the
/// function's declaration writes it, `(own draft).finish(io)`; before the call it reads as
/// taking the result.
fn ownCall(c: *Checker, g: *const ast.Expr, object: *const ast.Expr, name: []const u8) !void {
    c.ownership.own_call_reported = true;
    try c.judge(g);
    const x = c.source(object);
    const written = try c.print("{s}(own {s}){s}", .{ c.src.text[g.kind.give.start..object.start], x, c.src.text[object.end..g.end] });
    try c.reportEdit(g.start, "own-call", try c.print("`own` before a call reads as taking its result; `{s}` takes `{s}`, the value it is called on, with `own`, so the word stands before that value, in parentheses", .{ name, x }), .{ .start = g.start, .end = g.end, .text = written });
}

/// Whether `e` is `a ?? b`.
fn isDefault(e: *const ast.Expr) bool {
    return e.kind == .binary and e.kind.binary.op == .default;
}
