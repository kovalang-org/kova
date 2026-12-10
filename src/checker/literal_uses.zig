//! The type a later use gives an untyped literal: `let x = 5`, `let xs = [1, 2]` and
//! `for b in [0, 1]` have their `untyped-literal` error where nothing gives the literal a
//! type, and the name is declared with none. Its first read where a type is wanted that holds
//! the literal, as `put(b)` for `fn put(b: u8)`, makes the error's fix the edit that writes that
//! type (`use`); with no such use the fix keeps its words and the type that holds every item
//! (`helpers.exampleType`).

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const helpers = @import("helpers.zig");
const stripParens = helpers.stripParens;
const literalsHold = @import("operators.zig").literalsHold;

/// What a `Checker.LocalDecl` holds about a name an untyped literal was given: `l.literal`.
pub const LocalState = struct {
    pending: ?*Pending = null,
};

/// The error of the literal a name was given, waiting for a use to show its type.
pub const Pending = struct {
    /// The error, by its index in the list.
    diag: usize,
    /// The literal as written: the name's value, or the array a loop's name is an item of.
    literal: *const ast.Expr,
    /// The declaration the fix rewrites, as `let x`, from `start` to the literal's end; null
    /// for a loop's name, whose fix writes the type around the array.
    decl: ?[]const u8 = null,
    start: u32 = 0,
    /// The error's fix as reported, in words, which a second use of another type restores.
    words: ?[]const u8 = null,
    /// The type the first use gave the literal, as the fix writes it.
    typed: ?[]const u8 = null,
};

/// Waits for a use of local `i` to give the type of the literal of error `p.diag`.
pub fn bind(c: *Checker, i: u32, p: Pending) !void {
    const at = try c.arena.create(Pending);
    at.* = p;
    at.words = c.diags.items.items[p.diag].fix;
    c.locals.items[i].literal.pending = at;
}

/// A read of local `i`, which has no type, where `want` is wanted: when it holds the literal
/// the local waits on, the literal's error gets the edit that writes it. A later use that
/// gives it another type leaves the fix its words, as no one type serves both.
pub fn use(c: *Checker, i: u32, want: Type) !void {
    const p = c.locals.items[i].literal.pending orelse return;
    const t = if (p.decl == null) try c.table.list.slice(want) else want;
    if (!fits(c, p.literal, t)) return;
    const d = errorOf(c, p) orelse return;
    const ty = try written(c, p.literal, t, true);
    if (p.typed) |first| {
        if (std.mem.eql(u8, first, ty)) return;
        d.fix = p.words;
        d.edit = &.{};
        d.typed_fix = false;
        return;
    }
    p.typed = ty;
    const value = c.source(p.literal);
    const fix = try c.fixOf(if (p.decl) |decl| .{
        .start = p.start,
        .end = p.literal.end,
        .text = try c.print("{s}: {s} = {s}", .{ decl, ty, value }),
        .lead = "write the type its use needs: ",
        .typed = true,
    } else .{
        .start = p.literal.start,
        .end = p.literal.end,
        .text = try c.print("{s}({s})", .{ ty, value }),
        .lead = "give the literal the type its use needs: ",
    });
    d.fix = fix.text;
    d.edit = fix.edit;
    d.typed_fix = fix.typed;
}

/// The error `p` waits on, where it is still at its index: a check that was undone may have
/// dropped it, and another may stand there now.
fn errorOf(c: *Checker, p: *const Pending) ?*@import("../diag.zig").Diagnostic {
    if (p.diag >= c.diags.items.items.len) return null;
    const d = &c.diags.items.items[p.diag];
    const at = c.src.lineCol(p.literal.start);
    if (!std.mem.eql(u8, d.name, "untyped-literal") or d.line != at.line or d.col != at.col or !std.mem.eql(u8, d.file, c.src.name)) return null;
    return d;
}

/// Whether the literal `e` can be written of type `t`: each number fits it, each `null` is
/// an optional's, each array is as long as `t`'s.
fn fits(c: *Checker, e: *const ast.Expr, t: Type) bool {
    const x = stripParens(e);
    switch (x.kind) {
        .null => return t.isOptional(),
        .array_lit => |items| {
            const item = if (c.table.list.arrayOf(t)) |a| if (a.len == items.len) a.item else return false else c.table.list.sliceItem(t) orelse return false;
            for (items) |y| if (!fits(c, y, item)) return false;
            return true;
        },
        else => {
            const n = if (t.isOptional()) t.item() else t;
            if (helpers.fromC(x) != null) return false;
            return if (helpers.hasFloat(x)) n.isFloat() else n.isInt() and literalsHold(x, n);
        },
    }
}

/// The type to write for the literal `e`, which `fits` `t`: `[_]` and its items' for the
/// `outer` array, `[n]` for one inside it; an optional only where it holds `null`.
fn written(c: *Checker, e: *const ast.Expr, t: Type, outer: bool) ![]const u8 {
    const x = stripParens(e);
    if (x.kind == .null) return c.tn(t);
    if (x.kind != .array_lit) return c.tn(if (t.isOptional()) t.item() else t);
    const items = x.kind.array_lit;
    const item = if (c.table.list.arrayOf(t)) |a| a.item else c.table.list.sliceItem(t).?;
    const length = if (outer) "_" else try c.print("{d}", .{items.len});
    // The items' type is the first's, or the optional of it where one is `null`.
    const of = for (items) |y| {
        if (stripParens(y).kind == .null) break try c.tn(item);
    } else if (items.len == 0) try c.tn(item) else try written(c, items[0], item, false);
    return c.print("[{s}]{s}", .{ length, of });
}
