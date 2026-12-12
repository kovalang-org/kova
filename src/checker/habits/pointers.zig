//! Raw-pointer habits: other languages' ways to follow a pointer, take an address or copy a
//! run, and the functions of `std::ptr` a package calls in their place (design/memory.md,
//! Raw pointers): Rust's `p.add(i)` and `p.read()`, `ptr::addr_of(x)`, a view of the memory,
//! `String.from_c(p)`, and Rust's `ptr::copy_nonoverlapping` and its kin (`ptr_copy.zig`).

const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const isAdd = @import("../pointers.zig").isAdd;
const package_forms = @import("../pointers.zig").package_forms;

pub const call_rows = [_]habits.Row{
    // Rust's `ptr::addr_of!(x)` and `addr_of_mut!`, read as calls, and the names of an address
    // in other languages.
    .{ .module = "std::ptr", .names = &.{ "address_of", "addr_of", "addr_of_mut", "address", "from_ref", "from_mut", "ref" }, .handler = addressOf },
    // A view of the memory a pointer points to, as Rust's `slice::from_raw_parts(p, n)`.
    .{ .module = "std::ptr", .names = &.{ "view", "slice", "from_raw_parts", "as_slice", "deref", "get" }, .handler = view },
    // Rust's copies, `ptr::copy_nonoverlapping(src, dst, n)` and the pointer methods
    // `p.copy_to(dst, n)` and `p.copy_from(src, n)` written as functions, and C's `memcpy`.
    .{ .module = "std::ptr", .names = &.{ "copy_nonoverlapping", "copy_to", "copy_to_nonoverlapping", "copy_from", "copy_from_nonoverlapping", "memcpy", "memmove" }, .handler = copyNamed },
};

pub const value_rows = [_]habits.ValueRow{.{ .handler = pointerMethod }};

/// `ptr::addr_of(x)`, `ptr::addr_of_mut(x)` and the like: `ptr::of(x)`, with `mut` where it
/// was written or the name says so.
fn addressOf(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std or s.args.len != 1) return false;
    const a = s.args[0];
    const with_mut = a.kind == .borrow_mut or std.mem.endsWith(u8, s.name, "_mut");
    const place = if (a.kind == .borrow_mut) a.kind.borrow_mut else a;
    try c.argAlone(place);
    const written = try c.print("ptr::of({s}{s})", .{ if (with_mut) "mut " else "", c.source(place) });
    try c.reportEdit(s.name_at, "unknown-function", try c.print("`std::ptr` has no function `{s}`: the address of a place is `ptr::of(x)`, or `ptr::of(mut x)` where C writes there", .{s.name}), .{ .start = s.e.start, .end = s.e.end, .text = written, .import = "std::ptr" });
    return true;
}

/// `ptr::view(p, n)` and the like: a pointer is followed by a copy of what it points to.
fn view(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.name_at, "unknown-function", try c.print("`std::ptr` has no function `{s}`: what a pointer points to is copied out where it is read, so nothing of C's is held after the line", .{s.name}), "copy a counted byte buffer with `ptr::read_bytes(p, n)`, an item with `ptr::read(ptr::add(p, i))`, or a C string with `ptr::read_string(p)`");
    return true;
}

/// Rust's `ptr::copy_nonoverlapping(src, dst, n)`, `ptr::copy_to(p, dst)`, `ptr::copy_from(p,
/// src)` and C's `ptr::memcpy(dst, src, n)`: `ptr::copy` of the slice, in its order, the
/// destination first; the argument each name writes is the one Rust's or C's writes.
fn copyNamed(c: *Checker, s: Shape) habits.Error!bool {
    const dst_at: usize = if (isOneOf(s.name, &.{ "copy_from", "copy_from_nonoverlapping", "memcpy", "memmove" })) 0 else 1;
    try @import("../ptr_copy.zig").counted(c, s.e, dst_at);
    return true;
}

/// `p.add(i)`, `p.read()`, `p.write(x)` and any other function called on `p`, a raw pointer,
/// which has none: a line that follows one is marked `ptr::`.
fn pointerMethod(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (c.src.in_std) return false;
    const to = if (t.isOptional() and t.depth() == 1) t.item() else t;
    if (c.table.list.pointee(to) == null) return false;
    const call = e.kind.method_call;
    const name = call.name.text;
    for (call.args) |a| try c.argAlone(a);
    const p = c.source(call.object);
    const message = try c.print("`{s}` is {f}, a raw pointer, which has no functions: each line that follows one is marked `ptr::`", .{ p, diag.an(try c.tn(t)) });
    const written: ?[]const u8 = if (isAdd(name) and call.args.len == 1)
        try c.print("ptr::add({s}, {s})", .{ p, c.source(call.args[0]) })
    else if (isOneOf(name, &.{ "read", "read_unaligned", "read_volatile", "deref", "get" }) and call.args.len == 0)
        try c.print("ptr::read({s})", .{p})
    else if (isOneOf(name, &.{ "write", "write_unaligned", "write_volatile", "set" }) and call.args.len == 1)
        try c.print("ptr::write({s}, {s})", .{ p, c.source(call.args[0]) })
    else
        null;
    if (written) |w| {
        try c.reportEdit(call.name.start, "pointer-function", message, .{ .start = e.start, .end = e.end, .text = w, .import = "std::ptr" });
    } else if (isOneOf(name, &.{ "cast", "cast_mut", "cast_const", "as_ptr", "as_mut_ptr", "as_ref", "as_mut" })) {
        // Rust's `p.cast::<T>()`: put the target on a typed binding.
        try c.report(call.name.start, "pointer-function", try c.print("{s}, and a cast is written on a typed binding", .{message}), try c.print("write `let typed: {s}*Buf = ptr::cast({s})`", .{ if (t.isOptional()) "?" else "", p }));
    } else {
        try c.report(call.name.start, "pointer-function", message, package_forms);
    }
    return true;
}

/// Reports `e`, `String.from_c(p)` and the like: the walk to a NUL is `ptr::read_string(p)`,
/// which the line's `ptr::` marks. Returns whether it did; its argument is checked then.
pub fn stringFromC(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    const m = e.kind.method_call;
    if (m.args.len != 1 or !isOneOf(m.name.text, &.{ "from_c", "from_c_str", "from_cstr", "from_ptr", "from_raw" })) return false;
    try c.argAlone(m.args[0]);
    try c.reportEdit(m.name.start, "unknown-function", try c.print("`String` has no function `{s}`: a C string is read with `ptr::read_string(p)`, which copies its bytes up to the NUL into a `?String`, null for a null `p`", .{m.name.text}), .{ .start = e.start, .end = e.end, .text = try c.print("ptr::read_string({s})", .{c.source(m.args[0])}), .import = "std::ptr" });
    return true;
}
