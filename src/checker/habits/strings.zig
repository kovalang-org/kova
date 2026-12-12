//! String habits: a `String`'s functions and `std::ascii`'s as other languages name them, and
//! what they pass them (design/strings.md, What a `String` does): a byte for a part, an empty part, a position
//! to start at, Python's `sep.join(xs)`; and a loop that pads with spaces by hand, `padLoop`.

const std = @import("std");
const ast = @import("../../ast.zig");
const Checker = @import("../../checker.zig").Checker;
const C = @import("../../checked.zig");
const Type = C.Type;
const habits = @import("../habits.zig");
const containers = @import("containers.zig");
const noFunctions = @import("../calls.zig").noFunctions;
const charString = @import("../members.zig").charString;
const isOneOf = @import("../helpers.zig").isOneOf;
const isListFrom = @import("../calls.zig").isListFrom;
const takeOver = @import("../operators.zig").takeOver;
const byteLength = @import("../operators.zig").byteLength;
const argAloneValue = @import("../exprs.zig").argAloneValue;
const stripParens = @import("../helpers.zig").stripParens;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{"string"}, .match = .std_casefold, .bare = bare_string, .std_root = TypeFix.replace("String") },
    .{ .names = &.{"str"}, .bare = bare_string },
    .{ .names = &.{"Str"}, .std_root = TypeFix.replace("String") },
};
const bare_string: TypeFix = .{ .why = "the string type is `String`", .action = .{ .replace = "String" } };

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{"String.push"}, .handler = pushLiteral },
    .{ .functions = &.{"String.split"}, .handler = splitSeparator },
    .{ .functions = &(searches ++ [_][]const u8{ "String.cut", "String.cut_last", "String.trim_prefix", "String.trim_suffix", "String.replace_all" }), .handler = part },
};

/// `String.push` takes a byte worked out by the program, not a literal spelling of text.
fn pushLiteral(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1) return false;
    const arg = stripParens(a.args[0]);
    const text = switch (arg.kind) {
        .char => try charString(c, arg),
        .int => |n| if (n.magnitude <= 255 and (!n.negative or n.magnitude == 0)) try @import("../members.zig").byteString(c, @intCast(n.magnitude)) else return false,
        else => return false,
    };
    const object = c.source(a.e.kind.method_call.object);
    try c.reportEdit(arg.start, "literal-push", "`String.push` rejects byte literals; append a one-byte string instead", .of(a.e, try c.print("{s}->append({s})", .{ object, text })));
    return true;
}

/// The functions that search for a part.
const searches = [_][]const u8{ "String.index_of", "String.last_index_of", "String.contains", "String.count", "String.starts_with", "String.ends_with" };

/// `s.index_of(',')`, a byte where a part is taken, as `split`'s separator gets;
/// `s.index_of("")`, an empty part, which panics; `s.index_of(",", at)`, Python's start, a
/// slice here.
fn part(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call) return false;
    const x = c.source(a.e.kind.method_call.object);
    const short = a.sig.short;
    if (a.args.len == 0 and std.mem.eql(u8, short, "count")) {
        try c.report(a.e.start, "argument-count", "`String.count` takes a part to count non-overlapping matches, but is given none", try habits.utf8.countFix(c, x));
        return true;
    }
    const noun = if (std.mem.startsWith(u8, short, "cut") or std.mem.eql(u8, short, "split")) "separator" else "part";
    // Python's `s.find(sub, start)` and `s.startswith(prefix, start)`, JavaScript's
    // `s.includes(part, from)`.
    if (a.args.len == 2 and isOneOf(a.sig.name, &.{ "String.index_of", "String.contains", "String.starts_with" })) {
        const found = try c.argsAlone(a.args);
        try c.reportEdit(a.e.start, "argument-count", try c.print("`{s}` takes 1 value besides the `String` it is called on, the {s}, but is given 2: a search from a position is a slice, whose answer counts from it", .{ a.sig.name, noun }), .of(a.e, try c.print("{s}[{s}..].{s}({s})", .{ x, try c.boundText(a.args[1]), short, found.texts[0] })));
        return true;
    }
    const arg = stripParens(if (a.args.len == 1 or (a.args.len == 2 and std.mem.eql(u8, short, "replace_all"))) a.args[0] else return false);
    switch (arg.kind) {
        .char => {
            try c.reportEdit(arg.start, "type-mismatch", try c.print("`{s}` takes the {s} as a `String`, and `{s}` is a byte: a byte is a one-byte string", .{ a.sig.name, noun, c.source(arg) }), .of(arg, try charString(c, arg)));
            return true;
        },
        .string => |bytes| {
            // `count` checks the length after type checking, not just for literals.
            if (bytes.len > 0 or std.mem.eql(u8, short, "count")) return false;
            const example = if (a.args.len == 2) try c.print("\",\", {s}", .{c.source(a.args[1])}) else "\",\"";
            try c.report(arg.start, "empty-part", try c.print("`{s}` takes a {s} of one byte or more, and `\"\"` is empty: an empty {s} means something different in each language", .{ a.sig.name, noun, noun }), try c.print("give it a byte or a run of them, as `{s}.{s}({s})`", .{ x, short, example }));
            return true;
        },
        else => return false,
    }
}

/// A `count` whose checked part is known to be empty would always panic.
pub fn emptyCountPart(c: *Checker, e: *const ast.Expr, part_expr: *const ast.Expr, part_value: *const C.Expr) habits.Error!bool {
    if (byteLength(c, part_value) != 0) return false;
    const x = c.source(e.kind.method_call.object);
    try c.report(stripParens(part_expr).start, "empty-part", try c.print("`String.count` needs a non-empty part, and `{s}` has no bytes", .{c.source(part_expr)}), try c.print("pass the text to count, as in `{s}.count(\",\")`", .{x}));
    return true;
}

/// Python's `split()` and `maxsplit`, and a byte or an empty literal for the separator.
fn splitSeparator(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call) return false;
    const x = c.source(a.e.kind.method_call.object);
    switch (a.args.len) {
        0 => try c.reportEdit(a.e.start, "argument-count", "`split` takes the separator, and is given none: the runs between whitespace are `words()`", .{ .start = a.e.start, .end = a.e.end, .text = try c.print("{s}.words()", .{x}), .note = try c.print(", or `{s}.split(\",\")` at a separator", .{x}) }),
        1 => {
            const arg = stripParens(a.args[0]);
            if (arg.kind == .char) return part(c, a);
            if (arg.kind != .string) return false;
            const bytes = arg.kind.string;
            if (bytes.len == 0) {
                try c.report(arg.start, "empty-part", "`split` takes a separator of one byte or more, and `\"\"` is empty: an empty separator means something different in each language", try c.print("split at a byte or a run of them, as `{s}.split(\",\")`; for the bytes one at a time, `for b in {s}.bytes() {{`", .{ x, x }));
            } else return false;
        },
        else => {
            const args = try c.argsAlone(a.args);
            try c.report(a.e.start, "argument-count", try c.print("`split` takes one value, the separator, but is given {d}: it gives every piece", .{a.args.len}), try c.print("write `{s}.split({s})`; to split at the first separator alone, `{s}.cut({s})`", .{ x, args.texts[0], x, args.texts[0] }));
        },
    }
    return true;
}

pub const call_rows = [_]habits.Row{
    .{ .qualifiers = &.{"String"}, .names = &.{"new"}, .on_types = true, .handler = rustNew },
    // Go's `strings.HasPrefix(s, p)`, `strings.Index(s, sep)`, `strings.Cut(s, sep)`…
    .{ .qualifiers = &.{"strings"}, .handler = goStrings },
    // C's `isdigit(b)`, `ascii::to_lower(s)`, Go's `strings.ToLower(s)`.
    .{ .qualifiers = &.{ "", "*" }, .names = &asciiLoose(), .loose = true, .handler = asciiCall },
    .{ .qualifiers = &.{"std.ascii"}, .names = &.{"isHex"}, .handler = asciiCall },
    .{ .module = "std::ascii", .names = &.{"valid"}, .handler = asciiCall },
};

fn rustNew(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (s.form != .path or s.module != null or s.args.len != 0) return false;
    try emptyString(c, s.e, s.missingAt());
    return true;
}

pub fn emptyString(c: *Checker, e: *const ast.Expr, at: u32) habits.Error!void {
    try c.reportEdit(at, "unknown-function", "an empty `String` is a literal, not a constructor call", .of(e, "\"\""));
}

/// An in-place replacement must be writable and must not borrow the receiver in its
/// argument (including inside interpolation). Use the ordinary call checker for both.
pub fn appendRepair(c: *Checker, edit: Checker.Edit) habits.Error!?Checker.Fix {
    return if (try checkAppend(c, edit)) try c.fixOf(edit) else null;
}

fn checkAppend(c: *Checker, edit: Checker.Edit) habits.Error!bool {
    const typed = @import("../typed_locals.zig");
    return !c.diags.trial and typed.canCheckRepair(c) and try typed.checkRepair(c, edit.text, edit) == null;
}

fn appendHabit(c: *Checker, e: *const ast.Expr, missing: []const u8) habits.Error!bool {
    const call = e.kind.method_call;
    if (!isOneOf(call.name.text, &.{ "push_str", "WriteString", "appendSlice", "extend_from_slice" })) return false;
    const message = try c.print("{s}: text is added in place with `append`", .{missing});
    if (call.args.len == 1 and call.type_args == null and c.statement.current != null and c.statement.current.? == .expr) {
        const whole = c.statement.current.?.expr;
        if (stripParens(whole) == e) {
            const arg = stringOfBytes(call.args[0]) orelse call.args[0];
            if (try appendText(c, call.object, arg, .string)) |text| {
                if (try appendRepair(c, .of(whole, text))) |fix| {
                    try c.reportFix(call.name.start, "unknown-function", message, fix);
                    return true;
                }
            }
        }
    }
    try c.report(call.name.start, "unknown-function", message, append_advice);
    return true;
}

/// The complete RHS of `out = out + text`. Other string sums still make a new string.
pub fn assignJoin(c: *Checker, e: *const ast.Expr, l: *const ast.Expr, r: *const ast.Expr, t: Type) habits.Error!bool {
    const stmt = c.statement.current orelse return false;
    if (stmt != .assign) return false;
    const a = stmt.assign;
    if (stripParens(a.value) != e) return false;
    const dest = selfJoin(c, a) orelse return false;
    const at = e.kind.binary.op_start;
    const message = "`+` doesn't join strings: extend the existing `String` with `append`";
    if (try appendText(c, dest, r, t)) |text| {
        const edit = Checker.Edit{ .start = a.target.start, .end = a.value.end, .text = text };
        if (try appendRepair(c, edit)) |fix| {
            try c.reportFix(at, "string-join", message, fix);
            return true;
        }
    }
    if (c.loop.flows.items.len != 0) {
        // Only advise changing the destination in place if it can actually be changed.
        // Don't replace a loop's self-join with the self-interpolation that warns there.
        const empty = try c.print("{s}->append(\"\")", .{c.source(dest)});
        if (try checkAppend(c, .{ .start = a.target.start, .end = a.value.end, .text = empty })) {
            try c.report(at, "string-join", message, append_advice);
            return true;
        }
    }
    if (a.target.wholeWrite() == null and dest.kind == .name) if (c.findLocal(dest.kind.name)) |i| {
        const local = c.locals.items[i];
        if (local.mut_param or Checker.writable(local)) {
            // A bare assignment through a writable view also needs `.*` if it allocates.
            try reportJoin(c, at, a.target.start, a.value.end, try c.print("{s}.* = ", .{dest.kind.name}), l, r);
            return true;
        }
    };
    return false;
}

pub fn selfJoin(c: *Checker, a: ast.Assign) ?*const ast.Expr {
    const value = stripParens(a.value);
    const dest = a.target.wholeWrite() orelse stripParens(a.target);
    if (a.op != null or value.kind != .binary or value.kind.binary.op != .add or !stablePlace(dest) or
        !std.mem.eql(u8, c.source(dest), c.source(stripParens(value.kind.binary.lhs)))) return null;
    return dest;
}

pub const append_advice = "to append to a writable `String`, compute the text first, cloning it if it borrows the destination, then use `out->append(text)`";

fn stablePlace(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .name => true,
        .field => |f| stablePlace(stripParens(f.object)),
        else => false, // An index may call a function: don't remove an evaluation.
    };
}

pub fn appendText(c: *Checker, dest: *const ast.Expr, value: *const ast.Expr, t: Type) habits.Error!?[]const u8 {
    const x = stripParens(value);
    const source = c.source(value);
    const piece = if (t != .string or (x.kind == .interp and !simpleInterpolation(c, x.kind.interp))) blk: {
        // A custom formatter can read or change the output prefix. Format a String
        // operand on its own before appending it, just as the original expression did.
        if (std.mem.indexOfAny(u8, source, "\r\n") != null) return null;
        break :blk try c.print("\"${{{s}}}\"", .{source});
    } else source;
    return try c.print("{s}->append({s})", .{ c.source(dest), piece });
}

fn simpleInterpolation(c: *Checker, pieces: []const ast.Piece) bool {
    for (pieces) |piece| {
        if (piece != .value) continue;
        const x = stripParens(piece.value.expr);
        switch (x.kind) {
            .string, .char, .int, .float => {},
            .name => |name| {
                const l = c.findLocal(name) orelse return false;
                const t = c.locals.items[l].type;
                if (!(t == .string or t == .bool or t.isNumber())) return false;
            },
            else => return false,
        }
    }
    return true;
}

/// An allocating join keeps each operand's interpolation separate: a formatter sees
/// only the text in that operand, not an earlier operand's bytes.
pub fn reportJoin(c: *Checker, at: u32, start: u32, end: u32, prefix: []const u8, l: *const ast.Expr, r: *const ast.Expr) habits.Error!void {
    const message = "`+` doesn't join strings: a new `String` is made by interpolation, which allocates where it is written";
    const left = try joinOperand(c, l);
    const right = try joinOperand(c, r);
    if (left != null and right != null) {
        try c.reportEdit(at, "string-join", message, .{ .start = start, .end = end, .text = try c.print("{s}\"{s}{s}\"", .{ prefix, left.?, right.? }) });
    } else {
        try c.report(at, "string-join", message, "bind the operands separately and interpolate them in order, as in `\"${left}${right}\"`");
    }
}

fn joinOperand(c: *Checker, e: *const ast.Expr) habits.Error!?[]const u8 {
    const x = stripParens(e);
    const source = c.source(x);
    if (std.mem.indexOfAny(u8, source, "\r\n") != null) return null;
    if (x.kind == .string and source[0] == '"' and @import("../../lexer.zig").quoteWidth(source, 0) == 1) {
        const body = source[1 .. source.len - 1];
        // A `$` at an operand boundary must not make a new `${…}` with the next one.
        if (!std.mem.endsWith(u8, body, "$")) return body;
    }
    return try c.print("${{{s}}}", .{source});
}

/// The loose names of `ascii_names`, for its row.
fn asciiLoose() [ascii_names.len][]const u8 {
    var out: [ascii_names.len][]const u8 = undefined;
    for (ascii_names, &out) |n, *o| o.* = n[0];
    return out;
}

/// Another language's name for a function of a `String`, and ours. The trims of a given part,
/// `strip_prefix` and its kin, are `starts_with` then `trim_prefix` (see `takeNames`).
const names = [_]struct { []const u8, []const u8 }{
    .{ "find", "index_of" },               .{ "indexOf", "index_of" },          .{ "IndexByte", "index_of" },
    .{ "Index", "index_of" },              .{ "index", "index_of" },            .{ "find_last", "last_index_of" },
    .{ "rfind", "last_index_of" },         .{ "rindex", "last_index_of" },      .{ "LastIndex", "last_index_of" },
    .{ "LastIndexByte", "last_index_of" }, .{ "lastIndexOf", "last_index_of" }, .{ "includes", "contains" },
    .{ "Contains", "contains" },           .{ "has_prefix", "starts_with" },    .{ "HasPrefix", "starts_with" },
    .{ "startsWith", "starts_with" },      .{ "startswith", "starts_with" },    .{ "has_suffix", "ends_with" },
    .{ "HasSuffix", "ends_with" },         .{ "endsWith", "ends_with" },        .{ "endswith", "ends_with" },
    .{ "split_once", "cut" },              .{ "partition", "cut" },             .{ "Cut", "cut" },
    .{ "rsplit_once", "cut_last" },        .{ "rpartition", "cut_last" },       .{ "trim_left", "trim_start" },
    .{ "TrimLeft", "trim_start" },         .{ "lstrip", "trim_start" },         .{ "trimStart", "trim_start" },
    .{ "trim_right", "trim_end" },         .{ "TrimRight", "trim_end" },        .{ "rstrip", "trim_end" },
    .{ "trimEnd", "trim_end" },            .{ "strip", "trim" },                .{ "TrimSpace", "trim" },
    .{ "TrimPrefix", "trim_prefix" },      .{ "TrimSuffix", "trim_suffix" },    .{ "replace", "replace_all" },
    .{ "replaceAll", "replace_all" },      .{ "ReplaceAll", "replace_all" },    .{ "Repeat", "repeat" },
};

/// Rust's `strip_prefix`, Go's `CutPrefix` and Python's `removeprefix`, each of which tells
/// whether the part was there, and the suffix's: the side, `prefix` or `suffix`.
const take_names = [_]struct { []const u8, []const u8 }{
    .{ "strip_prefix", "prefix" }, .{ "CutPrefix", "prefix" }, .{ "removeprefix", "prefix" },
    .{ "strip_suffix", "suffix" }, .{ "CutSuffix", "suffix" }, .{ "removesuffix", "suffix" },
};

/// Reports `x.name(args)`, `e`, another language's name for a function of a `String`, `x`
/// as written, as `s.index_of(",")` or `strings.Index(s, ",")`, whose arguments are checked.
/// Returns whether it did.
pub fn method(c: *Checker, e: *const ast.Expr, name: []const u8, name_at: u32, x: []const u8, args: []const *ast.Expr) habits.Error!bool {
    const missing = try c.print("a `String` has no `{s}()`", .{name});
    if (try appendHabit(c, e, missing)) return true;
    const walk_names = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "split_whitespace", "words", "word", "the runs between whitespace" },
        .{ "fields", "words", "word", "the runs between whitespace" },
        .{ "Fields", "words", "word", "the runs between whitespace" },
        .{ "Lines", "lines", "line", "its lines" },
        .{ "splitlines", "lines", "line", "its lines" },
    };
    for (walk_names) |w| if (std.mem.eql(u8, name, w[0])) {
        const message = try c.print("{s}: {s} are given by the iterator `{s}()`, written after `in`", .{ missing, w[3], w[1] });
        const right = try c.print("{s}.{s}()", .{ x, w[1] });
        if (c.loop.form != null and c.loop.form.?.call == e) {
            try c.reportEdit(name_at, "unknown-function", message, .of(e, right));
        } else {
            try c.report(name_at, "unknown-function", message, try c.print("loop over them where they are used: `for {s} in {s} {{`", .{ w[2], right }));
        }
        return true;
    };
    // Python's `", ".join(xs)`: the items come first. A `String` given is no list of items.
    if (std.mem.eql(u8, name, "join") and args.len == 1) {
        const xs = try c.argsAlone(args);
        const t = xs.types[0];
        if (c.table.list.listOf(t) == null and c.table.list.arrayOf(t) == null) return false;
        try c.reportEdit(name_at, "unknown-function", try c.print("{s}: a list's items with a separator between are `xs.join(sep)`, called on the items", .{missing}), .of(e, try c.print("{s}.join({s})", .{ xs.texts[0], x })));
        return true;
    }
    // Rust's `s.to_lowercase()`, Python's `s.lower()`, Java's `s.equalsIgnoreCase(t)`; but
    // `s.fold(init, f)` is a reduce.
    if (asciiName(name)) |ours| if (!std.mem.startsWith(u8, ours, "is_") and !(habits.eqlLoose(name, "fold") and args.len > 0)) {
        const a = try c.argsAlone(args);
        const texts = try std.mem.concat(c.arena, []const u8, &.{ &.{x}, a.texts });
        if (caseName(name, ours)) |case| {
            try caseFix(c, e, name_at, missing, case, texts);
        } else {
            try asciiFix(c, e, name_at, try c.print("{s}: {s}", .{ missing, asciiWhat(ours) }), ours, texts);
        }
        return true;
    };
    // Java's and JavaScript's `s.charAt(i)`, `s.at(i)`: a character by its index, which a
    // string of UTF-8 has not; `s[i]` reads a byte.
    if (args.len == 1 and isOneOf(name, &.{ "at", "char_at", "charAt", "charCodeAt", "byte_at", "byteAt", "nth" })) {
        const i = c.source(args[0]);
        try c.reportEdit(name_at, "unknown-function", try c.print("{s}: a string holds UTF-8 bytes, one to four a character, so a character has no index; indexing a string reads a byte", .{missing}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}[{s}]", .{ x, i }), .note = try c.print(", a `u8`; or `{s}.get({s})`, null past the end", .{ x, i }) });
        return true;
    }
    return named(c, e, missing, name, name_at, x, args);
}

/// `method`, whose error starts with `missing`.
fn named(c: *Checker, e: *const ast.Expr, missing: []const u8, name: []const u8, name_at: u32, x: []const u8, args: []const *ast.Expr) habits.Error!bool {
    for (take_names) |t| if (std.mem.eql(u8, t[0], name)) {
        const part_ = if (args.len == 1) try textOf(c, args[0]) else "part";
        const ask = if (std.mem.eql(u8, t[1], "prefix")) "starts_with" else "ends_with";
        try c.report(name_at, "unknown-function", try c.print("{s}: whether a string {s} with a part is `{s}`, and the string without it `trim_{s}`, which gives it whole where the part isn't there", .{ missing, if (std.mem.eql(u8, t[1], "prefix")) "starts" else "ends", ask, t[1] }), try c.print("test it on a line of its own, `if {s}.{s}({s}) {{`, then take it: `{s}.trim_{s}({s})`", .{ x, ask, part_, x, t[1], part_ }));
        return true;
    };
    const named_ours = for (names) |n| {
        if (std.mem.eql(u8, n[0], name)) break n[1];
    } else return false;
    // A position compared with null, or with -1 as Java's, asks only whether there is one.
    const fits = args.len == 1 or (args.len == 2 and std.mem.eql(u8, named_ours, "index_of"));
    const asked = if (fits and std.mem.endsWith(u8, named_ours, "index_of")) containers.searchTestOf(c, e) else null;
    const ours = if (asked != null) "contains" else named_ours;
    const message = try c.print("{s}: {s}", .{ missing, what(ours) });
    if (asked) |t| {
        const from = if (args.len == 2) try c.print("[{s}..]", .{try c.boundText(args[1])}) else "";
        try c.reportEdit(name_at, "unknown-function", message, .{ .start = t.e.start, .end = t.e.end, .text = try c.print("{s}{s}{s}.contains({s})", .{ if (t.holds) "" else "!", x, from, try textOf(c, args[0]) }) });
        return true;
    }
    const takes_part = !std.mem.startsWith(u8, ours, "trim") or std.mem.endsWith(u8, ours, "fix");
    if (std.mem.eql(u8, ours, "replace_all")) {
        if (args.len == 2) {
            try c.reportEdit(name_at, "unknown-function", message, .of(e, try c.print("{s}.replace_all({s}, {s})", .{ x, try textOf(c, args[0]), try textOf(c, args[1]) })));
        } else {
            try c.report(name_at, "unknown-function", message, try c.print("write `{s}.replace_all(old, new)`", .{x}));
        }
    } else if (std.mem.eql(u8, ours, "index_of") and args.len == 2) {
        // Python's `s.find(sub, start)`, JavaScript's `s.indexOf(part, from)`.
        const at = try c.boundText(args[1]);
        try c.reportEdit(name_at, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}[{s}..].index_of({s})", .{ x, at, try textOf(c, args[0]) }), .note = try c.print(", a search from `{s}`, whose answer counts from it", .{at}) });
    } else if (takes_part and args.len == 1) {
        try c.reportEdit(name_at, "unknown-function", message, .of(e, try c.print("{s}.{s}({s})", .{ x, ours, try textOf(c, args[0]) })));
    } else if (!takes_part and args.len == 0) {
        try c.reportEdit(name_at, "unknown-function", message, .of(e, try c.print("{s}.{s}()", .{ x, ours })));
    } else if (!takes_part) {
        try c.report(name_at, "unknown-function", message, try c.print("write `{s}.{s}()`, which takes whitespace off; a given part, once, is `{s}.trim_{s}({s})`", .{ x, ours, x, if (std.mem.eql(u8, ours, "trim_end")) "suffix" else "prefix", c.source(args[0]) }));
    } else {
        try c.report(name_at, "unknown-function", message, try c.print("write `{s}.{s}(part)`", .{ x, ours }));
    }
    return true;
}

/// Whether `name` is another language's name `method` catches.
fn known(name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n[0], name)) return true;
    for (take_names) |t| if (std.mem.eql(u8, t[0], name)) return true;
    return false;
}

/// What our function `name` does, for a message.
fn what(name: []const u8) []const u8 {
    const whats = [_]struct { []const u8, []const u8 }{
        .{ "index_of", "where the first match of a part starts in a string is `index_of`, null where there is none" },
        .{ "last_index_of", "where the last match of a part starts in a string is `last_index_of`, null where there is none" },
        .{ "contains", "whether a string holds a part is `contains`" },
        .{ "starts_with", "whether a string starts with a part is `starts_with`" },
        .{ "ends_with", "whether a string ends with a part is `ends_with`" },
        .{ "cut", "a string's text before and after the first separator is `cut`, null where there is none" },
        .{ "cut_last", "a string's text before and after the last separator is `cut_last`, null where there is none" },
        .{ "trim_start", "a string without whitespace at its start is `trim_start`" },
        .{ "trim_end", "a string without whitespace at its end is `trim_end`" },
        .{ "trim", "a string without whitespace at either end is `trim`" },
        .{ "trim_prefix", "a string without a part at its start, once, is `trim_prefix`" },
        .{ "trim_suffix", "a string without a part at its end, once, is `trim_suffix`" },
        .{ "replace_all", "a string with every match of a part replaced is `replace_all`; one match is `cut` and interpolation" },
        .{ "repeat", "a string written `n` times is `repeat`" },
    };
    for (whats) |w| if (std.mem.eql(u8, w[0], name)) return w[1];
    unreachable;
}

/// `arg` as a part: a character literal as the one-byte string it stands for.
fn textOf(c: *Checker, arg: *const ast.Expr) habits.Error![]const u8 {
    const inner = stripParens(arg);
    return if (inner.kind == .char) charString(c, inner) else c.source(arg);
}

/// Go's `strings.HasPrefix(s, p)` and its kin: a function called on the string; and
/// `strings.Join(xs, sep)`, called on the items.
fn goStrings(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (std.mem.eql(u8, s.name, "Count")) return goCount(c, s);
    if (s.args.len == 0) return false;
    if (std.mem.eql(u8, s.name, "Join")) {
        const a = try c.argsAlone(s.args);
        const message = try c.print("{s}: a list's items with a separator between are `xs.join(sep)`, called on the items", .{try s.missing(c)});
        if (a.texts.len == 2) {
            try c.reportEdit(s.missingAt(), "unknown-function", message, s.edit(try c.print("{s}.join({s})", .{ a.texts[0], a.texts[1] })));
        } else {
            try c.report(s.missingAt(), "unknown-function", message, "write `xs.join(sep)`");
        }
        return true;
    }
    if (!known(s.name)) return false;
    for (s.args) |a| try c.argAlone(a);
    return named(c, s.e, try s.missing(c), s.name, s.missingAt(), c.source(s.args[0]), s.args[1..]);
}

/// Go accepts an empty part, so only offer an edit when the Kova call can recheck clean.
fn goCount(c: *Checker, s: habits.Shape) habits.Error!bool {
    const message = try c.print("{s}: the number of non-overlapping matches of a part is `count`", .{try s.missing(c)});
    if (s.args.len == 2) {
        const x = try argAloneValue(c, s.args[0]);
        const p = try argAloneValue(c, s.args[1]);
        const x_kind = stripParens(s.args[0]).kind;
        const p_kind = stripParens(s.args[1]).kind;
        if (x.type == .string and x_kind != .borrow_mut and x_kind != .give and p_kind != .borrow_mut and p_kind != .give and
            (p_kind == .char or (p.type == .string and byteLength(c, p) != 0)))
        {
            const text = try @import("../exprs.zig").receiverText(c, s.args[0]);
            try c.reportEdit(s.missingAt(), "unknown-function", message, s.edit(try c.print("{s}.count({s})", .{ text, try textOf(c, s.args[1]) })));
            return true;
        }
    } else for (s.args) |arg| try c.argAlone(arg);
    try c.report(s.missingAt(), "unknown-function", message, "call `s.count(part)` with a `String` to search and a non-empty `String` to count");
    return true;
}

/// Another language's name for a function of `std::ascii`, written loose (see
/// `habits.eqlLoose`), and ours: C's `isdigit` and `tolower`, Rust's `is_ascii_digit` and
/// `to_lowercase`, Go's `ToLower` and `EqualFold`, Java's `equalsIgnoreCase`.
const ascii_names = [_]struct { []const u8, []const u8 }{
    .{ "isdigit", "is_digit" },               .{ "isasciidigit", "is_digit" },              .{ "isnumeric", "is_digit" },
    .{ "isnumber", "is_digit" },              .{ "isalpha", "is_letter" },                  .{ "isalphabetic", "is_letter" },
    .{ "isasciialphabetic", "is_letter" },    .{ "isletter", "is_letter" },                 .{ "isspace", "is_space" },
    .{ "iswhitespace", "is_space" },          .{ "isasciiwhitespace", "is_space" },         .{ "tolower", "lower" },
    .{ "tolowercase", "lower" },              .{ "toasciilowercase", "lower" },             .{ "lowercase", "lower" },
    .{ "downcase", "lower" },                 .{ "lower", "lower" },                        .{ "toupper", "upper" },
    .{ "touppercase", "upper" },              .{ "toasciiuppercase", "upper" },             .{ "uppercase", "upper" },
    .{ "upcase", "upper" },                   .{ "upper", "upper" },                        .{ "eqignoreasciicase", "equal_ignore_case" },
    .{ "equalfold", "equal_ignore_case" },    .{ "equalsignorecase", "equal_ignore_case" }, .{ "equalignorecase", "equal_ignore_case" },
    .{ "eqignorecase", "equal_ignore_case" }, .{ "isasciihexdigit", "is_hex_digit" },       .{ "isxdigit", "is_hex_digit" },
    .{ "ishex", "is_hex_digit" },             .{ "isascii", "is_valid" },                   .{ "valid", "is_valid" },
    .{ "casefold", "case_fold" },             .{ "foldcase", "case_fold" },                 .{ "fold", "case_fold" },
};

/// The function of `std::unicode` for a case habit, `name` another language's for `ours`
/// (`ascii_names`), or null where the name says ASCII, as Rust's `to_ascii_lowercase`: a name
/// that doesn't means Unicode's case in Rust, Python, JavaScript, Java and Go.
fn caseName(name: []const u8, ours: []const u8) ?[]const u8 {
    if (!isOneOf(ours, &.{ "lower", "upper", "equal_ignore_case", "case_fold" })) return null;
    if (habits.eqlLoose(name, "toasciilowercase") or habits.eqlLoose(name, "toasciiuppercase") or habits.eqlLoose(name, "eqignoreasciicase")) return null;
    return ours;
}

/// Reports `e`, a case habit for `unicode::ours`, at `at`, with the fix that calls it with
/// `texts`, and the rule for when `std::ascii`'s is right instead; with another count of
/// arguments, in words.
fn caseFix(c: *Checker, e: *const ast.Expr, at: u32, missing: []const u8, ours: []const u8, texts: []const []const u8) habits.Error!void {
    const does: []const u8, const ascii: []const u8, const params: []const u8 = if (std.mem.eql(u8, ours, "lower"))
        .{ "text a person wrote is made lower case by `unicode::lower`", "ascii::lower", "s" }
    else if (std.mem.eql(u8, ours, "upper"))
        .{ "text a person wrote is made upper case by `unicode::upper`", "ascii::upper", "s" }
    else if (std.mem.eql(u8, ours, "case_fold"))
        .{ "text a person wrote is folded for matching without case by `unicode::case_fold`", "ascii::lower", "s" }
    else
        .{ "whether two texts a person wrote are equal ignoring case is `unicode::equal_ignore_case`", "ascii::equal_ignore_case", "a, b" };
    const message = try c.print("{s}: {s}; protocol text (a header name, hex, a DNS name) uses `{s}`, which knows the case of ASCII's letters alone", .{ missing, does, ascii });
    const path = "std::unicode";
    const bind = try c.file.fixModule(c.arena, c.file.modules.find(path).?);
    const wants: usize = if (std.mem.eql(u8, ours, "equal_ignore_case")) 2 else 1;
    if (texts.len != wants) {
        try c.report(at, "unknown-function", message, try c.print("write `{s}::{s}({s})`, or `{s}({s})` for protocol text{s}", .{ bind.name, ours, params, ascii, params, try bind.hint(c.arena) }));
        return;
    }
    const args = try std.mem.join(c.arena, ", ", texts);
    try c.reportEdit(at, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}::{s}({s})", .{ bind.name, ours, args }), .import = path, .note = try c.print(", or `{s}({s})` for protocol text", .{ ascii, args }) });
}

/// The function of `std::ascii` another language names `name`, or null.
fn asciiName(name: []const u8) ?[]const u8 {
    for (ascii_names) |n| if (habits.eqlLoose(name, n[0])) return n[1];
    return null;
}

/// What the function `ours` of `std::ascii` does, for a message.
fn asciiWhat(ours: []const u8) []const u8 {
    const whats = [_]struct { []const u8, []const u8 }{
        .{ "lower", "a string with `A` to `Z` made lower case is `ascii::lower`" },
        .{ "upper", "a string with `a` to `z` made upper case is `ascii::upper`" },
        .{ "equal_ignore_case", "whether two strings are equal with `A` to `Z` read as `a` to `z` is `ascii::equal_ignore_case`" },
        .{ "is_digit", "whether a byte is `0` to `9` is `ascii::is_digit`" },
        .{ "is_letter", "whether a byte is `a` to `z` or `A` to `Z` is `ascii::is_letter`" },
        .{ "is_space", "whether a byte is whitespace, as C's `isspace` reads it, is `ascii::is_space`" },
        .{ "is_hex_digit", "whether a byte is a hex digit is `ascii::is_hex_digit`" },
        .{ "is_valid", "whether every byte is below 0x80 is `ascii::is_valid`" },
    };
    for (whats) |w| if (std.mem.eql(u8, w[0], ours)) return w[1];
    unreachable;
}

/// Reports `e`, a call of another language's name for `ascii::ours`, at `at`, with the fix
/// that calls ours with `texts`, its arguments as written; with another count, in words.
fn asciiFix(c: *Checker, e: *const ast.Expr, at: u32, message: []const u8, ours: []const u8, texts: []const []const u8) habits.Error!void {
    const path = "std::ascii";
    const m = c.file.modules.find(path).?;
    const params: []const u8 = if (std.mem.eql(u8, ours, "is_valid")) "bytes" else if (std.mem.startsWith(u8, ours, "is_")) "b" else if (std.mem.eql(u8, ours, "equal_ignore_case")) "a, b" else "s";
    const wants: usize = if (std.mem.eql(u8, ours, "equal_ignore_case")) 2 else 1;
    const bind = try c.file.fixModule(c.arena, m);
    if (texts.len != wants) {
        try c.report(at, "unknown-function", message, try c.print("write `{s}::{s}({s})`{s}", .{ bind.name, ours, params, try bind.hint(c.arena) }));
        return;
    }
    try c.reportEdit(at, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = try c.print("{s}::{s}({s})", .{ bind.name, ours, try std.mem.join(c.arena, ", ", texts) }), .import = path });
}

/// `isdigit(b)`, `ascii::to_lower(s)`, `strings.ToLower(s)`: another language's name for a
/// function of `std::ascii`, bare or of a module that hasn't it. Our own name, bare, has the
/// error of a function another module has.
fn asciiCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    const ours = asciiName(s.name) orelse return false;
    if (std.mem.eql(u8, s.name, ours)) return false;
    // A bare `fold` is a reduce in other languages: only `unicode::fold(s)` folds case.
    if (std.mem.eql(u8, ours, "case_fold") and habits.eqlLoose(s.name, "fold") and (s.module == null or !std.mem.eql(u8, c.file.modules.path(s.module.?), "std::unicode"))) return false;
    // `ascii::to_lower(s)` asks for ASCII's case; `strings.ToLower(s)` and `toLowerCase(s)` for
    // Unicode's.
    const in_ascii = s.module != null and std.mem.eql(u8, c.file.modules.path(s.module.?), "std::ascii");
    if (!in_ascii) if (caseName(s.name, ours)) |case| {
        try caseFix(c, s.e, s.missingAt(), try s.missing(c), case, (try c.argsAlone(s.args)).texts);
        return true;
    };
    if (c.stdFn("std::ascii", ours) == null) return false;
    const valid = std.mem.eql(u8, ours, "is_valid");
    if (std.mem.eql(u8, s.name, "valid") and (s.module == null or !std.mem.eql(u8, c.file.modules.path(s.module.?), "std::ascii"))) return false;
    const a = try c.argsAlone(s.args);
    var texts: []const []const u8 = a.texts;
    if (valid or std.mem.eql(u8, ours, "is_hex_digit")) {
        texts = &.{};
        if (s.args.len == 1 and stripParens(s.args[0]).kind != .borrow_mut and stripParens(s.args[0]).kind != .give) {
            const t = a.types[0];
            if (valid and t == .u8) {
                texts = &.{try c.print("[{s}]", .{a.texts[0]})};
            } else if (valid and (t == .string or c.table.list.itemsOf(t) == .u8)) {
                texts = a.texts;
            } else if (!valid and (t == .u8 or stripParens(s.args[0]).kind == .char)) {
                texts = a.texts;
            }
        }
    }
    try asciiFix(c, s.e, s.missingAt(), try c.print("{s}: {s}", .{ try s.missing(c), asciiWhat(ours) }), ours, texts);
    return true;
}

pub const value_rows = [_]habits.ValueRow{.{ .handler = asciiOf }};

/// Rust's byte predicates and Rust or Python's test of a whole string or byte slice.
fn asciiOf(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    if (call.args.len != 0) return false;
    const ours = asciiName(name) orelse return false;
    if (std.mem.eql(u8, ours, "is_valid")) {
        if (std.mem.eql(u8, name, "valid") or !(t == .string or c.table.list.itemsOf(t) == .u8)) return false;
    } else {
        if (t != .u8 or !std.mem.startsWith(u8, ours, "is_") or c.table.isRejected(try c.tn(t), name) or c.findFn(name) != null) return false;
        for (2..c.file.modules.paths.len) |m| if (c.moduleFn(@intCast(m), name) != null) return false;
    }
    const i = c.stdFn("std::ascii", ours) orelse return false;
    const x = try c.text(call.object);
    if (isOneOf(ours, &.{ "is_hex_digit", "is_valid" })) {
        try asciiFix(c, e, call.name.start, try c.print("`{s}` has no function `{s}`: {s}", .{ x, name, asciiWhat(ours) }), ours, &.{x});
        return true;
    }
    var edit: Checker.Edit = .of(e, try c.print("{s}({s})", .{ try c.named(c.table.sigAt(i).*), x }));
    edit.import = c.table.sigAt(i).src.module;
    try noFunctions(c, call, x, t, try c.fixOf(edit));
    return true;
}

/// `x` is a checked receiver: remove the explicit `.bytes()` before a byte read.
pub fn byteRead(c: *Checker, e: *const ast.Expr, x: *const ast.Expr, receiver: *const C.Expr) habits.Error!bool {
    if (receiver.kind != .str_bytes) return false;
    const bytes = stripParens(x);
    const object = stringOfBytes(bytes) orelse return false;
    const text = c.src.text;
    try c.reportEdit(bytes.kind.method_call.name.start, "byte-read", "a `String` already reads by byte offset, so `.bytes()` is redundant here", .of(e, try c.print("{s}{s}", .{ text[e.start..object.end], text[bytes.end..e.end] })));
    return true;
}

/// Warns of `String.from(x.clone())` and `String.from(List<u8>.from(x))`, `e`,
/// whose list `list` is checked: bytes copied into a list sized to them, which the string
/// takes over and grows once more for its NUL. A copy of bytes into a `String` has one
/// spelling, `String.over(x).clone()` (design/strings.md, What a `String` does), as taking a list over has
/// `String.from(own list)`; that is the fix where `x` is a `List<u8>` the function owns and
/// uses no more. A warning: the call does what it says, slower. Called by `stringTypeCall`,
/// the only place a `String.from` is checked.
pub fn copiedBytes(c: *Checker, e: *const ast.Expr, list: *const C.Expr) habits.Error!void {
    const arg = stripParens(e.kind.method_call.args[0]);
    if (arg.kind != .method_call) return;
    const call = arg.kind.method_call;
    // `x.clone()` of a `List<u8>`, the compiler's, or of a `[]u8`, `std`'s; `List<u8>.from(x)`;
    // and `x` checked.
    const x: *const ast.Expr, const operand: *const C.Expr = switch (list.kind) {
        .clone => |k| .{ call.object, k.operand },
        .call => |k| if (k.through != null) return else if (std.mem.eql(u8, call.name.text, "clone") and call.args.len == 0 and c.table.sigAt(k.func).src.in_std)
            .{ call.object, k.args[0] }
        else if (call.args.len == 1 and isListFrom(c.table.types(), c.table.sigAt(k.func).*))
            .{ call.args[0], k.args[0] }
        else
            return,
        else => return,
    };
    const bytes = c.source(stripParens(x));
    // The bytes of a `String`, `s` or `s.bytes()`: the copy is the string's, as
    // `String.over` of a `String` doesn't compile.
    const text: ?[]const u8 = if (operand.kind != .str_bytes) null else if (stringOfBytes(x)) |s| c.source(stripParens(s)) else bytes;
    const copy_text = if (text) |s| try c.print("{s}.clone()", .{s}) else try c.print("String.over({s}).clone()", .{bytes});
    const message = try c.print("`{s}` copies the bytes into a list for `String.from` to take over, which grows it again for the NUL a `String` ends in: {s} with `{s}`, which allocates once", .{ c.source(arg), if (text) |s| try c.print("`{s}` is a `String`, copied", .{s}) else "bytes are copied into a `String`", copy_text });
    var edit: Checker.Edit = .of(e, copy_text);
    edit.lead = "copy them into a `String` in one step: ";
    const copy = try c.fixOf(edit);
    const fix = if (list.kind == .clone) try takeOver(c, x, e, copy, true) orelse copy else copy;
    try c.warnFix(e.start, "copied-bytes", message, fix);
}

/// The string of `e` when it is `s.bytes()`, else null.
pub fn stringOfBytes(x: *const ast.Expr) ?*const ast.Expr {
    const e = stripParens(x);
    if (e.kind != .method_call) return null;
    const call = e.kind.method_call;
    if (call.arrow or call.args.len != 0 or !std.mem.eql(u8, call.name.text, "bytes")) return null;
    return call.object;
}

/// A byte list that never acts as bytes is a String from the start. Classify every use,
/// not just the calls preceding a conversion: a read buffer can also be filled with text.
pub fn textBuilders(c: *Checker, body: []const ast.Stmt, errors: usize) habits.Error!void {
    if (c.src.in_std or c.diags.trial or c.ownership.met_err or c.erredSince(errors)) return;
    var uses: BuilderUses = .{ .c = c };
    for (c.locals.items) |l| {
        const bound = l.bound orelse continue;
        if (!l.mutable or l.anon.capture or l.in_unreachable_code or c.table.list.itemsOf(l.type) != .u8 or bound.value.kind != .call) continue;
        const call = bound.value.kind.call;
        if (call.through != null) continue;
        const sig = c.table.sigAt(call.func).*;
        const calls = @import("../calls.zig");
        if (!calls.isListFunction(c.table.types(), sig, "new")) {
            if (!calls.isListFrom(c.table.types(), sig) or call.args.len != 1) continue;
            const seed = call.args[0];
            if (seed.kind != .str_bytes or seed.kind.str_bytes.kind != .string or seed.kind.str_bytes.kind.string.len != 0) continue;
        }
        try uses.lists.put(c.arena, l.name, .{ .decl = bound.decl });
    }
    if (uses.lists.count() == 0) return;
    // If a spelling has several meanings in the body, leave it alone rather than
    // attributing another binding's writes to this one.
    for (c.locals.items) |l| if (uses.lists.getPtr(l.name)) |b| {
        if (l.bound == null or l.bound.?.decl.start != b.decl.start) b.other = true;
    };
    ast.walk(body, &uses);
    for (uses.lists.values()) |b| {
        if (b.other or !b.wrote or b.conversion == null) continue;
        const name = b.decl.name.text;
        const conversion = b.conversion.?;
        try c.warn(conversion.start, "text-builder", try c.print("`{s}` is a byte list used only to build text, then made a `String`", .{name}), try c.print("start with `var {s} = \"\"` and use the `String` directly instead of `{s}`; append literal bytes as one-byte strings", .{ name, c.source(conversion) }));
    }
}

const BuilderUses = struct {
    const Builder = struct {
        decl: ast.Local,
        wrote: bool = false,
        conversion: ?*const ast.Expr = null,
        other: bool = false,
    };

    c: *Checker,
    lists: std.StringArrayHashMapUnmanaged(Builder) = .empty,
    writing: ?*Builder = null,

    fn local(v: *BuilderUses, e: *const ast.Expr) ?*Builder {
        const x = stripParens(e);
        return if (x.kind == .name) v.lists.getPtr(x.kind.name) else null;
    }

    pub fn expr(v: *BuilderUses, e: *const ast.Expr) void {
        switch (e.kind) {
            .name => if (v.local(e)) |b| {
                b.other = true;
            },
            .method_call => |m| {
                if (v.local(m.object)) |b| {
                    const prior = v.writing;
                    defer v.writing = prior;
                    if (v.c.call.text_writes.contains(e)) {
                        b.wrote = true;
                        v.writing = b;
                    } else if (!(if (m.arrow) isOneOf(m.name.text, &.{ "reserve", "clear" }) else v.writing != b and std.mem.eql(u8, m.name.text, "len"))) {
                        // `String.append` can't read its own destination inside its interpolation.
                        b.other = true;
                    }
                    ast.walk(m.args, v);
                    return;
                }
                const object = stripParens(m.object);
                if (!m.arrow and m.args.len == 1 and object.kind == .name and std.mem.eql(u8, object.kind.name, "String")) {
                    const arg = m.args[0].stripParens();
                    const plain = if (std.mem.eql(u8, m.name.text, "over")) arg else if (std.mem.eql(u8, m.name.text, "from") and arg.kind == .give) arg.kind.give else null;
                    if (plain) |x| if (v.local(x)) |b| {
                        b.conversion = e;
                        return;
                    };
                }
            },
            else => {},
        }
        e.children(v);
    }
};

/// Warns at the range loop `f`, which `checked` is, where it pads a string by hand: it counts
/// from `s.len()` to a width, `for _ in s.len()..<w`, or from 0 to `w - s.len()`, and its body is
/// only `buf->append(" ")` or `buf->push(' ')`, next to `buf->append(s)`, before it or
/// after. `s.len()` counts bytes, so interpolation's width is a choice, not a rewrite.
/// A loop that does more, or pushes another byte, or pads what isn't a `String`, is left alone.
pub fn padLoop(c: *Checker, f: ast.For, r: ast.For.Range, checked: C.Range) habits.Error!void {
    if (r.inclusive or f.body.stmts.len != 1 or f.body.stmts[0] != .expr) return;
    const push = spaceTarget(f.body.stmts[0].expr) orelse return;
    if (push.kind != .name) return;
    const local = c.findLocal(push.kind.name) orelse return;
    const t = c.locals.items[local].type;
    if (t != .string and c.table.list.itemsOf(t) != .u8) return;
    // `s.len()..<w` or `0..<(w - s.len())`, where `s` is a `String`.
    const start = stripParens(r.start);
    const end = stripParens(r.end);
    const text = if (lenOf(start)) |s|
        if (checked.start.kind == .str_len) s else return
    else if (start.kind == .int and !start.kind.int.negative and start.kind.int.magnitude == 0 and end.kind == .binary and end.kind.binary.op == .sub and checked.end.kind == .binary and checked.end.kind.binary.rhs.kind == .str_len)
        lenOf(stripParens(end.kind.binary.rhs)) orelse return
    else
        return;
    const s = c.source(stripParens(text));
    const buf = c.source(push);
    // The append of `s` to the same buffer, next to the loop: the loop before it pads the left side.
    const side: u8 = if (c.statement.after.len > 0 and appends(c, c.statement.after[0], buf, s)) '>' else if (c.statement.before) |b| if (appends(c, b, buf, s)) '<' else return else return;
    const message = try c.print("this loop pads `{s}` by byte length; interpolation widths count terminal columns, not bytes", .{s});
    try c.warn(f.start, "pad-loop", message, try c.print("for bytes, replace just the loop with an append of `\"${{\"\":>spaces$}}\"`, with `spaces` the loop's pass count; for a width in columns, use `\"${{text:{c}width$}}\"` instead of padding and appending separately", .{side}));
}

/// `buf` of a call that adds one space.
fn spaceTarget(e: *const ast.Expr) ?*const ast.Expr {
    if (e.kind != .method_call) return null;
    const call = e.kind.method_call;
    if (!call.arrow or call.args.len != 1) return null;
    const arg = stripParens(call.args[0]);
    const space = switch (arg.kind) {
        .char => |ch| ch == ' ' and std.mem.eql(u8, call.name.text, "push"),
        .string => |s| std.mem.eql(u8, s, " ") and std.mem.eql(u8, call.name.text, "append"),
        else => false,
    };
    return if (space) stripParens(call.object) else null;
}

/// `s` of `s.len()`, where `e` is that call.
fn lenOf(e: *const ast.Expr) ?*const ast.Expr {
    if (e.kind != .method_call) return null;
    const call = e.kind.method_call;
    return if (!call.arrow and call.args.len == 0 and std.mem.eql(u8, call.name.text, "len")) call.object else null;
}

/// Whether statement `st` is `buf->append(s)`, as written.
fn appends(c: *Checker, st: ast.Stmt, buf: []const u8, s: []const u8) bool {
    if (st != .expr or st.expr.kind != .method_call) return false;
    const call = st.expr.kind.method_call;
    return call.arrow and std.mem.eql(u8, call.name.text, "append") and call.args.len == 1 and
        std.mem.eql(u8, c.source(stripParens(call.object)), buf) and std.mem.eql(u8, c.source(stripParens(call.args[0])), s);
}
