//! Source text to tokens. The lexer reports nothing itself: a character it doesn't know
//! becomes an `invalid` token, and the parser reports it where it meets it. Comments are
//! not tokens: they are kept in a list of their own, which only the formatter reads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fresh_stack = @import("host/fresh_stack.zig");

pub const Tag = enum {
    ident,
    int,
    /// A number literal with a fraction or an exponent, such as `1.5` or `2e9`.
    float,
    string,
    /// A character literal, as `'+'`, quotes included.
    char,
    /// A reserved word with no meaning in this step.
    keyword,
    kw_fn,
    kw_struct,
    kw_enum,
    kw_match,
    kw_let,
    kw_var,
    kw_return,
    kw_if,
    kw_else,
    kw_for,
    kw_in,
    kw_break,
    kw_continue,
    kw_test,
    kw_import,
    kw_true,
    kw_false,
    kw_null,
    kw_panic,
    kw_try,
    l_paren,
    r_paren,
    l_brace,
    r_brace,
    l_bracket,
    r_bracket,
    colon,
    colon_colon,
    comma,
    /// `.`, before a field or a function attached to a type.
    dot,
    /// `->`, a call that may change the value it is made on.
    arrow,
    /// `=>`, between a pattern of a `match` and its body.
    fat_arrow,
    equal,
    equal_equal,
    bang_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    plus,
    minus,
    /// `++` and `--` don't exist. They are tokens so the parser can name the fix.
    plus_plus,
    minus_minus,
    /// `**` doesn't exist either: a token, so `x ** y` isn't read as `x * *y`, and the
    /// parser names the fix. In a type it is C's two `*`, as in `**u8`, read for its error.
    star_star,
    star,
    slash,
    percent,
    plus_equal,
    minus_equal,
    star_equal,
    slash_equal,
    percent_equal,
    /// `+%`, `-%` and `*%`, which wrap where the plain operator would fail its check.
    plus_percent,
    minus_percent,
    star_percent,
    plus_percent_equal,
    minus_percent_equal,
    star_percent_equal,
    bang,
    amp_amp,
    pipe_pipe,
    /// `&`: bitwise and in an expression, and between the interfaces of a constraint.
    amp,
    /// `|`: bitwise or after an operand, and the start of an anonymous function before
    /// one. In a `match` pattern it is no operator, so the parser can name the fix for
    /// `A | B =>`.
    pipe,
    caret,
    /// `~x`, the bits of `x` flipped.
    tilde,
    /// `<<`. `>>` is no token: it is two `>` with nothing between them, joined by the
    /// parser, so the `>>` that closes `List<List<T>>` stays two.
    less_less,
    amp_equal,
    pipe_equal,
    caret_equal,
    less_less_equal,
    /// `>>=`, one token, as `>=` is.
    greater_greater_equal,
    /// `?`, before a type to make it optional. `??` is two.
    question,
    semicolon,
    /// `#`, which starts a declaration mark such as `#also_mut` (see `ast.Mark`).
    hash,
    /// `..<` and `..=`: the two ranges.
    dot_dot_less,
    dot_dot_equal,
    /// A bare `..`, which is not a range. A token so the parser can name both spellings.
    dot_dot,
    /// `...`, the habit of a pack, as `...Args` or `...args`, read for its error: there are
    /// no packs.
    ellipsis,
    newline,
    eof,
    invalid,
    unterminated_string,
    unterminated_fenced_string,
    /// Read as one token only to diagnose another language's literal.
    foreign_string,
    unterminated_char,
};

pub const Token = struct {
    tag: Tag,
    start: u32,
    end: u32,
};

/// A `//` comment. `end` is where its line ends, so the text may have trailing spaces.
pub const Comment = struct {
    start: u32,
    end: u32,
};

pub const Lexed = struct {
    tokens: []Token,
    comments: []Comment,
};

pub const reserved_words = [_][]const u8{
    "fn",       "let",    "var",   "const",  "struct",      "enum",      "interface", "implements",
    "extends",  "import", "pub",   "export", "packed",      "indirect",  "unsafe",    "test",
    "if",       "else",   "match", "for",    "in",          "break",     "continue",  "return",
    "try",      "lock",   "as",    "become", "unreachable", "mut",       "own",       "null",
    "true",     "false",  "Self",  "panic",  "debug_print", "taskgroup", "spawn",     "hold",
    "iterator", "yield",
};

pub fn wordTag(word: []const u8) Tag {
    return words.get(word) orelse .ident;
}

/// Each reserved word's tag: `.keyword`, but those the parser tells apart.
const words: std.StaticStringMap(Tag) = .initComptime(words: {
    @setEvalBranchQuota(10_000);
    const special = .{
        .{ "fn", Tag.kw_fn },
        .{ "struct", Tag.kw_struct },
        .{ "enum", Tag.kw_enum },
        .{ "match", Tag.kw_match },
        .{ "let", Tag.kw_let },
        .{ "var", Tag.kw_var },
        .{ "return", Tag.kw_return },
        .{ "if", Tag.kw_if },
        .{ "else", Tag.kw_else },
        .{ "for", Tag.kw_for },
        .{ "in", Tag.kw_in },
        .{ "break", Tag.kw_break },
        .{ "continue", Tag.kw_continue },
        .{ "test", Tag.kw_test },
        .{ "import", Tag.kw_import },
        .{ "true", Tag.kw_true },
        .{ "false", Tag.kw_false },
        .{ "null", Tag.kw_null },
        .{ "panic", Tag.kw_panic },
        .{ "try", Tag.kw_try },
    };
    var list: [reserved_words.len]struct { []const u8, Tag } = undefined;
    for (reserved_words, &list) |r, *e| {
        e.* = .{ r, .keyword };
        for (special) |x| if (std.mem.eql(u8, r, x[0])) {
            e.* = x;
        };
    }
    break :words list;
});

/// Whether a token is a reserved word, whatever its meaning.
pub fn isReserved(tag: Tag) bool {
    return switch (tag) {
        .keyword, .kw_fn, .kw_struct, .kw_enum, .kw_match, .kw_let, .kw_var, .kw_return, .kw_if, .kw_else, .kw_for, .kw_in, .kw_break, .kw_continue, .kw_test, .kw_import, .kw_true, .kw_false, .kw_null, .kw_panic, .kw_try => true,
        else => false,
    };
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Tokenizes the whole file. The last token is always `eof`.
pub fn tokenize(arena: Allocator, text: []const u8) !Lexed {
    return lex(arena, text, 0, &.{});
}

/// Tokenizes the whole file but the text inside each of `skips`, the offsets of a `{` and
/// of the `}` that closes it, sorted: each reads as `{` then `}`, their tokens where they
/// are written, with no comment inside. Each `{` starts a token where the whole file is
/// read (`std_index.zig` takes them from a function's body).
pub fn tokenizeSkipping(arena: Allocator, text: []const u8, skips: []const [2]u32) !Lexed {
    return lex(arena, text, 0, skips);
}

/// Tokenizes `span`, the offsets of a `{` and of the `}` that closes it, of `text`: the
/// tokens of the whole file's reading in that span, then `eof` past it.
pub fn tokenizeSpan(arena: Allocator, text: []const u8, span: [2]u32) !Lexed {
    return lex(arena, text[0 .. span[1] + 1], span[0], &.{});
}

/// A file has up to some 0.3 tokens a byte of what is read, so the list of tokens, built
/// in `arena`, rarely grows.
fn lex(arena: Allocator, text: []const u8, from: usize, skips: []const [2]u32) !Lexed {
    var read = text.len - from;
    for (skips) |s| read -= s[1] - s[0] - 1;
    var tokens: std.ArrayList(Token) = try .initCapacity(arena, read / 3 + skips.len + 1);
    var comments: std.ArrayList(Comment) = .empty;
    var i: usize = from;
    var skip: usize = 0;
    while (true) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r')) i += 1;
        if (i + 1 < text.len and text[i] == '/' and text[i + 1] == '/') {
            const comment_start = i;
            while (i < text.len and text[i] != '\n') i += 1;
            try comments.append(arena, .{ .start = @intCast(comment_start), .end = @intCast(i) });
        }
        const start = i;
        if (skip < skips.len and start == skips[skip][0]) {
            const close = skips[skip][1];
            try tokens.appendSlice(arena, &.{ .{ .tag = .l_brace, .start = @intCast(start), .end = @intCast(start + 1) }, .{ .tag = .r_brace, .start = close, .end = close + 1 } });
            i = close + 1;
            skip += 1;
            continue;
        }
        if (i == text.len) {
            try tokens.append(arena, .{ .tag = .eof, .start = @intCast(i), .end = @intCast(i) });
            return .{ .tokens = try tokens.toOwnedSlice(arena), .comments = try comments.toOwnedSlice(arena) };
        }
        const c = text[i];
        const next: u8 = if (i + 1 < text.len) text[i + 1] else 0;
        var tag: Tag = undefined;
        if (rawString(text, i)) |raw| {
            i = raw.end;
            tag = if (raw.close != null) .string else if (raw.quotes == 1) .unterminated_string else .unterminated_fenced_string;
        } else if (foreignString(text, i)) |foreign| {
            i = foreign.end;
            tag = .foreign_string;
        } else if (isIdentStart(c)) {
            while (i < text.len and isIdentChar(text[i])) i += 1;
            tag = wordTag(text[start..i]);
        } else if (std.ascii.isDigit(c)) {
            // Letters and `_` belong to the literal, so `0xFF` and `12ab` are one token each.
            while (i < text.len and isIdentChar(text[i])) i += 1;
            tag = .int;
            // A `.` followed by a digit starts a fraction, so `1.5` is one token, and `1.x`
            // and `0..<n` are not touched.
            if (i + 1 < text.len and text[i] == '.' and std.ascii.isDigit(text[i + 1])) {
                i += 1;
                while (i < text.len and isIdentChar(text[i])) i += 1;
                tag = .float;
            }
            // A decimal literal with an exponent is a float: `2e9`, and with a sign, `1e-3`.
            // `E` is read as well, so the parser can name the fix for `1E5`.
            if (!hasPrefix(text[start..i])) {
                if (i + 1 < text.len and (text[i - 1] == 'e' or text[i - 1] == 'E') and (text[i] == '+' or text[i] == '-') and std.ascii.isDigit(text[i + 1])) {
                    i += 1;
                    while (i < text.len and isIdentChar(text[i])) i += 1;
                }
                if (std.mem.indexOfAny(u8, text[start..i], "eE") != null) tag = .float;
            }
        } else if (c == '"') {
            const fence = quoteWidth(text, i);
            // If a `${` never closes, recover at the fence so the parser can name the missing `}`.
            const found = scanString(text, i + fence, fence, true);
            const scanned = if (found.closed) found else scanString(text, i + fence, fence, false);
            i = scanned.end;
            tag = if (scanned.closed) .string else if (fence == 1) .unterminated_string else .unterminated_fenced_string;
        } else if (c == '\'') {
            i += 1;
            while (i < text.len and text[i] != '\'' and text[i] != '\n') {
                i += if (text[i] == '\\' and i + 1 < text.len and text[i + 1] != '\n') 2 else 1;
            }
            if (i < text.len and text[i] == '\'') {
                i += 1;
                tag = .char;
            } else {
                tag = .unterminated_char;
            }
        } else if (c == '.' and next == '.') {
            const third: u8 = if (i + 2 < text.len) text[i + 2] else 0;
            // `...` after an operand, as in `0...3`, is a range written as in Swift: a bare
            // `..` of three dots, for the parser's error. Elsewhere it is a pack's habit, as
            // `...Args` after the `)` of a signature, where it is a return type.
            const after_operand = tokens.items.len > 0 and switch (tokens.items[tokens.items.len - 1].tag) {
                .ident, .int, .float, .string, .char, .r_bracket => true,
                else => false,
            };
            tag = switch (third) {
                '<' => .dot_dot_less,
                '=' => .dot_dot_equal,
                '.' => if (after_operand) .dot_dot else .ellipsis,
                else => .dot_dot,
            };
            i += if (tag == .dot_dot and third != '.') 2 else 3;
        } else {
            const two: ?Tag = switch (c) {
                ':' => if (next == ':') .colon_colon else null,
                '=' => if (next == '=') .equal_equal else if (next == '>') .fat_arrow else null,
                '!' => if (next == '=') .bang_equal else null,
                '<' => if (next == '=') .less_equal else if (next == '<') .less_less else null,
                '>' => if (next == '=') .greater_equal else null,
                '&' => if (next == '&') .amp_amp else if (next == '=') .amp_equal else null,
                '|' => if (next == '|') .pipe_pipe else if (next == '=') .pipe_equal else null,
                '^' => if (next == '=') .caret_equal else null,
                '+' => if (next == '+') .plus_plus else if (next == '=') .plus_equal else if (next == '%') .plus_percent else null,
                '-' => if (next == '-') .minus_minus else if (next == '=') .minus_equal else if (next == '>') .arrow else if (next == '%') .minus_percent else null,
                '*' => if (next == '*') .star_star else if (next == '=') .star_equal else if (next == '%') .star_percent else null,
                '/' => if (next == '=') .slash_equal else null,
                '%' => if (next == '=') .percent_equal else null,
                else => null,
            };
            const third: u8 = if (i + 2 < text.len) text[i + 2] else 0;
            // `<<=`, `>>=`, `+%=`, `-%=` and `*%=`.
            const three: ?Tag = if (third != '=') null else if (two) |t| switch (t) {
                .less_less => .less_less_equal,
                .plus_percent => .plus_percent_equal,
                .minus_percent => .minus_percent_equal,
                .star_percent => .star_percent_equal,
                else => null,
            } else if (c == '>' and next == '>') .greater_greater_equal else null;
            if (three) |t| {
                i += 3;
                tag = t;
            } else if (two) |t| {
                i += 2;
                tag = t;
            } else {
                i += 1;
                tag = switch (c) {
                    '\n' => .newline,
                    '(' => .l_paren,
                    ')' => .r_paren,
                    '{' => .l_brace,
                    '}' => .r_brace,
                    '[' => .l_bracket,
                    ']' => .r_bracket,
                    ':' => .colon,
                    ',' => .comma,
                    '.' => .dot,
                    '=' => .equal,
                    '<' => .less,
                    '>' => .greater,
                    '+' => .plus,
                    '-' => .minus,
                    '*' => .star,
                    '/' => .slash,
                    '%' => .percent,
                    '!' => .bang,
                    '&' => .amp,
                    '|' => .pipe,
                    '^' => .caret,
                    '~' => .tilde,
                    '?' => .question,
                    ';' => .semicolon,
                    '#' => .hash,
                    else => .invalid,
                };
                // Keep a multi-byte UTF-8 character in one token.
                if (tag == .invalid) {
                    while (i < text.len and text[i] & 0xC0 == 0x80) i += 1;
                }
            }
        }
        try tokens.append(arena, .{ .tag = tag, .start = @intCast(start), .end = @intCast(i) });
    }
}

/// Whether a number literal starts with `0x`, `0o` or `0b`, or a habit of another language such
/// as `0X`: a letter after a leading `0`, but for the `e` of an exponent, as in `0e5`.
fn hasPrefix(text: []const u8) bool {
    return text.len >= 2 and text[0] == '0' and std.ascii.isAlphabetic(text[1]) and text[1] != 'e' and text[1] != 'E';
}

pub const FloatLiteral = union(enum) {
    /// The literal with each `_` taken out, which `std.fmt.parseFloat` reads.
    digits: []const u8,
    /// `0x1.8p3` or `0b1.1`: there are no hex, octal or binary floats.
    prefixed,
    /// The integer part starts with `0`, as in `07.5`.
    leading_zero,
    /// `1E5`: the exponent letter is a lowercase `e`.
    upper_e,
    /// A type suffix, as C's `1.5f` or Rust's `1.5f32`: the literal is the text before it.
    suffix: []const u8,
    malformed,
};

/// Reads the text of a `float` token: digits, then a fraction, `.` and digits, or an
/// exponent, `e`, an optional sign and digits, or both. A `_` sits only between two digits.
pub fn parseFloat(arena: Allocator, text: []const u8) !FloatLiteral {
    if (hasPrefix(text)) return .prefixed;
    for ([_][]const u8{ "_f32", "_f64", "f32", "f64", "f", "F" }) |suffix| {
        if (!std.mem.endsWith(u8, text, suffix)) continue;
        const rest = text[0 .. text.len - suffix.len];
        if (try parseFloat(arena, rest) == .digits) return .{ .suffix = rest };
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    // Each part is a run of digits with `_` between two of them.
    const Part = struct {
        fn digits(t: []const u8, at: *usize, o: *std.ArrayList(u8), a: Allocator) !bool {
            const begin = at.*;
            while (at.* < t.len and (std.ascii.isDigit(t[at.*]) or t[at.*] == '_')) : (at.* += 1) {
                if (t[at.*] == '_') {
                    if (at.* == begin or at.* + 1 >= t.len or !std.ascii.isDigit(t[at.* + 1])) return false;
                } else try o.append(a, t[at.*]);
            }
            return at.* > begin;
        }
    };
    if (!try Part.digits(text, &i, &out, arena)) return .malformed;
    const int_end = i;
    if (i < text.len and text[i] == '.') {
        try out.append(arena, '.');
        i += 1;
        if (!try Part.digits(text, &i, &out, arena)) return .malformed;
    }
    var upper = false;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        upper = text[i] == 'E';
        try out.append(arena, 'e');
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) {
            try out.append(arena, text[i]);
            i += 1;
        }
        if (!try Part.digits(text, &i, &out, arena)) return .malformed;
    }
    if (i != text.len) return .malformed;
    if (int_end > 1 and text[0] == '0') return .leading_zero;
    if (upper) return .upper_e;
    return .{ .digits = out.items };
}

/// The units of a span literal, the largest first, each with its nanoseconds
/// (design/expressions.md).
pub const span_units = [_]struct { name: []const u8, ns: u64 }{
    .{ .name = "h", .ns = 3_600_000_000_000 }, .{ .name = "min", .ns = 60_000_000_000 },
    .{ .name = "s", .ns = 1_000_000_000 },     .{ .name = "ms", .ns = 1_000_000 },
    .{ .name = "us", .ns = 1_000 },            .{ .name = "ns", .ns = 1 },
};

pub const SpanLiteral = union(enum) {
    /// The span in nanoseconds.
    nanos: u64,
    /// More nanoseconds than a `u64` holds.
    too_long,
    /// No span literal: not a whole decimal number written with a unit.
    none,
};

/// Reads `text` as a span literal: a whole decimal number, `_` between digits allowed, then
/// at once a unit, `ns`, `us`, `ms`, `s`, `min` or `h`, as `250ms` or `1_500ms`.
pub fn spanLiteral(text: []const u8) SpanLiteral {
    const end = std.mem.indexOfNone(u8, text, "0123456789_") orelse return .none;
    if (end == 0) return .none;
    const unit = for (span_units) |u| {
        if (std.mem.eql(u8, text[end..], u.name)) break u.ns;
    } else return .none;
    const n = switch (parseInt(text[0..end])) {
        .value => |v| v,
        .too_large => return .too_long,
        .leading_zero, .malformed => return .none,
    };
    const ns = @mulWithOverflow(n, unit);
    return if (ns[1] != 0) .too_long else .{ .nanos = ns[0] };
}

/// `nanos` written as the literal that makes it, in the largest unit that holds it whole:
/// `1500ms`, `90s`, `2min`, `-5s`, `0s`, as a span's text is.
pub fn spanText(arena: Allocator, nanos: i128) ![]const u8 {
    if (nanos == 0) return "0s";
    for (span_units) |u| {
        if (@rem(nanos, @as(i128, u.ns)) == 0) return std.fmt.allocPrint(arena, "{d}{s}", .{ @divTrunc(nanos, @as(i128, u.ns)), u.name });
    }
    unreachable;
}

/// The span literal meant by `text`, another language's literal of a span, as `1.5s`,
/// `2m`, `5sec` or `1d`: the span in the largest unit that holds it whole (`1500ms`,
/// `2min`, `24h`). Null when `text` is no such literal, or the span isn't whole nanoseconds
/// or doesn't fit.
pub fn spanFix(arena: Allocator, text: []const u8) !?[]const u8 {
    const end = std.mem.indexOfNone(u8, text, "0123456789_.") orelse return null;
    const units = [_]struct { suffix: []const u8, ns: u128 }{
        .{ .suffix = "ns", .ns = 1 },                    .{ .suffix = "us", .ns = 1_000 },
        .{ .suffix = "ms", .ns = 1_000_000 },            .{ .suffix = "s", .ns = 1_000_000_000 },
        .{ .suffix = "sec", .ns = 1_000_000_000 },       .{ .suffix = "m", .ns = 60_000_000_000 },
        .{ .suffix = "min", .ns = 60_000_000_000 },      .{ .suffix = "h", .ns = 3_600_000_000_000 },
        .{ .suffix = "d", .ns = 86_400_000_000_000 },    .{ .suffix = "day", .ns = 86_400_000_000_000 },
        .{ .suffix = "days", .ns = 86_400_000_000_000 },
    };
    const unit = for (units) |u| {
        if (std.mem.eql(u8, text[end..], u.suffix)) break u.ns;
    } else return null;
    const number = text[0..end];
    const dot = std.mem.indexOfScalar(u8, number, '.') orelse number.len;
    const fraction = if (dot < number.len) number[dot + 1 ..] else "";
    if (dot == 0 or fraction.len > 18 or (dot < number.len and fraction.len == 0)) return null;
    const whole = std.fmt.parseInt(u64, number[0..dot], 10) catch return null;
    const part = if (fraction.len > 0) std.fmt.parseInt(u64, fraction, 10) catch return null else 0;
    const scale = std.math.pow(u128, 10, fraction.len);
    const scaled = (@as(u128, whole) * scale + part) * unit;
    if (scaled % scale != 0) return null;
    const ns = scaled / scale;
    if (ns > std.math.maxInt(i64)) return null;
    return try spanText(arena, @intCast(ns));
}

/// Whether `text`, a literal `spanFix` reads, counts days, as `1d` and `7days`: a span has
/// no such unit, since a day on the calendar isn't always 24 hours.
pub fn spanInDays(text: []const u8) bool {
    const end = std.mem.indexOfNone(u8, text, "0123456789_.") orelse return false;
    return std.mem.eql(u8, text[end..], "d") or std.mem.eql(u8, text[end..], "day") or std.mem.eql(u8, text[end..], "days");
}

pub const IntLiteral = union(enum) {
    value: u64,
    /// Bigger than any integer type holds.
    too_large,
    /// A decimal literal that starts with `0`, as C's octal does.
    leading_zero,
    malformed,
};

/// The base an integer literal's prefix names: `0x` 16, `0o` 8, `0b` 2; else 10, no prefix.
pub fn intBase(text: []const u8) u8 {
    if (text.len < 2 or text[0] != '0') return 10;
    return switch (text[1]) {
        'x' => 16,
        'o' => 8,
        'b' => 2,
        else => 10,
    };
}

/// An ordinary string opens with one quote; a fenced one with the whole run of three or more.
pub fn quoteWidth(text: []const u8, open: usize) usize {
    if (!std.mem.startsWith(u8, text[open..], "\"\"\"")) return 1;
    return 3 + quoteRun(text, open + 3);
}

fn quoteRun(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and text[end] == '"') end += 1;
    return end - start;
}

fn escapeWidth(text: []const u8, at: usize) usize {
    return if (at + 1 < text.len and text[at + 1] != '\n') 2 else 1;
}

fn opensValue(text: []const u8, at: usize) bool {
    return at + 1 < text.len and text[at] == '$' and text[at + 1] == '{';
}

/// The index after a closed string whose first quote is at `open`, a raw string's prefix
/// `r#…` before it included. Only fenced text can cross a newline. Bound a nested literal
/// before the parser diagnoses any newline in `${…}`.
pub fn stringEnd(text: []const u8, open: usize) ?usize {
    var r = open;
    while (r > 0 and text[r - 1] == '#') r -= 1;
    if (r > 0) if (rawString(text, r - 1)) |raw| return if (raw.close != null) raw.end else null;
    const fence = quoteWidth(text, open);
    const scanned = scanString(text, open + fence, fence, true);
    return if (scanned.closed) scanned.end else null;
}

fn scanString(text: []const u8, body: usize, fence: usize, interpolation: bool) struct { end: usize, closed: bool } {
    var i = body;
    while (i < text.len) switch (text[i]) {
        '\n' => {
            if (fence == 1) break;
            i += 1;
        },
        '"' => {
            if (fence == 1) return .{ .end = i + 1, .closed = true };
            const n = quoteRun(text, i);
            // Take the whole run so layout can diagnose an ambiguous closing fence.
            if (n >= fence) return .{ .end = i + n, .closed = true };
            i += n;
        },
        '\\' => i += escapeWidth(text, i),
        '$' => if (interpolation and opensValue(text, i)) {
            i = (valueEnd(text, i + 2, null) orelse break) + 1;
        } else {
            i += 1;
        },
        else => i += 1,
    };
    return .{ .end = i, .closed = false };
}

/// A raw string: `r"…"`, or `r"""` ending its line, the text, and `"""` on a line of its
/// own; `#`s after the `r` and the same number after the closing quotes fence text that
/// holds them. Nothing inside is an escape or a `${…}`.
pub const Raw = struct {
    /// The `#`s after the `r`.
    hashes: usize,
    /// 1 for a one-line string, 3 for one over lines.
    quotes: usize,
    /// Where the text starts, after the opening fence.
    body: usize,
    /// Where the closing fence starts; null where none does, on the line for a one-line string.
    close: ?usize,
    /// The index after the closing fence, or where reading stopped.
    end: usize,
};

/// The prefix of every raw string, and the mark repeated to fence its text.
pub const raw_prefix = "r";
pub const raw_hash = "#";

/// The raw string that opens at `text[open]`, an `r` that ends no name, or null.
pub fn rawString(text: []const u8, open: usize) ?Raw {
    if (text[open] != raw_prefix[0] or (open > 0 and isIdentChar(text[open - 1]))) return null;
    var quote = open + 1;
    while (quote < text.len and text[quote] == raw_hash[0]) quote += 1;
    if (quote == text.len or text[quote] != '"') return null;
    const hashes = quote - open - 1;
    const quotes: usize = if (std.mem.startsWith(u8, text[quote..], "\"\"\"")) 3 else 1;
    const body = quote + quotes;
    var i = body;
    while (i < text.len) : (i += 1) {
        if (quotes == 1 and text[i] == '\n') break;
        if (closesRaw(text[i..], quotes, hashes)) return .{ .hashes = hashes, .quotes = quotes, .body = body, .close = i, .end = i + quotes + hashes };
    }
    return .{ .hashes = hashes, .quotes = quotes, .body = body, .close = null, .end = i };
}

fn closesRaw(text: []const u8, quotes: usize, hashes: usize) bool {
    if (text.len < quotes + hashes) return false;
    for (text[0..quotes]) |c| if (c != '"') return false;
    for (text[quotes .. quotes + hashes]) |c| if (c != raw_hash[0]) return false;
    return true;
}

/// Whether a `string` token is a raw string.
pub fn isRaw(token: []const u8) bool {
    return token[0] == raw_prefix[0];
}

/// The fewest `#`s a raw string of `quotes` quotes needs to hold `text`, everything
/// between its fences: one more than the longest run of `#`s after a run of `quotes` quotes
/// in it, none where it has no such run.
pub fn rawHashes(text: []const u8, quotes: usize) usize {
    var need: usize = 0;
    var i: usize = 0;
    while (i + quotes <= text.len) : (i += 1) {
        if (!closesRaw(text[i..], quotes, 0)) continue;
        var run: usize = 0;
        while (i + quotes + run < text.len and text[i + quotes + run] == raw_hash[0]) run += 1;
        need = @max(need, run + 1);
    }
    return need;
}

/// `token`, a raw string, with the fewest `#`s its text needs, in `arena`; `token` itself
/// where it has them.
pub fn fewestHashes(arena: Allocator, token: []const u8) ![]const u8 {
    const raw = rawString(token, 0).?;
    const text = token[raw.body..raw.close.?];
    const need = rawHashes(text, raw.quotes);
    if (need >= raw.hashes) return token;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, raw_prefix);
    try out.appendNTimes(arena, raw_hash[0], need);
    try out.appendSlice(arena, token[1 + raw.hashes .. token.len - raw.hashes]);
    try out.appendNTimes(arena, raw_hash[0], need);
    return out.items;
}

/// The closing fence of the string token `token`, which may be unclosed: `"`, `""""` or `"#`.
pub fn closingFence(arena: Allocator, token: []const u8) ![]const u8 {
    const raw = rawString(token, 0) orelse return token[0..quoteWidth(token, 0)];
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, '"', raw.quotes);
    try out.appendNTimes(arena, raw_hash[0], raw.hashes);
    return out.items;
}

/// Bounds of another language's string for parser recovery only, never a Kova string.
pub fn foreignString(text: []const u8, open: usize) ?ForeignString {
    const c = text[open];
    if (c != 'f' and c != '`') return null;
    if (c != '`' and open > 0 and isIdentChar(text[open - 1])) return null;
    const quote = open + 1;
    if (c == 'f') {
        if (quote == text.len or text[quote] != '"') return null;
        const fence = quoteWidth(text, quote);
        const found = scanString(text, quote + fence, fence, false);
        return .{ .kind = .python, .start = quote + fence, .close = if (found.closed) found.end - fence else null, .end = found.end };
    }
    const close = std.mem.indexOfScalarPos(u8, text, quote, '`');
    return .{ .kind = .backquote, .start = quote, .close = close, .end = if (close) |end| end + 1 else text.len };
}

pub const ForeignString = struct {
    kind: enum { python, backquote },
    start: usize,
    close: ?usize,
    end: usize,
};

/// What `valueEnd` finds on its way, for the parser.
pub const ValueScan = struct {
    /// The `:` that starts the options: the first one outside brackets, braces, nested literals
    /// and a `::`.
    colon: ?usize = null,
    /// Where the value has a `\` outside a nested literal, which no expression holds: the
    /// `\"` before the opening quote of a nested string. Stores the first `max_strays`.
    strays: [max_strays]u32 = undefined,
    n_strays: usize = 0,

    /// A nested Kova string that spans lines, bounded for recovery before it is refused.
    multiline_literal: ?u32 = null,

    pub const max_strays = 8;

    pub fn found(s: *const ValueScan) []const u32 {
        return s.strays[0..s.n_strays];
    }
};

/// The index of the `}` that ends the value of the `${` just before `text[from]`, or null where
/// a newline outside a literal comes first. It counts `{`, `(` and `[` against their closers, and skips string and
/// character literals whole, a string's own `${…}` too, so `${f("}")}`, `${c == '"'}` and
/// `${P{ x: 1 }.x}` end where they should. A `'` starts a character literal only where one
/// closes (`charEnd`): in the options, `${s:'^6}`, it is a fill. From the first `:` of the options
/// on, the next `}` ends it. `scan` takes what the parser reads from the text on the way.
pub fn valueEnd(text: []const u8, from: usize, scan: ?*ValueScan) ?usize {
    // A string inside `${…}` holds `${…}` of its own, as deep as it is written; the parser
    // then refuses past its limit (`parser.max_depth`).
    if (fresh_stack.low()) return fresh_stack.call(valueEnd, .{ text, from, scan });
    var depth: usize = 0;
    var i = from;
    while (i < text.len) switch (text[i]) {
        '\n' => return null,
        '\\' => {
            if (scan) |s| if (s.n_strays < ValueScan.max_strays) {
                s.strays[s.n_strays] = @intCast(i);
                s.n_strays += 1;
            };
            i += escapeWidth(text, i);
        },
        '"' => {
            const end = stringEnd(text, i) orelse return null;
            if (scan) |s| {
                if (s.multiline_literal == null and std.mem.indexOfScalar(u8, text[i..end], '\n') != null) s.multiline_literal = @intCast(i);
            }
            i = end;
        },
        'r', 'f', '`' => if (rawString(text, i)) |raw| {
            if (raw.close == null) return null;
            if (scan) |s| {
                if (s.multiline_literal == null and raw.quotes == 3) s.multiline_literal = @intCast(i);
            }
            i = raw.end;
        } else if (foreignString(text, i)) |foreign| {
            if (foreign.close == null) return null;
            i = foreign.end;
        } else {
            i += 1;
        },
        '\'' => i = charEnd(text, i) orelse i + 1,
        '{', '(', '[' => {
            depth += 1;
            i += 1;
        },
        ')', ']' => {
            depth -|= 1;
            i += 1;
        },
        '}' => {
            if (depth == 0) return i;
            depth -= 1;
            i += 1;
        },
        ':' => {
            if (i + 1 < text.len and text[i + 1] == ':') {
                i += 2;
            } else if (depth == 0) {
                if (scan) |s| s.colon = i;
                while (i < text.len and text[i] != '\n') : (i += 1) if (text[i] == '}') return i;
                return null;
            } else {
                i += 1;
            }
        },
        else => i += 1,
    };
    return null;
}

/// The index after the character literal that opens at `text[open]`, a `'`: one character, or a
/// `\` escape, then the closing `'`. Null where no such literal closes.
fn charEnd(text: []const u8, open: usize) ?usize {
    var j = open + 1;
    if (j >= text.len or text[j] == '\n' or text[j] == '\'') return null;
    if (text[j] == '\\') {
        if (j + 1 >= text.len or text[j + 1] == '\n') return null;
        j += if (text[j + 1] == 'x') 4 else 2;
    } else {
        j += std.unicode.utf8ByteSequenceLength(text[j]) catch 1;
    }
    return if (j < text.len and text[j] == '\'') j + 1 else null;
}

/// Reads the text of an `int` token: decimal, `0x` hex, `0o` octal or `0b` binary, with `_`
/// allowed between two digits.
pub fn parseInt(text: []const u8) IntLiteral {
    const base = intBase(text);
    const digits = if (base == 10) text else text[2..];
    if (digits.len == 0 or digits[0] == '_' or digits[digits.len - 1] == '_') return .malformed;
    var value: u64 = 0;
    var too_large = false;
    var prev_underscore = false;
    for (digits) |c| {
        if (c == '_') {
            if (prev_underscore) return .malformed;
            prev_underscore = true;
            continue;
        }
        prev_underscore = false;
        const d = std.fmt.charToDigit(c, base) catch return .malformed;
        const mul = @mulWithOverflow(value, base);
        const add = @addWithOverflow(mul[0], d);
        if (mul[1] != 0 or add[1] != 0) too_large = true;
        value = add[0];
    }
    if (base == 10 and digits.len > 1 and digits[0] == '0') return .leading_zero;
    if (too_large) return .too_large;
    return .{ .value = value };
}

pub const StringLiteral = union(enum) {
    /// The bytes the literal stands for.
    bytes: []const u8,
    /// A `\` that starts no escape, at this offset in the token, with the length of what
    /// was read as the escape.
    bad_escape: struct { at: u32, len: u32 },
    /// A `${`, which starts an interpolation, at this offset in the token.
    interpolation: u32,
    bad_layout: LayoutError,
};

pub const StringLayout = struct {
    start: usize,
    end: usize,
    /// The closing line's prefix, null for an inline literal.
    indent: ?[]const u8 = null,
};

pub const LayoutError = struct {
    /// `raw_inline`: `r"""…"""` on one line, which a raw string writes `r"…"`.
    kind: enum { opening, closing, indent, quotes, raw_inline },
    /// Location of the error and, where available, the range of the edit.
    at: usize,
    end: usize = 0,
    indent: []const u8,
};

pub const LayoutOrError = union(enum) { layout: StringLayout, invalid: LayoutError };

/// Validate the fences and the exact byte prefix of each line before decoding any text.
pub fn stringLayout(token: []const u8) LayoutOrError {
    if (rawString(token, 0)) |raw| {
        const close = raw.close.?;
        if (raw.quotes == 1) return .{ .layout = .{ .start = raw.body, .end = close } };
        if (std.mem.indexOfScalarPos(u8, token, raw.body, '\n') == null) return .{ .invalid = .{ .kind = .raw_inline, .at = 0, .end = token.len, .indent = "" } };
        return linesLayout(token, raw.body, close);
    }
    const fence = quoteWidth(token, 0);
    const close = token.len - fence;
    const inline_layout: StringLayout = .{ .start = fence, .end = close };
    if (fence == 1) return .{ .layout = inline_layout };
    var run = close;
    while (run > fence and token[run - 1] == '"') run -= 1;
    // An escaped quote can sit immediately before the unescaped run.
    var slash = run;
    while (slash > fence and token[slash - 1] == '\\') slash -= 1;
    run += (run - slash) % 2;
    if (close - run >= fence) return .{ .invalid = .{ .kind = .quotes, .at = run, .end = close, .indent = "" } };
    if (std.mem.indexOfScalarPos(u8, token, fence, '\n') == null) return .{ .layout = inline_layout };
    return linesLayout(token, fence, close);
}

/// The layout of a fenced string over lines, whose text runs from `fence`, after the opening
/// fence, to `close`, where the closing fence starts.
fn linesLayout(token: []const u8, fence: usize, close: usize) LayoutOrError {
    const opening_lf = std.mem.indexOfScalarPos(u8, token, fence, '\n').?;
    const last = std.mem.lastIndexOfScalar(u8, token, '\n').?;
    const closing_line = token[last + 1 .. close];
    const indent = closing_line[0 .. closing_line.len - std.mem.trimStart(u8, closing_line, " \t").len];
    if (beforeLineEnd(token, opening_lf) != fence) return .{ .invalid = .{ .kind = .opening, .at = fence, .indent = indent } };
    if (indent.len != closing_line.len) return .{ .invalid = .{ .kind = .closing, .at = close, .indent = indent } };
    const start = opening_lf + 1;
    const end = if (opening_lf == last) start else beforeLineEnd(token, last);
    if (opening_lf != last and indent.len > 0) {
        var line = start;
        while (line < end) {
            const lf = std.mem.indexOfScalarPos(u8, token[0..end], line, '\n');
            const text = token[line..if (lf) |i| beforeLineEnd(token, i) else end];
            if (stringLinePrefix(text, indent) == null) {
                const spaces = text.len - std.mem.trimStart(u8, text, " \t").len;
                return .{ .invalid = .{ .kind = .indent, .at = line, .end = line + @min(spaces, indent.len), .indent = indent } };
            }
            line = if (lf) |i| i + 1 else break;
        }
    }
    return .{ .layout = .{ .start = start, .end = end, .indent = indent } };
}

/// Bytes to strip from a text line, excluding its line ending. A blank line without the
/// exact prefix is empty text; whitespace beyond a matching prefix is still data.
pub fn stringLinePrefix(line: []const u8, indent: []const u8) ?usize {
    if (std.mem.startsWith(u8, line, indent)) return indent.len;
    return if (std.mem.trimStart(u8, line, " \t").len == 0) line.len else null;
}

fn beforeLineEnd(token: []const u8, lf: usize) usize {
    return if (lf > 0 and token[lf - 1] == '\r') lf - 1 else lf;
}

/// Test names are labels: strip layout, but keep escapes and `${` as written.
pub fn stringLabel(arena: Allocator, token: []const u8, layout: StringLayout) ![]const u8 {
    const indent = layout.indent orelse return token[layout.start..layout.end];
    var out: std.ArrayList(u8) = .empty;
    var line = layout.start;
    while (line < layout.end) {
        const lf = std.mem.indexOfScalarPos(u8, token[0..layout.end], line, '\n');
        const text = token[line..if (lf) |i| beforeLineEnd(token, i) else layout.end];
        try out.appendSlice(arena, text[stringLinePrefix(text, indent).?..]);
        if (lf) |i| {
            try out.append(arena, '\n');
            line = i + 1;
        } else break;
    }
    return out.items;
}

/// Takes a closed string token, fences included. Both quoted forms use the same escape
/// decoder; a raw string's text is its bytes, the indentation taken off.
pub fn decodeString(arena: Allocator, token: []const u8) !StringLiteral {
    return switch (stringLayout(token)) {
        .invalid => |x| .{ .bad_layout = x },
        .layout => |x| if (isRaw(token)) .{ .bytes = try stringLabel(arena, token, x) } else decodeText(arena, token, x.start, x.end, x.indent),
    };
}

/// A part of a string literal (see `splitString`), by offsets into its token.
pub const Segment = union(enum) {
    /// Text, whose escapes `decodeText` reads.
    text: struct { start: u32, end: u32 },
    /// What is between a `${` and the `}` that ends it (`valueEnd`): `colon` is where its options
    /// start, and `strays` the `\`s outside the literals inside it (`ValueScan`).
    value: struct { start: u32, end: u32, colon: ?u32, strays: []const u32, multiline_literal: ?u32 },
    /// A `${` at this offset with no `}` that ends it in the literal.
    unclosed: u32,
};

/// Splits the text of a `string` token, quotes included, at each `${…}`, which ends at its
/// matching `}` (`valueEnd`). A `\` takes the character after it, so `\${` is text. Text that
/// is empty is left out.
pub fn splitString(arena: Allocator, token: []const u8) ![]const Segment {
    var out: std.ArrayList(Segment) = .empty;
    const layout = stringLayout(token).layout;
    const end: u32 = @intCast(layout.end);
    var start: u32 = @intCast(layout.start);
    var i = start;
    while (i < end) {
        if (token[i] == '\\') {
            i += @intCast(escapeWidth(token[0..end], i));
            continue;
        }
        if (!opensValue(token[0..end], i)) {
            i += 1;
            continue;
        }
        if (i > start) try out.append(arena, .{ .text = .{ .start = start, .end = i } });
        var scan: ValueScan = .{};
        const close = valueEnd(token[0..end], i + 2, &scan) orelse {
            try out.append(arena, .{ .unclosed = i });
            return out.items;
        };
        const colon: ?u32 = if (scan.colon) |k| @intCast(k) else null;
        try out.append(arena, .{ .value = .{
            .start = i + 2,
            .end = @intCast(close),
            .colon = colon,
            .strays = try arena.dupe(u32, scan.found()),
            .multiline_literal = scan.multiline_literal,
        } });
        i = @intCast(close + 1);
        start = i;
    }
    if (i > start) try out.append(arena, .{ .text = .{ .start = start, .end = @min(i, end) } });
    return out.items;
}

/// The tokens of `text` and, after each string's token, those of the code in its `${…}`s,
/// strings there too, each at its offset in `text`. Each `${…}`'s run ends in an `eof`, as
/// the file's does last, so a scan that reads a name's neighbours never reads across one.
/// A scan for the names code writes reads these: a name in an interpolation is code, not the
/// string's text.
pub fn codeTokens(arena: Allocator, text: []const u8) ![]const Token {
    var out: std.ArrayList(Token) = .empty;
    try appendCode(arena, text, 0, &out);
    return out.items;
}

/// Adds to `names` each name after `c::` in the source `text`, in a string's `${…}` too.
pub fn cNames(arena: Allocator, text: []const u8, names: *std.ArrayList([]const u8)) !void {
    const toks = try codeTokens(arena, text);
    for (toks, 0..) |t, i| {
        if (i + 2 >= toks.len or t.tag != .ident or toks[i + 1].tag != .colon_colon) continue;
        if (!std.mem.eql(u8, text[t.start..t.end], "c")) continue;
        try names.append(arena, text[toks[i + 2].start..toks[i + 2].end]);
    }
}

fn appendCode(arena: Allocator, code: []const u8, base: u32, out: *std.ArrayList(Token)) !void {
    for ((try tokenize(arena, code)).tokens) |t| {
        try out.append(arena, .{ .tag = t.tag, .start = base + t.start, .end = base + t.end });
        if (t.tag != .string) continue;
        const token = code[t.start..t.end];
        if (isRaw(token) or std.mem.indexOf(u8, token, "${") == null or stringLayout(token) == .invalid) continue;
        for (try splitString(arena, token)) |s| if (s == .value)
            try appendCode(arena, token[s.value.start .. s.value.colon orelse s.value.end], base + t.start + s.value.start, out);
    }
}

/// What the `\`s of a quoted string's text, outside its `${…}`s, are (`escapesOf`).
pub const Escapes = struct {
    /// Each `\` that starts no escape: its offset in the token, and the length read as one.
    bad: []const [2]u32,
    /// Whether any `\` starts an escape.
    valid: bool,
    /// Whether the string has a `${…}`.
    interpolation: bool,
};

/// The escapes of `token`, a quoted string token with a valid layout.
pub fn escapesOf(arena: Allocator, token: []const u8) !Escapes {
    const indent = stringLayout(token).layout.indent;
    var bad: std.ArrayList([2]u32) = .empty;
    var starts: usize = 0;
    var interpolation = false;
    for (try splitString(arena, token)) |seg| switch (seg) {
        .text => |x| {
            var k: usize = x.start;
            while (k < x.end) {
                if (token[k] == '\\') {
                    starts += 1;
                    k += escapeWidth(token[0..x.end], k);
                } else k += 1;
            }
            var i: usize = x.start;
            while (i < x.end) switch (try decodeText(arena, token, i, x.end, indent)) {
                .bad_escape => |b| {
                    try bad.append(arena, .{ b.at, b.len });
                    i = b.at + b.len;
                },
                else => break,
            };
        },
        .value, .unclosed => interpolation = true,
    };
    return .{ .bad = bad.items, .valid = starts > bad.items.len, .interpolation = interpolation };
}

/// Reads the escapes of `token[start..end]`, text of a string literal, with offsets into
/// the token (see `decodeString`).
pub fn decodeText(arena: Allocator, token: []const u8, start: usize, end: usize, indent: ?[]const u8) !StringLiteral {
    const body = token[0..end];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = start;
    while (i < body.len) {
        if (indent) |prefix| {
            if (i > 0 and body[i - 1] == '\n') {
                if (std.mem.startsWith(u8, body[i..], prefix)) {
                    i += prefix.len;
                } else {
                    const lf = std.mem.indexOfScalarPos(u8, body, i, '\n');
                    const line = body[i..if (lf) |k| beforeLineEnd(body, k) else body.len];
                    i += stringLinePrefix(line, prefix).?;
                }
                if (i == body.len) break;
            }
            if (body[i] == '\r' and i + 1 < body.len and body[i + 1] == '\n') i += 1;
        }
        const c = body[i];
        if (opensValue(body, i)) return .{ .interpolation = @intCast(i) };
        if (c != '\\') {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        const at: u32 = @intCast(i);
        const e: u8 = if (i + 1 < body.len) body[i + 1] else 0;
        i += 2;
        switch (e) {
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            't' => try out.append(arena, '\t'),
            '0' => try out.append(arena, 0),
            '\\', '"', '\'' => try out.append(arena, e),
            '$' => {
                if (i >= body.len or body[i] != '{') return .{ .bad_escape = .{ .at = at, .len = 2 } };
                try out.appendSlice(arena, "${");
                i += 1;
            },
            'x' => {
                if (i + 2 > body.len) return .{ .bad_escape = .{ .at = at, .len = @intCast(body.len - at) } };
                const byte = std.fmt.parseInt(u8, body[i .. i + 2], 16) catch return .{ .bad_escape = .{ .at = at, .len = 4 } };
                try out.append(arena, byte);
                i += 2;
            },
            'u' => {
                const close = if (i < body.len and body[i] == '{') std.mem.indexOfScalarPos(u8, body, i, '}') else null;
                const brace = close orelse return .{ .bad_escape = .{ .at = at, .len = 2 } };
                const len: u32 = @intCast(brace + 1 - at);
                const digits = body[i + 1 .. brace];
                if (digits.len == 0 or digits.len > 6) return .{ .bad_escape = .{ .at = at, .len = len } };
                const cp = std.fmt.parseInt(u21, digits, 16) catch return .{ .bad_escape = .{ .at = at, .len = len } };
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return .{ .bad_escape = .{ .at = at, .len = len } };
                try out.appendSlice(arena, buf[0..n]);
                i = brace + 1;
            },
            else => {
                // A character after `\` is kept whole, so the error quotes it.
                var n: usize = 1;
                while (i - 1 + n < body.len and body[i - 1 + n] & 0xC0 == 0x80) n += 1;
                return .{ .bad_escape = .{ .at = at, .len = @intCast(1 + @min(n, body.len + 1 - i)) } };
            },
        }
    }
    return .{ .bytes = out.items };
}

pub const CharLiteral = union(enum) {
    /// The one ASCII byte the literal stands for.
    byte: u8,
    /// `''`.
    empty,
    /// More than one character, as `'ab'`: the bytes they stand for.
    several: []const u8,
    /// One character outside ASCII, as `'é'`, or an escape of a byte past `\x7F`: its bytes.
    not_ascii: []const u8,
    /// A `\` that starts no escape of a character literal, at this offset in the token,
    /// with the length of what was read as the escape.
    bad_escape: struct { at: u32, len: u32 },
};

/// Reads the text of a `char` token, quotes included: one ASCII character, or one of the
/// escapes `\n`, `\r`, `\t`, `\0`, `\\`, `\"`, `\'` and `\xNN`, for a byte up to `\x7F`.
/// A string's `\u{…}` and `\${` are not escapes here.
pub fn decodeChar(arena: Allocator, token: []const u8) !CharLiteral {
    const body = token[1 .. token.len - 1];
    if (body.len == 0) return .empty;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\') {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        const at: u32 = @intCast(i + 1);
        const e: u8 = if (i + 1 < body.len) body[i + 1] else 0;
        i += 2;
        switch (e) {
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            't' => try out.append(arena, '\t'),
            '0' => try out.append(arena, 0),
            '\\', '"', '\'' => try out.append(arena, e),
            'x' => {
                if (i + 2 > body.len) return .{ .bad_escape = .{ .at = at, .len = @intCast(body.len + 1 - at) } };
                const byte = std.fmt.parseInt(u8, body[i .. i + 2], 16) catch return .{ .bad_escape = .{ .at = at, .len = 4 } };
                try out.append(arena, byte);
                i += 2;
            },
            else => {
                var n: usize = 1;
                while (i - 1 + n < body.len and body[i - 1 + n] & 0xC0 == 0x80) n += 1;
                return .{ .bad_escape = .{ .at = at, .len = @intCast(1 + @min(n, body.len + 1 - i)) } };
            },
        }
    }
    const bytes = out.items;
    // One character of several bytes, in UTF-8, is still one character.
    const one = bytes.len == 1 or (bytes[0] >= 0xC0 and (std.unicode.utf8ByteSequenceLength(bytes[0]) catch 0) == bytes.len);
    if (!one) return .{ .several = bytes };
    if (bytes.len > 1 or bytes[0] > 0x7F) return .{ .not_ascii = bytes };
    return .{ .byte = bytes[0] };
}

test "decodeChar" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqual(CharLiteral{ .byte = '+' }, try decodeChar(a, "'+'"));
    try t.expectEqual(CharLiteral{ .byte = '\'' }, try decodeChar(a, "'\\''"));
    try t.expectEqual(CharLiteral{ .byte = 0 }, try decodeChar(a, "'\\0'"));
    try t.expectEqual(CharLiteral{ .byte = 0x7F }, try decodeChar(a, "'\\x7F'"));
    try t.expectEqual(CharLiteral.empty, try decodeChar(a, "''"));
    try t.expectEqualStrings("ab", (try decodeChar(a, "'ab'")).several);
    try t.expectEqualStrings("é", (try decodeChar(a, "'é'")).not_ascii);
    try t.expectEqualStrings("\xff", (try decodeChar(a, "'\\xff'")).not_ascii);
    try t.expectEqual(CharLiteral{ .bad_escape = .{ .at = 1, .len = 2 } }, try decodeChar(a, "'\\u{41}'"));
}

test "decodeString" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqualStrings("a \"q\" \\ é\n\x00\xff😀${", (try decodeString(a, "\"a \\\"q\\\" \\\\ é\\n\\0\\xff\\u{1F600}\\${\"")).bytes);
    try t.expectEqualStrings("", (try decodeString(a, "\"\"")).bytes);
    try t.expectEqual(StringLiteral{ .interpolation = 2 }, try decodeString(a, "\"a${b}\""));
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 2, .len = 2 } }, try decodeString(a, "\"a\\qb\""));
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 1, .len = 4 } }, try decodeString(a, "\"\\xZZ\""));
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 1, .len = 8 } }, try decodeString(a, "\"\\u{D800}\""));
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 1, .len = 2 } }, try decodeString(a, "\"\\u1F600\""));
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 1, .len = 3 } }, try decodeString(a, "\"\\é\""));
}

test "fenced and ordinary strings share escapes and keep source offsets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqualStrings("\"\"\" \\ ${x}\na\nb", (try decodeString(a, "\"\"\"\"\r\n\t\"\"\" \\\\ \\${x}\\na\r\n\tb\r\n\t\"\"\"\"")).bytes);
    try t.expectEqual(StringLiteral{ .bad_escape = .{ .at = 7, .len = 2 } }, try decodeString(a, "\"\"\"\n  a\\q\n  \"\"\""));
}

test "splitString" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const parts = try splitString(a, "\"a ${b:>4} \\${c}${d}\"");
    try t.expectEqual(4, parts.len);
    try t.expectEqual(Segment{ .text = .{ .start = 1, .end = 3 } }, parts[0]);
    try t.expectEqual(5, parts[1].value.start);
    try t.expectEqual(9, parts[1].value.end);
    try t.expectEqual(6, parts[1].value.colon);
    try t.expectEqual(Segment{ .text = .{ .start = 10, .end = 16 } }, parts[2]);
    try t.expectEqual(18, parts[3].value.start);
    try t.expectEqual(null, parts[3].value.colon);
    try t.expectEqualStrings(" ${c}", (try decodeText(a, "\"a ${b:>4} \\${c}${d}\"", 10, 16, null)).bytes);
    const open = try splitString(a, "\"x${f(\"");
    try t.expectEqual(Segment{ .unclosed = 2 }, open[1]);
}

test "codeTokens reads the code of each interpolation, nested ones too" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "f(\"a ${c::X:>4} ${g(\"${c::Y}\")}\")";
    var names: std.ArrayList([]const u8) = .empty;
    const tokens = try codeTokens(arena.allocator(), text);
    for (tokens[0 .. tokens.len - 1], tokens[1..]) |colons, name| if (colons.tag == .colon_colon) try names.append(arena.allocator(), text[name.start..name.end]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "X", "Y" }), names.items);
    // The file's and each `${…}`'s: no run reads on into the next.
    var ends: usize = 0;
    for (tokens) |tok| ends += @intFromBool(tok.tag == .eof);
    try std.testing.expectEqual(4, ends);
    try std.testing.expectEqual(Tag.eof, tokens[tokens.len - 1].tag);
    try std.testing.expectEqual(text.len, tokens[tokens.len - 1].start);
}

test "a value ends at its own }, past the literals and braces inside it" {
    const t = std.testing;
    const end = struct {
        fn of(text: []const u8) ?usize {
            return valueEnd(text, 0, null);
        }
    }.of;
    try t.expectEqual(@as(?usize, 1), end("x}"));
    try t.expectEqual(@as(?usize, 12), end("pad(\"a}\", w)}"));
    try t.expectEqual(@as(?usize, 8), end("c == '\"'}"));
    try t.expectEqual(@as(?usize, 8), end("c == '}'}"));
    try t.expectEqual(@as(?usize, 11), end("P{ x: 1 }.x}\""));
    try t.expectEqual(@as(?usize, 18), end("f(\"a ${g(\"}\")} b\")}"));
    // `'` is a fill in the options, and the options end at the next `}`.
    try t.expectEqual(@as(?usize, 5), end("s:'^6}"));
    try t.expectEqual(@as(?usize, 5), end("s:\"^6}"));
    try t.expectEqual(@as(?usize, 4), end("a::b}"));
    try t.expectEqual(@as(?usize, null), end("f(a}"));
    try t.expectEqual(@as(?usize, null), end("x\"}\n"));
    var scan: ValueScan = .{};
    try t.expectEqual(@as(?usize, 23), valueEnd("f(\"a:b\", P{ x: 1 }):>w$}", 0, &scan));
    try t.expectEqual(@as(?usize, 19), scan.colon);
    scan = .{};
    try t.expectEqual(@as(?usize, 13), valueEnd("pad(\\\"a\\\", 3)}", 0, &scan));
    try t.expectEqualSlices(u32, &.{ 4, 7 }, scan.found());
}

test "a string holds strings and characters in its values, and is one token" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "\"${pad(\"rank\", w)} ${c == '\"'} ${\"x${\"y\"}\":>w$}\" z";
    const toks = (try tokenize(arena.allocator(), text)).tokens;
    try std.testing.expectEqual(3, toks.len);
    try std.testing.expectEqual(Tag.string, toks[0].tag);
    try std.testing.expectEqual(text.len - 2, toks[0].end);
}

test "a character literal is one token, and so is one that isn't closed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const toks = (try tokenize(arena.allocator(), "'a' '\\'' s[i] 'b\n")).tokens;
    const want = [_]Tag{ .char, .char, .ident, .l_bracket, .ident, .r_bracket, .unterminated_char, .newline, .eof };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, tok| try std.testing.expectEqual(w, tok.tag);
}

test "a string with an escaped quote is one token" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const toks = (try tokenize(arena.allocator(), "\"a\\\"b\\\\\" \"c\\\n")).tokens;
    try std.testing.expectEqual(4, toks.len);
    try std.testing.expectEqual(Tag.string, toks[0].tag);
    try std.testing.expectEqual(8, toks[0].end);
    try std.testing.expectEqual(Tag.unterminated_string, toks[1].tag);
}

test "parseInt" {
    const t = std.testing;
    try t.expectEqual(IntLiteral{ .value = 0 }, parseInt("0"));
    try t.expectEqual(IntLiteral{ .value = 1_000_000 }, parseInt("1_000_000"));
    try t.expectEqual(IntLiteral{ .value = 255 }, parseInt("0xFF"));
    try t.expectEqual(IntLiteral{ .value = 255 }, parseInt("0xf_f"));
    try t.expectEqual(IntLiteral{ .value = 10 }, parseInt("0b1010"));
    try t.expectEqual(IntLiteral{ .value = 420 }, parseInt("0o644"));
    try t.expectEqual(IntLiteral{ .value = 0o1777 }, parseInt("0o1_777"));
    try t.expectEqual(IntLiteral{ .value = 0 }, parseInt("0o0"));
    try t.expectEqual(IntLiteral{ .value = std.math.maxInt(u64) }, parseInt("0o1_777_777_777_777_777_777_777"));
    try t.expectEqual(IntLiteral.too_large, parseInt("0o2_000_000_000_000_000_000_000"));
    try t.expectEqual(IntLiteral{ .value = std.math.maxInt(u64) }, parseInt("18446744073709551615"));
    try t.expectEqual(IntLiteral{ .value = std.math.maxInt(u64) }, parseInt("0xFFFF_FFFF_FFFF_FFFF"));
    try t.expectEqual(IntLiteral.too_large, parseInt("18446744073709551616"));
    try t.expectEqual(IntLiteral.leading_zero, parseInt("007"));
    try t.expectEqual(IntLiteral.leading_zero, parseInt("0_1"));
    const bad = [_][]const u8{ "0x", "0b", "1_", "1__0", "0x_1", "12ab", "0b102", "0o", "0o8", "0o_7", "0O17", "0XFF", "1e9" };
    for (bad) |b| try t.expectEqual(IntLiteral.malformed, parseInt(b));
}

test "spanLiteral" {
    try std.testing.expectEqual(SpanLiteral{ .nanos = 250_000_000 }, spanLiteral("250ms"));
    try std.testing.expectEqual(SpanLiteral{ .nanos = 1_500_000_000 }, spanLiteral("1_500ms"));
    try std.testing.expectEqual(SpanLiteral{ .nanos = 120_000_000_000 }, spanLiteral("2min"));
    try std.testing.expectEqual(SpanLiteral{ .nanos = 0 }, spanLiteral("0s"));
    try std.testing.expectEqual(SpanLiteral.too_long, spanLiteral("18446744073709551615h"));
    for ([_][]const u8{ "5", "2m", "5sec", "05s", "0x5s", "_5s", "5_s", "s", "5S" }) |t| try std.testing.expectEqual(SpanLiteral.none, spanLiteral(t));
}

test "spanFix" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "5sec", "5s" },    .{ "2m", "2min" },    .{ "1.5s", "1500ms" }, .{ "2.5ms", "2500us" },
        .{ "0.05s", "50ms" }, .{ "1.5h", "90min" }, .{ "90m", "90min" },   .{ "120s", "2min" },
        .{ "0.5min", "30s" }, .{ "1d", "24h" },     .{ "7days", "168h" },  .{ "1.5day", "36h" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], (try spanFix(a, c[0])).?);
    for ([_][]const u8{ "1.5ns", "5", "0x5s", "5w", ".5s", "5.s", "1.2.3s", "18446744073709551615h" }) |t| try std.testing.expect(try spanFix(a, t) == null);
    try std.testing.expectEqualStrings("-5s", try spanText(a, -5_000_000_000));
    try std.testing.expectEqualStrings("1500ms", try spanText(a, 1_500_000_000));
}

test "parseFloat" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqualStrings("1.5", (try parseFloat(a, "1.5")).digits);
    try t.expectEqualStrings("1000.25e-3", (try parseFloat(a, "1_000.2_5e-3")).digits);
    try t.expectEqualStrings("2e9", (try parseFloat(a, "2e9")).digits);
    try t.expectEqualStrings("0.5e+10", (try parseFloat(a, "0.5e+10")).digits);
    try t.expectEqualStrings("0e-5", (try parseFloat(a, "0e-5")).digits);
    try t.expectEqual(FloatLiteral.upper_e, try parseFloat(a, "1E5"));
    try t.expectEqual(FloatLiteral.leading_zero, try parseFloat(a, "07.5"));
    try t.expectEqual(FloatLiteral.prefixed, try parseFloat(a, "0x1.8"));
    try t.expectEqualStrings("2.5", (try parseFloat(a, "2.5f")).suffix);
    try t.expectEqualStrings("1.0", (try parseFloat(a, "1.0_f64")).suffix);
    try t.expectEqualStrings("2e9", (try parseFloat(a, "2e9f32")).suffix);
    const bad = [_][]const u8{ "1_.5", "1._5", "1.5_", "1e", "1e_5", "1.5x", "1e5e5", "1__0.5", "1.5.5", "2e9ff", "1.5_f" };
    for (bad) |b| try t.expectEqual(FloatLiteral.malformed, try parseFloat(a, b));
}

test "a float is one token, and `.` after an integer that no digit follows is not part of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "1.5 2e9 1.5e-3 1E5 1.foo 0..<1 1. x 1e+ 0x1e-3 0.0..<1.0 0e-5";
    const toks = (try tokenize(arena.allocator(), src)).tokens;
    const want = [_]Tag{ .float, .float, .float, .float, .int, .dot, .ident, .int, .dot_dot_less, .int, .int, .dot, .ident, .float, .plus, .int, .minus, .int, .float, .dot_dot_less, .float, .float, .eof };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, tok| try std.testing.expectEqual(w, tok.tag);
}

test "`**` is one token, so `x ** y` never reads as `x * *y`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const toks = (try tokenize(arena.allocator(), "x ** 2.0 x**y a * *p *= *%")).tokens;
    const want = [_]Tag{ .ident, .star_star, .float, .ident, .star_star, .ident, .ident, .star, .star, .ident, .star_equal, .star_percent, .eof };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, tok| try std.testing.expectEqual(w, tok.tag);
}

test "tokenize" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "let x: u8 = (0xFF + -1) // note \ntesting::expect(a <= b && !c)\"s\"\"t\n@é x++ --y\nx += 1 -= *= /= %= fn var return\nfor i in 0..<n 1..=2 a..b; break continue\np.x->f struct enum match => | ?? null";
    const lexed = try tokenize(arena.allocator(), src);
    const toks = lexed.tokens;
    const want = [_]Tag{
        .kw_let,    .ident,       .colon,         .ident,               .equal,         .l_paren,   .int,
        .plus,      .minus,       .int,           .r_paren,             .newline,       .ident,     .colon_colon,
        .ident,     .l_paren,     .ident,         .less_equal,          .ident,         .amp_amp,   .bang,
        .ident,     .r_paren,     .string,        .unterminated_string, .newline,       .invalid,   .invalid,
        .ident,     .plus_plus,   .minus_minus,   .ident,               .newline,       .ident,     .plus_equal,
        .int,       .minus_equal, .star_equal,    .slash_equal,         .percent_equal, .kw_fn,     .kw_var,
        .kw_return, .newline,     .kw_for,        .ident,               .kw_in,         .int,       .dot_dot_less,
        .ident,     .int,         .dot_dot_equal, .int,                 .ident,         .dot_dot,   .ident,
        .semicolon, .kw_break,    .kw_continue,   .newline,             .ident,         .dot,       .ident,
        .arrow,     .ident,       .kw_struct,     .kw_enum,             .kw_match,      .fat_arrow, .pipe,
        .question,  .question,    .kw_null,       .eof,
    };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, tok| try std.testing.expectEqual(w, tok.tag);
    try std.testing.expectEqualStrings("é", src[toks[27].start..toks[27].end]);
    try std.testing.expectEqual(1, lexed.comments.len);
    try std.testing.expectEqualStrings("// note ", src[lexed.comments[0].start..lexed.comments[0].end]);
}

test "the bitwise and wrapping operators, and `>>` as two `>`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "a & b | c ^ ~d << e >> f &= |= ^= <<= >>= +% -% *% +%= -%= *%= List<List<u8>>";
    const toks = (try tokenize(arena.allocator(), src)).tokens;
    const want = [_]Tag{
        .ident,              .amp,                 .ident,              .pipe,                  .ident,        .caret,         .tilde,
        .ident,              .less_less,           .ident,              .greater,               .greater,      .ident,         .amp_equal,
        .pipe_equal,         .caret_equal,         .less_less_equal,    .greater_greater_equal, .plus_percent, .minus_percent, .star_percent,
        .plus_percent_equal, .minus_percent_equal, .star_percent_equal, .ident,                 .less,         .ident,         .less,
        .ident,              .greater,             .greater,            .eof,
    };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, tok| try std.testing.expectEqual(w, tok.tag);
}
