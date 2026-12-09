//! Iterators (design/control-flow.md, Iterators): `iterator (c: C).name(params) Item in c
//! { … yield v … }`, its declaration's rules, its `yield`s, and a call of it anywhere but after
//! `in` of a `for`, which the loop's checks reach (`loops.zig`, `iterate`).
//!
//! An iterator is a function in the table (`Signature.iterator`): its result type is the type of
//! its items, and `in c` makes each item a view of `c`. Its body is checked as that of a function
//! that returns nothing, so a bare `return` ends it and its end needs none; a `yield v` is checked
//! as a `return v` of the declared signature would be (`yieldStmt`), so `v` is an item, a view of
//! `c` or a value moved out, but flow goes on after it.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const Signature = @import("tables.zig").Signature;

/// What `Checker` holds about the iterator whose body is being checked: `c.iter`.
pub const CheckerState = struct {
    /// The iterator's signature as declared, its items' type its `ret`; null outside one.
    sig: ?*const Signature = null,
    /// In an anonymous function written in an iterator's body, whose `yield` would be its own.
    in_anon: bool = false,
    /// The innermost `lock`, `hold` or `taskgroup` block being checked, by its word and offset,
    /// which a `yield` can't leave.
    blocked: ?Block = null,

    pub const Block = struct { word: []const u8, at: u32 };

    pub const walk_state = .{
        .sig = .unchanged, // set once
        .in_anon = .unchanged, // set once
        .blocked = .unchanged, // `within` restores it
    };
};

/// Checks `yield v`. Outside an iterator's own body, or inside a block that holds something
/// to its `}`, it is an error, and `v` is still checked.
pub fn yieldStmt(c: *Checker, y: ast.Yield) !?C.Stmt {
    const sig = c.iter.sig orelse {
        try c.argAlone(y.value);
        if (c.iter.in_anon) {
            try c.report(y.start, "yield-place", "`yield` here would give an item from the anonymous function, a function of its own, and an iterator gives its items from its own body", "keep what the anonymous function finds in a list, and `yield` each item after the call: `for x in found {`, `yield x`, `}`");
        } else if (c.sig) |s| {
            try c.report(y.start, "yield-outside", try c.print("`yield` gives the next item of an iterator, and `{s}` is a function", .{try c.named(s.*)}), try c.print("declare it with `iterator` in place of `fn`, its result type the type of each item, `iterator {s}`, and loop over it after `in` of a `for`; or return the value", .{try iteratorHead(c, s.*)}));
        } else {
            try c.report(y.start, "yield-outside", "`yield` gives the next item of an iterator, and a test is none", "declare an iterator, `iterator (c: C).name() Item { … }`, and loop over it here: `for x in c.name() { … }`");
        }
        return null;
    };
    if (c.iter.blocked) |b| {
        try c.argAlone(y.value);
        try c.report(y.start, "yield-place", try c.print("`yield` runs the loop's body before the next line, and here it would run it inside the `{s}` block on line {d}, which holds what it holds until its `}}`", .{ b.word, c.lineOf(b.at) }), try c.print("copy out what the item needs into a `let` before the block's `}}`, and `yield` after the block", .{}));
        return null;
    }
    // Checked as a `return v` of the declared signature: an item, of its type, a view of
    // what `in` names or a value moved out. One declared `T!E` has had `iterator-error`,
    // whose fix gives `T`: its items are `T`s, so no error of a value or an error is a
    // yield's.
    const item_sig = if (sig.ret) |r| if (r.isUnion()) s: {
        const s = try c.arena.create(Signature);
        s.* = sig.*;
        s.ret = r.unionValue();
        break :s s;
    } else sig else sig;
    const body_sig = c.sig;
    c.sig = item_sig;
    defer c.sig = body_sig;
    const checked = try c.checkReturn(.{ .start = y.start, .value = y.value });
    const ret = (checked orelse return null).ret;
    return .{ .yield = .{ .value = ret.value orelse return null, .loc = ret.loc } };
}

/// The words a `return`'s errors say of the value it gives, which each picks where it is
/// reported. In an iterator's own body, where a `return` takes no value, that value is the
/// item a `yield` gives (`yieldStmt`); so is it for a move reported after the `yield`, as
/// one in an earlier pass of a loop.
pub const Said = struct {
    /// The statement, as a fix writes it: `return x`.
    word: []const u8,
    /// What the function does with its value, after its name: "`f` returns a `String`".
    gives: []const u8,
    /// What the value is moved into, as a move's errors name it.
    into: []const u8,
    /// The type its header names for the value.
    type: []const u8,
    /// What would drop a new value given as a view.
    dropper: []const u8,
    /// What owns the body's locals, and what it does as it drops them: "the function",
    /// "returns".
    body: []const u8,
    ends: []const u8,
    /// Where `return x` hands `x` with no word, and why `own` marks nothing there.
    back: []const u8,
    why: []const u8,
    /// The fix that gives views from it, before its header, as `return a view: `fn …``.
    views: []const u8,
    /// The fix that gives owners from it, before its header.
    owners: []const u8,
};

const returned: Said = .{
    .word = "return",
    .gives = "returns",
    .into = "into the returned value",
    .type = "the return type",
    .dropper = "the caller",
    .body = "the function",
    .ends = "returns",
    .back = "back",
    .why = "every name of the function ends there",
    .views = "return a view",
    .owners = "return an owner",
};

const yielded: Said = .{
    .word = "yield",
    .gives = "yields",
    .into = "into the item yielded",
    .type = "the item type",
    .dropper = "the loop",
    .body = "the iterator",
    .ends = "ends",
    .back = "to the loop",
    .why = "a name yielded is given up there, as one returned is",
    .views = "yield views",
    .owners = "yield owners",
};

/// The words of the value a `return` or a `yield` gives here (see `Said`).
pub fn said(c: *const Checker) Said {
    return if (c.iter.sig != null) yielded else returned;
}

/// `return v` in an iterator: its `return` ends it, and an item is given with `yield`.
pub fn iteratorReturn(c: *Checker, r: ast.Return, v: *const ast.Expr) !void {
    try c.argAlone(v);
    try c.reportEdit(v.start, "iterator-return", try c.print("`{s}` is an iterator: it gives each item with `yield`, and its `return` ends it, so it takes no value", .{try c.named(c.iter.sig.?.*)}), .{ .start = r.start, .end = v.end, .text = try c.print("yield {s}", .{c.source(v)}), .note = ", then `return` on the next line if the iterator ends there" });
}

/// `try` in an iterator's body, on `x`, a `T!E`: an iterator can't fail.
pub fn iteratorTry(c: *Checker, at: u32, x: []const u8) !void {
    try c.report(at, "iterator-try", try c.print("`try` passes an error up, and `{s}` is an iterator, which can't fail: its loop has no error to receive", .{try c.named(c.iter.sig.?.*)}), try c.print("handle the error here, as in `let r = {s}`, then `if r.error != null {{ … }}`; or, for a walk that may fail, declare a function that gives `?T!E`, null past the end, and loop with `for let x = try …`", .{x}));
}

/// The header of `sig`, a function, written as an iterator's: `(c: C).name() T`.
fn iteratorHead(c: *Checker, sig: Signature) ![]const u8 {
    const head = try c.table.head(c.arena, sig);
    const ret = if (sig.ret) |r| try c.tn(r) else "Item";
    const rest = head[(std.mem.indexOf(u8, head, "fn ") orelse 0) + 3 ..];
    const first: usize = if (sig.on_value) 1 else 0;
    return c.print("{s}({s}) {s} {{", .{ rest, if (sig.params.len > first) "…" else "", ret });
}

/// Makes `word`'s block, at `at`, the innermost one a `yield` can't leave, and returns the one
/// before, which the caller restores at the block's end.
pub fn within(c: *Checker, word: []const u8, at: u32) ?CheckerState.Block {
    const outer = c.iter.blocked;
    c.iter.blocked = .{ .word = word, .at = at };
    return outer;
}

/// Reports a call of iterator `sig`, `e`, written `text`, anywhere but after `in` of a `for`:
/// it is no value.
pub fn iteratorCall(c: *Checker, at: u32, sig: Signature, text: []const u8) !void {
    // `for let x = b.each()` names its item already: the fix keeps `x`.
    const pulled: ?[]const u8 = if (c.statement.current) |s| if (s == .local and s.local.pull and s.local.value != null and
        s.local.value.?.start <= at and at < s.local.value.?.end and !std.mem.eql(u8, s.local.name.text, "_")) s.local.name.text else null else null;
    const item = pulled orelse try c.freshNamed("x");
    const keep = if (sig.view != null and sig.ret != null) blk: {
        const copy = try c.copyOf(item, sig.ret) orelse break :blk "";
        break :blk try c.print("; to keep an item, push `{s}` onto a list in the loop's body", .{copy});
    } else "; to keep its items, push each onto a list in the loop's body";
    try c.report(at, "iterator-call", try c.print("`{s}` is an iterator: it gives its items to a `for` loop, written after `in`, and is no value to keep, pass or call alone", .{try c.named(sig)}), try c.print("loop over it: `for {s} in {s} {{`{s}", .{ item, text, keep }));
}

/// The declaration's own rules, reported at `f`'s parts: read-only parameters, an
/// item type, and no error. The signature is still made, so its loops are checked.
pub fn declaration(diags: *diag.List, src: *const diag.Source, f: ast.Fn) !void {
    const writable = f.on_value and f.arrow and f.params[0].isMut() and f.place != null;
    if (writable) {
        var dot = ast.FnHeader.of(f);
        dot.value.?.mode = null;
        dot.place = null;
        const fix = if (f.place.?.maybe)
            "declare the iterator with `.`, a read-only receiver and a nonoptional item `T in receiver`, then put `#also_mut` above it"
        else
            try diags.print("write `{f}` with this body, and put `#also_mut` above it", .{dot});
        try diags.add(src, f.name.start, "also-mut", "a writable iterator is declared by `#also_mut`, not by a separate `->` header", fix);
    }
    for (f.params, 0..) |p, k| {
        const m = p.mode orelse continue;
        if (k == 0 and f.on_value and f.arrow and m.kind == .mut and writable) continue;
        const word = if (m.kind == .mut) "mut" else "own";
        const fix = if (k == 0 and f.on_value and f.arrow)
            try diags.print("take it read-only: `iterator ({s}: {s}).{s}(…)`; a walk that changes what it walks is a function that hands out a place, in a `for let`", .{ p.name.text, p.type_name.text, f.name.text })
        else
            try diags.print("take it read-only: `{s}: {s}`; a walk that changes what it walks is a function that hands out a place, in a `for let`", .{ p.name.text, p.type_name.text });
        try diags.add(src, m.start, "iterator-param", try diags.print("an iterator reads its parameters, which its loop holds read-only to its end, and `{s}` is taken with `{s}`", .{ p.name.text, word }), fix);
    }
    const ret = f.ret orelse {
        try diags.add(src, f.name.start, "iterator-item", try diags.print("an iterator names the type of the items it gives after its parameters, and `{s}` names none", .{f.name.text}), try diags.print("write the item's type after `)`, as in `iterator (c: C).{s}() u32 {{`; with `in c` after it, each item is a view of `c`", .{f.name.text}));
        return;
    };
    if (std.mem.indexOfScalar(u8, ret.text, '!')) |bang| {
        try diags.add(src, ret.start, "iterator-error", try diags.print("an iterator can't fail, and `{s}` gives `{s}`, a value or an error", .{ f.name.text, ret.text }), try diags.print("give `{s}`, and handle each error in the body; a walk that may fail is a function that gives `?{s}{s}`, null past the end, looped over with `for let x = try …`", .{ ret.text[0..bang], ret.text[0..bang], ret.text[bang..] }));
    }
}
