# Unicode text: `std::unicode`

Part of the [design brief](README.md). Related: [Strings](strings.md) (`std::ascii`, `std::utf8`, interpolation widths), [Regular expressions](regex.md) (`\w`, `\b`, `\p{…}`, `(?i)`).

## The design in one example

A tool that prints a table of names typed by people, and counts each person once:

```
import std::ascii
import std::unicode

// Each column as wide as its widest cell, a cell past `cap` columns cut to whole characters.
fn fit(cell: String, cap: usize) String {
    if unicode::width(cell) <= cap {
        return cell.clone()
    }
    return "${unicode::truncate(cell, cap - 1)}…"
}

fn row(name: String, city: String, name_w: usize) String {
    return "${name:<name_w$}  ${city}\n"      // pads by columns: 山田太郎 is 8, Zoë is 3
}

fn same_person(a: String, b: String) bool {
    return unicode::equal_ignore_case(a, b)      // Straße and STRASSE, ΟΔΟΣ and οδος
}

fn is_user_header(name: String) bool {
    return ascii::equal_ignore_case(name, "X-User-Name")   // protocol text: ASCII's case only
}
```

## What is in `std::unicode`

- **A function whose answer depends on what a character means is here; one that only moves UTF-8 is in `std::utf8` or a method on `String`** ([Strings](strings.md#utf-8-bytes-and-code-points)). Go splits the same way (`unicode`, `unicode/utf8`). A code point is a `u32`; there is no `char` type.
- **`unicode::VERSION`** is the Unicode version every table in `std` follows, `"18.0.0"`, `std::regex`'s included: one script writes every table at one version, so `\p{L}` and `unicode::is_letter` never disagree (each module reads a file of its own, [Tables](#tables)).
- **Bytes that aren't valid UTF-8 are content.** Each maximal broken part, `std::utf8`'s unit, is a character of its own: one grapheme, one column wide, copied unchanged by the case functions, never a match for a property. Why: a log line or a file name with one bad byte still prints, aligns and compares, and every function counts the same units as `utf8::count` and interpolation.

### A code point's properties

- **`is_letter(cp)`** (General_Category L), **`is_digit(cp)`** (Nd), **`is_space(cp)`** (White_Space: `trim`'s 25), **`is_upper(cp)`**, **`is_lower(cp)`** (the derived Uppercase and Lowercase properties, as Rust's, so `ª` is lower and `Ⓐ` upper; Go's `IsUpper` is Lu alone), **`is_word(cp)`** (Alphabetic, marks, Nd, Pc, Join_Control: UTS #18's word character, regex `\w`).
- **`category(cp)`** returns a `unicode::Category`, Unicode's 30 General_Category values by their long names, `UppercaseLetter` to `Unassigned`. Why long names: `Lu` is read correctly only by a reader who knows the table, and a `match` over it is written once.
- `ascii::is_digit` and `T.parse` stay ASCII: a number in a file is `0`–`9`, and `٣` parsing as 3 would let text through that the next program refuses.

### Case

- **`lower(s)`, `upper(s)`** apply Unicode's full mappings with no locale: `ß` uppers to `SS`, `İ` lowers to `i̇`, and a capital sigma at a word's end lowers to `ς` (Final_Sigma, the one context rule without a locale). Rust, Python and JavaScript do the same; Go's `strings.ToUpper` maps one code point to one and leaves `ß`. Final_Sigma is read as ICU, Rust and Python read it: case-ignorable characters next to the sigma are skipped first, so one that is also cased, as U+0345, isn't the letter that decides; `ΑΣ` then U+0345 lowers to `ας` and U+0345. Bytes that aren't valid UTF-8 end the word.
- **`case_fold(s)`** is full case folding (CaseFolding.txt, C and F): the key for "the same ignoring case", `Straße` and `STRASSE` both `strasse`. **`equal_ignore_case(a, b)`** is `case_fold(a) == case_fold(b)` without allocating.
- **No locale.** Turkish and Azeri dotless i, Lithuanian dot rules and the like are locale data and belong in a package; `std`'s answers are the same on every machine.
- **`std::ascii` is for protocol text.** An HTTP header name, a hex digit, a DNS label or a keyword compares by ASCII's case: `X-Uſer-Name` (long s) folds to `x-user-name` but is not the header. Text a person wrote compares by `case_fold`. The habit forms (`to_lowercase`, `toLowerCase`, `lower()`, `casefold`, `EqualFold`, `strings.ToUpper`) don't compile, and the fix names both, with this rule.
- **No per-code-point mapping and no title case.** In the dry run, writers given `upper_of(cp)` and `lower_of(cp)` beside the string functions didn't use them, and all four writers who had to capitalise words wrote it from the string functions, as below; a per-code-point mapping gets `ß`, final sigma and `İ` wrong wherever it is used on text.

To capitalise a word, lower all of it (so a final sigma sees the letters before it), then upper its first character:

```
fn capitalise(word: String) String {
    let lowered: String = unicode::lower(word)
    for first in unicode::graphemes(word) {
        let head: String = unicode::lower(first)
        if lowered.starts_with(head) {
            return "${unicode::upper(first)}${lowered[head.len()..]}"
        }
        return "${unicode::upper(first)}${unicode::lower(word[first.len()..])}"
    }
    return lowered
}
```

### Characters as a reader sees them

- **`for g in unicode::graphemes(s)`** yields extended grapheme clusters (UAX #29, with the Indic conjunct rule), each a view of `s`: `e` and a combining accent are one, a flag is one, `👩‍💻` is one, CR and LF are one, and a broken unit of UTF-8 is one of its own.
- **`width(s)`** is the columns `s` takes in a terminal, summed per cluster: 2 for a cluster holding an East Asian Wide or Fullwidth code point, an Emoji_Presentation code point, a code point followed by U+FE0F, or a regional-indicator pair; 0 for a cluster of controls (C0, C1, `\t` and `\n` too), format characters (Cf), nonspacing or enclosing marks and variation selectors; else 1. Ambiguous characters are 1. Escape sequences aren't parsed: ESC is 0 and what follows it is text. It is the rule of Go's terminal libraries (uniseg) and close to what modern terminals draw; no rule matches every terminal and font.
- **`truncate(s, columns)`** is the longest prefix of whole clusters whose width is at most `columns`, a view of `s`: a cut never splits a flag, an accent from its letter or a broken byte from its unit.

### Interpolation counts columns

**A width in `${x:<w$}` and `.n` on a string count terminal columns, `unicode::width`'s.** `${name:<16}` lines up `山田太郎` and `Zoë`; `${note:.24}` is `truncate(note, 24)`. Why: interpolation pads only to line text up, and a column is the one count that lines up. In the dry run, both writers told that widths count columns padded with `${cell:<w$}` and passed; both told that widths count code points padded by hand with `" ".repeat(w - unicode::width(cell))` from the start, because the documentation said so, and passed. Without that sentence a writer with Rust's, Go's or Python's habit (all count code points or bytes) misaligns the first CJK or emoji cell, with no error. Numbers are ASCII, so `${n:>6}` is unchanged. The fill is written once for each missing column, as Rust writes it once for each missing character.

## Tables

- **Generated from the Unicode Character Database** by one script, each source file pinned by its SHA-256, into string literals read by small lookup functions (a block index, then a block of values, or a range search where that is smaller). Why not array literals: a 20,000-entry `[N]u32` literal cost a build 11 MB and 10–20 ms; the same bytes as a string literal cost 0.7 MB and no measurable time.
- **A program pays for what it reaches**: one that calls no `std::unicode` function, uses no `std::regex` and pads no string builds and links as before.
- **A code point's category and six properties are one record**, read through three levels (its high bits choose a block, its middle bits a block within it, its low bits the record): 20.7 KB, where a range search over the same 4,243 runs takes 17 KB and twelve steps. `lower`, `upper` and `case_fold` keep runs of code points that map by one offset, every one or every second (1.8 to 2.8 KB each), and share 1.4 KB for expansions. Each mapping adds a 490-byte index: a block of 512 code points names just the runs that intersect it, so a block with no mappings skips the search.
- **Grapheme clusters and widths are the runtime's**: the same script writes each code point's break class, conjunct class, Extended_Pictographic and columns into a C header the runtime reads through three levels (14.2 KB), and `graphemes`, `width` and `truncate` call the runtime's code, so interpolation and `std::unicode` count columns with one implementation and can't disagree. Why not Kova tables beside a C copy for interpolation: two segmenters to keep in step, and a program that pads and calls `width` would carry both; the runtime's C is optimised in a development build too. A million `width` calls over mixed text take 2.0G instructions this way, 14.0G with the dry run's segmenter written in Kova.
- **`std::regex` keeps its classes in a file of its own**, written by the same script at the same version, so `\p{L}` and `unicode::is_letter` agree on every code point (a case checks them) and a build that imports one module reads only its own tables: one file for both cost a build of `std::unicode` alone three times the instructions of reading its own.

## Costs accepted

- **A program that calls `std::unicode` carries its tables**: on x86-64 Linux, a release hello is 177,240 bytes. A program that prints `is_letter`'s result is 199,768 bytes; printing hello through `lower` takes 211,032 bytes (final sigma reads properties), and a program calling every function is 248,472 bytes. Importing it costs a build 4.8M instructions (7% of a hello's), under 0.01 s.
- **Padding a string links the width tables**, 15.7 KB in a release program (178,776 to 194,456 bytes; one that calls only `unicode::width` is 193,880), and costs a cluster walk per padded value where a code-point count was a byte loop. A number's width links none: `${n:>6}` costs 64 bytes of code. Printable ASCII takes a short path, eight bytes at a time: a loop that pads ASCII names and numbers, four widths a row, runs 3.6% more instructions and 2% more cycles than counting code points; the same loop over CJK and emoji 1.8 times the instructions.
- **Widths are a convention, not a fact.** A terminal that draws an emoji one column wide, or an ambiguous character two, misaligns with this rule as with every other. Unicode's next version may widen a character.
- **Full case mapping allocates**: `upper` may lengthen text (`ß`, `ŉ`, `ΐ`), so it can't work in place.
- **`(?i)` in a regex folds simply**, one code point to one, as RE2, Go and Rust do, so `(?i)straße` doesn't match `STRASSE`; `case_fold` and `equal_ignore_case` do. The difference is written in both places.

## Alternatives considered

| Alternative | Why not |
|---|---|
| Properties in `std::utf8`, one module | An encoding answers how bytes make code points; what a code point means changes each Unicode version. Go and Rust's crates keep them apart |
| Widths in interpolation by code point, as Rust, Go and Python | Lines up only ASCII; the column count is what padding is for |
| `upper_of(cp)`, `lower_of(cp)`, as Go's `unicode.ToUpper(r)` | Unused in the dry run where offered; right only for simple mappings, wrong for `ß`, final sigma and `İ` on text |
| Simple folding for `equal_ignore_case`, as Go's `EqualFold` | `Straße` ≠ `STRASSE`; full folding costs only a short buffer per side |
| Short category names (`Lu`) | Read correctly only with the table at hand |
| Locale-aware case (Turkish `i`) | Same input, different output by machine; locale data is a package's |
| Tables as `[N]u32` array literals | 11 MB and 10–20 ms per build each 20,000 entries |
| A per-byte width for broken UTF-8 | Two rules for one text; `std::utf8`'s unit is what everything else counts |

### Not yet

- **Normalisation** (NFC, NFD, NFKC): equality of `é` and `e` with a combining accent. Large tables; most text arrives composed.
- **Title case and `script(cp)`**, XID identifier properties, word, sentence and line breaking, bidirectional text. Adding any breaks nothing.
- **Collation and locale rules** never: a package's.
