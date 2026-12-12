//! Habits: another language's spelling, as `os.Exit(1)`, `http.get(url)` or `xs.size()`, caught
//! where the checker finds nothing by that name and answered with what this language writes.
//! The checker builds the shape of what is written and calls a hook; the hook walks the rows of
//! each domain's table in order, and the first handler that reports wins. A domain's rows and
//! handlers are in `habits/<domain>.zig`.
//!
//! A habit is added in its domain's file, with no edit here or in the checker: a handler that
//! reports it, or returns false to let the next row try, and a row naming it in the table of
//! the hook it belongs to, `call_rows`, `method_rows`, `value_rows` or `args_rows`. A new
//! domain's file adds its tables to the lists below. A row of `call_rows` names what is
//! written, not the form it is written in: the row of `exit` catches `exit(1)`, `os.Exit(1)`
//! and `std::process::exit(1)`; a handler tells the forms apart only where the habit is the
//! form, as Go's `time.Sleep`, a module's function written with `.`.
//!
//! The hooks:
//! - `call`: a call that names no function: `exit(1)`; `os.Exit(1)`, on a name that is no
//!   local; `os::exit(1)`, on a name that is no module; `fs::read(path)`, of a module without it.
//! - `method`: a function a type lacks, called on the type or on a value of it: `xs.size()`.
//! - `value`: a function called on a value, which its type lacks, before the type's own are
//!   looked up: `n.wrapping_add(1)`, `io.sleep(d)`, `a.swap(b)`; a row marked `found` sees
//!   one the type has too, as `h.digest("hex")`.
//! - `args`: a call of a function of `std` given what another language passes it:
//!   `std::Stop.on(io)`.
//!
//! A call that names a function, as `T.name(…)` of a struct or an enum with a function
//! `name` the call reaches, or `x.name(…)` on a value of one, reaches neither `call` nor
//! `value` but its `found` rows: a correct program's calls pay one lookup for them.
//!
//! A habit that is the shape of a statement, not a call, has no hook: its function is called
//! where the checker checks that statement, as `strings.padLoop` from a range loop.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const stripParens = @import("helpers.zig").stripParens;
const Signature = @import("tables.zig").Signature;
const lastName = @import("tables.zig").lastName;
pub const byte_order = @import("habits/byte_order.zig");
const basics = @import("habits/basics.zig");
const checksum = @import("habits/checksum.zig");
const concurrency = @import("habits/concurrency.zig");
const containers = @import("habits/containers.zig");
const crypto = @import("habits/crypto.zig");
pub const encodings = @import("habits/encodings.zig");
pub const flags = @import("habits/flags.zig");
const formats = @import("habits/formats.zig");
const io = @import("habits/io.zig");
const locks = @import("habits/locks.zig");
pub const math = @import("habits/math.zig");
const net = @import("habits/net.zig");
pub const parse_radix = @import("habits/parse_radix.zig");
pub const paths = @import("habits/paths.zig");
const pointers = @import("habits/pointers.zig");
const process = @import("habits/process.zig");
const reductions = @import("habits/reductions.zig");
const simd = @import("habits/simd.zig");
const strings = @import("habits/strings.zig");
const time = @import("habits/time.zig");
const tls = @import("habits/tls.zig");
const tty = @import("habits/tty.zig");
pub const utf8 = @import("habits/utf8.zig");

pub const Error = error{OutOfMemory};

/// A call as written, which names no function: `name(args)`, `qualifier.name(args)` or
/// `qualifier::name(args)`.
pub const Shape = struct {
    form: Form,
    /// What the name is qualified by, as written: `os` of `os.Exit(1)`, `std::process` of
    /// `std::process::exit(1)`, `std.crypto.random` of `std.crypto.random.int(u64)`; empty
    /// for a bare call.
    qualifier: []const u8,
    name: []const u8,
    args: []const *ast.Expr,
    e: *const ast.Expr,
    /// Where the call starts, and its name.
    at: u32,
    name_at: u32,
    /// The module the qualifier names, if any; `call` finds it.
    module: ?u32,
    /// Context for a fix that would give a different kind of result, if known.
    want: ?Type = null,

    pub const Form = enum { bare, dot, path };

    /// `name(args)`, `e`, where no local or function has the name.
    pub fn bare(e: *const ast.Expr) Shape {
        const x = e.kind.call;
        return .{ .form = .bare, .qualifier = "", .name = x.callee.text, .args = x.args, .e = e, .at = x.callee.start, .name_at = x.callee.start, .module = null };
    }

    /// `q.name(args)`, `e`, where `q` is a name that is no local, or names joined by `.`
    /// whose first is neither a local nor a type, as `std.crypto.random`; null for another.
    pub fn dot(c: *Checker, e: *const ast.Expr) ?Shape {
        const x = e.kind.method_call;
        const object = stripParens(x.object);
        var root = object;
        while (root.kind == .field) root = stripParens(root.kind.field.object);
        // A local, a constant or a function is a value: `.` after it calls on the value.
        if (root.kind != .name or c.findLocal(root.kind.name) != null or c.findConst(root.kind.name) != null or c.findFn(root.kind.name) != null) return null;
        if (root != object and c.namesType(root.kind.name)) return null;
        const q = if (root == object) object.kind.name else c.source(object);
        return .{ .form = .dot, .qualifier = q, .name = x.name.text, .args = x.args, .e = e, .at = e.start, .name_at = x.name.start, .module = null };
    }

    /// `q::name(args)`, `e`, where `q` names module `m`, which has no function `name`, or,
    /// with `m` null, no module.
    pub fn path(e: *const ast.Expr, m: ?u32) Shape {
        const x = e.kind.path_call;
        return .{ .form = .path, .qualifier = x.module.text, .name = x.name.text, .args = x.args, .e = e, .at = x.module.start, .name_at = x.name.start, .module = m };
    }

    /// The call as written, for a message: `exit`, `os.Exit`, `std::process::exit`.
    pub fn what(s: Shape, c: *Checker) Error![]const u8 {
        return switch (s.form) {
            .bare => s.name,
            .dot => c.print("{s}.{s}", .{ s.qualifier, s.name }),
            .path => c.print("{s}::{s}", .{ s.qualifier, s.name }),
        };
    }

    /// The start of an error that what the call names doesn't exist: "there is no function
    /// `f`" of a bare call, "`std::fs` has no function `f`" of a module's, else "there is no
    /// `q.f`".
    pub fn missing(s: Shape, c: *Checker) Error![]const u8 {
        if (s.form == .bare) return c.print("there is no function `{s}`", .{s.name});
        const m = s.module orelse return c.print("there is no `{s}`", .{try s.what(c)});
        return c.print("`{s}` has no function `{s}`", .{ c.file.modules.path(m), s.name });
    }

    /// Where the error `missing` starts points: at the name of a module's function, else
    /// at the call.
    pub fn missingAt(s: Shape) u32 {
        return if (s.module != null) s.name_at else s.at;
    }

    /// The fix that writes `text` in place of the call.
    pub fn edit(s: Shape, text: []const u8) Checker.Edit {
        return .of(s.e, text);
    }

    /// The fix that writes `before`, the code of `kept` as it is and `after` in place of the
    /// call (see `Checker.Edit.around`).
    pub fn around(s: Shape, before: []const u8, kept: *const ast.Expr, after: []const u8) Checker.Edit {
        return .around(s.e, before, kept, after);
    }
};

/// A row of `call`: which calls it catches, and the handler that reports them, or returns
/// false to let the next row try.
pub const Row = struct {
    /// The qualifiers caught, each a last name, as `process` catches `std::process::exit(1)`:
    /// `""` a bare call, `"*"` any qualifier but names joined by `.`, of a module that hasn't
    /// the name or of none. A last name is another language's module, so it skips the
    /// program's own module of that name: `rand::roll()` of a module `app::rand`.
    qualifiers: []const []const u8 = &.{},
    /// A module of `std` whose name is caught instead, by its path: `std::fs` catches
    /// `fs::read(path)` of the module, `fs.read(path)` and an `fs` that names no module.
    module: ?[]const u8 = null,
    /// The names caught, each compared as written, or with `loose` ignoring case and `_` (a
    /// loose name is written in lower case); none: every name.
    names: []const []const u8 = &.{},
    loose: bool = false,
    /// Catches a qualifier that names a type, as `std::Stop`; any other row skips one, but
    /// for `T::name(…)`, which gets the error of a type followed by `::`.
    on_types: bool = false,
    handler: *const fn (*Checker, Shape) Error!bool,

    /// `has`: the module the qualifier names has the name, as in `time.now(io)`, which only
    /// the module's rows catch.
    fn catches(row: Row, c: *Checker, s: Shape, has: bool) bool {
        if (row.module) |p| {
            if (s.module) |m| return std.mem.eql(u8, c.file.modules.path(m), p);
            return s.qualifier.len > 0 and std.mem.eql(u8, lastName(s.qualifier), lastName(p));
        }
        if (has) return false;
        const last = lastName(s.qualifier);
        // Names joined by `.`, as `std.crypto.random`, are caught only as written.
        const dotted = std.mem.indexOfScalar(u8, s.qualifier, '.') != null;
        const own = if (s.module) |m| m >= c.file.modules.user else false;
        for (row.qualifiers) |q| {
            if (s.qualifier.len > 0 and !dotted and std.mem.eql(u8, q, "*")) return true;
            if ((q.len > 0) == (s.qualifier.len > 0) and !own and std.mem.eql(u8, q, last)) return true;
        }
        return false;
    }
};

/// The rows of `call`, by domain.
const call_rows = byte_order.call_rows ++ reductions.call_rows ++ math.call_rows ++ simd.call_rows ++ process.call_rows ++ tty.call_rows ++ utf8.call_rows ++ strings.call_rows ++ formats.call_rows ++ paths.call_rows ++ paths.disk_call_rows ++ locks.call_rows ++ concurrency.call_rows ++ time.call_rows ++ encodings.call_rows ++ checksum.call_rows ++ crypto.call_rows ++ io.call_rows ++ flags.call_rows ++ net.call_rows ++ tls.call_rows ++ pointers.call_rows ++ containers.call_rows ++ parse_radix.call_rows ++ basics.call_rows;

/// The rows of `call_rows` that may catch a call's name, by name: `every` row that names
/// none, and those that name it, `exact`ly or, of a `loose` row, in its loose form (see
/// `looseForm`). `call` tries them in their order.
const call_index = index: {
    @setEvalBranchQuota(1_000_000);
    const Rows = std.bit_set.StaticBitSet(call_rows.len);
    var every: Rows = .empty;
    var longest = 0;
    var exact: []const struct { []const u8, Rows } = &.{};
    var loose: []const struct { []const u8, Rows } = &.{};
    for (call_rows, 0..) |row, i| {
        if (row.names.len == 0) every.set(i);
        for (row.names) |n| {
            if (row.loose) longest = @max(longest, n.len);
            const list = if (row.loose) &loose else &exact;
            const at = for (list.*, 0..) |e, k| {
                if (std.mem.eql(u8, e[0], n)) break k;
            } else at: {
                list.* = list.* ++ .{.{ n, Rows.empty }};
                break :at list.len - 1;
            };
            var with = list.*[0..list.len].*;
            with[at][1].set(i);
            list.* = &with;
        }
    }
    break :index .{
        .every = every,
        .longest = longest,
        .exact = std.StaticStringMap(Rows).initComptime(exact),
        .loose = std.StaticStringMap(Rows).initComptime(loose),
    };
};

/// `name` without `_`, in lower case, as a loose row's names are written, in `buf`: null
/// where it is longer than any of them.
fn looseForm(name: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    for (name) |ch| if (ch != '_') {
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(ch);
        n += 1;
    };
    return buf[0..n];
}

/// Reports `shape`, a call that names no function, when it is a habit. Returns whether it
/// did; its arguments are checked then.
pub fn call(c: *Checker, shape: Shape) Error!bool {
    const n = c.diags.items.items.len;
    var s = shape;
    if (s.module == null and s.qualifier.len > 0) s.module = c.file.lookup(s.qualifier);
    // A module only `std` calls is nothing a program's `os.Setenv(k, v)` names: another
    // language's, so its error never names `std::os`.
    if (s.module) |m| if (s.form == .dot and !c.src.in_std and c.file.modules.stdOnly(m)) {
        s.module = null;
    };
    const typed = s.qualifier.len > 0 and s.module == null and namesType(c, s.qualifier);
    const has = if (s.module) |m| c.moduleFn(m, s.name) != null else false;
    var rows = call_index.every;
    if (call_index.exact.get(s.name)) |r| rows.setUnion(r);
    var buf: [call_index.longest]u8 = undefined;
    if (looseForm(s.name, &buf)) |l| if (call_index.loose.get(l)) |r| rows.setUnion(r);
    var it = rows.iterator(.{});
    // A row that skips a type, caught for `T::name(…)`: unless a row for types reports it,
    // it gets the error of a type followed by `::`.
    var type_path = false;
    while (it.next()) |i| {
        const row = call_rows[i];
        if (!row.catches(c, s, has)) continue;
        if (typed and !row.on_types) {
            type_path = type_path or s.form == .path;
            continue;
        }
        if (try row.handler(c, s)) return handled(c, n);
    }
    if (!type_path) return false;
    // `File::open(path)` where `File` is a type.
    try @import("calls.zig").typePath(c, s.e);
    return handled(c, n);
}

/// The names in lower case that a row of `call` catches before a `.`, each another
/// language's module, as `os`, `fmt` and the `sys` of `sys.stdout`: a name written before
/// `.` that names nothing here is one of them, not a value not yet declared.
const foreign_modules = names: {
    @setEvalBranchQuota(100_000);
    var found: []const struct { []const u8 } = &.{};
    for (call_rows) |row| for (row.qualifiers) |q| {
        const first = q[0 .. std.mem.indexOfAny(u8, q, ".:") orelse q.len];
        if (first.len == 0 or !std.ascii.isLower(first[0]) or std.mem.eql(u8, first, "std")) continue;
        for (found) |f| {
            if (std.mem.eql(u8, f[0], first)) break;
        } else found = found ++ .{.{first}};
    };
    break :names std.StaticStringMap(void).initComptime(found);
};

/// Reports `name`, at `offset`, which names nothing here, read before a `.` as a value or a
/// module is: another language's module, or a module of `std` this file doesn't import.
/// Returns whether it did; a value not yet declared is left to the caller.
pub fn receiver(c: *Checker, offset: u32, name: []const u8) Error!bool {
    const missing = try c.print("there is no `{s}` here", .{name});
    if (process.receiverWhere(name)) |w| {
        try c.report(offset, "unknown-name", try c.print("{s}: {s}", .{ missing, w[0] }), w[1]);
        return true;
    }
    if (c.file.lookup(name)) |m| if (!c.file.modules.stdOnly(m)) {
        if (m >= c.file.modules.user or c.file.imported(m)) return false;
        const path = c.file.modules.path(m);
        try c.report(offset, "unknown-name", try c.print("{s}: `{s}` is a module, which this file doesn't import, and a module's names are written after `::`, not `.`", .{ missing, path }), try c.print("write `import {s}` at the top of the file and `{s}::` before the name; `kova doc {s}` lists its names", .{ path, c.file.modules.last(m), path }));
        return true;
    };
    if (!foreign_modules.has(name) or Type.fromName(name) != null) return false;
    try c.report(offset, "unknown-name", try c.print("{s}: `{s}` is another language's module, and no module of `std` has its name", .{ missing, name }), "find the module of `std` that does it with `kova doc --search WORD`, import it, as `import std::fs`, and write its names after `::`, as `fs::cwd(io)`");
    return true;
}

/// The name `e` is, where it names no local, constant or function, nor a module of this
/// program: another language's module, as `os`.
pub fn foreignRoot(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    const x = stripParens(e);
    if (x.kind != .name) return null;
    const q = x.kind.name;
    if (c.findLocal(q) != null or c.findConst(q) != null or c.findFn(q) != null) return null;
    if (c.file.lookup(q)) |m| if (m >= c.file.modules.user) return null;
    return q;
}

/// Whether `name` is a type's, declared or built in, as `String` or `u32`.
fn namesType(c: *Checker, name: []const u8) bool {
    return c.namesType(name) or Type.fromName(name) != null or std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "std::String");
}

/// A function `name` that type `s`, a struct, an enum or a type of `std`, lacks, called on
/// `object`, a value of it, or with `on_type` on the type, in the call `e`.
pub const Method = struct {
    e: *const ast.Expr,
    s: u32,
    object: *const ast.Expr,
    name: ast.Name,
    args: []const *ast.Expr,
    on_type: bool,

    /// The fix that writes `text` in place of the call.
    pub fn edit(m: Method, text: []const u8) Checker.Edit {
        return .of(m.e, text);
    }
};

/// A row of `method`.
pub const MethodRow = struct {
    handler: *const fn (*Checker, Method) Error!bool,
    /// Skipped where the name is a field of the type, which gets the error of a field called
    /// as a function; false for a habit that names a field on purpose, as `response.body()`.
    unless_field: bool = true,
};

/// The rows of `method`, by domain.
const method_rows = math.method_rows ++ paths.method_rows ++ locks.method_rows ++ time.method_rows ++ io.method_rows ++ process.method_rows ++ tty.method_rows ++ flags.method_rows ++ net.method_rows ++ tls.method_rows ++ crypto.method_rows ++ containers.method_rows ++ concurrency.method_rows ++ basics.method_rows;

/// Reports `m`, a function its type lacks, when it is a habit. Returns whether it did.
pub fn method(c: *Checker, m: Method) Error!bool {
    const info = c.table.typeAt(m.s).*;
    const field = if (info.field(m.name.text)) |k| !c.hidden(m.s) or info.fields[k].public else false;
    const n = c.diags.items.items.len;
    for (method_rows) |row| {
        if (field and row.unless_field) continue;
        if (try row.handler(c, m)) return handled(c, n);
    }
    return false;
}

/// A row of `value`.
pub const ValueRow = struct {
    /// Reports `x.name(args)`, `e`, on a value of type `t`, which lacks `name`, or returns
    /// false.
    handler: *const fn (c: *Checker, e: *const ast.Expr, t: Type) Error!bool,
    /// Tried also where the type has a function `name` the call reaches: a habit written
    /// with one, given what another language passes it, as Node's `h.digest("hex")`.
    found: bool = false,
};

const value_rows = math.value_rows ++ byte_order.value_rows ++ paths.value_rows ++ paths.disk_value_rows ++ encodings.value_rows ++ utf8.value_rows ++ strings.value_rows ++ formats.value_rows ++ io.value_rows ++ pointers.value_rows ++ concurrency.value_rows ++ containers.value_rows ++ basics.value_rows;

/// The rows of `value` marked `found`, in their order.
const found_value_rows = rows: {
    var found: []const ValueRow = &.{};
    for (value_rows) |row| if (row.found) {
        found = found ++ .{row};
    };
    break :rows found[0..found.len].*;
};

/// Reports `e`, `x.name(args)` on a value of type `t`, when it is a habit. Returns whether it
/// did. `found`: `t` has a function by the name that the call reaches, so only the rows
/// marked `found` are tried; a correct call pays for no other.
pub fn value(c: *Checker, e: *const ast.Expr, t: Type, found: bool) Error!bool {
    const rows: []const ValueRow = if (found) &found_value_rows else value_rows;
    const n = c.diags.items.items.len;
    for (rows) |row| if (try row.handler(c, e, t)) return handled(c, n);
    return false;
}

/// True, for a habit reported since there were `n` diagnostics: its fix writes the call
/// in this language, a slice in it as `Checker.text` writes Go's `b[i:]`, so that slice's
/// own error (`slice-colon`), from an argument a handler checked, is left out, where an
/// error of the habit's stays.
fn handled(c: *Checker, n: usize) bool {
    const items = c.diags.items.items;
    for (items[n..]) |d| {
        if (!d.warning and !std.mem.eql(u8, d.name, "slice-colon")) break;
    } else return true;
    var k = n;
    for (items[n..]) |d| if (!std.mem.eql(u8, d.name, "slice-colon")) {
        items[k] = d;
        k += 1;
    };
    c.diags.items.shrinkRetainingCapacity(k);
    return true;
}

/// A call `e` of `sig`, a function of `std`, given `args`, not counting what it is called on,
/// `receiver`, checked (null for a call on no value).
pub const Args = struct {
    e: *const ast.Expr,
    sig: Signature,
    args: []const *ast.Expr,
    receiver: ?*C.Expr,
};

/// A row of `args`: the functions of `std` it catches, by name, as `std::Stop.on`.
pub const ArgsRow = struct {
    functions: []const []const u8,
    handler: *const fn (*Checker, Args) Error!bool,
};

const args_rows = math.args_rows ++ strings.args_rows ++ paths.args_rows ++ time.args_rows ++ io.args_rows ++ process.args_rows ++ net.args_rows ++ concurrency.args_rows ++ containers.args_rows ++ crypto.args_rows ++ encodings.args_rows;

/// Reports `a`, a call of a function of `std` given what another language passes it.
/// Returns whether it did; its arguments are checked then.
pub fn args(c: *Checker, a: Args) Error!bool {
    if (!a.sig.src.in_std) return false;
    const n = c.diags.items.items.len;
    for (args_rows) |row| for (row.functions) |f| if (std.mem.eql(u8, f, a.sig.name)) {
        if (try row.handler(c, a)) return handled(c, n);
    };
    return false;
}

/// A habit attached to the use of a resolved `std` iterator, not to its lowering.
pub const IteratorRow = struct {
    module: []const u8,
    function: []const u8,
    value: *const fn (*Checker, u32, Signature, []const u8, []const *ast.Expr) Error!void,
};

const iterator_rows = utf8.iterator_rows;

fn iteratorRow(sig: Signature) ?IteratorRow {
    if (!sig.src.in_std) return null;
    for (iterator_rows) |row| if (sig.owner == null and std.mem.eql(u8, sig.src.module, row.module) and std.mem.eql(u8, sig.short, row.function)) return row;
    return null;
}

pub fn iteratorValue(c: *Checker, at: u32, sig: Signature, text: []const u8, args_: []const *ast.Expr) Error!bool {
    const row = iteratorRow(sig) orelse return false;
    try row.value(c, at, sig, text, args_);
    return true;
}

/// `a` equals `b`, a word in lower case, ignoring case and `_`.
pub fn eqlLoose(a: []const u8, b: []const u8) bool {
    var n: usize = 0;
    for (a) |ch| if (ch != '_') {
        if (n == b.len or std.ascii.toLower(ch) != b[n]) return false;
        n += 1;
    };
    return n == b.len;
}

/// Whether `name` equals one of `words`, each in lower case, ignoring case and `_`.
pub fn isOneOfLoose(name: []const u8, words: []const []const u8) bool {
    for (words) |w| if (eqlLoose(name, w)) return true;
    return false;
}
