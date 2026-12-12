//! `ptr::copy(dst, src)` (design/memory.md, Raw pointers): a run of items copied between a
//! slice of the program's and the memory a raw pointer points to, either way, destination
//! first, with the count the slice's. The slice written to is borrowed with `mut`, as a C
//! call borrows a buffer (`c_borrow.zig`), and the line is a C call's to the facts after it:
//! one `.items` and one `.pointer`. Also the forms other languages write for it, each fixed
//! to `ptr::copy`: a count (`memcpy`'s and Rust's), arguments in Rust's order, Rust's
//! `copy_nonoverlapping`, `copy_to` and `copy_from`, `ptr::read(p, mut buf)` and
//! `ptr::write(p, items)`, and `c::memcpy` or `c::memmove` given the program's own memory.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const How = @import("views.zig").How;
const Given = @import("views.zig").Given;
const Borrowing = @import("views.zig").Borrowing;
const stripParens = @import("helpers.zig").stripParens;
const isOneOf = @import("helpers.zig").isOneOf;
const pathType = @import("c_borrow.zig").pathType;
const containers = @import("habits/containers.zig");

/// What `ptr::copy` is, for a message.
const what_copy = "`ptr::copy(dst, src)` copies a run of items between a slice and the memory a raw pointer points to, destination first, and the slice gives the count";

/// Checks `ptr::copy(dst, src)`, `e`, on a line of its own: its value, of type `void`; null
/// after an error, which is reported, its arguments checked.
pub fn copy(c: *Checker, e: *const ast.Expr) !?*C.Expr {
    const args = e.kind.path_call.args;
    if (args.len == 3) {
        try counted(c, e, null);
        return null;
    }
    if (args.len != 2) {
        for (args) |a| try c.argAlone(a);
        try c.report(e.start, "argument-count", try c.print("`ptr::copy` takes 2 values, but is given {d}", .{args.len}), "write `ptr::copy(mut buf, p)` to fill `buf` from `p`, or `ptr::copy(p, items)` to copy `items` to `p`");
        return null;
    }
    const dst = args[0];
    const src = args[1];
    if (src.kind == .borrow_mut) {
        const first = try c.argAloneType(dst);
        const second = try c.argAloneType(src);
        if (dst.kind == .borrow_mut) {
            // Two slices, each with `mut`: `=`.
            if (c.table.list.itemsOf(first)) |item| if (c.table.list.itemsOf(second) != null) {
                const message = try c.print("`ptr::copy` copies between a slice and the memory a raw pointer points to, and both are slices: {s}", .{containers.copy_form});
                try containers.reportCopy(c, e, e.kind.path_call.name.start, message, stripParens(dst.kind.borrow_mut), c.source(stripParens(src.kind.borrow_mut)), second, item);
                return null;
            };
            try c.reportEdit(src.start, "extra-mut", "`ptr::copy` reads its second value, the source, so it is passed without `mut`: `mut` marks the slice it writes, the destination, which comes first", .of(src, c.source(src.kind.borrow_mut)));
        } else {
            // Rust's order, `ptr::copy(src, dst, count)`.
            try c.reportEdit(e.start, "copy-order", try c.print("`ptr::copy` takes the destination first, as `buf[..] = src` does, and `{s}` is written: `mut` marks the slice it fills", .{c.source(src.kind.borrow_mut)}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}, {s})", .{ callee(c, e), c.source(src), c.source(dst) }) });
        }
        return null;
    }
    for (args, 0..) |a, k| if (stripParens(a).kind == .null) {
        try c.argAlone(args[1 - k]);
        try c.report(a.start, "null-pointer", "`ptr::copy` is given `null`, which has nothing to copy to or from", "pass the pointer C handed over: a `?Ptr<T>` that holds null copies nothing for an empty slice, and panics for another");
        return null;
    };
    const mark = c.views.borrowed_log.items.len;
    if (dst.kind == .borrow_mut) {
        const b = try written(c, dst) orelse {
            try c.argAlone(src);
            return null;
        };
        defer c.endBorrowed(b.borrowing);
        const p = try pointer(c, e, src, dst, b.items.type) orelse return null;
        try c.borrowedChange(b.borrowing);
        const g: Given = .{ .expr = stripParens(dst.kind.borrow_mut), .at = dst.start, .param = .{ .name = "", .type = .err }, .hold = .write, .receiver = false, .type = b.type, .view = true, .label = "for its destination" };
        if (try c.laterUse(e, g, mark, .call)) return null;
        if (try c.borrowedNarrowed(e, null, args, b.borrowing, .call)) return null;
        return try made(c, e, &.{ .{ .items = b.items }, .{ .pointer = p } });
    }
    // `ptr::copy(p, items)`, or a slice first with no `mut`, Rust's order.
    const first = try c.exprInPlace(dst, null);
    if (first.type == .err) {
        try c.argAlone(src);
        return null;
    }
    if (first.type == .string or c.table.list.itemsOf(first.type) != null) {
        try sliceFirst(c, e, first.type);
        return null;
    }
    const to = try pointee(c, dst, first, src) orelse return null;
    if (!try c.cChanges(dst, first, try c.print("`ptr::copy` changes what `{s}` points to", .{c.source(stripParens(dst))}))) {
        try c.argAlone(src);
        return null;
    }
    const v = try c.exprInPlace(src, null);
    if (v.type == .err) return null;
    if (v.type == .string) {
        const x = c.source(stripParens(src));
        const bytes = try c.print("{s}.bytes()", .{if (stripParens(src).kind == .binary) try c.print("({s})", .{x}) else x});
        try c.reportEdit(src.start, "type-mismatch", try c.print("`ptr::copy` copies the items of a slice, and `{s}` is a `String`, whose bytes are `{s}`", .{ x, bytes }), .of(src, bytes));
        return null;
    }
    if (rawPointer(c, v.type) != null) {
        try twoPointers(c, e);
        return null;
    }
    const item = c.table.list.itemsOf(v.type) orelse {
        try c.report(src.start, "type-mismatch", try c.print("`ptr::copy` copies the items of a slice to `{s}`, and `{s}` is {f}", .{ c.source(stripParens(dst)), c.source(stripParens(src)), diag.an(try c.tn(v.type)) }), "give a `List`, an array or a slice, or a part of one, as `items[0..<n]`");
        return null;
    };
    if (!try fits(c, e, dst, src, to, item)) return null;
    const items = if (c.table.list.isSlice(v.type)) v else try c.wholeSlice(src, v, try c.table.list.slice(item));
    if (items.type == .err) return null;
    return try made(c, e, &.{ .{ .pointer = first }, .{ .items = items } });
}

/// The checked `ptr::copy` of `args`, at `e`.
fn made(c: *Checker, e: *const ast.Expr, args: []const C.CArg) !*C.Expr {
    const v = try c.new(.void, .{ .ptr_copy_items = .{ .args = try c.arena.dupe(C.CArg, args), .loc = c.loc(e.start) } });
    return v;
}

/// `ptr::copy` or `std::ptr::copy`, as `e` writes it.
fn callee(c: *Checker, e: *const ast.Expr) []const u8 {
    const name = e.kind.path_call.name;
    return c.src.text[e.start .. name.start + name.text.len];
}

/// What a raw pointer of type `t`, `Ptr<T>` or `?Ptr<T>`, points to; null for another type.
fn rawPointer(c: *Checker, t: Type) ?Type {
    if (c.table.list.pointee(t)) |to| return to;
    if (t.isOptional() and t.depth() == 1) return c.table.list.pointee(t.item());
    return null;
}

const Written = struct { items: *C.Expr, type: Type, borrowing: Borrowing };

/// `mut place`, `a`, the destination of `ptr::copy`: the slice of its items,
/// borrowed with `mut`, as a C call borrows a buffer. Null after an error.
fn written(c: *Checker, a: *const ast.Expr) !?Written {
    const place = a.kind.borrow_mut;
    const inner = stripParens(place);
    const whole = if (inner.kind == .slice) inner.kind.slice.object else inner;
    const how: How = .{ .arrow = false, .callee = "ptr::copy", .param = "its destination", .short = "copy", .want = .err };
    const mark = c.views.borrowed_log.items.len;
    if (try pathType(c, whole) == .string) {
        try c.argAlone(place);
        try stringWritten(c, place);
        return null;
    }
    if (!try c.borrowable(whole, how, null)) return null;
    try c.enterInPlace(whole);
    const v = try c.placeExpr(whole);
    c.leaveInPlace();
    if (v.type == .err) return null;
    if (v.type.base() == .string) {
        try stringWritten(c, place);
        return null;
    }
    const item = c.table.list.itemsOf(v.type) orelse {
        if (inner.kind == .slice) {
            _ = try c.sliceOf(inner, v, mark);
            return null;
        }
        const x = c.source(inner);
        if (rawPointer(c, v.type) != null) {
            try c.reportEdit(a.start, "extra-mut", try c.print("`{s}` is a raw pointer, {f}, which `ptr::copy` follows as it is: `mut` marks a slice it writes", .{ x, diag.an(try c.tn(v.type)) }), .of(a, x));
        } else {
            try c.report(place.start, "type-mismatch", try c.print("`ptr::copy` fills the items of a slice, and `{s}` is {f}", .{ x, diag.an(try c.tn(v.type)) }), "give a `List`, an array or a slice, or a part of one, as `mut buf[0..<n]`; a value of its own is written with `ptr::write(p, x)` or read with `ptr::read(p)`");
        }
        return null;
    };
    const borrow = try c.borrowedRef(whole, v, v.type, how) orelse return null;
    if (try @import("c_structs.zig").itemsOff(c, whole, borrow.value)) {
        c.endBorrowed(borrow.borrowing);
        return null;
    }
    const items = if (inner.kind == .slice)
        try c.sliceOf(inner, v, mark)
    else if (c.table.list.isSlice(v.type))
        v
    else if (c.table.list.arrayOf(v.type) != null)
        try c.arraySlice(v)
    else
        try c.new(try c.table.list.slice(item), .{ .as_slice = v });
    if (items.type == .err) {
        c.endBorrowed(borrow.borrowing);
        return null;
    }
    const address = try c.madeFor(borrow.value, items);
    if (c.table.export_facts) try @import("facts.zig").noteWritableItems(c, address, c.scratchAlloc());
    return .{ .items = address, .type = v.type, .borrowing = borrow.borrowing };
}

fn stringWritten(c: *Checker, place: *const ast.Expr) !void {
    try c.report(place.start, "string-bytes", try c.print("the bytes of a `String` can't change, so `ptr::copy` can't fill `{s}`", .{c.source(stripParens(place))}), "fill a `List<u8>` or an array, as `var buf = List<u8>.filled(n, 0)` and `ptr::copy(mut buf, p)`; `String.over(buf).clone()` makes a string of them");
}

/// The raw pointer `a`, the source of `ptr::copy` at `e` that fills `dst`, a slice of type
/// `slice`: checked, null after an error.
fn pointer(c: *Checker, e: *const ast.Expr, a: *const ast.Expr, dst: *const ast.Expr, slice: Type) !?*C.Expr {
    const v = try c.exprInPlace(a, null);
    if (v.type == .err) return null;
    const item = c.table.list.itemsOf(slice).?;
    if (rawPointer(c, v.type) == null) {
        if (c.table.list.itemsOf(v.type) != null or v.type == .string) {
            const message = try c.print("`ptr::copy` copies between a slice and the memory a raw pointer points to, and `{s}` is {f}: {s}", .{ c.source(stripParens(a)), diag.an(try c.tn(v.type)), containers.copy_form });
            try containers.reportCopy(c, e, e.kind.path_call.name.start, message, stripParens(dst.kind.borrow_mut), c.source(stripParens(a)), v.type, item);
            return null;
        }
        try c.report(a.start, "type-mismatch", try c.print("`ptr::copy` fills `{s}` from the memory a raw pointer points to, and `{s}` is {f}", .{ c.source(stripParens(dst.kind.borrow_mut)), c.source(stripParens(a)), diag.an(try c.tn(v.type)) }), "give a `Ptr<T>` or a `?Ptr<T>`, as C hands over, or `ptr::add(p, i)` of one");
        return null;
    }
    const to = try pointee(c, a, v, null) orelse return null;
    if (!try fits(c, e, a, dst, to, item)) return null;
    return v;
}

/// What `v`, the raw pointer `a`, the pointer of `ptr::copy`, points to; null after
/// an error, which is reported, `rest` checked then.
fn pointee(c: *Checker, a: *const ast.Expr, v: *C.Expr, rest: ?*const ast.Expr) !?Type {
    const to = rawPointer(c, v.type) orelse {
        if (rest) |r| try c.argAlone(r);
        try c.report(a.start, "type-mismatch", try c.print("`ptr::copy` copies between a slice and the memory a raw pointer points to, and `{s}` is {f}", .{ c.source(stripParens(a)), diag.an(try c.tn(v.type)) }), "give a `Ptr<T>` or a `?Ptr<T>`, as C hands over, or `ptr::add(p, i)` of one; then the slice");
        return null;
    };
    return to;
}

/// Whether a slice of `item`s, `slice`, and a pointer to `to`, `p`, copy plain data of one
/// type, given to `ptr::copy` at `e`; a byte slice takes an `AnyPtr` too. Reports it if not.
fn fits(c: *Checker, e: *const ast.Expr, p: *const ast.Expr, slice: *const ast.Expr, to: Type, item: Type) !bool {
    const x = c.source(stripParens(p));
    const s = c.source(stripParens(if (slice.kind == .borrow_mut) slice.kind.borrow_mut else slice));
    if (to == .void) {
        if (item == .u8) return true;
        try c.report(p.start, "type-mismatch", try c.print("`{s}` is an `AnyPtr`, which points to something the program can't name, and `{s}` holds `{s}`s: only a slice of bytes takes it", .{ x, s, try c.tn(item) }), try c.print("cast it to the pointer it is on a typed binding first, as `let typed: Ptr<{s}> = ptr::cast({s})`, and copy from that", .{ try c.tn(item), x }));
        return false;
    }
    if (to != item) {
        try c.report(p.start, "type-mismatch", try c.print("`ptr::copy` copies items of one type, and `{s}` points to `{s}`s where `{s}` holds `{s}`s", .{ x, try c.tn(to), s, try c.tn(item) }), try c.print("give a slice of `{s}`s, or cast the pointer on a typed binding first, as `let typed: Ptr<{s}> = ptr::cast({s})`", .{ try c.tn(to), try c.tn(item), x }));
        return false;
    }
    return @import("pointers.zig").copies(c, e, p, to, "copy");
}

/// Reports `ptr::copy(items, p)`, `e`, a slice first with no `mut`, whose first argument is
/// of type `t`. Where `p` is a raw pointer it reads two ways that copy in opposite
/// directions, Rust's order or a `mut` left out, so the fix names both; a `String`, whose
/// bytes can't change, is only read: the copy of its bytes to `p`, as an edit. Its second
/// argument is checked.
fn sliceFirst(c: *Checker, e: *const ast.Expr, t: Type) !void {
    const args = e.kind.path_call.args;
    const second = try c.argAloneType(args[1]);
    const x = c.source(stripParens(args[0]));
    const y = c.source(stripParens(args[1]));
    if (rawPointer(c, second) != null) {
        const message = try c.print("`ptr::copy` takes the destination first, as `buf[..] = src` does, and a slice it fills carries `mut`: `{s}` comes first with none", .{x});
        if (t == .string) {
            const bytes = if (stripParens(args[0]).kind == .binary) try c.print("({s}).bytes()", .{x}) else try c.print("{s}.bytes()", .{x});
            try c.reportEdit(e.start, "copy-order", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}, {s})", .{ callee(c, e), y, bytes }) });
            return;
        }
        try c.report(e.start, "copy-order", message, try c.print("to fill `{s}` from `{s}`, write `{s}(mut {s}, {s})`; to copy `{s}` to the memory `{s}` points to, write `{s}({s}, {s})`", .{ x, y, callee(c, e), x, y, x, y, callee(c, e), y, x }));
        return;
    }
    if (c.table.list.itemsOf(second)) |item| if (c.table.list.itemsOf(t)) |_| {
        const message = try c.print("`ptr::copy` copies between a slice and the memory a raw pointer points to, and both are slices: {s}", .{containers.copy_form});
        return containers.reportCopy(c, e, e.kind.path_call.name.start, message, stripParens(args[0]), y, second, item);
    };
    try c.report(args[1].start, "type-mismatch", try c.print("`ptr::copy` copies between a slice and the memory a raw pointer points to, and `{s}` is {f}", .{ y, diag.an(try c.tn(second)) }), what_copy);
}

/// Reports `e`, `ptr::copy(p, q)` of two raw pointers.
fn twoPointers(c: *Checker, e: *const ast.Expr) !void {
    if (c.src.in_std)
        return c.report(e.start, "copy-pointers", "`ptr::copy` copies between a slice and the memory a raw pointer points to, and both are raw pointers", "`std` moves items between two raw pointers with `ptr::move_items(to, from, count)`");
    try c.report(e.start, "copy-pointers", "`ptr::copy` copies between a slice and the memory a raw pointer points to, and both are raw pointers: nothing of the program's says how many items either holds", "copy between two of C's buffers in C, with `memmove(to, from, n)` declared by `#include <string.h>` in `c.h`, called as `c::memmove`; or copy one side into a slice of the program's first");
}

/// Reports `e`, a copy of the other languages' with a count, or a name `std::ptr` lacks:
/// `ptr::copy(dst, src, n)`, Rust's `ptr::copy_nonoverlapping(src, dst, n)`, `copy_to(p,
/// dst)`, `copy_from(p, src)`. `dst_at` is the argument the copy writes, where the name
/// says (null for `ptr::copy`, where only `mut` or a `String` says it). Each argument is
/// checked; the fix is `ptr::copy` of the slice, cut to the count: an edit where the way is
/// sure, else words naming both ways.
pub fn counted(c: *Checker, e: *const ast.Expr, dst_at: ?usize) !void {
    const call = e.kind.path_call;
    const args = call.args;
    var types: [3]Type = .{ .err, .err, .err };
    for (args, 0..) |a, k| {
        const t = try c.argAloneType(a);
        if (k < 3) types[k] = t;
    }
    const own = std.mem.eql(u8, call.name.text, "copy");
    const message = if (own)
        try c.print("`ptr::copy` takes no count: the slice it copies to or from gives it, so the copy can't run past it", .{})
    else
        try c.print("`std::ptr` has no function `{s}`: {s}", .{ call.name.text, what_copy });
    if (args.len < 2 or args.len > 3) return c.report(call.name.start, "unknown-function", message, "write `ptr::copy(mut buf, p)` to fill `buf` from `p`, or `ptr::copy(p, items)` to copy `items` to `p`");
    // The slice and the pointer, whichever order they come in.
    const slice_at: usize = for (0..2) |k| {
        if (args[k].kind == .borrow_mut or types[k] == .string or c.table.list.itemsOf(types[k]) != null) break k;
    } else {
        if (rawPointer(c, types[0]) != null and rawPointer(c, types[1]) != null) return twoPointers(c, e);
        return c.report(call.name.start, "unknown-function", message, "write `ptr::copy(mut buf, p)` to fill `buf` from `p`, or `ptr::copy(p, items)` to copy `items` to `p`");
    };
    const p_at = 1 - slice_at;
    const a = args[slice_at];
    const fills = a.kind == .borrow_mut or dst_at == slice_at;
    if (rawPointer(c, types[p_at]) == null or (fills and types[slice_at] == .string)) {
        return c.report(call.name.start, "unknown-function", message, "write `ptr::copy(mut buf, p)` to fill `buf` from `p`, or `ptr::copy(p, items)` to copy `items` to `p`");
    }
    const place = stripParens(if (a.kind == .borrow_mut) a.kind.borrow_mut else a);
    var s = c.source(place);
    if (types[slice_at] == .string) s = try c.print("{s}.bytes()", .{s});
    if (args.len == 3) s = try cut(c, place, s, args[2]) orelse
        return c.report(call.name.start, "unknown-function", message, "write `ptr::copy(mut buf, p)` to fill `buf` from `p`, or `ptr::copy(p, items)` to copy `items` to `p`, with the slice cut to the run, as `buf[a..<b]`");
    const p = c.source(stripParens(args[p_at]));
    if (own and a.kind != .borrow_mut and types[slice_at] != .string) {
        // No `mut` says which way: Rust's `ptr::copy(src, dst, n)` and C's `memcpy(dst,
        // src, n)` copy in opposite directions.
        return c.report(call.name.start, "unknown-function", message, try c.print("to fill `{s}` from `{s}`, write `ptr::copy(mut {s}, {s})`; to copy `{s}` to the memory `{s}` points to, write `ptr::copy({s}, {s})`", .{ c.source(place), p, s, p, c.source(place), p, p, s }));
    }
    const text = if (fills) try c.print("ptr::copy(mut {s}, {s})", .{ s, p }) else try c.print("ptr::copy({s}, {s})", .{ p, s });
    try c.reportEdit(call.name.start, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = text, .import = "std::ptr" });
}

/// `s`, the text of `place`, a slice, or of the bytes of a `String` where it is one, cut
/// to its first `n` items: as it is where `n` is its length; of a slice from `a` written
/// with no end, the run from `a`. Null where `place` is a slice with an end.
fn cut(c: *Checker, place: *const ast.Expr, s: []const u8, n: *const ast.Expr) !?[]const u8 {
    const count = c.source(stripParens(n));
    if (std.mem.eql(u8, count, try c.print("{s}.len()", .{s}))) return s;
    if (std.mem.endsWith(u8, s, ".bytes()") and std.mem.eql(u8, count, try c.print("{s}.len()", .{s[0 .. s.len - ".bytes()".len]}))) return s;
    if (place.kind == .slice) {
        const x = place.kind.slice;
        if (x.end != null) return null;
        const object = c.source(x.object);
        const start = x.start orelse return try c.print("{s}[..<{s}]", .{ object, try c.boundText(n) });
        const a = try c.boundText(start);
        return try c.print("{s}[{s}..<({s} + {s})]", .{ object, a, a, count });
    }
    return try c.print("{s}[0..<{s}]", .{ s, try c.boundText(n) });
}

/// Reports `e`, `ptr::read(p, mut buf)` or `ptr::read(p, buf)`, a run read into a slice:
/// `ptr::copy(mut buf, p)`. True when it is one; its arguments are checked then.
pub fn readInto(c: *Checker, e: *const ast.Expr) !bool {
    const args = e.kind.path_call.args;
    if (args.len != 2) return false;
    const t = try c.argAloneType(args[1]);
    if (args[1].kind != .borrow_mut and c.table.list.itemsOf(t) == null) {
        // Not a slice: the count's error is the call's.
        try c.argAlone(args[0]);
        try c.report(e.start, "argument-count", "`ptr::read` takes 1 value, but is given 2", "write `ptr::read(p)`, and item `i` of a C array `ptr::read(ptr::add(p, i))`");
        return true;
    }
    try c.argAlone(args[0]);
    const buf = c.source(stripParens(if (args[1].kind == .borrow_mut) args[1].kind.borrow_mut else args[1]));
    try c.reportEdit(e.kind.path_call.name.start, "unknown-function", "`ptr::read` reads one item: a run of them is copied into a slice with `ptr::copy(mut buf, p)`, the destination first, and the slice gives the count", .{ .start = e.start, .end = e.end, .text = try c.print("{s}(mut {s}, {s})", .{ try copyCallee(c, e), buf, c.source(stripParens(args[0])) }) });
    return true;
}

/// The callee of `e`, `ptr::read` or `std::ptr::write`, renamed to `copy`.
fn copyCallee(c: *Checker, e: *const ast.Expr) ![]const u8 {
    const name = e.kind.path_call.name;
    return c.print("{s}copy", .{c.src.text[e.start..name.start]});
}

/// Reports `ptr::write(p, items)`, `e`, whose second argument, checked as `v`, is a run of
/// what `p` points to, `to`: `ptr::copy(p, items)`. True when it is one.
pub fn writeRun(c: *Checker, e: *const ast.Expr, v: *const C.Expr, to: Type) !bool {
    const args = e.kind.path_call.args;
    const item = c.table.list.itemsOf(v.type) orelse return false;
    if (item != to) return false;
    try c.reportEdit(e.kind.path_call.name.start, "unknown-function", try c.print("`ptr::write` writes one item, and `{s}` is a run of them: a run is copied with `ptr::copy(p, items)`, and the slice gives the count", .{c.source(stripParens(args[1]))}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}, {s})", .{ try copyCallee(c, e), c.source(stripParens(args[0])), c.source(stripParens(args[1])) }) });
    return true;
}

/// Reports `c::memcpy` or `c::memmove`, `e`, of C function `name`, whose arguments `args`
/// are checked: one that is the program's own memory, whose length nothing checks the
/// count against. Its fix is `ptr::copy`: an edit where the count is the buffer's length or
/// cuts a clear run of its bytes. True when it is one.
pub fn memcpy(c: *Checker, e: *const ast.Expr, name: []const u8, args: []const C.CArg) !bool {
    if (!isOneOf(name, &.{ "memcpy", "memmove" }) or args.len != 3) return false;
    const written_args = e.kind.path_call.args;
    const own_at: usize = for (0..2) |k| {
        if (ownMemory(args[k])) break k;
    } else return false;
    const a = written_args[own_at];
    const place = stripParens(if (a.kind == .borrow_mut) a.kind.borrow_mut else a);
    const x = c.source(place);
    const how = if (own_at == 0) "writes" else "reads";
    const message = try c.print("`c::{s}` is given `{s}`, the program's own memory, and {s} as many bytes as its count says, which nothing checks against `{s}`: past its end, {s}", .{ name, x, how, x, if (own_at == 0) "it writes over the program's memory" else "it copies what lies beyond" });
    const other = 1 - own_at;
    const words = "copy between a slice and a raw pointer with `ptr::copy(mut buf, p)` or `ptr::copy(p, items)`, whose count is the slice's: cut the slice to the run, as `buf[0..<n]`; a single value is read with `ptr::read(p)` and written with `ptr::write(p, x)`";
    if (ownMemory(args[other])) {
        return reportTrue(c, e, "c-memcpy", message, try c.print("between the program's own lists, arrays and slices, copy with `=`, as `dst[..<n] = src[..<n]`, for plain data", .{}));
    }
    if (args[other] != .pointer) return reportTrue(c, e, "c-memcpy", message, words);
    // An edit where the count is in bytes and `ptr::copy` takes the pair: byte items and a
    // pointer to them, or an untyped one for `u8`.
    const to = rawPointer(c, args[other].pointer.type) orelse .err;
    const bytes: ?[]const u8 = switch (args[own_at]) {
        .items => |v| if (c.table.list.itemsOf(v.type)) |item| (if ((item == .u8 or item == .i8) and (to == item or (to == .void and item == .u8))) x else null) else null,
        .string => if (own_at == 1 and (to == .u8 or to == .void)) try c.print("{s}.bytes()", .{if (place.kind == .binary) try c.print("({s})", .{x}) else x}) else null,
        else => null,
    };
    const s = try cut(c, place, bytes orelse return reportTrue(c, e, "c-memcpy", message, words), written_args[2]) orelse return reportTrue(c, e, "c-memcpy", message, words);
    const p = c.source(stripParens(written_args[other]));
    const text = if (own_at == 0) try c.print("ptr::copy(mut {s}, {s})", .{ s, p }) else try c.print("ptr::copy({s}, {s})", .{ p, s });
    try c.reportEdit(e.start, "c-memcpy", message, .{ .start = e.start, .end = e.end, .text = text, .import = "std::ptr", .note = ", whose count is the slice's" });
    return true;
}

fn reportTrue(c: *Checker, e: *const ast.Expr, rule: []const u8, message: []const u8, fix: []const u8) !bool {
    try c.report(e.start, rule, message, fix);
    return true;
}

/// Whether `a`, an argument of a C call, is the program's own memory: a buffer, a value
/// borrowed or read through a pointer, or a string's bytes.
fn ownMemory(a: C.CArg) bool {
    return switch (a) {
        .items, .borrowed, .read, .string, .counted, .context => true,
        .value, .null, .pointer => false,
    };
}
