//! Raw pointers (design/memory.md, Raw pointers; design/c-abi.md, A C handle): the `std::ptr`
//! intrinsics every source calls, each the mark of its own line; the three mistakes with an address (`ptr::of` of a buffer
//! where its first item's address is wanted, a borrow by a raw `Ptr<T>` parameter, the address of
//! a local returned); a handle's pointer given where what it points to may change, a change
//! of the handle (`changes`); an `AnyPtr` where another pointer is wanted
//! (`voidBack`); and the forms other languages write to follow a pointer, `*p`, `p.*`,
//! `p.add(i)`, `p[i]`, `p + i`. `ptr::copy` is `ptr_copy.zig`'s. The functions only `std`'s
//! own source calls, its lowest layer, are `calls.zig`'s `ptrCall`; a package that calls one
//! is told so here.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const habits = @import("habits.zig");
const stripParens = @import("helpers.zig").stripParens;
const Modules = @import("tables.zig").Modules;
const How = @import("views.zig").How;
const handlePointer = @import("helpers.zig").handlePointer;
const ptr_copy = @import("ptr_copy.zig");
const holdsPointer = @import("helpers.zig").holdsPointer;

/// What `Checker` holds about raw pointers: `c.pointers`.
pub const CheckerState = struct {
    /// The binding whose initializer is being checked. Only its root can be a cast.
    initializer: ?Initializer = null,

    /// The expressions being checked where a handle's pointer field may stand, used where it
    /// lies: an operand of a comparison, an argument of a `ptr::` call, a place
    /// `std` borrows, the value a field or an item is read from (see `inPlace`).
    in_place: std.ArrayList(*const ast.Expr) = .empty,
    /// The arguments being checked that a function of the program's borrows or takes with
    /// `mut`: an `indirect` field of a `c::` type borrowed so passes its address (see `wholeRead`).
    borrowed: std.ArrayList(*const ast.Expr) = .empty,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .initializer = .unchanged,
        .in_place = .unchanged, // each setter takes off what it adds
        .borrowed = .unchanged, // as `in_place`
    };
};

pub const Initializer = struct {
    local: ast.Local,
    declared: ?Type,
};

pub fn initializer(c: *Checker, l: ast.Local, declared: ?Type, sink: @import("moves.zig").Sink) !*C.Expr {
    const outer = c.pointers.initializer;
    c.pointers.initializer = .{ .local = l, .declared = declared };
    defer c.pointers.initializer = outer;
    return c.moveResult(l.value.?, declared, sink);
}

/// Checks `e` with `c.expr`, wanting `want`, where a handle's pointer field is used in place.
pub fn exprInPlace(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    try c.pointers.in_place.append(c.arena, stripParens(e));
    defer _ = c.pointers.in_place.pop();
    return c.expr(e, want);
}

/// Marks `e` as a place where a handle's pointer field is used in place, until `leave`.
pub fn enter(c: *Checker, e: *const ast.Expr) !void {
    try c.pointers.in_place.append(c.arena, stripParens(e));
}

pub fn leave(c: *Checker) void {
    _ = c.pointers.in_place.pop();
}

/// The handle and the field whose pointer `v`, a checked value, reads: `db.raw`, an item
/// of a `[N]Ptr<T>` field, a pointer inside an `export struct` field, or `ptr::add` of one,
/// which counts as it (design/c-abi.md, A C handle, provisional). Null for any other.
fn handleRead(c: *Checker, v: *const C.Expr) ?Held {
    const types = c.table.types();
    var at = v;
    while (true) {
        switch (at.kind) {
            .ptr_add => |a| {
                at = a.ptr;
                continue;
            },
            .payload => |object| {
                at = object;
                continue;
            },
            else => {},
        }
        break;
    }
    // A C struct that holds one is used in place by `wholeRead`'s rule, and its address,
    // `ptr::of(mut d.strm)`, is how C is given it to keep.
    if (!holdsPointer(types, at.type) or isCRecord(types, at.type)) return null;
    return holderOf(c, at);
}

/// A handle, and its field that holds a raw pointer.
const Held = struct { holder: Type, field: []const u8 };

/// The handle that `v`, a field or an item read, lies in, and the handle's field it is in
/// or is; null when it lies in none.
fn holderOf(c: *Checker, v: *const C.Expr) ?Held {
    const types = c.table.types();
    var at = v;
    while (true) {
        const object = switch (at.kind) {
            .field => |f| f.object,
            .list_index => |li| li.object,
            .payload => |object| object,
            else => return null,
        };
        if (object.type.base().namedIndex()) |k| if (handlePointer(types, infoAt(types, k).*)) |hf| return .{ .holder = object.type, .field = hf.name };
        at = object;
    }
}

/// Whether `t` is a C struct, or an optional or an array of them.
fn isCRecord(types: []const @import("types.zig").TypeInfo, t: Type) bool {
    const i = t.base().namedIndex() orelse return false;
    if (infoAt(types, i).c_record != null) return true;
    return infoAt(types, i).array != null and infoAt(types, i).generic != i and isCRecord(types, infoAt(types, i).args[0]);
}

/// `v`, the checked value of `e`, unless it reads whole, where it doesn't lie, a C value
/// that stays where it is (design/c-abi.md, A C handle, provisional): an `indirect` field
/// of a `c::` type, whose address C may keep (`indirect-copy`); or a C struct that holds a
/// raw pointer, in a handle, as the handle's pointer is (`handle-pointer`). Then reported,
/// and an error.
fn wholeRead(c: *Checker, e: *const ast.Expr, v: *C.Expr) !*C.Expr {
    const types = c.table.types();
    if (v.kind == .field) {
        const f = v.kind.field;
        if (f.object.type.base().namedIndex()) |s| {
            const fields = infoAt(types, s).fields;
            const borrowed = std.mem.indexOfScalar(*const ast.Expr, c.pointers.borrowed.items, stripParens(e)) != null;
            if (f.index < fields.len and fields[f.index].indirect and fields[f.index].c_written != null and !borrowed) {
                const x = c.source(stripParens(e));
                try c.report(e.start, "indirect-copy", try c.print("`{s}` is an `indirect` field of a C type, which stays at one address, as C may keep it, and isn't read whole: a copy elsewhere is a value C doesn't know", .{x}), try c.print("pass it where it lies, `mut {s}` or `{s}` to a function, or `ptr::of(mut {s})` where C keeps the address; or read the fields wanted, as `{s}.{s}`", .{ x, x, x, x, try firstField(c, v.type) }));
                return c.err_expr;
            }
        }
    }
    if ((v.kind != .field and v.kind != .list_index) or !isCRecord(types, v.type) or !holdsPointer(types, v.type)) return v;
    const read = holderOf(c, v) orelse return v;
    const x = c.source(stripParens(e));
    const holder = try c.tn(read.holder);
    try c.report(e.start, "handle-pointer", try c.print("`{s}` is a C struct that holds a raw pointer, in `{s}`, a handle: a copy would be a second way into the C object, which `mut` and `lock` on the handle can't see", .{ x, holder }), try c.print("use it in place: pass it to a C function, or read the fields wanted, as `{s}.{s}`; or declare the helper on the handle, `fn ({s}: mut {s})->…()`", .{ x, try firstField(c, v.type), rootName(stripParens(e)), holder }));
    return c.err_expr;
}

/// The name `e`, a place, is reached from, as `db` of `db.raw`: "h" where it is no name.
fn rootName(e: *const ast.Expr) []const u8 {
    var root = e;
    while (true) root = stripParens(switch (root.kind) {
        .field => |f| f.object,
        .index => |ix| ix.object,
        .path_call => |pc| if (pc.args.len > 0) pc.args[0] else break,
        else => break,
    });
    return if (root.kind == .name) root.kind.name else "h";
}

/// The first field of C struct `t`, or of its items, that holds no raw pointer, for a fix:
/// one a body may bind, and no C function pointer.
fn firstField(c: *Checker, t: Type) ![]const u8 {
    const types = c.table.types();
    var i = t.base().namedIndex() orelse return "field";
    while (infoAt(types, i).array != null and infoAt(types, i).generic != i) i = infoAt(types, i).args[0].base().namedIndex() orelse return "field";
    // A C function pointer is plain data, and no value worth reading out for an example.
    for (infoAt(types, i).fields) |f| if (!holdsPointer(types, f.type) and @import("c_callbacks.zig").cFunction(types, f.type) == null) return f.name;
    return "field";
}

/// `v`, the checked value of `e`, unless it reads a handle's pointer where it doesn't lie
/// (see `CheckerState.in_place`): then reported, and an error. A copy would be a second
/// way into the C object, which `mut` and `lock` on the handle can't see.
pub fn inPlace(c: *Checker, e: *const ast.Expr, v: *C.Expr) !*C.Expr {
    if (c.src.in_std or v.type == .err) return v;
    const inner = stripParens(e);
    for (c.pointers.in_place.items) |x| if (x == inner) return v;
    const read = handleRead(c, v) orelse return wholeRead(c, e, v);
    const x = c.source(inner);
    const holder = try c.tn(read.holder);
    const name = rootName(inner);
    try c.report(e.start, "handle-pointer", try c.print("`{s}` is `{s}`'s pointer, used where it lies: a copy would be a second way into the C object, which `mut` and `lock` on `{s}` can't see", .{ x, holder, name }), try c.print("use it in place, in a comparison or as an argument of a `ptr::` call, and test it again where a narrowing is needed; or declare the helper on the handle, `fn ({s}: mut {s})->…()`", .{ name, holder }));
    return c.err_expr;
}

/// Checks `v`, checked from `a`, given where
/// what it points to may change, as `cause` says (a `c::` parameter whose pointee isn't
/// `const`, "`c::sqlite3_exec` takes `sqlite3 *`, with no `const`: C may change what
/// `db.raw` points to", a variadic call's arguments, `ptr::write`): when it is a handle's
/// pointer, that is a change of the
/// handle, which must be a place the function may change, as for `mut` or `->`: a `var`, a
/// `mut` parameter, the data of a `lock mut`. It counts as one, for `unchanged-mut` and a
/// `var` that never changes. A bare pointer isn't checked. False after the error, reported.
pub fn changes(c: *Checker, a: *const ast.Expr, v: *const C.Expr, cause: []const u8) !bool {
    if (c.src.in_std or v.type == .err) return true;
    const read = handleRead(c, v) orelse return true;
    var at = v;
    while (true) at = switch (at.kind) {
        .ptr_add => |x| x.ptr,
        .payload => |object| object,
        .field => |f| f.object,
        .list_index => |li| li.object,
        .local => break,
        else => break,
    };
    var root = stripParens(a);
    while (true) root = stripParens(switch (root.kind) {
        .field => |f| f.object,
        .index => |ix| ix.object,
        .path_call => |pc| if (pc.args.len > 0) pc.args[0] else break,
        else => break,
    });
    if (at.kind == .local) return changesLocal(c, a, at.kind.local, root, read.holder, cause);
    // A view a call gives, as `s.first().p` of `fn (s: Shelf).first() Text in s`: a change of
    // what it lies in. A temporary the call owns is the statement's to change.
    const ws = c.viewIn(root, at.type) orelse return true;
    for (ws) |w| if (w == .place) if (w.place.local) |i| {
        if (!try changesLocal(c, a, i, null, read.holder, cause)) return false;
    };
    return true;
}

/// `changes` of local `i`, which the handle's pointer `a` lies in, through `root`, the name
/// it is reached from as written, or a view of it.
fn changesLocal(c: *Checker, a: *const ast.Expr, i: u32, root: ?*const ast.Expr, holder_type: Type, cause: []const u8) !bool {
    const l = c.locals.items[i];
    if (l.tasks.locked) |k| if (k.mut == null) {
        try c.lockRead(a.start, l, try c.print("be changed: {s}", .{cause}));
        return false;
    };
    if (l.param and !l.mutable) {
        const sig = c.sig orelse {
            try c.report(a.start, "c-changes", try c.print("{s}, and `{s}` is read-only here", .{ cause, l.name }), "leave the test parameter unchanged and pass a writable local to C instead");
            return false;
        };
        const fix = if (i == 0 and sig.on_value)
            try c.print("{s}, and call it with `->`", .{try c.mutValue(sig.short, l.name, l.type)})
        else
            try c.print("take it as `mut`, `{s}: mut {s}`, so its callers pass it with `mut`", .{ l.name, try c.tn(l.type) });
        try c.report(a.start, "c-changes", try c.print("{s}, and `{s}` is read-only here", .{ cause, l.name }), fix);
        return false;
    }
    if (!l.mutable and !l.param and l.binding == null and l.loop.item == null and !l.anon.capture) {
        try c.report(a.start, "c-changes", try c.print("{s}, and `{s}` is declared with `let`, which is deeply immutable", .{ cause, l.name }), try c.print("declare it with `var` on line {d}: `var {s}`", .{ l.line, l.name }));
        return false;
    }
    // A binding, an item, a capture: as a place borrowed with `mut`.
    const holder = try c.tn(holder_type);
    if (root) |r| if (r.kind == .name and !try c.borrowable(r, .{ .arrow = false, .callee = holder, .param = "", .short = holder, .want = l.type, .change = try c.print("be changed: {s}", .{cause}) }, null)) return false;
    c.locals.items[i].writes += 1;
    c.writeBacking(i);
    return true;
}

/// The bare types of a `void*` and the more specific pointer wanted in its place.
pub fn voidTarget(c: *Checker, from: Type, to: Type) ?Type {
    const raw = @import("c_names.zig").rawPointer;
    if (c.table.list.pointee(raw(c, from) orelse return null) != .void or from.isUnion()) return null;
    const target = raw(c, to) orelse return null;
    if (c.table.list.pointee(target) == .void or !castTarget(c, target)) return null;
    return target;
}

/// Reports `a`, an `AnyPtr` used where a more specific pointer is wanted.
pub fn voidBack(c: *Checker, a: *const ast.Expr, from: Type, to: Type) !bool {
    const target = voidTarget(c, from, to) orelse return false;
    const named = if (from.isOptional()) target.optional() else target;
    const message = try c.print("`{s}` is {f}, and an `AnyPtr` only becomes {f} by an explicit cast", .{ c.source(stripParens(a)), diag.an(try c.tn(from)), diag.an(try c.tn(named)) });
    try c.report(a.start, "type-mismatch", message, try voidFix(c, a, named, !(if (to.isUnion()) to.unionValue() else to).isOptional()));
    return true;
}

pub fn voidFix(c: *Checker, a: *const ast.Expr, named: Type, nonnull: bool) ![]const u8 {
    const name = try c.freshNamed("typed");
    const binding = try c.print("let {s}: {s} = ptr::cast({s})", .{ name, try c.tn(named), c.source(a) });
    if (named.isOptional() and nonnull)
        return c.print("bind `{s}`, test `{s}` for null, then use it", .{ binding, name });
    return c.print("bind the cast on its own line, `{s}`, and use that pointer", .{binding});
}

/// Makes a conversion from `AnyPtr` explicit in a typed local initializer.
pub fn voidInitializer(c: *Checker, a: *const ast.Expr, from: Type, to: Type, l: ast.Local) !bool {
    const target = voidTarget(c, from, to) orelse return false;
    const text = try c.print("ptr::cast({s})", .{c.source(a)});
    const message = try c.print("`{s}` is {f}, and doesn't take a pointer type from where its result goes", .{ c.source(a), diag.an(try c.tn(from)) });
    if (to.isUnion()) {
        const named = if (from.isOptional()) target.optional() else target;
        try c.report(a.start, "pointer-cast-needed", message, try voidFix(c, a, named, !to.unionValue().isOptional()));
    } else if (from.isOptional() and !to.isOptional()) {
        try c.report(a.start, "pointer-cast-needed", message, try c.print("write `{s}: {s} = {s}`, and test for null before using the pointer", .{ l.name.text, try c.tn(target.optional()), text }));
    } else {
        try c.reportEdit(a.start, "pointer-cast-needed", message, .{ .start = a.start, .end = a.end, .text = text, .import = "std::ptr" });
    }
    return true;
}

fn castTarget(c: *Checker, bare: Type) bool {
    const to = c.table.list.pointee(bare) orelse return false;
    if (!@import("written_types.zig").cReads(c.table.types(), to) or @import("c_callbacks.zig").cFunction(c.table.types(), bare) != null) return false;
    // A type parameter need not instantiate to a C-readable type.
    var item = to;
    while (true) {
        const t = item.base();
        if (c.table.list.pointee(t)) |next| {
            item = next;
        } else return if (t.namedIndex()) |i| !c.table.typeAt(i).param else true;
    }
}

fn cast(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, want: ?Type) !*C.Expr {
    const p = try c.exprInPlace(arg, null);
    if (p.type == .err) return p;
    // `ptr::add(h.raw, i)` is a handle's pointer too. Casting would make a second way in.
    if (!c.src.in_std) if (handleRead(c, p)) |held| {
        try c.report(arg.start, "handle-pointer", try c.print("`{s}` is a pointer into `{s}`, a handle: casting it would copy the pointer away from the handle", .{ c.source(arg), try c.tn(held.holder) }), "use the pointer in place at its declared type, or wrap the operation in C and pass the field directly to that wrapper");
        return c.err_expr;
    };
    const raw = @import("c_names.zig").rawPointer;
    const site = c.pointers.initializer;
    const root = if (site) |s| stripParens(s.local.value.?) == e else false;
    const named = if (root) site.?.declared else null;
    const cFunction = @import("c_callbacks.zig").cFunction;
    const types = c.table.types();
    const from_fn = cFunction(types, p.type) != null;
    if (from_fn) if (named) |t| if (cFunction(types, t) != null) {
        const message = "`ptr::cast` takes a raw data pointer, not a function pointer";
        if ((try c.coerce(p, t)).type == t) {
            try c.reportEdit(e.start, "type-mismatch", message, .of(e, c.source(arg)));
        } else {
            try c.report(arg.start, "type-mismatch", message, try c.print("give `{s}` a callback of type `{s}` directly, without `ptr::cast`", .{ site.?.local.name.text, try c.tn(t) }));
        }
        return c.err_expr;
    };
    const from = if (p.type.isUnion()) null else raw(c, p.type);
    if (from == null or from_fn) {
        try c.report(arg.start, "type-mismatch", "`ptr::cast` takes a raw data pointer, not an integer or a function pointer", "pass a `Ptr<T>` or a `?Ptr<T>`");
        return c.err_expr;
    }
    if (named == .err) return c.err_expr;
    if (named == null) {
        const example = try c.table.list.pointer(if (c.table.list.pointee(from.?) == .u8) .i8 else .u8);
        const w = if (want) |wanted| raw(c, wanted) else null;
        const t = if (w != null and castTarget(c, w.?) and c.table.list.pointee(w.?) != .void and w.? != from.?) w.? else example;
        const shown = try c.tn(if (p.type.isOptional()) t.optional() else t);
        const name = if (root) site.?.local.name.text else try c.freshNamed("typed");
        const message = "`ptr::cast` must be the value of a `let` or `var` with a written pointer type";
        const text = try c.print("{s}: {s} = {s}", .{ name, shown, c.source(e) });
        if (root) {
            try c.report(e.start, "pointer-cast-place", message, try c.print("write the target type on `{s}`, as in `{s} {s}`", .{ name, if (site.?.local.mutable) "var" else "let", text }));
        } else {
            try c.report(e.start, "pointer-cast-place", message, try c.print("bind it first, as in `let {s}`, and use `{s}` here", .{ text, name }));
        }
        return c.err_expr;
    }
    const t = named.?;
    const to = raw(c, t);
    if (t.isUnion() or to == null or !castTarget(c, to.?)) {
        try c.report(e.start, "pointer-cast-type", "`ptr::cast` needs a raw data pointer to a type C can read as its target", "write a `Ptr<T>` or a `?Ptr<T>` on the binding, with a C-readable pointee");
        return c.err_expr;
    }
    if (p.type.isOptional() and !t.isOptional()) {
        try c.report(arg.start, "optional-use", "`ptr::cast` carries null; it cannot cast a pointer that may be null to a non-null pointer", try c.print("cast to `{s}`, or test the input for null before casting", .{try c.tn(to.?.optional())}));
        return c.err_expr;
    }
    if (from.? == to.? or c.table.list.pointee(to.?) == .void) {
        try c.reportEdit(e.start, "pointer-cast-unneeded", "this pointer already fits without `ptr::cast`", .of(e, c.source(arg)));
        return c.err_expr;
    }
    return c.new(t, .{ .as_void = p });
}

/// The functions of `std::ptr` a package calls, for a fix.
pub const package_forms = "a package's are `ptr::read(p)`, `ptr::write(p, x)`, `ptr::copy(mut buf, p)` and `ptr::copy(p, items)`, `ptr::add(p, i)`, `ptr::of(place)` or `ptr::of(mut place)`, `ptr::read_string(p)`, `ptr::read_bytes(p, n)`, `ptr::cast(p)`, and `ptr::call(f, …)` of a C function pointer";

const Name = enum { read, write, copy, add, of, read_string, read_bytes, cast };

const Form = struct { name: Name, form: []const u8, count: usize };

const forms = [_]Form{
    .{ .name = .read, .form = "ptr::read(p)", .count = 1 },
    .{ .name = .write, .form = "ptr::write(p, x)", .count = 2 },
    .{ .name = .copy, .form = "ptr::copy(mut buf, p)", .count = 2 },
    .{ .name = .add, .form = "ptr::add(p, i)", .count = 2 },
    .{ .name = .of, .form = "ptr::of(place)", .count = 1 },
    .{ .name = .cast, .form = "let typed: ?Ptr<u8> = ptr::cast(p)", .count = 1 },
    .{ .name = .read_bytes, .form = "ptr::read_bytes(p, n)", .count = 2 },
    .{ .name = .read_string, .form = "ptr::read_string(p)", .count = 1 },
};

/// The functions of `std::ptr` only `std`'s own source calls, each with the fix a package
/// that calls one gets (provisional): `form`, the package's call that does
/// the job, written with the call's own arguments, and what it does, `note`.
const std_only = [_]struct { name: []const u8, form: []const u8 = "", note: []const u8 = "", fix: []const u8 = package_forms }{
    .{ .name = "nowhere", .fix = "a pointer that may be null is a `?Ptr<T>`, and its null is `null`" },
    .{ .name = "item", .form = "ptr::read(ptr::add({0s}, {1s}))", .fix = "read item `i` with `ptr::read(ptr::add(p, i))`" },
    .{ .name = "resize" },
    .{ .name = "sub" },
    .{ .name = "free", .fix = "memory C allocated is freed by C, as `c::free(p)`" },
    .{ .name = "move_items", .fix = "a package copies plain data between a slice and the memory a raw pointer points to with `ptr::copy(mut buf, p)` or `ptr::copy(p, items)`, the slice giving the count; between two of C's buffers, with C's `memmove`" },
    .{ .name = "drops" },
    .{ .name = "try_fill_bytes", .fix = "make a filled list with `List<T>.filled(n, value)`, or write to existing memory one item at a time with `ptr::write`" },
    .{ .name = "move_out", .form = "ptr::read({0s})", .note = ", which copies plain data; a value that owns is taken with a parameter mode, `x: own T`" },
    .{ .name = "move_in", .form = "ptr::write({0s}, {1s})", .note = ", which copies plain data there; a value that owns is given with a parameter mode, `x: own T`" },
};

/// Whether `name` is one of the functions of `std::ptr` every source calls.
pub fn isForm(name: []const u8) bool {
    if (std.mem.eql(u8, name, "call")) return true;
    for (forms) |f| if (std.mem.eql(u8, @tagName(f.name), name)) return true;
    return false;
}

/// The form of `ptr::name` a package calls, after its arguments are counted; null after an
/// error, which is reported, its arguments checked.
fn formOf(c: *Checker, e: *const ast.Expr) !?Form {
    const written = e.kind.path_call;
    const name = written.name.text;
    const form = for (forms) |f| {
        if (std.mem.eql(u8, @tagName(f.name), name)) break f;
    } else {
        if (try habits.call(c, habits.Shape.path(e, Modules.ptr))) return null;
        // The first argument's type: the fix is an edit where it is a raw pointer.
        var first: Type = .err;
        for (written.args, 0..) |a, k| {
            const t = try c.argAloneType(a);
            if (k == 0) first = t;
        }
        inline for (std_only) |s| if (std.mem.eql(u8, s.name, name)) {
            const message = try c.print("`ptr::{s}` is `std`'s own, of its lowest layer: a package follows a pointer with the public functions of `std::ptr`", .{name});
            const args = written.args;
            const count = comptime std.mem.count(u8, s.form, "{");
            const fits = c.table.list.pointee(first) != null;
            if (count > 0 and args.len == count and fits) {
                var parts: [2][]const u8 = undefined;
                for (args, 0..) |a, k| parts[k] = c.source(stripParens(if (a.kind == .borrow_mut) a.kind.borrow_mut else a));
                const text = if (count == 1) try c.print(s.form, .{parts[0]}) else try c.print(s.form, .{ parts[0], parts[1] });
                try c.reportEdit(written.name.start, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = text, .note = s.note, .import = "std::ptr" });
            } else try c.report(written.name.start, "unknown-function", message, s.fix);
            return null;
        };
        try c.report(written.name.start, "unknown-function", try c.print("`std::ptr` has no function `{s}`", .{name}), package_forms);
        return null;
    };
    if (form.name == .read and written.args.len == 2 and try ptr_copy.readInto(c, e)) return null;
    if (written.args.len != form.count) {
        for (written.args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`ptr::{s}` takes {d} value{s}, but is given {d}", .{ name, form.count, if (form.count == 1) "" else "s", written.args.len }), try c.print("write `{s}`", .{form.form}));
        return null;
    }
    return form;
}

/// Checks `ptr::name(args)`, `e`, a value, in a package's source. `want` is the type
/// wanted, which `ptr::of` checks a buffer's address against.
pub fn call(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    if (std.mem.eql(u8, e.kind.path_call.name.text, "call")) {
        const v = try @import("fn_pointers.zig").call(c, e, false);
        if (v.type != .void) return v;
        try c.report(e.start, "no-value", try c.print("`{s}` returns nothing, so its `ptr::call` has no value", .{c.source(stripParens(e.kind.path_call.args[0]))}), "call it on a line of its own");
        return c.err_expr;
    }
    const form = try formOf(c, e) orelse return c.err_expr;
    const args = e.kind.path_call.args;
    switch (form.name) {
        .cast => return cast(c, e, args[0], want),
        .read_bytes => return readBytes(c, e, args[0], args[1]),
        .read => {
            const p = try pointerArg(c, args[0], "read") orelse return c.err_expr;
            const to = c.table.list.pointee(p.type).?;
            if (!try copies(c, e, args[0], to, "read")) return c.err_expr;
            return c.new(to, .{ .ptr_read = p });
        },
        .add => {
            const p = try pointerArg(c, args[0], "add");
            const n = try c.expr(args[1], .usize);
            const ptr = p orelse return c.err_expr;
            if (n.type == .err) return c.err_expr;
            if (n.type != .usize) {
                try c.report(args[1].start, "type-mismatch", try c.print("`ptr::add` takes a `usize` after the pointer, and `{s}` is {f}", .{ c.source(args[1]), diag.an(try c.tn(n.type)) }), "write `ptr::add(p, i)`, with `usize(i)` for another integer");
                return c.err_expr;
            }
            if (!try sized(c, e, args[0], c.table.list.pointee(ptr.type).?, "add")) return c.err_expr;
            // `ptr::add(h.p, i)` counts as `h.p`.
            return inPlace(c, e, try c.new(ptr.type, .{ .ptr_add = .{ .ptr = ptr, .index = n, .wraps = !c.src.in_std } }));
        },
        .read_string => {
            const bytes = try c.table.list.pointer(.u8);
            const p = try exprInPlace(c, args[0], bytes.optional());
            if (p.type == .err) return c.err_expr;
            if (p.type != bytes and p.type != bytes.optional()) {
                try c.report(args[0].start, "type-mismatch", try c.print("`ptr::read_string` takes the C string at a `?Ptr<u8>`, and `{s}` is {f}", .{ c.source(args[0]), diag.an(try c.tn(p.type)) }), "give it a `?Ptr<u8>`, the address of a NUL-ended run of bytes");
                return c.err_expr;
            }
            return c.new(Type.string.optional(), .{ .ptr_read_string = p });
        },
        .of => return addressOf(c, e, args[0], want),
        .write, .copy => {
            for (args) |a| try c.argAlone(a);
            try c.report(e.start, "operand-type", try c.print("`ptr::{s}` gives no value", .{@tagName(form.name)}), "call it on a line of its own");
            return c.err_expr;
        },
    }
}

/// Copies a counted buffer; a null pointer denotes an empty buffer only at length zero.
fn readBytes(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, length: *const ast.Expr) !*C.Expr {
    const void_ptr = try c.table.list.pointer(.void);
    const p = try exprInPlace(c, arg, void_ptr.optional());
    const n = try c.expr(length, .usize);
    if (p.type == .err or n.type == .err) return c.err_expr;
    const bare = if (p.type.isOptional() and p.type.depth() == 1) p.type.item() else p.type;
    const to = c.table.list.pointee(bare);
    if (to != .void and to != .u8) {
        try c.report(arg.start, "type-mismatch", try c.print("`ptr::read_bytes` reads from a `Ptr<u8>` or an `AnyPtr`, and `{s}` is {f}", .{ c.source(arg), diag.an(try c.tn(p.type)) }), "pass a `Ptr<u8>` or an `AnyPtr`, optional or not");
        return c.err_expr;
    }
    if (n.type != .usize) {
        try c.report(length.start, "type-mismatch", try c.print("`ptr::read_bytes` takes a `usize` length, and `{s}` is {f}", .{ c.source(length), diag.an(try c.tn(n.type)) }), "give the number of bytes as a `usize`");
        return c.err_expr;
    }
    if (p.kind == .null and n.kind == .int and n.kind.int != 0) {
        try c.report(e.start, "null-pointer", "`ptr::read_bytes` cannot read a nonempty buffer from null", "pass a pointer to the bytes, or use a length of zero for an empty buffer");
        return c.err_expr;
    }
    return c.new(try c.table.list.byteList(), .{ .ptr_read_bytes = .{ .ptr = p, .count = n, .loc = c.loc(e.start) } });
}

/// Checks `ptr::name(args)`, `e`, on a line of its own, in a package's source: `write`, or
/// another, whose value is unused.
pub fn stmt(c: *Checker, e: *const ast.Expr) !?C.Stmt {
    // A call through a function pointer, whose result may be dropped, as a `c::` call's.
    if (std.mem.eql(u8, e.kind.path_call.name.text, "call")) {
        const v = try @import("fn_pointers.zig").call(c, e, true);
        if (v.type == .err) return null;
        // Checked here, not by `c.expr`, which gives an expression its position.
        if (v.location() == null) v.origin = try c.loc(e.start).save(c.arena);
        return .{ .eval = v };
    }
    if (std.mem.eql(u8, e.kind.path_call.name.text, "copy")) {
        const v = try ptr_copy.copy(c, e) orelse return null;
        v.origin = try c.loc(e.start).save(c.arena);
        return .{ .eval = v };
    }
    if (!std.mem.eql(u8, e.kind.path_call.name.text, "write")) {
        const v = try call(c, e, null);
        if (v.type != .err) try c.unusedValue(e);
        return null;
    }
    _ = try formOf(c, e) orelse return null;
    const args = e.kind.path_call.args;
    const p = try pointerArg(c, args[0], "write") orelse {
        try c.argAlone(args[1]);
        return null;
    };
    const to = c.table.list.pointee(p.type).?;
    if (!try copies(c, e, args[0], to, "write") or !try changes(c, args[0], p, try c.print("`ptr::write` changes what `{s}` points to", .{c.source(stripParens(args[0]))}))) {
        try c.argAlone(args[1]);
        return null;
    }
    const v = try c.expr(args[1], to);
    if (v.type == .err) return null;
    if (v.type != to) {
        if (try ptr_copy.writeRun(c, e, v, to)) return null;
        try c.report(args[1].start, "type-mismatch", try c.print("`{s}` points to {f}, and `{s}` is {f}", .{ c.source(args[0]), diag.an(try c.tn(to)), c.source(args[1]), diag.an(try c.tn(v.type)) }), "write a value of the type the pointer points to");
        return null;
    }
    return .{ .ptr_write = .{ .ptr = p, .value = v } };
}

/// The raw pointer `arg`, the first argument of `ptr::name`, checked; null after an
/// error, which is reported. A `?Ptr<T>` is tested for null first. An `AnyPtr` is no
/// `Ptr<T>`: what it points to has no type, so no size.
fn pointerArg(c: *Checker, arg: *const ast.Expr, name: []const u8) !?*C.Expr {
    const p = try exprInPlace(c, arg, null);
    if (p.type == .err) return null;
    const x = c.source(arg);
    const item = if (p.type.isOptional() and p.type.depth() == 1) p.type.item() else p.type;
    if (c.table.list.pointee(item) == .void) {
        const fix = if (std.mem.eql(u8, name, "add")) "cast it to the pointer it is on a typed binding first, as `let bytes: Ptr<u8> = ptr::cast(p)` to count in bytes" else "cast it to the pointer it is on a typed binding first, as `let p: Ptr<Point> = ptr::cast(raw)`; or pass it back to C, which knows what it points to";
        try c.report(arg.start, "type-mismatch", try c.print("`ptr::{s}` takes a raw pointer, `Ptr<T>`, and `{s}` is {f}, which points to something the program can't name", .{ name, x, diag.an(try c.tn(p.type)) }), fix);
        return null;
    }
    if (p.type.isOptional() and p.type.depth() == 1 and c.table.list.pointee(p.type.item()) != null) {
        // A test that narrowed it, ended since, as by assigning another field of its union.
        if (try c.notNarrowed(arg, p.type)) return null;
        try c.report(arg.start, "optional-use", try c.print("`{s}` is {f}, which may be null, and `ptr::{s}` follows it", .{ x, diag.an(try c.tn(p.type)), name }), try c.print("test it first, `if {s} != null {{ … }}`, and call `ptr::{s}` inside", .{ x, name }));
        return null;
    }
    if (c.table.list.pointee(p.type) == null) {
        try c.report(arg.start, "type-mismatch", try c.print("`ptr::{s}` takes a raw pointer, `Ptr<T>`, and `{s}` is {f}", .{ name, x, diag.an(try c.tn(p.type)) }), "give it a `Ptr<T>`: a field or a local of one, `ptr::of(place)` or `ptr::add(p, i)`");
        return null;
    }
    return p;
}

/// Whether `to`, what `ptr::name` at `e` follows `arg` to, has a size the program knows.
/// Reports it if not.
fn sized(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, to: Type, name: []const u8) !bool {
    const x = c.source(arg);
    const k = to.namedIndex() orelse return true;
    const r = c.table.typeAt(k).c_record orelse return true;
    if (r.unbuilt == null) return true;
    if (r.function != null) {
        try c.report(e.start, "pointee-size", try c.print("`{s}` is a C function pointer, `{s}`, whose function no value of the program holds, so `ptr::{s}` has nothing to go by", .{ x, r.pointer_shown.?, name }), "pass it to the C function that calls it");
        return false;
    }
    const t = try c.tn(to);
    try c.report(e.start, "pointee-size", try c.print("`{s}` points to {f}, a C struct reached only through a pointer here, so `ptr::{s}` has no size to go by", .{ x, diag.an(t), name }), "pass the pointer back to C, whose functions read and change what it points to");
    return false;
}

/// Whether what `arg` points to, `to`, is plain data with a size, which `ptr::read` and
/// `ptr::write` copy, at `e`. Reports it if not: a type that owns would have two owners. In
/// `std`'s own source the fix is the function that moves it, `ptr::move_out` or `move_in`.
pub fn copies(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, to: Type, name: []const u8) !bool {
    if (!try sized(c, e, arg, to, name)) return false;
    if (c.isPlain(to)) return true;
    const t = try c.tn(to);
    const param = if (to.namedIndex()) |k| c.table.typeAt(k).param else false;
    const what = if (param)
        try c.print("`{s}` could be a type that owns", .{t})
    else
        try c.print("{f} owns what it holds", .{diag.an(t)});
    const read = std.mem.eql(u8, name, "read");
    if (std.mem.eql(u8, name, "copy")) {
        const message = try c.print("`ptr::copy` copies items bit for bit, and {s}: a second owner would free it twice", .{what});
        const fix = if (c.src.in_std) "move items that own between two raw pointers with `ptr::move_items(to, from, count)`" else "copy only plain data through a pointer; build a list of values that own in the program, each with `.clone()`";
        try c.report(e.start, "pointer-owner", message, fix);
        return false;
    }
    const verb = if (read) "copies what it points to" else "copies a value there";
    if (c.src.in_std) {
        const written = e.kind.path_call;
        const move = if (read) "ptr::move_out" else "ptr::move_in";
        const does = if (read) "moves it out and leaves the place holding nothing" else "moves it into a place that holds nothing";
        try c.reportEdit(e.start, "pointer-owner", try c.print("`ptr::{s}` {s}, and {s}: a second owner would free it twice", .{ name, verb, what }), .{ .start = written.module.start, .end = written.name.start + @as(u32, @intCast(name.len)), .text = move, .note = try c.print(", which {s}", .{does}) });
        return false;
    }
    try c.report(e.start, "pointer-owner", try c.print("`ptr::{s}` {s}, and {s}: a second owner would free it twice", .{ name, verb, what }), try c.print("take the value with a parameter mode, not a pointer: `x: {s}`, `x: mut {s}` or `x: own {s}`", .{ t, t, t }));
    return false;
}

/// The last name of `place`, a field's or a local's, for a local named after it.
pub fn lastName(place: *const ast.Expr) []const u8 {
    var p = place;
    while (p.kind == .paren) p = p.kind.paren;
    return switch (p.kind) {
        .field => |f| f.name.text,
        .name => |n| n,
        else => "v",
    };
}

/// Checks `ptr::of(place)` or `ptr::of(mut place)`, `e`: the address of a place that stays,
/// for C to keep past a call. With `mut`, a place `f(mut place)` could borrow; without, any
/// named place but a temporary or a part a read-only parameter holds in place, which may
/// be a copy. `want` is the type wanted: a buffer where a `Ptr<T>` of its items is wanted is
/// its first item's address.
fn addressOf(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, want: ?Type) !*C.Expr {
    const with_mut = arg.kind == .borrow_mut;
    const place = if (with_mut) arg.kind.borrow_mut else arg;
    const how: How = .{ .arrow = false, .callee = "ptr::of", .param = "the place", .short = "of", .want = .err };
    try enter(c, place);
    const outer = c.views.read_address;
    if (!with_mut) c.views.read_address = place;
    const checked = c.placeExpr(place);
    c.views.read_address = outer;
    leave(c);
    const v = try checked;
    if (v.type == .err) return c.err_expr;
    // The address of a handle's pointer is a second way to it: `ptr::read` of it copies
    // the pointer out of the handle (design/c-abi.md, A C handle, provisional).
    if (!c.src.in_std) if (handleRead(c, v)) |read| {
        const x = c.source(place);
        try c.report(e.start, "handle-pointer", try c.print("`{s}` is `{s}`'s pointer, used where it lies: its address is a second way to it, which `ptr::read` copies out, and `mut` and `lock` on the handle can't see", .{ x, try c.tn(read.holder) }), try c.print("give C the pointer itself, `{s}`; where C writes one there during the call, pass the field, `mut {s}`", .{ x, x }));
        return c.err_expr;
    };
    if (want) |w| if (try buffer(c, e, place, v.type, w, with_mut)) return c.err_expr;
    if (!try stays(c, place, v, with_mut)) return c.err_expr;
    if (with_mut and !try c.borrowable(place, how, v)) return c.err_expr;
    // A byte of a `String`, read only (`indexRead` refuses one with `mut`): its address is
    // where its checked index finds it in the string's bytes, which nothing borrows.
    if (v.kind == .list_index and v.kind.list_index.object.kind == .str_bytes) return c.new(try c.table.list.pointer(v.type), .{ .ptr_of = v });
    const borrow = try c.borrowedRef(place, v, v.type, how) orelse return c.err_expr;
    // A field C put off its alignment is borrowed as a copy, whose address stays nowhere:
    // projected from a local or from a place a call hands out.
    if (try @import("c_structs.zig").offAlignOf(c, borrow.value)) |off| {
        const x = c.source(place);
        const y = try c.freshNamed(lastName(place));
        const lies = try @import("c_structs.zig").lies(c, off);
        try c.report(e.start, "off-alignment", try c.print("`{s}` is a field C put off its alignment: {s}, and {f} is aligned to {d}, so no pointer to one reaches it", .{ x, lies, diag.an(try c.tn(v.type)), off.need }), try c.print("copy it into a `var` and take that one's address: `var {s} = {s}`, `ptr::of(mut {s})`; then, where C has written it, `{s} = {s}`", .{ y, x, y, x, y }));
        return c.err_expr;
    }
    if (with_mut) {
        if (try c.borrowedNarrowed(e, null, e.kind.path_call.args, borrow.borrowing, .call)) return c.err_expr;
        c.endBorrowed(borrow.borrowing);
        try c.borrowedChange(borrow.borrowing);
    }
    return c.new(try c.table.list.pointer(v.type), .{ .ptr_of = borrow.value });
}

/// Reports `ptr::of(place)`, `e`, of a buffer, a place of type `t`, where `want`, a pointer
/// to its items, is wanted: true when it is one.
fn buffer(c: *Checker, e: *const ast.Expr, place: *const ast.Expr, t: Type, want: Type, borrows: bool) !bool {
    const w = if (want.isOptional() and want.depth() == 1) want.item() else want;
    const to = c.table.list.pointee(w) orelse return false;
    const item = if (c.table.list.listOf(t)) |l| l.item else if (c.table.list.arrayOf(t)) |a| a.item else return false;
    if (item != to) return false;
    const x = c.source(place);
    const first = try c.print("ptr::of({s}{s}[0])", .{ if (borrows) "mut " else "", x });
    try c.reportEdit(e.start, "type-mismatch", try c.print("`{s}` is the address of {f} itself, and {f} is wanted here: its first item's address is `{s}`", .{ c.source(e), diag.an(try c.tn(t)), diag.an(try c.tn(want)), first }), .{ .start = e.start, .end = e.end, .text = first, .import = "std::ptr" });
    return true;
}

/// Whether `place`, checked as `v`, stays where it is for `ptr::of`: a part of a local, or of
/// what a parameter reaches on the heap. `borrowable` checks writability separately.
fn stays(c: *Checker, place: *const ast.Expr, v: *const C.Expr, with_mut: bool) !bool {
    const inner = stripParens(place);
    const x = c.source(inner);
    var at = v;
    var base = inner;
    // The array nearest `base` that `place` indexes, with its type.
    var array: ?Array = null;
    var heap = false;
    while (true) at = switch (at.kind) {
        .field => |f| blk: {
            const written = stripParens(base);
            if (written.kind == .field) base = written.kind.field.object;
            break :blk f.object;
        },
        .payload => |object| object,
        .list_index => |li| blk: {
            const written = stripParens(base);
            if (written.kind == .index) {
                base = written.kind.index.object;
                if (li.at.of == .array) array = .{ .expr = base, .type = li.object.type };
            }
            if (li.at.of != .array) heap = true;
            break :blk li.object;
        },
        // A `String`'s bytes lie outside it, in the binary or on the heap, never in a copy;
        // read only, as no `mut` place reaches them.
        .str_bytes => |object| if (with_mut) return madeHere(c, place, base, at.type, array, with_mut) else object,
        .local => break,
        else => return madeHere(c, place, base, at.type, array, with_mut),
    };
    const l = c.locals.items[at.kind.local];
    // A view held as a copy keeps nothing of the place it views but what a String or
    // slice in it points to, so its address would be the copy's.
    if (!with_mut and !heap and !l.param and @import("facts.zig").heldAsCopy(c, at.kind.local)) {
        const t = l.type.base();
        const held = try c.tn(if (t.isUnion()) t.unionValue().base() else t);
        const y = try c.freshNamed(lastName(inner));
        // A `let` of a part that isn't plain data views it, and is held as a copy again.
        const copy = if (c.isPlain(v.type)) "" else ".clone()";
        try c.report(place.start, "borrow-copy", try c.print("`{s}` views {f} and holds it as a copy: the address of `{s}` would be the copy's, not that of the place `{s}` views", .{ l.name, diag.an(held), x, l.name }), try c.print("take the address through a writable view of that place, `ptr::of(mut …)`; or copy it into a local and take that one's address: `let {s} = {s}{s}`, `ptr::of({s})`", .{ y, x, copy, y }));
        return false;
    }
    if (with_mut or !l.param or l.mut_param or heap) return true;
    const t = try c.tn(l.type);
    try c.report(place.start, "borrow-parameter", try c.print("`{s}` is a parameter taken read-only, which may be a copy of the caller's value, so its address ends with the call", .{l.name}), try c.print("take it as `mut`, `{s}: mut {s}`, and write `ptr::of(mut {s})`", .{ l.name, t, x }));
    return false;
}

/// Reports `place`, given to `ptr::of`, whose value, of type `t` where `base` holds it, is
/// made where it is written; false then.
fn madeHere(c: *Checker, place: *const ast.Expr, base: *const ast.Expr, t: Type, array: ?Array, with_mut: bool) !bool {
    const inner = stripParens(place);
    // `borrowable` already handles a writable address of a whole temporary.
    if (with_mut and base == inner) return true;
    const message = try c.print("`ptr::of` takes the address of a place that stays, and `{s}` is a value made here, which ends with its line", .{c.source(inner)});
    try c.report(place.start, "borrow-value", message, try addressFix(c, inner, base, t, array, with_mut));
    return false;
}

const Array = struct { expr: *const ast.Expr, type: Type };

/// Name the value that holds the place, not the item or field read out of it. A view of
/// plain data is copied where a `let` names it, so the fix names the array it indexes as a
/// slice, a view, and never takes the address of a copy.
fn addressFix(c: *Checker, place: *const ast.Expr, base: *const ast.Expr, t: Type, array: ?Array, with_mut: bool) ![]const u8 {
    const source = c.src.text;
    if (c.viewIn(base, t)) |within| {
        if (with_mut) return "take the address of a place in a named, writable buffer with `ptr::of(mut …)`; this view is read-only";
        if (c.copiedView(t)) {
            const from = if (within.len == 1 and within[0] == .place) try c.print("`{s}`", .{within[0].place.text}) else "the local or parameter that holds it";
            const a = array orelse return c.print("a `let` copies {f}, so naming `{s}` would give C the copy's address: write the place it views, starting from {s}", .{ diag.an(try c.tn(t)), c.source(base), from });
            const item = c.table.list.arrayOf(a.type).?.item;
            const name = try c.freshNamed(lastName(a.expr));
            return c.print("name the array as a slice, a view of it, as in `let {s}: []{s} = {s}`, then write `ptr::of({s}{s})`", .{ name, try c.tn(item), c.source(a.expr), name, source[a.expr.end..place.end] });
        }
    }
    const inner = stripParens(base);
    const name = try c.freshNamed(if (base != place and inner.kind == .method_call) inner.kind.method_call.name.text else "held");
    const fixed = try c.print("ptr::of({s}{s}{s}{s})", .{ if (with_mut) "mut " else "", source[place.start..base.start], name, source[base.end..place.end] });
    if (base == place) return c.print("hold it in a local first, as in `let {s} = {s}`, then write `{s}`", .{ name, c.source(base), fixed });
    return c.print("name what holds it first, as in `{s} {s} = {s}`, then write `{s}`", .{ if (with_mut) "var" else "let", name, c.source(base), fixed });
}

/// Reports `e`, C's `*p`, or `p.*` anywhere but left of `=` (`checkAssign` takes it there):
/// there is no dereference for a read. Of a raw pointer the fix reads through it,
/// `ptr::read(p)`, and of Rust's `*p.add(i)`, `ptr::read(ptr::add(p, i))`; of any other
/// value it is the value itself.
pub fn dereference(c: *Checker, e: *const ast.Expr) !*C.Expr {
    return dereferenceIn(c, e, e);
}

/// `dereference` of `e` written inside `whole`, the parentheses around it, as C's
/// `(*p).x` is: the fix writes over them.
pub fn dereferenceIn(c: *Checker, e: *const ast.Expr, whole: *const ast.Expr) !*C.Expr {
    const u = e.kind.unary;
    const x = c.source(u.operand);
    const operand = stripParens(u.operand);
    // A name is looked up, not read, so a value that isn't a pointer isn't moved by it.
    const t = if (operand.kind == .name) (if (c.findLocal(operand.kind.name)) |i| c.locals.items[i].type else Type.err) else (try c.expr(u.operand, null)).type;
    const added = if (t == .err) try rustAdd(c, operand) else null;
    if (added != null or (t != .err and c.table.list.pointee(t) != null)) {
        try c.reportEdit(u.op_start, "dereference", "there is no dereference: what a raw pointer points to is read with `ptr::read(p)`, which copies it, and marks its line", .{ .start = whole.start, .end = whole.end, .text = try c.print("ptr::read({s})", .{added orelse x}), .import = "std::ptr" });
    } else if (u.op == .deref_after) {
        // Zig's `p.*` outside the left of `=`: the whole write through a view stands only there.
        try c.reportEdit(u.op_start, "dereference", try c.print("`.*` stands only left of `=`, where the whole value is written through a writable view; read, borrowed, or with a field or an item after it, `{s}` is written alone", .{x}), .of(whole, try c.takenText(e, u.operand, t)));
    } else {
        try c.reportEdit(u.op_start, "dereference", "there is no dereference: a name is the value itself, a field marked `indirect` is read as any other field, and a raw pointer is read with `ptr::read(p)`", .of(whole, try c.takenText(e, u.operand, t)));
    }
    return c.err_expr;
}

/// `ptr::add(p, i)` for `e`, Rust's `p.add(i)` or `p.offset(i)`; null for another value.
pub fn rustAdd(c: *Checker, e: *const ast.Expr) !?[]const u8 {
    if (e.kind != .method_call) return null;
    const m = e.kind.method_call;
    if (m.args.len != 1 or !isAdd(m.name.text)) return null;
    return try c.print("ptr::add({s}, {s})", .{ c.source(m.object), c.source(m.args[0]) });
}

/// Whether `name` is another language's function that moves a pointer on, as Rust's
/// `p.add(i)`.
pub fn isAdd(name: []const u8) bool {
    for ([_][]const u8{ "add", "offset", "wrapping_add", "byte_add" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Reports `arg`, `x` or `mut x` given to `p`, a raw `Ptr<T>` parameter of `sig`, named `param`
/// in messages, which the function may keep: a borrow ends with the call, so the address to
/// keep is `ptr::of(x)`. True when it is one; the argument is checked then.
pub fn borrowedByPointer(c: *Checker, sig: *const @import("tables.zig").Signature, arg: *const ast.Expr, p: @import("tables.zig").Signature.Param, param: []const u8) !bool {
    // A `mut` or `own` parameter of a pointer type takes a pointer, borrowed or given.
    if (c.src.in_std or sig.src.in_std or p.mut or p.own) return false;
    const t = if (p.type.isOptional() and p.type.depth() == 1) p.type.item() else p.type;
    if (c.table.list.pointee(t) == null) return false;
    const with_mut = arg.kind == .borrow_mut;
    const place = stripParens(if (with_mut) arg.kind.borrow_mut else arg);
    // A name of a value that isn't a raw pointer, given bare.
    if (!with_mut) {
        if (place.kind != .name) return false;
        const i = c.findLocal(place.kind.name) orelse return false;
        const held = c.locals.items[i].type;
        const h = if (held.isOptional() and held.depth() == 1) held.item() else held;
        if (held == .err or c.table.list.pointee(h) != null) return false;
    }
    try c.argAlone(arg);
    const x = c.source(place);
    const written = try c.print("ptr::of({s}{s})", .{ if (with_mut) "mut " else "", x });
    try c.reportEdit(arg.start, "borrow-pointer", try c.print("{s} of `{s}` is a raw pointer, which `{s}` may keep past the call, and a borrow ends with the call", .{ param, try c.named(sig), try c.named(sig) }), .{ .start = arg.start, .end = arg.end, .text = written, .import = "std::ptr" });
    return true;
}

/// Reports `v`, a returned value, when it is or holds `ptr::of` of a place that ends with
/// the function: a local, or a parameter not taken with `mut`. True when it is one.
pub fn returnedAddress(c: *Checker, v: *const ast.Expr) !bool {
    if (c.src.in_std) return false;
    const e = stripParens(v);
    switch (e.kind) {
        .struct_lit => |lit| {
            for (lit.fields) |f| if (try returnedAddress(c, f.value)) return true;
            return false;
        },
        .array_lit => |items| {
            for (items) |x| if (try returnedAddress(c, x)) return true;
            return false;
        },
        .path_call => |pc| {
            if (!std.mem.eql(u8, pc.module.text, "ptr")) return false;
            if (std.mem.eql(u8, pc.name.text, "add") and pc.args.len == 2) return returnedAddress(c, pc.args[0]);
            if (!std.mem.eql(u8, pc.name.text, "of") or pc.args.len != 1) return false;
            const arg = pc.args[0];
            var root = stripParens(if (arg.kind == .borrow_mut) arg.kind.borrow_mut else arg);
            while (true) root = stripParens(switch (root.kind) {
                .field => |f| f.object,
                .index => |x| x.object,
                else => break,
            });
            if (root.kind != .name) return false;
            const i = c.findLocal(root.kind.name) orelse return false;
            const l = c.locals.items[i];
            if (l.mut_param) return false;
            const said = @import("iterators.zig").said(c);
            const what = if (l.param or l.own_param) try c.print("a parameter not taken with `mut`, which may be a copy that ends with {s}", .{said.body}) else try c.print("a local, which ends with {s}", .{said.body});
            const place = c.source(stripParens(if (arg.kind == .borrow_mut) arg.kind.borrow_mut else arg));
            // An iterator takes no `mut` parameter (`iterator-param`): its item is the value.
            const fix = if (c.iter.sig != null)
                try c.print("yield `{s}` itself", .{place})
            else if (l.type.base() == .string)
                // A byte of a `String` is never borrowed to change, so a `mut` parameter
                // would change nothing.
                try c.print("return `{s}` itself, or take its address with `ptr::of` where the string outlives its use", .{place})
            else
                try c.print("return `{s}` itself, or take the place as a `mut` parameter, `{s}: mut {s}`, and return its address", .{ place, l.name, try c.tn(l.type) });
            try c.report(e.start, "return-address", try c.print("`{s}` is {s}: its address would point at nothing once {s} {s}", .{ l.name, what, said.body, said.ends }), fix);
            return true;
        },
        else => return false,
    }
}

/// Reports `e`, a field read or assigned, where it is written `p->name`, C's (see
/// `pointerField` for a raw pointer `p`): `->` only calls, and a field is read with `.`.
pub fn arrowField(c: *Checker, e: *const ast.Expr) !void {
    const f = e.kind.field;
    const at = f.arrow orelse return;
    // `u8->max`: the constant, in capitals; `typeConstant` leaves it to this one.
    const text = try c.typeConstantText(e) orelse try c.print("{s}.{s}", .{ c.source(f.object), f.name.text });
    try c.reportEdit(at, "arrow-field", try c.print("`->` calls a function that may change the value it is called on, and `{s}` is not called", .{f.name.text}), .{ .start = e.start, .end = e.end, .text = text, .lead = "read a field with `.`: " });
}

/// Reports `e`, a field `p.name` of `t`, a raw pointer, `Ptr<T>` or `?Ptr<T>`: a field is read
/// through one by `ptr::read(p).name`, which reads that field and no byte outside it
/// (design/memory.md, Raw pointers), and a write stores a whole value with `ptr::write`.
/// `write` where `e` is assigned. True when it is one.
pub fn pointerField(c: *Checker, e: *const ast.Expr, t: Type, write: bool) !bool {
    const optional = t.isOptional() and t.depth() == 1 and c.table.list.pointee(t.item()) != null;
    if (!optional and c.table.list.pointee(t) == null) return false;
    const f = e.kind.field;
    const p = c.source(stripParens(f.object));
    const message = try c.print("`{s}` is a raw pointer, {f}, which has no fields: what it points to is read with `ptr::read`, which marks the line", .{ p, diag.an(try c.tn(t)) });
    if (write) {
        try c.report(f.name.start, "pointer-field", message, try c.print("`ptr::write` stores a whole value: `var v = ptr::read({s})`, `v.{s} = …`, then `ptr::write({s}, v)`; or have a C function assign it", .{ p, f.name.text, p }));
        return true;
    }
    const read = try c.print("ptr::read({s}).{s}", .{ p, f.name.text });
    if (optional) {
        try c.report(f.name.start, "pointer-field", message, try c.print("test it first, `if {s} != null {{ … }}`, and read `{s}` inside, which reads that field and no byte outside it", .{ p, read }));
        return true;
    }
    try c.reportEdit(f.name.start, "pointer-field", message, .{ .start = e.start, .end = e.end, .text = read, .import = "std::ptr", .note = ", which reads that field and no byte outside it" });
    return true;
}
