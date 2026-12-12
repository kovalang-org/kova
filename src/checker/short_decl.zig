//! Go's short declaration, `x := v`, which the parser reads as the `let` or `var` it means
//! (`ast.Local.go`), reported with what the fix writes: an assignment where the name is
//! declared already, one value where Go's names a pair, and, once the body is checked, `var`
//! where the name changes. The form is syntax the language doesn't have, so like a parse
//! error it stays an error in code no test reaches.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const needsContext = @import("helpers.zig").needsContext;

pub const name = "short-decl";

/// A local declared with `x := v`, reported once its body is checked (`report`).
pub const Pending = struct {
    /// The offset of the `:=`.
    at: u32,
    /// What the edit writes over: from the name to the value's end, or that of Go's test
    /// of the error; in the header of an `if`, its `if`, which the edit moves to the next
    /// line (`also`).
    start: ?u32 = null,
    end: u32,
    /// What the edit writes after the keyword and the name, ` = v` or ` = try f()`.
    rest: []const u8,
    note: []const u8 = "",
    also: []const diag.Piece = &.{},
    /// Written in the header of an `if`.
    header: bool = false,
    /// Written in the header of Go's `switch`, which the edit writes `match`.
    match: bool = false,
    /// In the header of an `if` the edit can't move it from, the words that say where.
    words: ?[]const u8 = null,
    /// In the header of an `if`, a later declaration of the name in the block, which Go's
    /// scope of the `if` allows: its `shadowing` is this error's, which renames this one.
    again: ?struct { line: u32, rename: []const u8 } = null,
    /// The modules the type in `rest` names that the file doesn't import.
    imports: []const []const u8 = &.{},
    /// The name of the error Go's test after it tests, `err` of `if err != nil`.
    err: ?[]const u8 = null,
};

/// Checks `l`, written `x := v` (`go`), as what it means.
pub fn stmt(c: *Checker, l: ast.Local, go: *const ast.Local.Go) !?C.Stmt {
    if (go.more.len > 0 and go.check == null) return pair(c, l, go);
    const value = l.value.?;
    var read = l;
    read.go = null;
    if (go.check != null) {
        const tried = try c.arena.create(ast.Expr);
        tried.* = .{ .start = value.start, .end = value.end, .kind = .{ .@"try" = value } };
        read.value = tried;
    }
    // The edit writes the declaration's start, `let x =`, and leaves the value where it is;
    // with Go's test, the whole of it; in the header of an `if`, the whole of it, on the
    // line before the `if`.
    const shown = if (go.check != null) try c.print("try {s}", .{c.source(value)}) else c.source(value);
    const moved = if (go.check == null) go.header else null;
    const end = if (go.check) |k| k.end else go.at + 2;
    const rest = if (go.check != null or moved != null) try c.print(" = {s}", .{shown}) else " =";
    const note = if (go.check != null) "" else try c.print(" in place of `{s} :=`", .{l.name.text});
    const before = if (moved) |h| try beforeIf(c, h) else null;
    // The `try` Go's test is read as stands only where it can pass the error up: else
    // the error says what does (`fits`).
    const outer = c.statement.go_try;
    defer c.statement.go_try = outer;
    c.statement.go_try = if (go.check != null) .{ .e = read.value.? } else null;
    // `_ := f()`, `_, err := f()`: a value kept by no name is the call on its own line.
    if (std.mem.eql(u8, l.name.text, "_")) {
        const checked = try c.stmt(.{ .expr = read.value.? });
        if (unfit(c)) |t| return words(c, l, go, t, false, checked);
        const message = if (go.check != null) try pairMessage(c, go.more[0].text) else "there is no `:=`, and `_` keeps nothing: a call whose value isn't kept is a line of its own";
        try c.reportEdit(go.at, name, message, .{ .start = l.start, .end = if (go.check) |k| k.end else value.end, .text = shown, .fragment = true });
        return checked;
    }
    if (c.findLocal(l.name.text)) |i| {
        // A name means one thing in a function, so the `:=` changes the one declared.
        const target = try c.arena.create(ast.Expr);
        target.* = .{ .start = l.name.start, .end = l.name.start + @as(u32, @intCast(l.name.text.len)), .kind = .{ .name = l.name.text } };
        const body = if (c.sig == null) "a test" else "a function";
        // Go's `if x := v; …` declares a second `x`, for the `if` only, and leaves the
        // first as it was after it: the fix is another name, in words, which the uses in
        // the `if` take. The value is checked alone, as no `x` is changed. The `x` of an
        // `if` before it ended at its `}`, and is changed, as Go's are one after the other.
        const earlier_header = if (c.locals.items[i].short_decl) |p| p.header else false;
        if (moved != null and !earlier_header) {
            _ = try c.exprAny(value, if (needsContext(value)) .err else null);
            const fresh = try c.freshNamed(l.name.text);
            const where = before.?.words orelse std.mem.trimStart(u8, before.?.note, " ");
            const word = if (moved.?.match) "`switch`" else "`if`";
            try c.report(go.at, name, try c.print("there is no `:=`, and `{s}` is declared already, on line {d}: Go's `{s}` in the header of {s} {s} is a second one, for the {s} only, and a name means one thing throughout {s}", .{ l.name.text, c.locals.items[i].line, l.name.text, if (moved.?.match) "a" else "an", word, word, body }), try c.print("declare it under another name, as `let {s} = {s}`, {s}; and write `{s}` for `{s}` in the {s}", .{ fresh, shown, where, fresh, l.name.text, if (moved.?.match) "`match`" else "`if`" }));
            return null;
        }
        const checked = try c.stmt(.{ .assign = .{ .target = target, .op = null, .op_start = go.at, .value = read.value.? } });
        if (unfit(c)) |t| return words(c, l, go, t, true, checked);
        const message = try c.print("there is no `:=`, and `{s}` is declared already, on line {d}: a name means one thing throughout {s}, so this changes it", .{ l.name.text, c.locals.items[i].line, body });
        const second = "; for a second value beside it, declare it under another name";
        if (moved != null) {
            const b = before.?;
            const assign = try c.print("{s}{s}", .{ l.name.text, rest });
            if (b.words) |w| {
                try c.report(go.at, name, message, try c.print("to change it, write `{s}` {s}{s}", .{ assign, w, second }));
            } else try c.reportEdit(go.at, name, message, .{ .start = b.start, .end = b.end, .text = assign, .also = b.also, .lead = "to change it, write ", .fragment = true, .note = try c.print("{s}{s}", .{ b.note, second }) });
            return checked;
        }
        try c.reportEdit(go.at, name, message, .{ .start = l.start, .end = end, .text = try c.print("{s}{s}", .{ l.name.text, rest }), .lead = "to change it, write ", .fragment = true, .note = try c.print("{s}{s}", .{ note, second }) });
        return checked;
    }
    const checked = try c.stmt(.{ .local = read });
    if (unfit(c)) |t| return words(c, l, go, t, false, checked);
    if (c.findLocal(l.name.text)) |i| if (c.locals.items[i].start == l.name.start) {
        // The type the `let` shows, which the edit writes as it writes the rest: a fix
        // that writes `let x = try f()` whole gets it from its text.
        const typed = if (go.check == null) try @import("typed_locals.zig").writtenType(c, read) else null;
        c.locals.items[i].short_decl = .{
            .at = go.at,
            .start = if (before) |b| b.start else null,
            .end = if (before) |b| b.end else end,
            .rest = if (typed) |t| try c.print(": {s}{s}", .{ t.text, rest }) else rest,
            .note = if (before) |b| b.note else note,
            .also = if (before) |b| b.also else &.{},
            .header = moved != null,
            .match = if (moved) |h| h.match else false,
            .words = if (before) |b| b.words else null,
            .err = if (go.check != null) go.more[0].text else null,
            .imports = if (typed) |t| t.imports else &.{},
        };
    };
    return checked;
}

/// Reports the local `l`, declared with `x := v`, now that whether it changes is known.
pub fn report(c: *Checker, l: Checker.LocalDecl) !void {
    const p = l.short_decl.?;
    const changes = l.writes > 0;
    // In an `if`'s header, the local moves to a line of its own.
    const where = if (p.header) " on a line of its own" else "";
    const before = if (p.match) " or `switch`, and no statement before the value of a `match`" else if (p.header) ", and no statement before the condition of an `if`" else "";
    const message = if (p.err) |err| try pairMessage(c, err) else if (changes) try c.print("there is no `:=`{s}: a local that changes, as `{s}` does, is declared{s} with `var`", .{ before, l.name, where }) else try c.print("there is no `:=`{s}: a local is declared{s} with `let`, or with `var` if it changes", .{ before, where });
    const keyword = if (changes) "var" else "let";
    // A later declaration of the name: this one is renamed, in words, as its uses are.
    if (p.again) |a| {
        const w = p.words orelse std.mem.trimStart(u8, p.note, " ");
        return c.report(p.at, name, message, try c.print("declare it under another name, as line {d} declares `{s}` again: write `{s} {s}{s}` {s}; and write `{s}` for `{s}` in the {s}", .{ a.line, l.name, keyword, a.rename, p.rest, w, a.rename, l.name, if (p.match) "`match`" else "`if`" }));
    }
    const decl = try c.print("{s} {s}{s}", .{ keyword, l.name, p.rest });
    if (p.words) |w| return c.report(p.at, name, message, try c.print("write `{s}` {s}", .{ decl, w }));
    try c.reportEdit(p.at, name, message, .{ .start = p.start orelse l.start, .end = p.end, .text = decl, .note = p.note, .also = p.also, .import = if (p.imports.len > 0) p.imports[0] else null, .import_also = if (p.imports.len > 1) p.imports[1] else null, .fragment = true });
}

/// Where the edit of a local written in the header `h` of an `if` writes it: on the line
/// before the `if`, over the `if`, which moves to the next line with the condition; in
/// words where the `if` doesn't start its line, or the header is an `else if`'s, whose
/// local goes inside the `else`.
fn beforeIf(c: *Checker, h: ast.Local.Go.Header) !struct { start: u32, end: u32, note: []const u8, also: []const diag.Piece, words: ?[]const u8 } {
    const file = c.src.text;
    const line = c.src.lineSpan(h.at)[0];
    const indent = file[line..h.at];
    if (!h.first or std.mem.trim(u8, indent, " \t").len != 0) {
        const words_ = if (h.match)
            "on a line of its own before the `switch`, and write `match` and the value alone"
        else if (h.first)
            "on a line of its own before the `if`, and remove it and the `;` from the condition"
        else
            "inside the `else`, on a line of its own: write `} else {`, the declaration and the `if` without it, and close the `else` after the `if`'s `}`";
        return .{ .start = h.at, .end = h.at, .note = "", .also = &.{}, .words = words_ };
    }
    // Go's `switch`, whose word the edit writes `match`.
    const word: []const u8 = if (h.match) "switch" else "if";
    const also = try c.arena.dupe(diag.Piece, &.{.{ .start = h.at + @as(u32, @intCast(word.len)), .end = h.after, .text = try c.print("\n{s}{s} ", .{ indent, if (h.match) "match" else "if" }) }});
    const note = if (h.match) " on a line of its own before the `match`, which takes the value alone" else " on a line of its own before the `if`, and remove it and the `;` from the condition";
    return .{ .start = h.at, .end = h.at + @as(u32, @intCast(word.len)), .note = note, .also = also, .words = null };
}

fn pairMessage(c: *Checker, err: []const u8) ![]const u8 {
    return c.print("there is no `:=`, and a call that can fail gives one value, its result or its error: `try` passes the error up, as Go's `if {s} != nil` and its `return` do", .{err});
}

/// The type of the call Go's `x, err := f()` and its test give `try`, where that `try`
/// can't pass its error up (`fits`); null where it can, or there is no test.
fn unfit(c: *Checker) ?C.Type {
    const g = c.statement.go_try orelse return null;
    return g.unfit;
}

/// Whether `try` passes up the error of `v`, as Go's test after `x, err := f()` does with
/// its `return`: a value that can fail, in a function that returns its error.
pub fn fits(c: *Checker, v: *const C.Expr) bool {
    if (!v.type.isUnion()) return false;
    const sig = c.sig orelse return true;
    const r = sig.ret orelse return false;
    return r == .err or r.isUnion();
}

/// Reports Go's `x, err := f()` and its test where `try` can't stand for them (`fits`), in
/// words: `f()`, of type `t`, can't fail, or the function returns no error to pass up.
fn words(c: *Checker, l: ast.Local, go: *const ast.Local.Go, t: C.Type, declared: bool, checked: ?C.Stmt) !?C.Stmt {
    try pairWords(c, l, go, t, declared);
    return checked;
}

/// Go's `a, b := f()`, with no test of an error after it, reported in words: a call gives
/// one value, which the first name is read to bind. The value is checked, and each name
/// declared with no type, so its uses have no errors of their own.
fn pair(c: *Checker, l: ast.Local, go: *const ast.Local.Go) !?C.Stmt {
    const value = l.value.?;
    const v = try c.exprAny(value, if (needsContext(value)) .err else null);
    try pairWords(c, l, go, v.type, c.findLocal(l.name.text) != null);
    try declareErr(c, l.name);
    for (go.more) |n| try declareErr(c, n);
    return null;
}

/// The error of `pair`, or of `words`, where the value is of type `t`, and the first name
/// is `declared` already, which the fix changes.
fn pairWords(c: *Checker, l: ast.Local, go: *const ast.Local.Go, t: C.Type, declared: bool) !void {
    const value = l.value.?;
    const call = c.source(value);
    const first = if (std.mem.eql(u8, l.name.text, "_")) "result" else l.name.text;
    const keyword = if (declared) "" else if (l.mutable) "var " else "let ";
    if (t != .err and t.isUnion() and go.more.len == 1) {
        const err = go.more[0].text;
        const tried = if (t.unionValue() == .void or std.mem.eql(u8, l.name.text, "_")) try c.print("try {s}", .{call}) else try c.print("{s}{s} = try {s}", .{ keyword, first, call });
        if (go.check != null) {
            // Go's test passes the error up, but the function returns none.
            const sig = c.sig.?;
            const r = sig.ret orelse .void;
            const holds = if (sig.ret) |rt| try c.print("returns {f}, which holds no error", .{diag.an(try c.tn(rt))}) else "returns nothing";
            const message = try c.print("there is no `:=`, and a call that can fail gives one value, its result or its error: `try` passes the error up, as Go's `if {s} != nil` and its `return` do, but `{s}` {s}", .{ err, try c.named(sig), holds });
            const fix = if (r.base().isUnion())
                try c.print("test the error here: `{s}{s} = {s}`, then `if {s}.error != null {{ … }}`", .{ keyword, first, call, first })
            else
                try c.print("make it return a value or an error, `{s}(…) {s} {{`, and write `{s}`", .{ try c.table.head(c.arena, sig.*), try c.tn(C.Type.errorUnion(r, t.unionError())), tried });
            return c.report(go.at, name, message, fix);
        }
        try c.report(go.at, name, try c.print("there is no `:=`, and `{s}` gives one value, {f}, its result or its error: there is no `{s}` beside it", .{ call, diag.an(try c.tn(t)), err }), try c.print("to pass the error up, write `{s}`; to handle it, write `{s}{s} = {s}`, then `if {s}.error != null {{ … }}`, in which `{s}.error` is the error, and after which `{s}` is the `{s}`", .{ tried, keyword, first, call, first, first, first, try c.tn(t.unionValue()) }));
    } else if (t != .err and t.isOptional() and go.more.len == 1) {
        // Go's `if v, ok := m[k]; ok {`: the test is for a value.
        if (go.header != null) return c.report(go.at, name, try c.print("there is no `:=`, and `{s}` gives one value, {f}, null where there is none: there is no `{s}` beside it", .{ call, diag.an(try c.tn(t)), go.more[0].text }), try c.print("write `{s}{s} = {s}` on a line of its own before the `if`, and test `if {s} != null {{`, inside which `{s}` is the `{s}`", .{ keyword, first, call, first, first, try c.tn(t.item()) }));
        try c.report(go.at, name, try c.print("there is no `:=`, and `{s}` gives one value, {f}, null where there is none: there is no `{s}` beside it", .{ call, diag.an(try c.tn(t)), go.more[0].text }), try c.print("write `{s}{s} = {s}`, then `if {s} == null {{ … }}`, after which `{s}` is the `{s}`", .{ keyword, first, call, first, first, try c.tn(t.item()) }));
    } else if (t != .err) {
        // A struct: named for its type, its fields read from it.
        const info = if (t.namedIndex()) |k| c.table.typeAt(k).* else null;
        const fields = if (info != null and info.?.variants == null and !info.?.param) info.?.fields else &.{};
        if (fields.len == 0) {
            // A value that holds no pair: one name for it, and no test of an error.
            const what = if (go.check != null) "which can't fail" else try c.print("not {d}", .{go.more.len + 1});
            const without = if (go.check) |_| try c.print(", without the test of `{s}`", .{go.more[0].text}) else "";
            return c.report(go.at, name, try c.print("there is no `:=`, and `{s}` gives one value, {f}, {s}", .{ call, diag.an(try c.tn(t)), what }), try c.print("write `{s}{s} = {s}`{s}", .{ keyword, first, call, without }));
        }
        const whole = try c.freshNamed(try snake(c, info.?.declared_name orelse info.?.name));
        var reads: std.ArrayList(u8) = .empty;
        for (fields, 0..) |f, k| try reads.print(c.arena, "{s}`{s}.{s}`", .{ if (k == 0) "" else if (k + 1 == fields.len) " and " else ", ", whole, f.name });
        try c.report(go.at, name, try c.print("there is no `:=`, and `{s}` gives one value, {f}, not {d}", .{ call, diag.an(try c.tn(t)), go.more.len + 1 }), try c.print("write `{s} {s} = {s}`, and read its fields, {s}", .{ if (l.mutable) "var" else "let", whole, call, reads.items }));
    } else {
        try c.report(go.at, name, "there is no `:=`, and a call gives one value", try c.print("write `{s}{s} = {s}`; a function that gives several values returns a struct of them", .{ keyword, first, call }));
    }
}

fn declareErr(c: *Checker, n: ast.Name) !void {
    if (std.mem.eql(u8, n.text, "_") or c.findLocal(n.text) != null) return;
    _ = try c.declare(n, .err, true, .local);
}

/// `name`, a type's, as a local's: `ByteRange` is `byte_range`.
fn snake(c: *Checker, type_name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (type_name, 0..) |ch, k| {
        if (std.ascii.isUpper(ch) and k > 0) try out.append(c.arena, '_');
        try out.append(c.arena, std.ascii.toLower(ch));
    }
    return out.items;
}
