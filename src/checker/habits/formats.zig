//! Format habits: text made of values by another language's format string, as Rust's
//! `format!("{} items", n)`, Go's `fmt.Sprintf("%d items", n)`, C's `sprintf(buf, "%d", n)`,
//! Python's `"%d" % n` and `"{}".format(n)` and Zig's `std.fmt.allocPrint(a, "{d}", .{n})`,
//! and the text of one value, as Rust's `n.to_string()`, Python's `str(n)` and Go's
//! `strconv.Itoa(n)`. Here text is made by interpolation, `"${n} items"`, each value's
//! options after a colon, as `${x:>8.2}` (design/strings.md, Interpolation). `text` writes a
//! format string and its values as one literal, which the print habits use too.

const std = @import("std");
const ast = @import("../../ast.zig");
const Checker = @import("../../checker.zig").Checker;
const C = @import("../../checked.zig");
const Type = C.Type;
const habits = @import("../habits.zig");
const diag = @import("../../diag.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;

/// How a format string names its placeholders, and whose options they take where languages
/// write the same option differently: C's, Go's and Python's `%d`, which translates only
/// where all three write the same; Rust's `{}`; Python's `{}`; Zig's `{d}`, whose letter
/// says how, not which value; or, where the call doesn't say, `%` and Rust's `{}` both, each
/// where a value is left for it; or none, as Go's `fmt.Sprintln`.
pub const Style = enum {
    percent,
    braces,
    python,
    zig,
    any,
    none,

    /// Whether the first value is a format string that names every value after it.
    fn names(s: Style) bool {
        return s != .any and s != .none;
    }
};

/// The string literal that writes `args`, of types `types`, as a call of another language
/// that formats them does: the first, a format string in `style`, takes the values after it
/// in its placeholders, and the rest follow, a space before each (Python's `print(a, b)`).
/// `end` closes the text, as `\n`. Null where a placeholder has no sure translation, as C's
/// `%*d`; where the values run out, or, for a `style` that `names` them, some are left over
/// or the format string isn't a literal; and where a value is passed by name, as Rust's
/// `w = 6`.
pub fn text(c: *Checker, args: []const *const ast.Expr, types: []const Type, style: Style, end: []const u8) !?[]const u8 {
    for (args) |a| if (stripParens(a).kind == .named_arg) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.arena, '"');
    var next: usize = 0;
    if (args.len > 0) if (body(c, args[0])) |b| {
        next = 1;
        var past: usize = 1;
        if (!try formatInto(c, &out, b, args, types, &next, &past, style)) return null;
        next = @max(next, past);
    };
    if (style.names() and args.len > 1 and next < args.len) return null;
    for (args[next..], next..) |a, k| {
        const sep = if (k > 0) " " else "";
        if (body(c, a)) |b| try out.print(c.arena, "{s}{s}", .{ sep, try inPlace(c, b) }) else try out.print(c.arena, "{s}${{{s}}}", .{ sep, c.source(stripParens(a)) });
    }
    try out.print(c.arena, "{s}\"", .{end});
    return out.items;
}

/// What `e` holds between its quotes, where it is a one-line string literal, as written.
pub fn body(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    const x = c.source(stripParens(e));
    if (x.len < 2 or x[0] != '"' or x[x.len - 1] != '"' or std.mem.startsWith(u8, x, "\"\"\"")) return null;
    return x[1 .. x.len - 1];
}

/// What string literal `b` holds, written inside another: a `${` in it, text there, escaped.
fn inPlace(c: *Checker, b: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, c.arena, b, "${", "\\${");
}

/// Writes format string `b`, `args[0]`, to `out`, each placeholder the value of `args` at
/// `next.*` (which it moves past) or the one it names by its place after `b`, as `{0}`,
/// `past.*` then past the last so named. False where one has no sure translation.
fn formatInto(c: *Checker, out: *std.ArrayList(u8), b: []const u8, args: []const *const ast.Expr, types: []const Type, next: *usize, past: *usize, style: Style) !bool {
    var k: usize = 0;
    while (k < b.len) {
        const ch = b[k];
        const braces = (style == .braces or style == .python or style == .zig or style == .any) and (ch == '{' or ch == '}');
        if (braces and k + 1 < b.len and b[k + 1] == ch) {
            try out.append(c.arena, ch);
            k += 2;
        } else if (ch == '%' and (style == .percent or style == .any) and k + 1 < b.len and b[k + 1] == '%') {
            try out.append(c.arena, '%');
            k += 2;
        } else if (ch == '\\' and k + 1 < b.len) {
            try out.appendSlice(c.arena, b[k .. k + 2]);
            k += 2;
        } else if (ch == '$' and k + 1 < b.len and b[k + 1] == '{') {
            // A literal `${`, which interpolation would read.
            try out.appendSlice(c.arena, "\\$");
            k += 1;
        } else if (ch == '{' and (style == .braces or style == .python or style == .zig or (style == .any and next.* < args.len))) {
            const close = std.mem.indexOfScalarPos(u8, b, k, '}');
            const spec = if (close) |e| braceSpec(b[k + 1 .. e], style) else null;
            if (spec == null and style == .any) {
                try out.append(c.arena, ch);
                k += 1;
                continue;
            }
            if (spec == null) return false;
            const value: Value = if (spec.?.name) |n| .{ .text = n, .type = .err } else at: {
                const i = if (spec.?.index) |n| named: {
                    past.* = @max(past.*, n + 2);
                    break :named n + 1;
                } else next: {
                    next.* += 1;
                    break :next next.* - 1;
                };
                if (i >= args.len) return false;
                break :at .{ .text = c.source(stripParens(args[i])), .type = types[i], .literal = body(c, args[i]) };
            };
            if (!try placeholder(c, out, value, spec.?.options, style)) return false;
            k = close.? + 1;
        } else if (ch == '%' and (style == .percent or (style == .any and next.* < args.len)) and k + 1 < b.len) {
            const p = percentSpec(b[k + 1 ..]) orelse {
                if (style == .any) {
                    try out.append(c.arena, ch);
                    k += 1;
                    continue;
                }
                return false;
            };
            const options = p.options orelse return false;
            if (next.* >= args.len) return false;
            const i = next.*;
            next.* += 1;
            if (!try placeholder(c, out, .{ .text = c.source(stripParens(args[i])), .type = types[i], .literal = body(c, args[i]) }, options, .percent)) return false;
            k += 1 + p.len;
        } else {
            try out.append(c.arena, ch);
            k += 1;
        }
    }
    return true;
}

/// A value a placeholder writes: its code, its type (`.err` where unknown), and what it
/// holds, where it is a string literal.
const Value = struct { text: []const u8, type: Type, literal: ?[]const u8 = null };

/// Writes `v` with `o`, its options in `style`: a string literal with none is written in place.
fn placeholder(c: *Checker, out: *std.ArrayList(u8), v: Value, o: Options, style: Style) !bool {
    const written = try hole(c, v, o, style) orelse return false;
    try out.appendSlice(c.arena, written);
    return true;
}

/// `v` written with `o`, options in `style`, in a literal, as `${x:>4}`; a string literal
/// with no options, what it holds. Null where the options don't write here what they write
/// there for `v`'s type.
fn hole(c: *Checker, v: Value, o: Options, style: Style) !?[]const u8 {
    if (o.empty()) if (v.literal) |l| return try inPlace(c, l);
    const t = v.type;
    if (t != .err and !o.takes.fits(t)) return null;
    // The literal form, `?`, takes no option but `#`.
    if (std.mem.endsWith(u8, o.kind, "?") and (o.alignment != null or o.plus or o.zero or o.width.len > 0 or o.places != null)) return null;
    var options = o;
    switch (style) {
        // Python writes a `bool` given options as the integer it is, `1`; a float with
        // places and no `f` to that many digits in all, `1.2e+03` of `{:.2}`; and with `0`
        // and a side, zeros on that side, `42000` of `{:<05}`.
        .python => if ((t == .bool and !o.empty()) or (o.places != null and !o.float and t != .string) or (o.zero and o.alignment != null)) return null,
        // Zig rounds a float's places from its shortest digits, a tie up (`0.13` of
        // `0.125`), ignores places of text and integers, writes `+` before a signed
        // integer given a width, and puts zeros before a sign.
        .zig => {
            if (o.places != null) {
                if (!t.isInt() and t != .string) return null;
                options.places = null;
            }
            if ((t.isSigned() and o.width.len > 0) or (o.zero and !(t.isInt() and !t.isSigned()))) return null;
        },
        else => {},
    }
    var x = v.text;
    // An integer has no places: C and Python write it as a float, Rust ignores them.
    if (t.isInt() and options.places != null) {
        if (o.float) x = try c.print("f64({s})", .{x}) else options.places = null;
    }
    // A signed integer in hex, octal or binary: C and Rust write its bits, Go and Python a
    // sign, and here neither without a conversion that says which.
    if (t.isSigned() and o.kind.len > 0 and std.mem.indexOfScalar(u8, "xXob", o.kind[0]) != null) return null;
    const written = try options.write(c, t, style == .zig) orelse return null;
    return try c.print("${{{s}{s}}}", .{ x, written });
}

/// A placeholder's options, read from another language's: `[[fill]align][+][#][0][width]
/// [.places][kind]`, which interpolation writes after a colon in the same order.
pub const Options = struct {
    fill: []const u8 = "",
    alignment: ?u8 = null,
    plus: bool = false,
    alternate: bool = false,
    zero: bool = false,
    width: []const u8 = "",
    places: ?[]const u8 = null,
    /// `x`, `X`, `o`, `b`, `e`, `E`, `?`, `x?` or `X?`; empty for the plain form.
    kind: []const u8 = "",
    /// The value is written as a float, as by C's `%f` and Python's `{:.2f}`, so an integer
    /// is converted first.
    float: bool = false,
    /// The values the placeholder writes the same here, as `int` of C's `%d`: C writes a
    /// float's bytes, Go `%!d(float64=1.5)` and Python `1`.
    takes: Takes = .any,

    const Takes = enum {
        any,
        int,
        unsigned,
        number,
        string,
        bool,

        fn fits(k: Takes, t: Type) bool {
            return switch (k) {
                .any => true,
                .int => t.isInt(),
                .unsigned => t.isInt() and !t.isSigned(),
                .number => t.isNumber(),
                .string => t == .string,
                .bool => t == .bool,
            };
        }
    };

    fn empty(o: Options) bool {
        return o.alignment == null and !o.plus and !o.alternate and !o.zero and o.width.len == 0 and o.places == null and o.kind.len == 0;
    }

    /// `:` and the options, for a value of type `t`, or empty for none. A width with no side
    /// gets the side other languages give `t`: right for a number, left for anything else,
    /// or with `right`, as Zig's, right for all. Null where it needs `t`'s side and `t` is
    /// unknown.
    fn write(o: Options, c: *Checker, t: Type, right: bool) !?[]const u8 {
        if (o.empty()) return "";
        var alignment = o.alignment;
        if (o.zero) alignment = null else if (alignment == null and o.width.len > 0) {
            if (t == .err and !right) return null;
            alignment = if (right or t.isNumber()) '>' else '<';
        }
        var w: std.ArrayList(u8) = .empty;
        try w.append(c.arena, ':');
        if (alignment) |a| try w.print(c.arena, "{s}{c}", .{ o.fill, a });
        if (o.plus) try w.append(c.arena, '+');
        if (o.alternate) try w.append(c.arena, '#');
        if (o.zero) try w.append(c.arena, '0');
        try w.appendSlice(c.arena, o.width);
        if (o.places) |p| try w.print(c.arena, ".{s}", .{p});
        try w.appendSlice(c.arena, o.kind);
        return w.items;
    }
};

/// A `{…}` placeholder's content, `inner`, in `style`: the value it takes, by `index` or by
/// `name` (Rust's `{n}`), else the next, and its options; null where they have no sure
/// translation. In Zig's, a word first is the specifier, as `d` of `{d:>4}`, not a name.
fn braceSpec(inner: []const u8, style: Style) ?struct { index: ?usize = null, name: ?[]const u8 = null, options: Options } {
    const colon = std.mem.indexOfScalar(u8, inner, ':') orelse inner.len;
    var head = inner[0..colon];
    const spec = if (colon < inner.len) inner[colon + 1 ..] else "";
    var o: Options = .{};
    // Python's `{!s}`, the plain form; `{!r}`'s quotes are Python's, `'a'`.
    if (std.mem.indexOfScalar(u8, head, '!')) |bang| {
        if (!std.mem.eql(u8, head[bang + 1 ..], "s")) return null;
        head = head[0..bang];
    }
    if (style == .zig) {
        // Zig's specifier: `d` a number, `s` text, `any` and `?` the plain form.
        const takes = [_]struct { []const u8, Options.Takes }{ .{ "", .any }, .{ "any", .any }, .{ "?", .any }, .{ "d", .number }, .{ "s", .string }, .{ "x", .int }, .{ "X", .int }, .{ "o", .int }, .{ "b", .int }, .{ "e", .number } };
        for (takes) |k| if (std.mem.eql(u8, k[0], head)) {
            o.takes = k[1];
            if (k[1] == .int or std.mem.eql(u8, head, "e")) o.kind = head;
            if (!readOptions(spec, &o, style)) return null;
            return .{ .options = o };
        };
        return null;
    }
    if (!readOptions(spec, &o, style)) return null;
    if (head.len == 0) return .{ .options = o };
    if (std.fmt.parseInt(usize, head, 10)) |i| return .{ .index = i, .options = o } else |_| {}
    for (head, 0..) |ch, i| if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (i > 0 and std.ascii.isDigit(ch)))) return null;
    return .{ .name = head, .options = o };
}

/// Reads the options after a `{…}` placeholder's colon, in `style`, Rust's, Python's or
/// Zig's, into `o`; false for one with no sure translation, as Python's `,` or `%`.
fn readOptions(spec: []const u8, o: *Options, style: Style) bool {
    var s = spec;
    if (s.len >= 2 and std.mem.indexOfScalar(u8, "<^>", s[1]) != null and s[0] < 0x80) {
        o.fill = s[0..1];
        o.alignment = s[1];
        s = s[2..];
    } else if (s.len >= 1 and std.mem.indexOfScalar(u8, "<^>", s[0]) != null) {
        o.alignment = s[0];
        s = s[1..];
    }
    // Zig's options are a fill, a side, a width and places.
    const zig = style == .zig;
    if (!zig and s.len > 0 and s[0] == '+') {
        o.plus = true;
        s = s[1..];
    } else if (!zig and s.len > 0 and s[0] == '-') s = s[1..];
    if (!zig and s.len > 0 and s[0] == '#') {
        o.alternate = true;
        s = s[1..];
    }
    if (s.len > 0 and s[0] == '0') {
        o.zero = true;
        s = s[1..];
    }
    // A width, or Rust's width from a name, as `w$` of `{:>w$}`.
    var width: usize = 0;
    while (width < s.len and std.ascii.isDigit(s[width])) width += 1;
    if (width == 0) {
        while (width < s.len and (std.ascii.isAlphanumeric(s[width]) or s[width] == '_')) width += 1;
        if (width == s.len or s[width] != '$') width = 0 else width += 1;
    } else if (width < s.len and s[width] == '$') return false;
    o.width = s[0..width];
    s = s[width..];
    if (s.len > 0 and s[0] == '.') {
        var places: usize = 1;
        while (places < s.len and std.ascii.isDigit(s[places])) places += 1;
        if (places == 1) return false;
        o.places = s[1..places];
        s = s[places..];
    }
    if (zig) return s.len == 0;
    // The kind: Rust's, and Python's letters, of which `f`, `d` and `s` are the plain form.
    // Python writes `e`'s exponent with a sign and two digits, `1.5e+03`, and `#X`'s
    // prefix in capitals, `0XFF`.
    const python = style == .python;
    if (isOneOf(s, &.{ "x", "X", "o", "b" })) {
        if (python and o.alternate and s[0] == 'X') return false;
        o.kind = s;
        o.takes = .int;
    } else if (isOneOf(s, &.{ "e", "E" })) {
        if (python) return false;
        o.kind = s;
        o.takes = .number;
    } else if (isOneOf(s, &.{ "?", "x?", "X?" })) {
        o.kind = s;
    } else if (isOneOf(s, &.{ "f", "F" })) {
        // Python's `{:f}` writes six places.
        if (o.places == null) o.places = "6";
        o.float = true;
        o.takes = .number;
    } else if (std.mem.eql(u8, s, "d")) {
        o.takes = .int;
    } else if (std.mem.eql(u8, s, "s")) {
        o.takes = .string;
    } else if (s.len > 0) return false;
    return true;
}

/// A C, Go or Python conversion after its `%`, `s`: its length and its options, null where
/// the three don't all write what interpolation does (`options` null), as `%*d`, `%c`,
/// `%e` (`1.5e+03`), `%g` and `#`, whose prefix differs; the whole null for no conversion,
/// as `%` before a space.
fn percentSpec(s: []const u8) ?struct { len: usize, options: ?Options } {
    var o: Options = .{};
    var k: usize = 0;
    var left = false;
    var sure = true;
    while (k < s.len and std.mem.indexOfScalar(u8, "-+ #0", s[k]) != null) : (k += 1) switch (s[k]) {
        '-' => left = true,
        '+' => o.plus = true,
        '#' => o.alternate = true,
        '0' => o.zero = true,
        else => sure = false,
    };
    const w = k;
    while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
    o.width = s[w..k];
    if (k < s.len and (s[k] == '*' or s[k] == '$')) sure = false;
    while (k < s.len and std.mem.indexOfScalar(u8, "*$", s[k]) != null) k += 1;
    if (k < s.len and s[k] == '.') {
        k += 1;
        const p = k;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
        if (k < s.len and s[k] == '*') {
            sure = false;
            k += 1;
        }
        o.places = s[p..k];
    }
    // C's length modifiers, as `ll` of `%lld`: a letter before the verb, so Go's `%q` and
    // `%t` stay verbs.
    while (k + 1 < s.len and std.mem.indexOfScalar(u8, "hlLqjzt", s[k]) != null and std.ascii.isAlphabetic(s[k + 1])) k += 1;
    if (k == s.len or !std.ascii.isAlphabetic(s[k])) return null;
    const verb = s[k];
    const len = k + 1;
    // `#` writes `0X` before `%#X`, and before `%#o` `0` in C and Go, `0o` in Python.
    if (!sure or o.alternate) return .{ .len = len, .options = null };
    // C pads on the left unless `-` says right; `0` pads a number with zeros.
    if (left) {
        o.alignment = '<';
        o.zero = false;
    } else if (o.width.len > 0 and !o.zero) o.alignment = '>';
    switch (verb) {
        'd', 'i', 'u' => {
            if (o.places != null) return .{ .len = len, .options = null };
            // C's `%u` of a negative number writes its bits.
            o.takes = if (verb == 'u') .unsigned else .int;
        },
        // `%.2v` of a float is Go's `%.2g`.
        's', 'v' => if (o.plus or (verb == 'v' and o.places != null)) return .{ .len = len, .options = null },
        't' => {
            if (o.plus or o.places != null) return .{ .len = len, .options = null };
            o.takes = .bool;
        },
        // `%f` writes six places where none are named.
        'f', 'F' => {
            if (o.places == null) o.places = "6";
            o.float = true;
            o.takes = .number;
        },
        'x', 'X', 'o', 'b' => {
            if (o.places != null) return .{ .len = len, .options = null };
            o.kind = s[k .. k + 1];
            o.takes = .int;
        },
        // Go's `%q` of text, quoted; of a number, a character.
        'q' => {
            if (o.places != null) return .{ .len = len, .options = null };
            o.kind = "?";
            o.takes = .string;
        },
        else => return .{ .len = len, .options = null },
    }
    if (o.places) |p| if (p.len == 0) {
        o.places = "0";
    };
    return .{ .len = len, .options = o };
}

pub const call_rows = [_]habits.Row{
    // Rust's `format!(…)` and a free `format(…)`; Python's `format(x, ".2f")`; Go's
    // `fmt.Sprintf(…)`, `fmt.Sprint(…)` and `fmt.Sprintln(…)`; C's `sprintf(buf, …)` and
    // `snprintf(buf, n, …)`.
    .{ .qualifiers = &.{ "", "fmt" }, .names = &.{ "format", "format!", "Sprintf", "Sprint", "Sprintln", "sprintf", "snprintf" }, .handler = formatCall },
    // Zig's `std.fmt.allocPrint(a, "{d}", .{n})`, `bufPrint(&buf, …)` and `comptimePrint(…)`.
    .{ .qualifiers = &.{ "std.fmt", "fmt" }, .names = &.{ "allocPrint", "allocPrintZ", "bufPrint", "bufPrintZ", "comptimePrint" }, .handler = zigFormat },
    // Python's `str(n)`, Go's `strconv.Itoa(n)` and `strconv.FormatInt(n, 16)`.
    .{ .qualifiers = &.{""}, .names = &.{"str"}, .handler = textCall },
    .{ .qualifiers = &.{"strconv"}, .names = &.{ "Itoa", "FormatInt", "FormatUint", "FormatBool" }, .handler = textCall },
};

const made = "text is made of values by interpolation, each written in place as `${x}`, its options after a colon, as `${x:>8.2}`";

/// Reports `s`, a call that formats text as another language does: the literal that makes
/// it, an edit where the format string's placeholders translate.
fn formatCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const args = s.args;
    // C's `sprintf(buf, …)` and `snprintf(buf, n, …)` write into a buffer, which the
    // literal replaces: no edit.
    const into: usize = if (std.mem.eql(u8, s.name, "sprintf") and args.len > 1 and body(c, args[0]) == null) 1 else if (std.mem.eql(u8, s.name, "snprintf")) 2 else 0;
    if (into > 0) {
        if (args.len <= into) return false;
        const literal = try text(c, args[into..], a.types[into..], .percent, "") orelse "\"…\"";
        try c.report(s.at, "string-format", try c.print("{s}: interpolation makes text of values, each written in place as `${{x}}`, into a `String` of its own, so there is no buffer to write", .{try s.missing(c)}), try c.print("write `{s}` in place of `{s}`, as in `let text = {s}`", .{ literal, c.source(args[0]), literal }));
        return true;
    }
    if (args.len == 0) return false;
    // Python's `format(x, ".2f")`: one value and its options.
    if (std.mem.eql(u8, s.name, "format") and args.len == 2 and body(c, args[0]) == null and body(c, args[1]) != null) {
        var o: Options = .{};
        const read = readOptions(body(c, args[1]).?, &o, .python);
        try reportText(c, s.e, s.at, try s.missing(c), try one(c, .{ .text = c.source(stripParens(args[0])), .type = a.types[0] }, if (read) o else null, .python));
        return true;
    }
    // Go's `fmt.Sprint` and `fmt.Sprintln` read no format string.
    const literal = if (std.mem.eql(u8, s.name, "Sprint"))
        try sprint(c, args, a.types)
    else if (std.mem.eql(u8, s.name, "Sprintln"))
        try text(c, args, a.types, .none, "\\n")
    else if (body(c, args[0]) == null)
        null
    else
        try text(c, args, a.types, if (std.mem.endsWith(u8, s.name, "f")) .percent else .braces, "");
    try reportText(c, s.e, s.at, try s.missing(c), literal);
    return true;
}

/// Go's `fmt.Sprint(args)`, of `types`, as a literal: a space between two values where
/// neither is a string.
fn sprint(c: *Checker, args: []const *ast.Expr, types: []const Type) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.arena, '"');
    for (args, types, 0..) |a, t, k| {
        if (k > 0 and t != .string and types[k - 1] != .string) try out.append(c.arena, ' ');
        if (body(c, a)) |b| try out.appendSlice(c.arena, try inPlace(c, b)) else try out.print(c.arena, "${{{s}}}", .{c.source(stripParens(a))});
    }
    try out.append(c.arena, '"');
    return out.items;
}

/// Zig's `std.fmt.allocPrint(a, "{d}", .{n})` and `bufPrint(&buf, …)`, whose first argument,
/// the allocator or the buffer, the literal replaces; `comptimePrint` has none.
fn zigFormat(c: *Checker, s: habits.Shape) habits.Error!bool {
    const skip: usize = if (std.mem.eql(u8, s.name, "comptimePrint")) 0 else 1;
    if (s.args.len != skip + 2 or body(c, s.args[skip]) == null) return false;
    for (s.args[0..skip]) |a| try c.argAlone(a);
    var values: std.ArrayList(*ast.Expr) = .empty;
    try values.append(c.arena, s.args[skip]);
    const tuple = stripParens(s.args[skip + 1]);
    if (tuple.kind == .tuple) try values.appendSlice(c.arena, tuple.kind.tuple) else try values.append(c.arena, s.args[skip + 1]);
    const a = try c.argsAlone(values.items[1..]);
    const types = try c.arena.alloc(Type, values.items.len);
    types[0] = .string;
    @memcpy(types[1..], a.types);
    try reportText(c, s.e, s.at, try s.missing(c), try text(c, values.items, types, .zig, ""));
    return true;
}

/// Reports `e`, at `at`, which made text as another language does, `missing` saying what
/// it names doesn't exist: replaced by `literal`, else in words.
pub fn reportText(c: *Checker, e: *const ast.Expr, at: u32, missing: []const u8, literal: ?[]const u8) !void {
    const message = try c.print("{s}: {s}", .{ missing, made });
    if (literal) |l| {
        try c.reportEdit(at, "string-format", message, .of(e, l));
    } else {
        try c.report(at, "string-format", message, "write the text as one string literal, each value in it as `${x}`, as in `\"${n} items\"`, with its options after a colon, `${x:>8.2}` for a width of 8 and 2 places");
    }
}

/// Python's `str(n)`, Go's `strconv.Itoa(n)`, `strconv.FormatInt(n, 16)` and
/// `strconv.FormatBool(b)`: the text of one value, `"${n}"`.
fn textCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    const radix = isOneOf(s.name, &.{ "FormatInt", "FormatUint" });
    if (s.args.len != @as(usize, if (radix) 2 else 1)) return false;
    const a = try c.argsAlone(s.args);
    const o = if (radix) radixOptions(c.source(stripParens(s.args[1]))) else Options{};
    try reportText(c, s.e, s.at, try s.missing(c), try one(c, .{ .text = c.source(stripParens(s.args[0])), .type = a.types[0] }, o, .braces));
    return true;
}

/// `v` written with `o`, options in `style`, as a literal of its own, as `"${n:x}"`; null
/// where `o` is, or doesn't translate for `v`'s type.
fn one(c: *Checker, v: Value, o: ?Options, style: Style) !?[]const u8 {
    const written = try hole(c, v, o orelse return null, style) orelse return null;
    return try c.print("\"{s}\"", .{written});
}

/// The options that write a number in `radix`, as written: a kind of `x` for `16`; null for
/// a radix interpolation has none for.
fn radixOptions(radix: []const u8) ?Options {
    const kinds = [_]struct { []const u8, []const u8 }{ .{ "10", "" }, .{ "16", "x" }, .{ "8", "o" }, .{ "2", "b" } };
    for (kinds) |k| if (std.mem.eql(u8, k[0], radix)) return .{ .kind = k[1], .takes = .int };
    return null;
}

pub const value_rows = [_]habits.ValueRow{.{ .handler = toText }};

/// Rust's `x.to_string()`, JavaScript's `x.toString()`, `n.toString(16)` and `x.toFixed(2)`,
/// on a value whose type has no such function: `"${x}"`; `toFixed`'s in words, as it rounds
/// a tie away from zero.
fn toText(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    if (t == .string or t == .err) return false;
    const fixed = std.mem.eql(u8, name, "toFixed");
    if (!fixed and !isOneOf(name, &.{ "to_string", "toString" })) return false;
    if (call.args.len > 1 or (fixed and call.args.len != 1)) return false;
    _ = try c.argsAlone(call.args);
    const arg = if (call.args.len == 1) c.source(stripParens(call.args[0])) else "";
    const o: ?Options = if (fixed)
        (if (std.fmt.parseInt(u8, arg, 10)) |_| .{ .places = arg, .float = true } else |_| null)
    else if (call.args.len == 1)
        radixOptions(arg)
    else
        .{};
    const x = c.source(call.object);
    const missing = try c.print("`{s}` is {f}, which has no function `{s}`", .{ x, diag.an(try c.tn(t)), name });
    const literal = try one(c, .{ .text = x, .type = t }, o, .braces);
    if (fixed) if (literal) |l| {
        try c.report(call.name.start, "string-format", try c.print("{s}: {s}", .{ missing, made }), try c.print("write `{s}`, which rounds a tie to even, `0.12` of `0.125`, where `toFixed` rounds it away from zero", .{l}));
        return true;
    };
    try reportText(c, e, call.name.start, missing, literal);
    return true;
}
