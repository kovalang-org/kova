---
id: strings
title: Strings and Formatting
section: language
summary: Growing strings, views and bytes, multiline and raw literals, interpolation and format options, std::Format, searching, std::ascii, std::unicode and std::utf8
aliases: [string, str, text, char, bytes, utf8, unicode, ascii, format, printf, interpolation, f-string, multiline, raw string, heredoc, split, cut, trim, lines, words, join, replace, lower, upper]
section_aliases:
  interpolation: ["strings#formatting"]
  strings-and-bytes: ["strings#bytes"]
---

# Strings and Formatting

- [Strings and Bytes](#strings-and-bytes): `String` counts bytes; `s[i]` reads one and a slice borrows them.
- [Building Text](#building-text): Build text with `var out = ""` and `out->append(...)`.
- [Multiline Strings](#multiline-strings): Use triple quotes for multiline text; a blank final line keeps a newline.
- [Interpolation](#interpolation): Interpolate with `${...}`; a colon introduces format options.
- [Custom Formatting](#custom-formatting): Implement `std::Format` to append custom text to an output string.
- [Searching](#searching): Search, trim and split without copying the pieces.
- [ASCII and UTF-8](#ascii-and-utf-8): Use `std::ascii` for protocol text, `std::unicode` for text a person wrote, and `std::utf8` to decode code points.
- [Byte Encodings](#byte-encodings): Encode or decode bytes with hex or a base encoding.

`String` holds bytes, UTF-8 by convention (nothing checks it). An owned `String` in a writable place can grow in place. There is no `char`: a character literal such as `'+'` is a `u8` and must be ASCII; a decoded code point is a `u32`.

## Strings and Bytes

- A `String` owns its bytes or is a view into another value. A literal without `${}` allocates nothing.
- Slices (`s[a..<b]`, `s[a..=b]`, `s[a..]`, `s[..<b]`), `trim`, `cut` and the pieces of `lines`, `split` and `words` are views into `s`: store one as `view.clone()` (`kova doc ownership#views`).
- Positions and `s.len()` count bytes. `s[i]` reads a `u8` at byte offset `i`, not a character. An out-of-range index or slice panics with the index and length. `s.get(i)` returns a `?u8`, null if `i` is out of range; `s.get_last()` returns null if `s` is empty. Use `s.get_last()` instead of `s.get(s.len() - 1)`, which panics on an empty string.
- String bytes are read-only: you cannot assign to or take a writable view of a byte or a slice of the string (`string-bytes`). Use a `List<u8>` for in-place byte edits.
- Walk with `s.bytes()` or `utf8::code_points(s)`; bare `for c in s` is `not-iterable`.
- A `String` is accepted where a read-only `[]u8` is expected: `w->write(s, io)`. A generic `[]T` parameter doesn't take a `String`: pass `s.bytes()`.
- Bytes to `String`: `String.from(own list)` takes over the byte list's storage instead of making a separate copy. It may grow the storage for a trailing NUL that `len()` doesn't count. `String.over(bytes)` borrows a byte slice, list or array without copying, checking UTF-8 or adding a NUL. `String.over(bytes).clone()` copies into an owned string.
- For a copy from bytes, use `String.over(bytes).clone()` rather than cloning into a list just to pass it to `String.from`.
- `==` compares bytes, `<` orders by bytes (`"B" < "a"`).

```kova
pub fn first_byte(s: String) ?u8 {
    return s.get(0)
}

pub fn has_slash(path: String) bool {
    return path.len() > 0 && path[0] == '/'
}
```

## Building Text

Start with an empty string, append the pieces, and return the string itself. Use `List<u8>` for binary data or a buffer that needs writable byte slices, not for building text.

```kova
pub fn report(lines: []String) String {
    var out = ""
    for line in lines {
        out->append("${line}\n")
    }
    return out
}
```

- `out->append(text)` adds a string. `out->push(b)` adds a computed byte; write `out->append("+")` for a literal. The first write to a literal copies its bytes to writable storage. Clone a view before changing it.
- `out->reserve(n)` makes room for `n` more bytes. `out->clear()` empties the string and keeps its storage; `out->keep_first(n)` keeps the first `n` bytes and panics beyond the length. `out->pop()` removes and returns the last byte, or `null` when empty.
- Interpolation passed directly to `out->append("…${x}…")` writes into `out` without making a temporary string. All holes are evaluated before any text is appended. A hole cannot read or borrow `out`, even for `out.len()` (`same-value`); compute the value first and clone it if it borrows `out`.
- Use `out->append(text)` instead of `out += text` or `out = out + text`. In a loop, write `out->append("${line}\n")` instead of `out = "${out}${line}\n"` (`self-interpolation`): copying the growing prefix on every pass takes quadratic time.

## Multiline Strings

`"""` starts a literal in which `"` needs no escape. Escapes and `${}` work as in `"..."`; a literal `${` is `\${`. Text containing `"""` uses a longer fence, `""""`.

- On one line: `"""{"id": ${id}}"""`.
- Over lines: the opening `"""` ends its line and the closing `"""` stands alone. The closing line's indentation is removed from every line; each nonblank line must start with exactly that whitespace (`string-layout`). The breaks after the opening and before the closing fence are not part of the text.
- Add a blank line before the closing fence to keep a final newline. Line breaks are `\n` even in a CRLF file; write `\r` before the break to get CRLF.

```kova
import std::testing

test "multiline text and JSON escapes" {
    let lines: String = """
        alpha
        beta

        """
    testing::expect(lines == "alpha\nbeta\n")

    let json: String = """
        {"line":"first\\nsecond", "label":"\${literal}"}
        """
    testing::expect(json == "{\"line\":\"first\\nsecond\", \"label\":\"\${literal}\"}")
}
```

## Raw Strings

`r"…"` is a string in which nothing is an escape and `${` is text, for text another interpreter reads with escapes of its own, as a regular expression: `r"^(\w+)=(\d+)$"` is the text `"^(\\w+)=(\\d+)$"` writes. `r"\n"` is two characters.

- Text holding a `"` takes `#`s after the `r` and as many after the closing quote: `r#"say "hi""#`. The formatter keeps the fewest the text needs.
- Over lines: `r"""` ends its line, the text follows, and `"""` stands alone, with indentation and line breaks taken as in `"""` (`string-layout`). Text holding `"""` takes `#`s: `r#"""` … `"""#`. There is no one-line `r"""…"""`.
- Raw or quoted is the writer's choice; the formatter never turns one into the other. A `\` that is no escape, as in `"\d"` (`bad-escape`), gets the raw form as its fix where nothing else in the string is an escape, else the doubled `"\\d"`.

```kova
import std::testing

test "raw text keeps its backslashes" {
    testing::expect(r"\d+\.\d+" == "\\d+\\.\\d+")
    testing::expect(r#""(\w+)""# == "\"(\\w+)\"")
    let pattern: String = r"""
        (?x) \A
        (?P<key> \w+ ) = (?P<value> \d+ )
        """
    testing::expect(pattern == "(?x) \\A\n(?P<key> \\w+ ) = (?P<value> \\d+ )")
}
```

## Interpolation

For number formatting, `"${x}"` turns a float into the shortest text that reads back (`1.0`, `1e-5`, `nan`). To format it with two decimal places, write `"${x:.2}"`.

`+` doesn't join strings (`string-join`). Use interpolation to combine pieces, or `xs.join(sep)` to join a collection with a separator.

`"${expr}"` builds a new owned `String` unless passed directly to `String.append`. The expression stays on one line and may hold strings, characters and braces: `"${"name":>w$}"`.

`${x}` with no options writes integers in decimal, `bool` as `true`/`false`, a `String` as its bytes, an optional as its value or `null`, and anything else as a literal (`Point{ x: 1, y: -2 }`, `Shape.Empty`, `[1, 2]`, `["ann": 31]`) with inner strings quoted.

Options follow a colon: `[[fill]align][sign][#][0][width][.places][type]`, or `no_dot_zero`.

| Option | Meaning |
|---|---|
| `<` `^` `>`, with a fill char before | Align left, centre, right: `${s:*^10}`. A width needs a side: `${x:6}` is rejected |
| width, `w$` | Minimum width in terminal columns, as `unicode::width` counts them (`山` and most emoji take 2, a combining accent 0), a literal or a `usize` name with `$`: `${s:<w$}`. The fill is written once per missing column |
| `0` | Zero-pad a number after its sign and prefix: `${n:06}` (not `${n:>06}`) |
| `+` | Write `+` before a non-negative number |
| `.places`, `.p$` | A float's decimals, rounded half to even (`${2.5:.0}` is `2`); with `e`, digits after the point; of a `String`, the longest start of whole characters that takes at most that many columns, `unicode::truncate`'s |
| `x` `X` `o` `b` | Hex, octal, binary of an unsigned integer; convert a signed one with `u32(n)` or `u32.wrap(n)` |
| `#` | Prefix `0x`, `0o`, `0b`, counted in the width: `${n:#06x}` of 255 is `0x00ff` |
| `e` `E` | Exponent form: `${v:e}` of 1500.0 is `1.5e3` |
| `no_dot_zero` | A whole float without `.0` (`3`); combines with sign, fill and width, not places |
| `?`, `#?`, `x?`, `X?`, `#x?` | The literal form (quotes a `String`); `#` spreads it over lines; `x`/`X` writes its integers in hex |

To line text up, use the width and alignment options above instead of adding spaces in a loop: `${name:<16}` lines up `山田太郎` and `Zoë`, where `name.len()` counts bytes and `utf8::count` code points. Keep byte-counted padding if a protocol requires a width in bytes.

An option that doesn't apply to the type is `format-spec`, as `${n:.2}` of a `u32`: write `${f64(n):.2}`.

An earlier interpolation hole cannot borrow a value that a later hole changes (`same-value`). Compute the text of the first hole before changing the value, or move the change to a separate statement.

## Custom Formatting

Every type formats as its literal form. For your own text, name `std::Format` and write `fn (x: Self).format(out: mut String)`, which appends bytes and takes no `io`.

- It changes `${x}` and `xs.join(sep)`. The literal form stays the compiler's: `${x:?}`, values inside a `List` or struct, and the sides a failed `testing::expect(a == b)` shows.
- A direct call to `x.format(mut out)` needs a visible method. For `dt: time::DateTime`, use `out->append("${dt}")`: interpolation can use its private formatter.
- A `x: std::Format` parameter takes any type. `<T: std::Format>` is `format-constraint`: every `T` formats.
- Append a `String` with `out->append(s)`; `s.format(mut out)` is `string-format`.

```kova
import std
import std::testing

pub struct Celsius implements std::Format {
    pub degrees: f64,
}

pub fn (c: Celsius).format(out: mut String) {
    out->append("${c.degrees:.1}°C")
}

test "own text, compiler's literal" {
    let t = Celsius{ degrees: 21.46 }
    testing::expect("${t}" == "21.5°C")
    testing::expect("${t:?}" == "Celsius{ degrees: 21.46 }")
}
```

## Searching

Positions are byte offsets. A searched part is a non-empty `String`: an empty part panics, and a character literal is rejected (write `","`, not `','`).

| Call | Gives |
|---|---|
| `s.contains(p)`, `s.starts_with(p)`, `s.ends_with(p)` | `bool` |
| `s.index_of(p)`, `s.last_index_of(p)` | `?usize`, start of the first or last match. From a position: `s[at..].index_of(p)` |
| `s.count(p)` | Non-overlapping matches |
| `s.cut(sep)`, `s.cut_last(sep)` | `?std::Cut` with `.before` and `.after`, split at the first or last `sep` |
| `s.trim()`, `s.trim_start()`, `s.trim_end()` | Without whitespace at both ends, the start or the end (below) |
| `s.trim_prefix(p)`, `s.trim_suffix(p)` | Without `p` once, or `s` unchanged |
| `for l in s.lines()` | Lines without `\n` or `\r\n`; a final line break adds no empty line |
| `for p in s.split(sep)` | Every piece, empty ones kept: `"a,,b"` gives `a`, `""`, `b` |
| `for w in s.words()` | Runs between whitespace, never empty |
| `s.replace_all(old, new)`, `s.repeat(n)`, `xs.join(sep)` | New owned `String`s |

- Only the last row allocates.
- Whitespace, for `trim`, `trim_start`, `trim_end` and `words`, is Unicode's White_Space, as Go's `strings.TrimSpace` and `Fields` and Rust's `trim` and `split_whitespace` take it: space, `\t`, `\n`, `\v`, `\f`, `\r`, U+0085, the no-break space U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F and U+3000. Bytes that aren't valid UTF-8 are text, and no character is split. `ascii::is_space(b)` tests ASCII's six alone; a format that names its own whitespace, as HTTP's space and tab, tests its bytes itself, with `ascii::is_space(b)` or `b == ' '`.
- Use `s.starts_with(prefix)` instead of slicing and comparing a prefix by its literal length.
- When you only need to know whether `p` occurs, use `s.contains(p)`.
- `s.split("\n")` gives the exact pieces: a final `\n` gives an empty last piece, a `\r` before a `\n` stays in its piece, and the pieces joined with `"\n"` give `s` back. `s.lines()` reads `\n` or `\r\n` and drops a final end. A format with one line end, as a `\r\n` protocol that refuses a bare `\n`, splits at it.

```kova
import std
import std::testing

pub fn header_value(line: String, name: String) ?String {
    let kv: ?std::Cut = line.cut(":")
    if kv == null || kv.before.trim() != name {
        return null
    }
    return kv.after.trim().clone()
}

test "header value" {
    testing::expect(header_value("Host: example.com", "Host") == "example.com")
    testing::expect(header_value("no colon", "Host") == null)
}
```

## ASCII and UTF-8

`String` methods work on bytes, which is correct for any UTF-8. Character meaning lives in `std::ascii` for protocol text (a header name, hex, a keyword) and `std::unicode` for text a person wrote; decoding in `std::utf8`, whose functions take any `[]u8`, a `String` included.

- `ascii::lower(s)`, `ascii::upper(s)` build a new string, changing only `A`-`Z`/`a`-`z`. `ascii::equal_ignore_case(a, b)` compares without making a copy; `ascii::is_valid(bytes)` (every byte below `0x80`); `ascii::is_digit(b)`, `is_hex_digit`, `is_letter`, `is_space` take a `u8`.
- `unicode::lower(s)`, `unicode::upper(s)` and `unicode::case_fold(s)` build a new string by Unicode's full mappings, with no locale: `upper("straße")` is `"STRASSE"`, a final `Σ` lowers to `ς`. `unicode::equal_ignore_case(a, b)` is `case_fold(a) == case_fold(b)` without a copy. Broken UTF-8 is copied unchanged.
- `unicode::is_letter(cp)`, `is_digit`, `is_space`, `is_upper`, `is_lower`, `is_word` and `unicode::category(cp)` take a `u32` code point; `unicode::VERSION` is the Unicode version of `std`'s tables.
- `utf8::is_valid(bytes)`, `utf8::index_of_invalid(bytes) ?usize`, `utf8::replace_invalid(bytes) String`.
- `for g in unicode::graphemes(s)`: each user-perceived character (extended grapheme cluster) as a view of `s`, an accent with its letter, a flag or `👩‍💻` as one. `unicode::width(s)` is the columns `s` takes in a terminal, as `${}` widths count them; `unicode::truncate(s, columns)` the longest start of `s` of whole characters that fits, as `${s:.n}`.
- `utf8::count(bytes)`: code points, each broken sequence counting as one.
- `for cp in utf8::code_points(bytes)`: each code point as a `u32`, U+FFFD for a broken sequence. In `for i, cp in …`, `i` counts code points from 0, not bytes: in `"é!"` the `!` is at 1, its byte offset 2. A byte offset is a `utf8::get` loop, as below.
- `utf8::get(bytes, i) ?utf8::Decoded` decodes at byte offset `i` (null at or past the end); `utf8::get_before(bytes, i)` the last code point of `bytes[..<i]` (null at 0 or past the end). `Decoded` has `code_point` and `encoded_length`.
- `utf8::push(mut out, cp)` appends a code point's UTF-8 to a `String`; an invalid one writes U+FFFD.

```kova
import std::testing
import std::utf8

test "byte offset of each character" {
    var offsets = List<usize>.new()
    var i: usize = 0
    for let d = utf8::get("héllo", i) {
        offsets->push(i)
        i += d.encoded_length
    }
    testing::expect(offsets == List<usize>.from([0, 1, 3, 4, 5]))
}
```

```kova
import std::ascii
import std::testing
import std::unicode

test "names by Unicode's case, headers by ASCII's" {
    testing::expect(unicode::equal_ignore_case("Straße", "STRASSE"))
    testing::expect(unicode::lower("ΟΔΟΣ") == "οδος")
    testing::expect(ascii::equal_ignore_case("content-type", "Content-Type"))
    testing::expect(!ascii::equal_ignore_case("straße", "STRASSE"))
}
```

```kova
import std::testing
import std::unicode

// A table cell `columns` wide, a longer text cut to whole characters with `…`.
fn cell(text: String, columns: usize) String {
    if unicode::width(text) <= columns {
        return "${text:<columns$}"
    }
    // A wide character that doesn't fit leaves a column over: pad the cut too.
    let cut: String = "${unicode::truncate(text, columns - 1)}…"
    return "${cut:<columns$}"
}

test "cells line up by columns" {
    testing::expect("${cell("山田太郎", 6)}|" == "山田… |")
    testing::expect("${cell("Zoë", 6)}|" == "Zoë   |")
    testing::expect(unicode::width("👩‍💻") == 2)
}
```

## Byte Encodings

Import `std::hex`, `std::base64`, `std::base64url` or `std::base32`. Each `encode(bytes)` returns an ASCII `String`; each `decode(text)` returns `List<u8>!std::DecodeError`. Both take `[]u8`, so you can pass a string directly.

| Module | Writes | Accepts |
|---|---|---|
| `hex` | Lowercase digit pairs | Either case, no prefix or whitespace |
| `base64` | Padded standard alphabet | Optional complete padding; ignores CR and LF |
| `base64url` | Unpadded URL-safe alphabet | Optional complete padding, no whitespace |
| `base32` | Uppercase with padding | Either case, optional complete padding, no whitespace |

`std::DecodeError.BadByte { at, byte }` gives the offending byte and its zero-based offset in the original input, including skipped line breaks. A misplaced padding byte or a final digit with nonzero unused bits can be the bad byte. `Truncated` means the input ended inside a group. A bad byte takes precedence over a short ending.
