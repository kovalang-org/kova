# Strings and slicing

Part of the [design brief](README.md). Related: [Memory](memory.md) (views, `in`, plain data, [arrays and slices](memory.md#arrays-and-slices)), [Errors](errors.md) (`T!E`, `try`).

## Strings

- **`String` is one type, an ordinary owning value.** A `String` field or local owns its bytes; a `String` parameter borrows the string, passed as a pointer and a length; `trim` and slicing return views into the string they were given. Why: the borrow rules already tell an owner from a view, so a second type, as Rust's `&str`, would only add conversions.
- **A view can't be stored or returned as an owner.** `return User{ name: view }` is a compile error whose fix is `view.clone()`, so the allocation is visible. A slice or `trim` of a literal is a view like any other.
- **A literal owns nothing.** Its bytes are in the binary, and its capacity is zero, so there is nothing to free. It is a new value, as `make()` is: `let t = "x"` owns it, and storing it or giving it away copies nothing.
- **A literal and an owned `String` end in a NUL byte that `len()` doesn't count**, so either can go to C as a C string without a copy. A view has no such byte.
- **A `String` grows in place, and is the one buffer for text.** `var out = ""`, then `out->append(text)` adds a string and `out->push(b)` a byte held in a value; `reserve(n)` makes room for `n` more bytes, `clear()` empties the string, `keep_first(n)` keeps its first `n` bytes (panicking past the length), and `pop()` removes and returns the last byte, or null when empty. Shrinking keeps any room already allocated. `push` of a literal doesn't compile: known text is `out->append("<")`, one spelling. A string changes only through these functions: `s[i] = x`, `mut s[i]`, `s[a..<b] = src` and a `mut []u8` of a string don't compile. A literal is copied when it first needs writable storage. Appending empty text, `reserve(0)`, keeping the whole length, and shrinking a literal to empty need no allocation. A read-only view cannot be the receiver of a mutating call; clone it first to change a copy. A `List<u8>` holds bytes that aren't text. Why: text built in a `List<u8>` printed as numbers until converted, a one-off string that became a loop changed type, and both writers given only the compiler stumbled on the conversion; a `String` that grows keeps text a `String` from the first line to the last, at no cost in size: its capacity takes the place of the flag that says a literal owns nothing. `push` stays because escapers and encoders compute bytes (a hex digit, an escaped character, an encoded code point), and one computed byte would otherwise send the whole builder back to a `List<u8>`.
- **`s.bytes()` gives the string's bytes as a `[]u8` inside it**, an ordinary function, `fn (s: String).bytes() []u8 in s`: `for b in s.bytes()`, and a slice's own functions.
- **A `String` is borrowed wherever a read-only `[]u8` is expected**, as a list is borrowed as a `[]T`: `to->write(text, io)` or `buf[..<2] = "ab"`. Writing `.bytes()` there compiles too and reads the same bytes; its docs say the bare string is the form to write. Never as a `mut []u8`, since a writable byte slice could change the string behind its owner; nor as a type parameter's `[]T`, beside a `[]u8` in `==`, or as a `?[]u8`: those take `s.bytes()`. Why: 45 of 74 `->write(` calls in the cases carried `.bytes()`, and the dry run wrote the call without it; the word told the reader nothing the argument's type didn't.
- **The encoding is UTF-8 by convention, not by guarantee.** Literals are written in UTF-8 and `\xNN` can put any byte in one. Bytes from a file, a C caller or the OS are accepted as they are; `std::utf8` checks or decodes them on request. Why: guaranteed UTF-8 needs a fallible conversion at every boundary, and a type each for paths, OS strings and C strings.
- **A `"""` literal is a string over several lines, or one line holding quotes.** It is a `"…"` literal with two changes: `"` needs no escape inside it, and it may span lines. Escapes (`\n`, `\t`, `\\`, `\xNN`) and `${…}` work as in `"…"`; a literal `${` is `\${`.
  ```
  let one = """{"name": "ann", "id": ${id}}"""
  let fixture = """
      {
        "user": "ann",
        "note": "line one\nline two"
      }
      """
  ```
  Over several lines, the opening `"""` ends its line and the closing `"""` stands on its own; the closing line's indentation is taken off every text line, and each nonblank line must start with exactly that whitespace (question 302). The line breaks after the opening and before the closing are not part of the text, so `fixture` starts with `{` and ends with `}`. A physical LF or CRLF both read as `\n`, so a fixture checked out with either line ending gives the same bytes, as in Swift and Java; `\r` before a break puts CRLF in the value. A text holding `"""` uses a longer fence, `""""`, and so on (question 301 for quotes touching the fence). A `${…}` stays on one line (question 303). Why: `tests/cases/encoding/json` escapes 69 quotes on 20 lines; the indentation rule (Swift's, C#'s, Elixir's) lets a fixture indent with its code and the formatter re-indent it without changing its value; escapes as in `"…"`, so one rule reads every string, as in Python, Swift, Java and Julia.
- **`r"…"` is a raw string: nothing inside is an escape, and `${` is text.** `#`s fence text that holds a `"`: `r#"say "hi""#` closes at a `"` followed by as many `#`s as opened it. Over lines, `r"""` ends its line and `"""` stands on a line of its own, the text's indentation and line breaks taken as in `"""`; text holding `"""` takes `#`s, `r#"""` … `"""#`. There is no one-line `r"""…"""`.
  ```
  let pair = r"^(\w+)=(\d+\.\d+)$"
  let quoted = r#""((?:[^"\\]|\\.)*)""#
  let token = r"[!#$%&'*+.^_`|~0-9A-Za-z-]+"
  ```
  Raw or quoted is the writer's choice, and nothing pushes either way: the formatter cuts `#`s to the fewest the text needs and changes nothing else, and no rule refuses a valid literal for its kind, `"\\d+"` included. Whether a text is a pattern is intent the compiler can't see: `"\\n"` rewritten to `r"\n"` would read as a newline, and a pattern would change its kind of literal in a diff the day it gains its first backslash. So this is not two forms for one job: the spelling carries the writer's reading, as `0xFF` and `255` both compile and the formatter keeps the base. A `\` that is no escape in C, Go, Rust, Zig, JavaScript or Python either, as `"\d"` (`bad-escape`), gets `r"…"` as its fix where the string has no other escape and no `${…}`, else the doubled `"\\d"`, since `r"\d+\n"` would change the value; one that stands for a byte there, as `\e` or `\1`, gets that byte in hex, in words since `\1` may be a pattern's group, and `\u00e9` the list of escapes, and `\b`, a backspace there and a word boundary in a pattern, gets both spellings in words. Rust's and Python's `r"…"` compile, but for Python's `\"` inside one, which ends a Kova raw string: its fix writes the `#`s (`string-habit`); Go's and TypeScript's backquotes don't (`string-habit`), and the fix writes the raw form where the text holds a `\` or a `"`. Why: a pattern is text for a second interpreter with escapes of its own, so the string's escape layer adds nothing and the reader has to undo it, `"^(\\w+)=(\\d+\\.\\d+)$"`; a shell fragment and a Windows path are the same. The `#`s give every line of text a raw form but one that starts with `""`, which `r"""` or `r#"""` opens over lines; writers from Rust and Python already write `r"…"`.
- **`s[i]` reads the byte at offset `i`, a `u8`, and `s.len()` counts bytes.** An out-of-range index panics with the index and length. `s.get(i)` gives a `?u8`, null past the end, and `s.get_last()` gives the last byte or null when empty, as on a `[]T`. They only read (above). Why: offsets are bytes everywhere else, in `len()`, slicing and every search; without `s[i]`, both writers given only the compiler bound `let b: []u8 = text` at the top of each function to index it, then turned every slice of `b` back into text. A `u8` taken for a character fails where it is used as text, since a `u8` is not a `String`. `s[a..<b]` is a text view.
- **There is no `char` type.** A character literal such as `'+'` is a `u8` and must be ASCII (`'\xFF'` doesn't compile; write `0xFF`); it never takes its type from its context, so `let w: u32 = 'w'` needs `u32('w')`. A decoded code point is a `u32`.
- **Slicing uses the range syntax**, `xs[a..<b]`, `xs[a..=b]`, `xs[..<b]`, `xs[a..]`, on `String`, `[]T`, `[N]T` and `List<T>`. The result is a view, and its bounds are checked like any index; out of range panics with the numbers, `index 3 is out of range for a length of 3`.
- **A bare `for x in s` over a string doesn't compile.** The loop says which it wants: `for b in s.bytes()` for `u8`s, or `for c in utf8::code_points(s)` for decoded `u32`s.

```rust
struct User { name: String, email: String }

fn parse_user(line: String) User!ParseError {
    let parts = line.cut(",")
    if parts == null {
        return ParseError.MissingComma
    }
    let name = parts.before.trim()  // a view into line: no allocation
    let email = parts.after.trim()
    return User{ name: name.clone(), email: email.clone() }  // storing needs an owner
}

fn guest() User {
    return User{ name: "guest", email: "" }  // literals live in the binary: no allocation
}
```

## What a `String` does

The text functions were designed as one set, from what the cases, `std`, the dry run and a 3,450-line Go CLI do with text, not one at a time as programs asked. Programs do four things with text: ask about it, take a part of it, walk it in pieces, build it. Each job has one form.

- **A position is a byte offset, and every searched part is a `String`.** A match of valid UTF-8 inside valid UTF-8 starts and ends on a character boundary, so no search needs code points, and slicing at a position a search gave never splits a character. A byte is a one-byte string, `s.index_of(",")`: one function for a byte or a run, and a character literal there doesn't compile.
- **A function whose answer depends on what a character means is in `std::ascii` or `std::unicode`; one that moves bytes is a method**, correct for any UTF-8. `ascii::lower(s)` says which alphabet it lowers, where `s.to_lower()` would promise Unicode's. `trim` and `words` are methods though they read whitespace: Unicode's is a fixed set of 25 characters, so they are right for any UTF-8 without Unicode's tables and split no character, where lowering needs those tables and lowering only ASCII would be silently wrong for `Élan`.
- **A searched part is never empty.** An empty part, separator or `old` panics, naming the function, on every run that reaches it; the compiler refuses only the language's own provable failures ([Principles](README.md#principles)), not a `std` function's checks. Why: what an empty part means differs by function and by language (Go's `Split(s, "")` splits into characters, `Index(s, "")` is 0), and an empty one is mostly a variable empty by mistake. `join`'s `sep` and `replace_all`'s `new` are not searched and may be empty.
- **Whitespace is Unicode's White_Space for `trim`, `trim_start`, `trim_end` and `words`**: space, `\t`, `\n`, `\v`, `\f`, `\r`, U+0085, the no-break space U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F and U+3000. Bytes that aren't valid UTF-8 are content, and no character is split. `ascii::is_space` is ASCII's six, C's `isspace`. Why: Go's `strings.TrimSpace` and `Fields` (`unicode.IsSpace`) and Rust's `trim` and `split_whitespace` take these 25; Python's `str.strip` adds U+001C to U+001F, and TypeScript's `trim` takes U+FEFF and not U+0085. Only Zig (`std.ascii.whitespace`) and C take ASCII's alone, and Rust names that form apart, `trim_ascii`. An ASCII-only `trim` is silent for a writer from the others: it leaves a no-break space on the text with no error, and a port of a Go program found it only by comparing its output with the original's byte for byte.

Asking:

- **`s.contains(part)`, `s.starts_with(part)`, `s.ends_with(part)`** give a `bool`; **`s.count(part)`** the number of non-overlapping matches, as Go's `strings.Count`.
- **`s.index_of(part)` gives where the first match starts, `s.last_index_of(part)` where the last starts**, a `?usize`, null when there is none. A search from a position is a slice, `s[at..].index_of(part)`, whose answer counts from `at`. Why `index_of`: one word for a position wherever Kova searches, a `[]T`'s `xs.index_of(x)` too, as JavaScript, Java, C# and Kotlin say `indexOf`; `find` names the item in TypeScript and Rust's `iter().find()`, and cold readers read a list's `find` so.

Taking a part, a view into `s`:

- **`s.cut(sep)` splits at the first `sep`, `s.cut_last(sep)` at the last**: a `?std::Cut in s`, null when there is none, else a struct of two views, `.before` and `.after`, `sep` in neither. Why: the names say which side is which, where `line[colon + 1..]` holds an offset to get right; null makes the missing separator a case the code handles; a chain reads down the page, `open.after.cut("): ")`. It was the commonest parse in both surveys: 22 of the Go CLI's text calls, and 29 search-then-slice sites in the cases and `std`.
- **`s.trim()`, `s.trim_start()`, `s.trim_end()` take whitespace off both ends, the start, the end.**
- **`s.trim_prefix(part)` and `s.trim_suffix(part)` take `part` off once where `s` starts or ends with it, and give `s` whole where it doesn't**: normalising, `ref.trim_prefix("refs/heads/")`. A prefix that must be there is tested on a line of its own, then taken. Each call does one job, and the `trim` family never fails. *start* and *end* are positions and take nothing; *prefix* and *suffix* are given parts.
- **Slicing, `s[a..<b]`,** takes a part at a position.

Walking, with iterators of `std`'s ([Control flow](control-flow.md)):

- **`for line in s.lines()`**: `\n` or `\r\n` ends a line, the last line may have no end, and a final end starts no empty line: `"a\nb\n"` and `"a\r\nb"` are both `a`, `b`; `""` has none.
- **`for part in s.split(sep)`**: the exact pieces between separators, empty ones kept: n separators give n + 1 pieces, and `""` is one empty piece.
- **`for word in s.words()`**: the runs of what isn't whitespace, never empty.
- **Each piece is a view into `s`, and each walk is an iterator, never a value**, so no piece is allocated, and one kept is a `.clone()` on the line. A list of views can't exist, so a `split` that gave a list would clone every piece. A call to one anywhere but after `in`, `let parts = s.split(",")`, doesn't compile (`iterator-call`). `for i, piece in …` numbers the pieces from 0. The body can't change `s` or `sep` (`loop-change`): the pieces lie in `s`'s bytes.

Building, a new owned `String` each:

- **Interpolation, `"${key}: ${value}"`, for one string; `out->append(…)` on a `String` that grows, in a loop.** An interpolation given directly to `String.append` writes straight into `out`, with no string in between. Its `${…}` can't read or borrow `out` (`same-value`), not even for `out.len()`: compute that value into a local before the call, making an owned copy if it borrows `out`. All holes are worked out before any text is written, so a failed `try` in a hole leaves `out` untouched. A string grown by interpolating itself in a loop, `out = "${out}${line}\n"`, warns (`self-interpolation`), with `out->append("${line}\n")` as the fix: each pass copies all of it. `out += x` and `out = out + x` get the same fix. Text built in a `List<u8>` and then made a `String` compiles, but a `String` is the thing to build.
- **`xs.join(sep)` on any `[]T`**: each item's text, as `${x}` writes it, with `sep` between, `ids.join(", ")`. It reads in order, the items then what goes between, and is on `[]T` because any item has a text. Two to 40 strings, integers or `bool`s are measured first, so the string is allocated once, at its exact length; otherwise it grows, as it does where the first item is empty.
- **`s.replace_all(old, new)`**: every match of `old`, left to right, none overlapping. The name says every match: a bare `replace` replaces all of them in Rust, Go and Python and the first in JavaScript. One match is `cut` and interpolation, `"${at.before}${new}${at.after}"`, which handles a missing one.
- **`s.repeat(n)`**: `s` `n` times, a rule line or an indent. Padding to a width is interpolation's, `${x:<w$}`, which counts terminal columns, so `" ".repeat(w - s.len())` misaligns any text with a character of two bytes or more.
- **`out->append(text)`** adds a string to a `String`, or puts its bytes on a `List<u8>`.

`std::ascii`:

- **`ascii::lower(s)`, `ascii::upper(s)`**: a new `String`, `A`–`Z` and `a`–`z` changed, every other byte as it is.
- **`ascii::equal_ignore_case(a, b)`**: equal with `A`–`Z` read as `a`–`z`, allocating nothing: an HTTP header's name, a DNS name.
- **`ascii::is_digit(b)`, `is_hex_digit(b)`, `is_letter(b)`, `is_space(b)`** of a `u8`, and **`ascii::is_valid(bytes)`**, every byte below `0x80`, true for empty input.

### UTF-8 bytes and code points

**`std::utf8` reads any `[]u8`, a string, list, array or slice, and a broken sequence reads as one U+FFFD per Unicode maximal subpart.** In `"\xe2\x82"` the cut character is one unit of two bytes; in `"\xc0\x80"` neither byte can start a valid sequence, so each is its own unit. Valid text follows Unicode Table 3-7: no overlong form, surrogate, or value past U+10FFFF. Why one rule: every function below counts and replaces the same units, and `std::unicode` and interpolation's widths take each as a character of its own, one column wide.

- **`utf8::is_valid(bytes)`** tells valid text (a literal U+FFFD included) from broken input; **`utf8::index_of_invalid(bytes) ?usize`** gives the offset of the first broken unit.
- **`utf8::count(bytes)`** counts units, not bytes: a decoded code point or one maximal subpart each.
- **`utf8::get(bytes, i) ?utf8::Decoded`** reads at byte offset `i`, null at or past the end; **`utf8::get_before(bytes, i)`** gives the last unit of `bytes[..<i]`. `Decoded` holds a `code_point: u32` and an `encoded_length: usize`.
- **`for cp in utf8::code_points(bytes)`** yields `u32`s. `for i, cp in …` counts them from 0, as over any iterator: `i` is a code point's place, a column in code points, not its byte offset as in Go's `for i, r := range s`. A byte offset is a `utf8::get` loop advancing by `encoded_length`.
- **`utf8::push(mut out, cp)`** appends one code point to a `String`, U+FFFD for a surrogate or a value past U+10FFFF; **`utf8::replace_invalid(bytes)`** makes an owned UTF-8 copy.

Unicode properties and case are `std::unicode`'s ([Unicode text](unicode.md)), whose design also holds graphemes and display width; normalisation is not yet.

**Another language's form gets a fix that names Kova's**, one way per job: `find`, `indexOf`, `rfind`, `split_once`, `strip_prefix`, `lstrip`, `split_whitespace`, `splitlines`, `to_lowercase`, `EqualFold` and their kin; Go's `strings.HasPrefix(s, p)` becomes the method on `s`. A few habits get a form of their own:

- **`split()` with no separator, Python's, doesn't compile**: `words()`. `s.split("\n")` compiles and gives the exact pieces; `lines()` is the walk that reads both line ends.
- **A test against `-1`**, Java's and JavaScript's, doesn't compile, as a `?usize` is never `-1`: `s.contains(x)`. `s.index_of(x) != null` compiles and means the same; `contains` is the form its docs name.

```rust
// a task file: a header of `key: value` lines between `---` lines, then the body
fn parse(text: String, fields: mut Map<String, String>) String!TaskError in text {
    if !text.starts_with("---\n") {
        return TaskError.NoHeader
    }
    let parts = text.trim_prefix("---\n").cut("\n---\n")
    if parts == null {
        return TaskError.Unclosed
    }
    for i, line in parts.before.lines() {
        let field = line.cut(":")
        if field == null {
            return TaskError.BadLine{ line: i + 2 }
        }
        fields->put(field.before.trim().clone(), field.after.trim().clone())
    }
    return parts.after
}
```

## Formatting values into a string

- **An ordinary string literal may contain `${expr}`; the result is a new owned `String`.** A literal without `${` allocates nothing. For literal text, plain strings, decimal integers and `bool`s, the compiler can add up the bytes after evaluating every value and before writing the first. This includes signs and padding on the numbers and padding on `bool`s: `${year}-${month:02}` needs one allocation even when `month` has three digits. The width is a minimum, and each missing column costs the fill character's byte length. A single plain piece needs no separate count. Other pieces let the string grow as it is written: a guess can waste space in every kept string, and a custom `format` can even take the prefix and replace it. A panic's reason is written once at most, so it skips the count. An interpolation passed directly to `String.append` writes into its destination instead of allocating a new string. There is no format function and no format string chosen at run time.
- **Every type can be interpolated: the compiler writes `std::Format` for every type**, as it does `clone`, so anything prints while debugging. A type that wants its own text writes `fn (x: Self).format(out: mut String)` and names `std::Format`. It appends text and takes no `io`, so it can't do I/O; it can't format `x` itself, which would recurse, but writes the fields (`${x:?}` it may: the literal form is the compiler's). A width, `+` or `#?` around one that removed text written before its value panics rather than read past it. Interpolation can use a private formatter; a direct call must respect its visibility. For `dt: time::DateTime` outside `std::time`, write `out->append("${dt}")`.
- **`std::Format` constrains nothing, since every type has it**: a generic body interpolates a `T` as it is, and `<T: std::Format>` doesn't compile (`format-constraint`). It is a parameter type, as any interface: `fn show(x: std::Format) String` takes a value of any type.
- **A value of any interface formats**: every interface's table holds the type's `format`, so `${e}` works on an `e: std::Error` and on any value borrowed through an interface. Why: every error type formats so that `main` can print any error ([Errors](errors.md)).
- **A value has two forms: its text, which `${x}` writes, and its literal form, which every debugging view writes**: `${x:?}`, a failed `expect` of a comparison, `debug_print`, an error that leaves a test, and a value held in another's literal form. Outside `std`, a type's own `format` gives its text only; its literal form is the compiler's, all the way down: `Reading{ place: "attic", temp: Celsius{ degrees: 21.46 } }`. Why: a type's own `format` may drop what tells two values apart; `Celsius` written as `${c.degrees:.1}°C` failed a test with `got 21.5°C, want 21.5°C`. In `std`, a type's own `format` writes both forms unless the type is an error or a struct with one or more fields, all public. Two such structs, `http::Header` and `http::Cookie`, use their own `format` for both forms to hide credentials. This lets `Map` show its entries instead of its storage, `std::Duration` write `1500ms`, and `crypto::Secret` hide its bytes.
- **Hex escapes write uppercase digits**: `\x1B` in the literal form, `\u001B` in JSON (question below).
- **The options after the colon are Rust's**, `[[fill]align][sign][#][0][width][.places][type]`, and write what Rust's `format!` writes. Why: options are rare, in 7 of 656 interpolations in the cases and the dry run, and agents already write Rust's; "the options are Rust's" is a rule a reader can hold. Where Rust takes a result from the value's type rather than the options, the form doesn't compile and the error gives the fix:
  - **A width needs its side**, `${x:<6}` or `${x:>6}`, or `0` for zeros, `${n:06}`. Why: a side taken from the type, numbers right and anything else left, isn't on the line, and `${x:6}` would pad a `?u32` on the left when null and on the right when set.
  - **`x`, `X`, `o` and `b` take an unsigned integer only**; a signed one is converted, `u32(n)` or `u32.wrap(n)` for its bits. Why: C and Rust write a negative number's bits and Go, Zig and Python its sign, `-ff`, so the line can't show which; `0x${n:x}` wrote `0x-ff`.
  - Each option is for its kind of value only (`${n:.2}` of a `u32` doesn't compile, where Rust ignores it); a width or places from a name takes its `$`, `${s:<w$}`, a `usize`; Rust's arguments by position, `1$` and `.*`, don't exist; `?` takes no option but `#`, `x` and `X`.
  - **A width counts terminal columns, `unicode::width`'s, not bytes or code points**: `${word:<5}` of `"été"` pads two spaces, of `"山田"` one; the fill is written once for each column missing. **`.n` of a string keeps the longest start of whole characters that takes at most `n` columns**, `unicode::truncate`'s: `${"東京都":.5}` is `東京`. Numbers are ASCII, so their widths are their characters. Why columns, where Rust, Go and Python count code points or bytes: interpolation pads only to line text up, and a column is the one count that does ([Interpolation counts columns](unicode.md#interpolation-counts-columns)).
  - **`.2` rounds to the nearest, a tie to even, from the value the float holds exactly**, as C's `printf`, Python and Rust do: `${2.675:.2}` is `2.67`.
  - **`no_dot_zero` drops a whole float's `.0`**, `3` for `3.0`, with the same shortest digits and exponent cutoff: for JSON and CSV writers, without an integer conversion. Why not `g`: it means general formatting, which differs by language.
  - **`#?` writes the literal form over lines, as Rust's `{:#?}`**, the one-line literal form laid out again.
- **A `${…}` holds an expression as it is written anywhere else**, string and character literals, braces and nested `${…}` included, as in JavaScript, Python 3.12, Swift and Kotlin: `"${pad("rank", w)}"`, `"${"rank":>w$}"`. It runs to its matching `}`; the options follow the first `:` outside brackets and nested literals that isn't half of a `::`. It stays on one line. Why: a rule that an expression can't hold its own literals surprises a reader everywhere they have seen it nest.
- **A value that a later `${…}` changes, moves or frees doesn't compile** (`same-value`, `moved`), as for a call's arguments: `"${xs} ${grow(mut xs)}"`. Rust's `format!` rejects the same. It lets the compiler work out every value before writing any; the fix writes the value first, or makes the change on a line before. A primitive is copied as it is worked out, so `"${n} ${bump(mut n)}"` writes the old `n`.

What `${x}` writes with no options:

- **An integer in decimal, a `bool` as `true` or `false`, and a `String` as its bytes.** A `u8` is a number.
- **A float as the shortest decimal that reads back as the same value of its type, written as a float literal**: `1.0`, `0.1`, `1.5e-5`; digits written out from 1e-4 up to 1e16, as Python does; `nan`, `inf`, `-inf`. An `f32` is shortest as an `f32`. Why: it loses no information and adds none, so a value printed while debugging is the value, and `1.0` keeps a float from reading as an integer in a failed test.
- **Anything else as the language writes it as a literal**: `Point{ x: 1, y: -2 }`, `Shape.Empty`, `["a", "b"]`, a `Map` as `["ann": 31]` in the order put, which is Swift's form (the language has no map literal). A string held in a value is in quotes with its escapes, so a reader of a printed struct sees where each string ends; at the top, `${s}` is its bytes, as Python's `str` of a list uses each item's `repr`. An optional is its value's text or `null`. A function value is written as its type, `fn(u32) bool`.
- **`out->append(s)` adds a string to a `String` or a byte list**; `s.format(mut out)` of a `String` doesn't compile.
- **`String.from(list)` takes a `List<u8>` with `own`**, taking over its allocation and adding the NUL after the bytes. An empty list gives the empty literal and needs no allocation. **`String.over(bytes)` reads bytes as a `String` in place**, `fn String.over(bytes: []u8) String in bytes`, with no UTF-8 check and no NUL, under the view rules. A copy has one spelling, `String.over(b).clone()`; Go's `string(b)` gets it, and `String.from` of bytes it can't take gets both forms; other spellings of a copy compile, but this is the one to write. Why: three costs, one name each, so the line shows whether bytes are taken over, borrowed or copied; without a view, programs made a `String` per CSV field rather than views of one record buffer. `from` takes what it is given, as `List<T>.from` does; `over` says what the string lies on, and its signature's `in` says it borrows, so no name carries the word the compiler uses for every borrowed result.
- **A `panic` reason may interpolate** ([Errors](errors.md)), and a failed `testing::expect(a == b)` shows both values in their literal form ([Tests](tooling.md#tests)).

```rust
let msg = "user ${name} has ${count} items"
let row = "${id:>6}  ${price:.2}  ${flags:x}"  // width, places, hex

struct Celsius implements std::Format {
    degrees: f64,
}

fn (c: Celsius).format(out: mut String) {
    out->append("${c.degrees:.1}°C")
}
```

## Text of bytes

**`encode(bytes: []u8) String` and `decode(text: []u8) List<u8>!std::DecodeError`** in `std::hex`, `std::base64`, `std::base64url` and `std::base32`. Either takes an array, a list, a slice or a `String`, borrowed. Encoding writes ASCII text; decoded bytes that are text become a `String` by `String.from`. The decoder's [error](#decoding-text-to-bytes) names the offending byte.

| Module | Writes | Reads |
|---|---|---|
| `hex` | Two lowercase digits per byte | Digit pairs of either case; no prefix, separators or whitespace |
| `base64` | RFC 4648 §4, padded | Optional complete `=` padding; ignores only CR and LF, anywhere |
| `base64url` | RFC 4648 §5, unpadded | Its own alphabet, optional complete `=` padding, no whitespace |
| `base32` | RFC 4648 §6, uppercase and padded | Either case, optional complete `=` padding, no whitespace |

None writes line breaks. The decoders refuse nonzero unused bits in a final digit (`YR==`), and since padding and whitespace allow more than one spelling, a program compares decoded bytes, with `crypto::constant_time_equal` where either side is secret. There is no uppercase or other-padding variant: `ascii::upper(hex::encode(b))`, and a trimmed or appended `=`. The hex of a run of bytes is `${hex::encode(b)}`; `${n:x}` writes one number.

### Decoding text to bytes

**One `std::DecodeError` serves every byte encoding** (hex, base64, base64url, base32), so a function reading two of them can `try` both with one return type. It implements `std::Error`, `std::Equality` and `std::Format`. Unlike `T.parse`'s `null`, it tells a caller where a key file or certificate broke:

- `BadByte { at: usize, byte: u8 }`: the zero-based offset in the original text (skipped line ends count) and the byte that is outside the alphabet, padding in the wrong place, or a final digit with nonzero unused bits.
- `Truncated`: the input ended inside a group.

The first bad byte wins over a short end. Each decoder's alphabet and groups: [Text of bytes](#text-of-bytes).

## Costs accepted

- **A `String` can hold invalid UTF-8.** Code that needs valid text checks where the bytes come in, as the JSON reader and writer do ([Encoding](encoding.md#jsonvalue-and-the-wire-test)).
- **`s[i]` is a byte, not a character, as in Go and C**: on non-ASCII text it is a fragment of one, and a reader from Python or JavaScript may expect a character.
- **A stored string is always its own copy**, unless it is a literal; one test of its capacity when a `String` is freed.
- **A `String` that grew may hold more than its length** until it is dropped, and a literal is copied the first time it changes.
- **Two runs of bytes grow**: a `String` for text and a `List<u8>` for bytes; which one a builder needs is a choice a warning steers.
- **Slicing is heavier than Go's or Python's**, `xs[0..<9]` against `xs[0:9]`, and those habits cost a retry.
- **Every owned string carries one more byte**, a `String` parameter passed on as a C string is cloned first, and a `String` with a NUL inside it reads as a shorter string in C.
- **Formatting a line for a file builds a temporary string**, where C's `fprintf` doesn't; one given directly to a `String`'s `append` doesn't.
- **A second way to fence text, and a third kind of literal**: `#`s beside the long quote run, and a reader must know that `r"\n"` is two characters. A line of text that starts with `""` has no one-line raw form: it is written over lines or quoted.
- **`${` is special in every string literal**, there is a small option language, and translated messages need a library, as no format string is chosen at run time.
- **`${s}` and a string inside a value are written differently**: its bytes at the top, in quotes inside a list or a field.
- **Compiler-written formatting runs in bounded stack; a written `format` that recurses doesn't.** `std`'s `Map`, `Set`, `HandleMap` and `json::Value` write their own `format`, so a value nested through one takes stack per level: 200,001 nested maps overflow a 512 KiB stack.
- **Every interface's table holds two formats**, the text and the literal form, compiled for every type borrowed as an interface, even where nothing formats it.
- **A type can't shorten or hide its literal form**: a secret field shows in a failed test and in `debug_print`, and a large buffer is written whole.
- **A prefix that must be there is named twice**, `starts_with("--")` then `trim_prefix("--")`.
- **`cut` needs a null test even where the format guarantees the separator.**
- **The pieces of a walk can't be indexed or counted without the loop**: the third field is a test of `i`, and a list of them is a loop of `.clone()`s.
- **`trim` and `words` take Unicode's whitespace**, so a format whose specification names ASCII's, as HTTP's fields and cookies do, can't use them without accepting more than it should; `std` trims those with an ASCII trim of its own (question below). `words` looks each byte up in a table of 256 entries where ASCII's set alone needs one compare: about the same time on ASCII text, in more instructions.

## Alternatives considered

| Idea | Why not |
|---|---|
| Two string types, owned and view, as in Rust | Conversions at every boundary; the borrow rules already tell the two apart |
| Reference-counted strings | Hidden counting on every copy; two names would share storage |
| Guaranteed valid UTF-8, as Rust's `str` | A fallible conversion at every boundary; paths, OS strings and C strings would each need a type |
| A `char` type | One more primitive; a code point is a `u32` |
| Indexing a string by code point | Linear time, or four bytes per character |
| `for x in s` over a string | Bytes or code points is a choice the code should state |
| `as_bytes()` beside `s.bytes()`, as Rust | Two names for one job |
| A separate string builder type, as Go's `strings.Builder` or Java's `StringBuilder` | A `String` grows, so it is the builder; a second type would hold the same text and need a conversion at the end |
| Text built in a byte list, as Zig's `ArrayList(u8)` or Go's `[]byte` | Text in progress prints as numbers, a one-off string changes type when it becomes a loop, and every builder ends in a conversion |
| No string type, `[]u8` throughout, as Zig | `${x}` couldn't tell text from a list of numbers, and a parameter wouldn't say it holds text |
| `+` and `+=` on strings, as Java, Go and Python | `+` in a loop copies everything on each pass; interpolation joins once and `append` grows in place |
| `s[i]` refused, as Rust and Swift | Offsets are bytes everywhere else; writers bound the string as `[]u8` to index it and converted each slice back |
| `.bytes()` wherever a string is read as bytes, with no borrow | 217 of 393 writes in the cases pass a literal; `.bytes()` there says nothing the parameter's type doesn't |
| No `push`, a byte added as a one-byte slice `s[i..=i]` | A computed byte would send the builder back to a `List<u8>`, and a slice held in a name is slower than a byte store |
| `push(char)` taking a code point, as Rust | There is no `char`; a code point goes in with `utf8::push(mut out, cp)` |
| `b.text()` for the view, mirroring `s.bytes()` | A function on `[]u8` alone, which a generic slice can't declare; the compiler would special-case it |
| Format functions with placeholders, as Go's `Sprintf` or C's `printf` | Placeholders and arguments fall out of step, and it needs compiler special-casing anyway |
| `{…}` for interpolation, as Python's f-strings, Rust and C# | With no prefix every literal brace doubles (266 literals of the cases and `std`); with one, a forgotten prefix prints `{n}` unseen |
| Backtick literals for interpolation, as TypeScript | A second kind of string literal for the same job |
| A `${…}` value read in its turn, as Python's f-strings, so `"${xs} ${grow(mut xs)}"` writes the old `xs` | A string would read differently from a call, whose arguments can't read a value a later one changes. Allowing it later breaks nothing |
| Backquotes for raw text, as Go and Odin | No text can hold a backquote: a pattern would write `\x60`, and Markdown fences and shell's `` `cmd` `` can't be written. JavaScript's interpolate and Go's don't, so a reader from one misreads the other, and they are awkward to quote in Markdown, where code is discussed |
| `r` on the `"""` fences, without `#`s | A longer quote run is a longer fence and raw text has no `\"`, so a text that starts with `"` would have no one-line form |
| Zig's `\\` lines for raw text | A short pattern takes lines of its own, and `\\\A` reads as an escaped backslash |
| A pattern literal the compiler knows, as JavaScript's `/…/`, Swift's and Julia's | A `std` type in the grammar, for patterns alone |
| Unknown escapes kept as written, as Python outside raw strings | A typo in any string compiles |
| The formatter or a warning moving a pattern to `r"…"`, or raw text to quotes | The compiler can't see which text is a pattern ([Strings](#strings)) |
| Backslashes kept as written in `"""`, as Kotlin, Scala and C# | Most languages with `"""` process escapes; a `\n` that stays two characters goes unseen |
| Printing a type only when it opts in, as Rust's `derive(Debug)` | An agent debugging wants to print anything without editing the type first |
| Two formatting interfaces, as Rust's `Display` and `Debug` | Two functions to write and choose between; the literal form is always the compiler's, so only the text is ever written |
| A width's side from the value's type, as Python and Rust | The line doesn't show it, and a `?u32` padded left when null and right when set |
| Hex of a negative number as sign and magnitude, `-ff`, as Go, Zig and Python | C and Rust write the bits, so half the habits read it wrong; `0x${n:x}` wrote `0x-ff` |
| `${x:g}` for a whole float without `.0` | `g` means general formatting, which differs by language; `no_dot_zero` says the one thing that changes |
| A float without a fraction when it has none, `1` for `1.0`, as Rust's `Display` and JavaScript | A float in a failed test would read as an integer |
| Six places by default, as C's `%f` | `0.1` becomes `0.100000` and `1e-9` becomes `0.000000` |
| `xs[a:b]`, as Go and Python | A second spelling of a range once `a..<b` exists for loops and patterns |
| `xs.slice(a, b)`, as JavaScript | Repeats the target and leaves `b` ambiguous |
| `find` and `rfind`, as Rust | A list's `find` reads as the item; `index_of` is a position on a string and a `[]T` alike |
| A byte search beside a run search, Go's `IndexByte` | A byte is a one-byte string; two forms for one job |
| `strip_prefix` giving `?String`, as Rust, or Go's `CutPrefix` | Normalising would need a fallback to `s`, which `??` can't give a view; `starts_with` then `trim_prefix` gives each job its call |
| `s.to_lower()`, as Rust and Go | The method promises Unicode's case; `ascii::lower(s)` says which alphabet |
| `replace(old, new)` | Every match in Rust, Go and Python, the first in JavaScript: the reader can't tell |
| `replacen`, or Go's `Replace(s, old, new, n)` | `cut` and interpolation, which make a missing match a case the code handles |
| `split` giving a list, as Go's `Split` | A list can't hold views, so every piece would be cloned; 14 of 23 splits in a Go CLI were walked once |
| `split(sep, n)`, Go's `SplitN` | `cut`, and `cut` again on `.after` |
| `lines` keeping the `\n`, as Go's `Lines` | Every caller trims it |
| `s.split("\n")` and `s.split("\r\n")` refused, with `s.lines()` as the fix | They differ from `lines()` on a final line end, on the `\r` of a `\r\n` and on a bare `\n` in a `\r\n` format, and the pieces of a split join back into the text where lines don't: the fix would change what right code does ([Tooling](tooling.md#tooling)). In the dry run a writer of a parser whose input splits at `\n` alone wrote an `index_of` loop by hand to get past it |
| `for i, cp in utf8::code_points(s)` refused, with a `utf8::get` loop or a counter by hand as the fix | Go's `for i, r := range s` and Rust's `s.char_indices()` give byte offsets, but `for i, x in` counts from 0 over every other iterator, and a count is what right code wants for a column in code points, a caret under a character. A `utf8::get` loop gives another number past the first multi-byte code point (`!` of `"é!"`: 1, against byte offset 2), and a counter by hand the same number spelled worse ([Tooling](tooling.md#tooling)) |
| `sep.join(xs)`, as Python; `strings.Join(xs, sep)`, as Go | `xs.join(sep)` reads in order: the items, then what goes between |
| Whitespace as C's `isspace`, ASCII's six bytes, as Zig and C | Silent for a writer from Go, Rust, Python or TypeScript, whose `trim` takes a no-break space off: a port of a Go program left one on its text, and only a byte-for-byte comparison with the original found it |
| Trimming a set of characters, Go's `Trim(s, cutset)` | Go's `TrimLeft(s, "http://")` is misread as taking a prefix often enough that staticcheck warns (SA1024); `trim_prefix` names a part |

### Not yet

- **A way to change the interpolation marker in `"""`, as Kotlin's and C#'s `$$"""`.** When `\${` piles up in the cases; adding it breaks nothing.
- **A mark that leaves a field out of the literal form**, for a secret or a large buffer. Few types need it, and adding it breaks nothing.
- **Normalisation** in `std::unicode` ([Unicode text](unicode.md#not-yet)).

## Open questions

### Question 354: Does a program get an ASCII-only trim?

`trim` takes Unicode's whitespace. A format whose specification names ASCII's must not take a no-break space off: HTTP's optional whitespace is space and tab. Each of `std`'s own five trims outside `String` is such a place, all in HTTP (a field's value, `Connection`'s options, `Content-Type`'s media type twice, a cookie's pairs), and they use an ASCII trim programs can't call. Rust has `trim_ascii` and `split_ascii_whitespace`; Go's `strings` has none, but `net/textproto` exports `TrimString` for its own protocols; Python's `bytes.strip` is ASCII's; Zig's `std.mem.trim(u8, s, " \t")` and C's `isspace` loops take a set the caller names.
- **A: None** (recommended) — a wire format's parser writes its own: `for b in s.bytes()` with `ascii::is_space(b)`, or `trim_prefix(" ")`.
  + One trim, one meaning; nothing to choose wrong. − A loop of a few lines in a protocol parser.
- **B: `ascii::trim(s)`, `ascii::trim_start(s)`, `ascii::trim_end(s)`** — the two `std` uses made `pub`, and the end's beside them.
  + Says the alphabet on the line, as `ascii::lower(s)` does. − Two trims, and a writer must know which a format wants.
- **C: `s.trim_ascii()` and its kin, methods as Rust's** — `s.trim_ascii_start()`, `s.trim_ascii_end()`.
  + Rust's name. − A method whose answer depends on an alphabet, where Kova puts those in `std::ascii`.
Why A: most programs read text a person wrote, which `trim` serves; the protocols with a fixed set are mostly `std`'s own, and Go leaves them to the protocol's package. Evidence: `std`'s five HTTP trims.
Confidence: medium; a second program parsing a wire format by hand would bring B.
Easiest to reverse: A; B adds a name later without breaking any program.

### Question 343: Which case do hex escapes write?

A 400 fault can show a quoted key and raw message text together; the same escaped byte should look the same in both.

- **A: Uppercase (recommended).** `\x1B`, as Kova's literal formatter writes it; `\u001B` in JSON.
- **B: Lowercase.** `\x1b`, as Go's `%q` writes it; `\u001b` in JSON.

Why A: one spelling in mixed text without changing how Kova displays string literals. Neither changes which bytes are escaped or numeric `:x` and `:X`. Confidence: high on one case, medium on uppercase; a required output convention could change it.

### Question 301: May text quotes touch the inline closing fence?

The last character of inline text may itself be `"`. Both options use the whole opening quote run for the fence.
- **A: Allow a short run before the fence** (recommended) — `"""x""""` gives `x"`; `"""x"""""` gives `x""`. `"""x""""""` is ambiguous: write `"""x\""""""` or `""""x"""""""` for `x"""`. A run twice the fence width or more is an error.
  + Quoted text can end without an escape. − The reader counts from the right to find the fence.
- **B: Require an exact closing run** — write `"""x\""""` for `x"`.
  + A fence is always a whole run. − Even one trailing text quote needs an escape.
Why A: inline quoted text reads as written at the end. Kotlin puts extra quotes before its fixed triple close; C# raw strings and Swift need a separate closing line; Java text blocks close at the first unescaped triple.
Confidence: medium; prefer B if reviewers routinely miscount. Easiest to reverse: B; A can accept more later.

### Question 302: Must the closing indentation match byte for byte?

When `→` stands for a tab and `·` for a space, does a closing `→"""` accept a line written `····text`?
- **A: Exact prefix on nonblank lines** (recommended) — `→text` passes; `····text` fails. Blank lines pass without the prefix, so an editor can strip one to nothing; whitespace beyond the prefix is text.
  + The bytes removed are visible in a diff. − A pasted nonblank line may need re-indenting.
- **B: Visual columns** — at a four-column tab stop `→text` and `····text` both pass.
  + Accepts more pasted text. − A reader with another tab stop sees a different indent from the one removed.
Why A: the writer can copy the fence's indent without knowing the reader's editor. Swift requires an exact nonblank prefix; C# compares whitespace characters; Java counts leading whitespace characters, not columns.
Confidence: high; reconsider if pasted fixtures routinely need retabbing. Easiest to reverse: A.

### Question 303: May a nested string span lines inside interpolation?

Sometimes the value inserted with `${…}` is itself a block of text. `/` below marks a source line break.
- **A: One source line for `${…}`** (recommended) — write `let part = """` / `    text` / `    """`, then `"${part}"`.
  + The reader sees each substitution on one line. − The writer needs a binding even for one use.
- **B: Allow line breaks inside nested strings** — `"${"""` / `    text` / `    """}"` gives `"text"`.
  + A literal works directly where a name would. − The reader must track two strings to find the end.
Why A: a name marks the boundary between the fixture and what it inserts. Swift permits multi-line literals inside interpolation, and C# and Kotlin allow line breaks inside interpolation expressions.
Confidence: medium; reconsider if many bindings exist solely for this rule. Easiest to reverse: A; B accepts more without changing existing values.
