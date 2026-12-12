//! Locks across processes: other languages' ways to lock a file, as C's `flock(fd,
//! LOCK_EX)`, Go's `syscall.Flock`, Python's `fcntl.flock`, Rust's `file.lock()` and fs2's
//! `file.try_lock_exclusive()`, and to let one go, `lock.unlock()`, each answered with
//! `fs::Lock.open(path, io)`, held by a block, `hold try fs::Lock.open(path, io) { … }`
//! (design/effects.md, Effects).

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const diag = @import("../../diag.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{"Mutex"}, .bare = .{ .action = .{ .advice = "write `std::Mutex<T>`, a type of `std`" }, .needs_std = true } },
    .{ .names = &.{"ReadWriteMutex"}, .bare = .{ .action = .{ .advice = "write `std::ReadWriteMutex<T>`, a type of `std`" }, .needs_std = true } },
    .{ .names = &.{ "RwLock", "RWLock", "RWMutex", "RwMutex", "SharedMutex" }, .std_root = TypeFix.advice(rwlock_fix), .bare = .{ .action = .{ .advice = rwlock_fix }, .needs_std = true } },
};
const rwlock_fix = "write `std::ReadWriteMutex<T>`: inside `lock m { … }` any number of tasks read its data at once, and inside `lock mut m { … }` one task changes it alone";

pub const call_rows = [_]habits.Row{
    // C's `flock(fd, LOCK_EX)` and `lockf(fd, F_LOCK, 0)`, Go's `syscall.Flock(fd, …)`,
    // Python's `fcntl.flock(f, …)`, Windows' `LockFileEx`, Node's `lockfile.lock(path)`, and
    // a function of `std::fs` by one of their names, as `fs::flock(path, io)`.
    .{ .qualifiers = &.{ "", "*" }, .names = &file_names, .handler = lockCall },
    // fs2's and Rust's names, a mutex's too (C++'s `std::try_lock(a, b)`, `mu.try_lock()`):
    // only as a function of `std::fs`, as `fs::try_lock(path, io)`.
    .{ .module = "std::fs", .names = &shared_names, .handler = lockCall },
    .{ .qualifiers = &.{ "lockfile", "proper_lockfile", "filelock", "portalocker" }, .names = &.{ "lock", "lockSync", "acquire" }, .handler = lockCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = lockMethod },
};

/// Other languages' names for locking a file, and no mutex.
const file_names = [_][]const u8{ "flock", "Flock", "lockf", "LockFile", "LockFileEx", "lock_file", "lockFile" };

/// Other languages' names for locking a file that name a mutex's lock too.
const shared_names = [_][]const u8{ "try_lock", "lock_exclusive", "try_lock_exclusive", "lock_shared", "try_lock_shared", "is_locked", "isLocked" };

/// Every name above.
const names = file_names ++ shared_names;

/// What `fs::Lock` does, after the error's start.
const what = "a file is locked across processes by its path, `fs::Lock.open(path, io)`, which waits for the lock and holds it until it is dropped";

/// Whether a call by `name`, given `texts`, asks for a try that gives up at once: Rust's
/// `try_lock`, C's `LOCK_NB`, Python's `fcntl.LOCK_NB`, a `nonblocking` open, or a question
/// whether another holds it, as `is_locked`.
fn tries(name: []const u8, texts: []const []const u8) bool {
    if (std.mem.startsWith(u8, name, "try") or std.mem.startsWith(u8, name, "Try")) return true;
    if (asks(name) or std.ascii.findIgnoreCase(name, "nonblock") != null or std.ascii.findIgnoreCase(name, "non_block") != null) return true;
    for (texts) |x| if (std.mem.indexOf(u8, x, "LOCK_NB") != null or std.mem.indexOf(u8, x, "F_TLOCK") != null) return true;
    return false;
}

/// Whether `name` asks whether a lock is held, as `is_locked`, `isLocked` or `locked`.
fn asks(name: []const u8) bool {
    return isOneOf(name, &.{ "locked", "is_locked", "isLocked", "is_free", "isFree", "is_held", "isHeld", "held" });
}

/// The capability among `texts` of `types`, and the first `String`, a path, where they are.
const Given = struct { path: ?[]const u8 = null, io: ?[]const u8 = null };

fn given(c: *Checker, texts: []const []const u8, types: []const Type) Given {
    var g: Given = .{};
    for (texts, types) |x, t| {
        if (g.io == null and c.table.list.capability(t) == .io) g.io = x;
        if (g.path == null and t == .string) g.path = x;
    }
    return g;
}

/// The open that `fix` writes: through `x`, or through it narrowed to one try.
fn openText(c: *Checker, p: []const u8, x: []const u8, once: bool) ![]const u8 {
    if (once) return c.print("fs::Lock.open({s}, {s}.within(0s))", .{ p, x });
    return c.print("fs::Lock.open({s}, {s})", .{ p, x });
}

/// The fix for `e`, a call that locks a file, given what it was given, `g`, `once` for one
/// that tries once: with the path, the open in its place, or where the call is alone on its
/// line, held by a block, in words, as it spans lines; without the path, words.
fn fix(c: *Checker, e: *const ast.Expr, g: Given, once: bool) !Checker.Fix {
    const x = g.io orelse "io";
    const p = g.path orelse {
        const import_fs = try c.file.importIt(c.arena, c.file.modules.find("std::fs").?);
        if (once) return .{ .text = try c.print("open the lock by the file's path, through `{s}` narrowed to one try, and hold it by a block around the lines that need it: `hold try fs::Lock.open(path, {s}.within(0s)) {{ … }}`, which fails with `TimedOut` while another holds it, and lets go at its `}}`{s}", .{ x, x, import_fs }) };
        return .{ .text = try c.print("open the lock by the file's path, and hold it by a block around the lines that need it: `hold try fs::Lock.open(path, {s}) {{ … }}`, which waits for it, and lets go at its `}}`{s}", .{ x, import_fs }) };
    };
    const open = try openText(c, p, x, once);
    // The test of an `if`, as `if fs::is_locked(p, io) {`: the open is the test.
    if (once and inCondition(c, e)) {
        const y = try c.freshName();
        return .{ .text = try c.print("whether another holds the lock shows at its open through `{s}.within(0s)`, which fails with `std::IoError.TimedOut` then: bind it and test its error, `let {s} = {s}`, `if {s}.error != null {{ … }}`, with the lines that run while another holds it, in a block that leaves, then hold it on the line after the test, `hold own {s} {{ … }}`, around the lines that run while it is held", .{ x, y, open, y, y }) };
    }
    if (c.statement.alone) |a| {
        const whole = stripParens(a.e);
        const call = if (whole.kind == .@"try") stripParens(whole.kind.@"try") else whole;
        if (!a.ret and call == e) return c.fixOf(.{ .start = a.e.start, .end = a.e.end, .text = try c.print("hold try {s} {{ … }}", .{open}), .import = "std::fs", .io = g.io == null, .fails = true, .lead = "hold it by a block around the lines that need it: ", .note = ", which lets go at its `}`" });
    }
    // The value of a `let`, which would hold it unheld: held by a block in its place.
    if (c.statement.untyped_let) |u| {
        const v = stripParens(u.value);
        if (v == e or (v.kind == .@"try" and stripParens(v.kind.@"try") == e)) return c.fixOf(.{ .start = u.span[0], .end = u.span[1], .text = try c.print("hold try {s} {{ … }}", .{open}), .import = "std::fs", .io = g.io == null, .fails = true, .lead = "hold it by a block around the lines that need it, in place of the `let`: ", .note = ", which lets go at its `}`" });
    }
    return c.fixOf(.{ .start = e.start, .end = e.end, .text = open, .import = "std::fs", .io = g.io == null });
}

/// Whether `e` is the test of the `if` being checked, or that test negated.
fn inCondition(c: *Checker, e: *const ast.Expr) bool {
    const s = c.statement.current orelse return false;
    if (s != .expr or s.expr.kind != .@"if") return false;
    var cond = stripParens(s.expr.kind.@"if".branches[0].cond);
    if (cond.kind == .unary and cond.kind.unary.op == .not) cond = stripParens(cond.kind.unary.operand);
    return cond == e;
}

/// The texts and types of `args`, each checked but a flag of another language's, as
/// `LOCK_EX` or `lockf`'s `F_TLOCK`, which the fix leaves out: an error that it names
/// nothing would be noise.
fn argsBut(c: *Checker, args: []const *ast.Expr) !struct { texts: []const []const u8, types: []const Type } {
    const texts = try c.arena.alloc([]const u8, args.len);
    const types = try c.arena.alloc(Type, args.len);
    for (args, texts, types) |arg, *x, *t| {
        x.* = c.source(arg);
        t.* = .err;
        if (std.mem.indexOf(u8, x.*, "LOCK_") != null or std.mem.indexOf(u8, x.*, "F_LOCK") != null or std.mem.indexOf(u8, x.*, "F_TLOCK") != null) continue;
        const one = try c.argsAlone(&.{arg});
        x.* = one.texts[0];
        t.* = one.types[0];
    }
    return .{ .texts = texts, .types = types };
}

/// `flock(fd, LOCK_EX)` and its kin, `s`.
fn lockCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try argsBut(c, s.args);
    const once = tries(s.name, a.texts);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), what }), try fix(c, s.e, given(c, a.texts, a.types), once));
    return true;
}

/// `f.lock()`, `f.try_lock_exclusive()` and `f.unlock()` on a file, Rust's and fs2's; on an
/// `fs::Lock`, `l.unlock()` and its kin; and `fs::Lock.try_open(path, io)`, a function the
/// type lacks.
fn lockMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    const name = m.name.text;
    const x = c.source(stripParens(m.object));
    // A let-go on a value held only for its drop, as an `fs::Lock`: the `}` of its `hold`.
    if (!m.on_type and c.heldOnly(Type.ofNamed(m.s)) and isOneOf(name, &.{ "unlock", "release", "close", "drop", "free", "unlock_file" })) {
        const lock = std.mem.eql(u8, info.name, "fs::Lock");
        const held = if (lock) "an `fs::Lock`" else try c.print("{f}", .{diag.an(try c.tn(Type.ofNamed(m.s)))});
        try c.report(m.name.start, "close", try c.print("there is no `{s}.{s}()`: {s} is held by a block, and let go at its `}}` and on every other way out", .{ x, name, held }), try c.print("remove the call, and hold {s} by a block around the lines that need it: `{s}", .{ if (lock) "the lock" else "it", try c.holdOf(x, if (lock) "hold try fs::Lock.open(path, io) { … }`" else "hold try … { … }`") }));
        // The writer meant to let it go here: it isn't dropped unheld too.
        if (c.findLocal(x)) |i| c.locals.items[i].moves += 1;
        return true;
    }
    if (!info.src.in_std) return false;
    if (std.mem.eql(u8, info.name, "fs::Lock")) {
        const a = try c.argsAlone(m.args);
        if (m.on_type) {
            try c.reportFix(m.name.start, "unknown-function", try c.print("`fs::Lock` has no function `{s}`: a lock is opened with `fs::Lock.open(path, io)`, which waits as long as `io` lets it", .{name}), try fix(c, m.e, given(c, a.texts, a.types), tries(name, a.texts)));
            return true;
        }
        // A question whether it is held: the lock in hand is; another's shows at its open.
        if (asks(name)) {
            try c.report(m.name.start, "unknown-function", try c.print("`fs::Lock` has no function `{s}`: an `fs::Lock` is held from its open to the `}}` of its `hold`, and whether another holds it shows at the open: through `io.within(0s)`, it fails with `std::IoError.TimedOut` then", .{name}), "remove the call: the lines in the block of its `hold` run while it is held; to choose what runs where another holds it, open it through `io.within(0s)` and test the open's error before the `hold`");
            return true;
        }
        if (isOneOf(name, &.{ "lock", "try_lock", "acquire", "lock_exclusive", "try_lock_exclusive" })) {
            try c.report(m.name.start, "unknown-function", try c.print("`fs::Lock` has no function `{s}`: `fs::Lock.open(path, io)` gives the lock held, and a try is that open through `io.within(0s)`", .{name}), "remove the call: the lock is held from its open, by the block of its `hold`");
            return true;
        }
        return false;
    }
    if (m.on_type or !(std.mem.eql(u8, info.name, "fs::FileReader") or std.mem.eql(u8, info.name, "fs::FileWriter"))) return false;
    if (std.mem.eql(u8, name, "unlock")) {
        try c.report(m.name.start, "unknown-function", try c.print("`{s}` has no function `unlock`: a lock across processes is an `fs::Lock` of its own, held by a block and let go at its `}}`", .{info.name}), "remove the call; hold the lock by a block around the lines that need it: `hold try fs::Lock.open(path, io) { … }`");
        return true;
    }
    if (!isOneOf(name, &.{ "lock", "flock" }) and !isOneOf(name, &names)) return false;
    const a = try argsBut(c, m.args);
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: a lock across processes is a value of its own, opened by the file's path, `fs::Lock.open(path, io)`, which waits for the lock and holds it until it is dropped", .{ info.name, name }), try fix(c, m.e, given(c, a.texts, a.types), tries(name, a.texts)));
    return true;
}
