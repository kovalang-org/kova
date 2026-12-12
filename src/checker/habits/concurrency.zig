//! Concurrency habits: other languages' task groups, parallel loops, channels and mutexes.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const diag = @import("../../diag.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const mutexName = @import("../format.zig").mutexName;
const stripParens = @import("../helpers.zig").stripParens;
const isCancelCall = @import("time.zig").isCancelCall;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;
const ImportRow = @import("types.zig").ImportRow;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{ "TaskGroup", "TryTaskGroup", "WaitGroup", "waitgroup", "taskgroup", "ErrGroup", "TaskScope" }, .std_root = group_fix },
    .{ .names = &.{ "sync::WaitGroup", "errgroup::Group" }, .match = .written, .missing_module = group_fix },
    .{ .names = &.{ "ThreadPool", "EventLoop" }, .std_root = TypeFix.advice("a program builds no scheduler: tasks that wait run on `io`, a thread each, as in `taskgroup (io) {`; tasks that compute run on `cpu`, the pool reached by `let cpu = io.cpu()`") },
};
const group_fix = TypeFix.advice("tasks run in a block, which is no value: write `taskgroup (io) {`, and `spawn f(x)` inside it for each task, `try spawn f(x)` for one that may fail; a result goes to a place declared above the block, as `results->push(try spawn f(x))`");

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"std::concurrent"}, .fix = .{ .advice = "remove this line; " ++ concurrent_fix } },
};
const concurrent_fix = "there are no concurrent loops: a loop whose items each run on a task is a `for` that spawns, in a `taskgroup` block, as `taskgroup (cpu) { for x in xs { spawn f(x) } }`";

pub const call_rows = [_]habits.Row{
    // `g.wait_all(io)`, where `g` names nothing, and `tasks.cancel()` in a
    // block, as if the block were a value.
    .{ .qualifiers = &.{"*"}, .handler = waitAll },
    .{ .qualifiers = &.{"concurrent"}, .handler = concurrent },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = channel },
    .{ .handler = mutex },
    .{ .handler = thenMethod },
};

pub const value_rows = [_]habits.ValueRow{.{ .handler = then }};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{ "std::Channel<T>.new", "std::Sender<T>.send", "std::Receiver<T>.receive" }, .handler = channelArgs },
};

fn waitAll(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form != .dot or s.module != null) return false;
    if (!std.mem.eql(u8, s.name, "wait_all") and !(isCancelCall(s.name) and c.innerBlock() != null)) return false;
    try c.noWaitAll(s.e, null);
    return true;
}

fn concurrent(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.at, "unknown-module", try c.print("there is no module `{s}`", .{s.qualifier}), concurrent_fix);
    return true;
}

/// JS's `p.then(f)`, on a value of a type of no functions, or a `bool` (whose `then` is
/// Rust's); on another, `thenMethod`, after the type's own habits.
fn then(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (t == .bool or t.namedIndex() != null) return false;
    return thenCall(c, e);
}

/// JS's `p.then(f)`, on a value of a struct, an enum or a type of `std` that lacks `then`.
fn thenMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    return !m.on_type and try thenCall(c, m.e);
}

/// Reports `e`, `x.then(f)`, when it has one argument: a call returns when its result is
/// ready, so what follows it is the next line.
fn thenCall(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    const call = e.kind.method_call;
    if (!std.mem.eql(u8, call.name.text, "then") or call.args.len != 1) return false;
    try c.argAlone(call.args[0]);
    const object = stripParens(call.object);
    const x = c.source(object);
    const f = stripParens(call.args[0]);
    const message = try ast.noAwaitMessage(c.arena, ".then", x);
    const at_once = try ast.atOnceFix(c.arena, object, x);
    if (f.kind == .name and (c.findFn(f.kind.name) != null or c.findLocal(f.kind.name) != null)) {
        try c.reportEdit(call.name.start, "await", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ f.kind.name, x }), .note = try c.print("; {s}", .{at_once}) });
    } else {
        try c.report(call.name.start, "await", message, try c.print("write `let r = {s}`, then on the lines after it what the function does with `r`; {s}", .{ x, at_once }));
    }
    return true;
}

/// Reports `lock` at `at`, after `sep` on `object` in `e`, a guard another language's
/// lock gives, bound by an untyped `let` or `var` if one has `e` for its value.
fn noLock(c: *Checker, at: u32, sep: []const u8, object: *const ast.Expr, e: *const ast.Expr) habits.Error!void {
    const into: ?[]const u8 = if (c.statement.untyped_let) |l| (if (l.value == e) l.decl[std.mem.indexOfScalar(u8, l.decl, ' ').? + 1 ..] else null) else null;
    const words = try ast.noLock(c.arena, sep, c.source(stripParens(object)), into);
    try c.report(at, "lock-form", words.message, words.fix);
}

/// What `fieldWord` made of a field read.
pub const FieldWord = enum { none, object, err };

/// `e`, `x.await`, `x.lock` or `x.spawn`, of a value of type `t`: Rust's `.await`, a lock's
/// guard and a process's or a task's start, in words a field may have. Where `t` has a
/// member of the name the read is a field's, and `.none`; else it is reported, and read as
/// `x` (`.object`), as `.await` is, or as an error (`.err`). The parser reads each as a
/// field, so a field so named is declared and read as any other.
pub fn fieldWord(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!FieldWord {
    const f = e.kind.field;
    const word = std.meta.stringToEnum(enum { await, lock, spawn }, f.name.text) orelse return .none;
    if (hasMember(c, t, f.name.text)) return .none;
    const object = stripParens(f.object);
    const x = c.source(object);
    switch (word) {
        .await => {
            const fix = try c.print("remove `.await`; {s}", .{try ast.atOnceFix(c.arena, object, x)});
            try c.reportFix(f.name.start, "await", try ast.noAwaitMessage(c.arena, ".await", x), .{ .text = fix, .edit = try c.arena.dupe(diag.Piece, &.{.{ .start = f.object.end, .end = e.end, .text = "" }}) });
            return .object;
        },
        .lock => try noLock(c, f.name.start, ".", object, e),
        .spawn => {
            const spawn = try ast.noSpawn(c.arena, ".", x);
            try c.report(f.name.start, "spawn-form", spawn.message, spawn.fix);
        },
    }
    return .err;
}

/// Whether `t`, or what it holds as an optional, a result or a raw pointer, has a field, a
/// variant's field or an attached function named `name` (a function's read says to call
/// it). A C struct is taken to, so that its own lookup says what it has: a member reached
/// through one with no name, a macro of `c.h`.
fn hasMember(c: *Checker, t: Type, name: []const u8) bool {
    var u = t;
    while (true) {
        if (u.isUnion()) u = u.unionValue() else if (u.isOptional()) u = u.item() else if (c.table.list.pointee(u)) |p| u = p else break;
    }
    const s = u.namedIndex() orelse return false;
    const info = c.table.typeAt(s).*;
    return info.c_record != null or info.field(name) != null or info.variantWithField(name) != null or c.table.findAttached(s, name) != null;
}

fn channel(c: *Checker, m: habits.Method) habits.Error!bool {
    return c.channelHabit(m.name.start, m.s, m.object, m.name.text, m.on_type);
}

fn channelArgs(c: *Checker, a: habits.Args) habits.Error!bool {
    return c.channelArgCount(a.e, a.sig, a.args);
}

/// `m.unlock()`, `m.with(f)`, `m.read()`: a mutex's data is reached by `lock` alone.
fn mutex(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const mx = c.table.list.mutexOf(Type.ofNamed(m.s)) orelse return false;
    const name = m.name.text;
    const x = c.source(stripParens(m.object));
    // `m.lock()`, and `var g = m.lock()`, a guard, whose uses go in the `lock`'s block.
    if (std.mem.eql(u8, name, "lock")) {
        const arrow = if (m.e.kind == .method_call and m.e.kind.method_call.arrow) "->" else ".";
        try noLock(c, m.name.start, arrow, m.object, m.e);
        return true;
    }
    const fix = for ([_][]const u8{ "read", "rlock" }) |r| {
        if (std.mem.eql(u8, name, r)) break try c.print("write `lock {s} {{ … }}`: inside the block `{s}` is the data, read{s}", .{ x, x, if (mx.rw) " beside other tasks that read" else "" });
    } else for ([_][]const u8{"write"}) |w| {
        if (std.mem.eql(u8, name, w)) break try c.print("write `lock mut {s} {{ … }}`: inside the block `{s}` is the data, changed by one task alone", .{ x, x });
    } else try c.lockFix(m.object);
    try c.report(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: the data of a `{s}` is reached only by the `lock` statement, which unlocks as its block ends", .{ try c.named(c.table.typeAt(m.s).*), name, mutexName(mx) }), fix);
    return true;
}
