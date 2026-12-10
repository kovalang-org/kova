# Regular expressions: `std::regex`

Part of the [design brief](README.md). Related: [Strings](strings.md) (the raw literal `r"…"`, `\s` as `trim`'s whitespace, broken UTF-8), [Memory](memory.md) (views, what a struct holding a view may hold), [Generics](generics.md#function-values-and-callbacks) (anonymous functions), [Effects](effects.md) (`path::matches`, a glob).

## The design in one example

A log scanner makes its patterns once, shares them with every task, and reads named groups as views of the line:

```
import std::regex

struct Patterns {
    line: regex::Regex,
    bot: regex::Regex,
}

fn Patterns.new() Patterns {
    let line = regex::Regex.new(r"""
        (?x)
        (?P<host> [^\x20]+ ) \x20 [^\x20]+ \x20 [^\x20]+ \x20                 # host, ident, user
        \[ [0-9]{2} / [A-Z][a-z]{2} / [0-9]{4} : (?P<hour> [01][0-9] | 2[0-3] ) : [0-5][0-9] : [0-5][0-9] \x20 [+-][0-9]{4} \]
        \x20 " [A-Z]+ \x20 [^\x20"]+ \x20 HTTP/[0-9]\.[0-9] " \x20 (?P<status> [1-5] ) [0-9]{2} \x20 (?: [0-9]+ | - )
        (?: \x20 " [^"]* " \x20 " (?P<agent> [^"]* ) " )?                      # referer and agent, together or neither
        """)
    let bot = regex::Regex.new(r"(?i)bot|crawler|spider")
    return Patterns{ line: own line, bot: own bot }
}

struct Entry {
    host: String,
    hour: String,
    bot: bool,
}

fn parse_line(line: String, p: Patterns) ?Entry in line {
    let hit = p.line.whole_groups(line)
    if hit == null {
        return null
    }
    let agent: ?String = hit.optional("agent")
    return Entry{ host: hit.group("host"), hour: hit.group("hour"), bot: agent != null && p.bot.found_in(agent) }
}
```

## A pattern and a `Regex`

- **`std::regex` is RE2's family of syntax with leftmost-first matching, and one search takes time linear in its input, for every pattern.** It is written in Kova: Go's `regexp/syntax` (parser, simplifier, classes) translated, and a back end of its own. No backreferences and no lookaround, so any engine can sit underneath and no pattern makes a search exponential. Why not vendor a library: of the mature fast ones, PCRE2 backtracks (no linear bound, a match limit that becomes an error on every search, fast only with a JIT), RE2 is C++ that needs Abseil, and Rust's regex is about 135,000 lines of Rust; Go's front end is 3,815 lines of plain structs and slices.
- **A `Regex` is read-only and holds no cache, so it is shared like any borrowed value**, between functions and between tasks, with no lock and no `mut`. Everything a search reuses is built when the pattern is made; what one search needs (its threads, its group positions) lives for that search. Go dropped its locked cache in 1.12 ("`Copy` is no longer necessary to avoid lock contention"), and Rust's regex added a fast path for the owning thread after reports that "sharing one regex across many threads can lead to big slowdowns due to mutex contention". A `mut` pattern would say a search changes it, and a pattern shared by tasks would then need a copy per task.
- **Two constructors for two jobs.** `Regex.new(pattern)` is for a pattern written in the source: a bad one panics, naming the byte and the problem, each time the line runs, so the first test or run finds it. `Regex.compile(pattern)` returns `Regex!SyntaxError` for text met at run time. No rule ties `new` to a literal, because a pattern put together from constant pieces is not a constant, and a ban on `new` in a loop would change what a program does with a bad pattern in a loop that never runs. Making a pattern costs far more than a search, and the documentation says so where `new` is described: in the dry run every one of 24 programs made each pattern once (7 of 8 log scanners in `main`, three calls above the function that reads a line, the eighth in the function two calls above it), and every one of 8 readers given a scanner that made its pattern per line caught it, each quoting that sentence.
- **A pattern is written raw**, `r"\d+\.\d+"`, or over lines with `r"""` ([Strings](strings.md#strings)); a quoted `"\\d+"` compiles too and nothing pushes either way. In the dry run 23 of 24 programs wrote at least one pattern in `(?x)`, over lines.
- **Text only, and offsets are bytes**, as everywhere in `String`. A match is a view of the searched text, as `std::Cut` is, so the borrow rules refuse a change to the text while a match of it is in use.

## Searching

```
std::regex: pub struct Regex
std::regex: pub fn Regex.new(pattern: String) Regex                      // a bad pattern panics
std::regex: pub fn Regex.compile(pattern: String) Regex!SyntaxError
std::regex: pub fn (re: Regex).matches_whole(s: String) bool
std::regex: pub fn (re: Regex).found_in(s: String) bool
std::regex: pub fn (re: Regex).whole_match(s: String) ?Match in s
std::regex: pub fn (re: Regex).first_match(s: String) ?Match in s
std::regex: pub fn (re: Regex).match_at(s: String, at: usize) ?Match in s
std::regex: pub iterator (re: Regex).all_matches(s: String) Match in s
std::regex: pub fn (re: Regex).whole_groups(s: String) ?Groups in s
std::regex: pub fn (re: Regex).first_groups(s: String) ?Groups in s
std::regex: pub fn (re: Regex).groups_at(s: String, at: usize) ?Groups in s
std::regex: pub iterator (re: Regex).all_groups(s: String) Groups in s
std::regex: pub iterator (re: Regex).split(s: String) String in s
std::regex: pub fn (re: Regex).replace_all(s: String, new: String) String
std::regex: pub fn (re: Regex).replace_all_with(s: String, write: fn(Groups, mut String)) String
std::regex: pub struct Match                    // pub text: String, start: usize, end: usize
std::regex: pub struct Groups                   // as Match, and every group's position
std::regex: pub fn (m: Groups).group(name: String) String in m
std::regex: pub fn (m: Groups).optional(name: String) ?String in m
std::regex: pub struct SyntaxError implements std::Error, std::Format    // pub at: usize, kind, text
std::regex: pub enum SyntaxErrorKind
std::regex: pub fn escape(text: String) String
```

- **A search's name says where its match lies**: `whole_` covers all of `s` (`^` and `$` implied), `first_` is the leftmost anywhere, `_at` starts at `at`, `all_` is every one, left to right and none overlapping. `matches_whole` and `found_in` are the yes-or-no forms. Why whole and part have different names: a validator that searches where it means the whole field is the classic regex bug, and `path::matches` already means the whole name; `matches` alone reads as "some part" to a Rust or Go reader. In the dry run 0 of 4 validators and 0 of 8 log scanners searched where they meant the whole, and 8 of 8 readers given a validator with one field searched caught it, no reader misread a name, and no writer guessed one wrong.
- **`match_at` and `groups_at` find a match that starts at `at`, and the pattern sees all of `s`**: `^` and `\A` still mean the start of `s`, and `\b` looks at the byte before `at`. A tokenizer is a loop of them. Why: all 8 lexer writers of the dry run looked for it and each found a workaround that costs something: 3 searched the slice `src[pos..]` anchored with `\A` (the pattern no longer sees what is before `pos`), 3 searched forward from `pos` and compared the match's start (a failed search scans the rest of the input, once per error), 2 put whitespace and comments into the same pattern so the matches tile the input and a gap is the error. Three readers doubted that the `\A`-slice form stays linear. There is no search forward from a position: `all_matches` walks every match, and `first_match(s[at..])` serves where nothing before `at` matters ([Alternatives](#alternatives-considered)).
- **A search that reads no group returns the small `Match`**; the `_groups` forms find the same match and then its groups, a second pass over the match alone ([The engines](#the-engines)).
- **`all_matches`, `all_groups` and `split` never loop on an empty match**: an empty match right after the previous match is skipped (Go's rule), so a pattern that can match the empty text still ends. `split` gives no empty piece for an empty match at the start. An empty text splits to one empty piece by any pattern, as `String.split` gives; Go's `Split` gives none for the empty pattern alone, a special case with no use.
- **`replace_all(s, new)` takes `new` as text: there is no template language.** `$1` and `${x}` in it are themselves. A template next to Kova's own interpolation goes wrong both ways: `"${month}/${day}"` with a local `month` in scope interpolates it without complaint, and Go's `$1x` means `${1x}`.
- **`replace_all_with(s, write)` builds each replacement from the match's groups**: `write` appends it to its `String` argument, and the text between matches is kept. An anonymous function changes nothing outside itself ([Generics](generics.md#function-values-and-callbacks)), so a replacement that also counts, or keeps any other state, is a loop, and the documentation of `replace_all_with` shows it:

  ```
  var out = String.new()
  var kept: usize = 0
  var replaced: usize = 0
  for m in call.all_groups(text) {
      out->append(text[kept..<m.start])
      out->append("move_from(${m.group("from")}, ${m.group("to")})")
      kept = m.end
      replaced += 1
  }
  out->append(text[kept..])
  ```

  In the dry run all 4 writers of a find-and-replace that reports its count wrote this loop, at about the length of the callback form.
- **`escape(text)` backslashes every byte the syntax gives a meaning**, under `(?x)` too, so the pattern matches `text` itself.

## Groups

- **A `Groups` is a view of the searched text that holds every group's position, and a group is read by its name**: `hit.group("hour")` is a `String in hit`. Reading a group against another text can't be written, and the read names what the group is. There is no read by number: a reader would count parentheses, and a group added in front renumbers every read after it. An unnamed `(…)` still captures and counts toward the limit below; `(?:…)` doesn't.
- **A group that can be missing from a match is read with `optional`**, a `?String in hit`, null when it took no part. A group can be missing when it is inside `?`, `*` or `{0,n}`, or on one side of a `|`. `group` panics when the pattern has no group of that name, or when the group can be missing, whether or not it took part in this match; `optional` panics when there is no such name. So a misspelt name or a group read the wrong way panics on the first match read, on every run, and the first test finds it.
- **A pattern has at most 32 capturing groups**; a 33rd is `TooManyGroups` where the pattern is made, whose fix is `(?:…)` for the groups not read. A struct that holds a view can hold neither an array nor a list it owns ([Memory](memory.md#returning-a-view)), so a `Groups` keeps its positions in fixed fields, and the cap bounds them. Why 32: Go and Rust source literals have at most 16 groups (99% have 6 or fewer, counted over 690 of them); only machine-made patterns pass it (rebar's three, with 35, 88 and 105). In the dry run no program had more than 7, and the 8 writers of a lexer with 35 token kinds, 4 of them without a cap, all wrote 4 to 6 groups and told keywords and operators apart by a `match` on the text.
- **A `Groups` carries a hash of each group's name beside its position**, because a `Groups` is returned as a view of the searched text alone and can't also view the `Regex` that holds the names. A read hashes the name and scans at most 32 entries.
- **Group names start with a letter or `_`**, so no name reads as a number, and a name used twice in one pattern is an error (Rust and PCRE refuse it; Go 1.26 accepts it).
- Why groups in a view of the input, and why names rather than handles found once: [Alternatives considered](#alternatives-considered), from the dry run.

## The syntax

RE2's, as Go parses it: `.`; classes `[abc]`, `[^a-z]`, `[[:alpha:]]`, `\pL`, `\p{Greek}`; `^ $ \A \z \b \B`; `* + ? {n} {n,} {n,m}`, each lazy with a `?` after it; `|`; `(x)`, `(?P<name>x)` and `(?<name>x)`, `(?:x)`; flags `(?i)`, `(?m)`, `(?s)`, `(?U)` and `(?x)`, for the rest of a group or as `(?i:x)`, and turned off with `-`. Escapes: `\a \f \t \n \r \v`, octal `\123`, `\x7F`, `\x{10FFFF}`, and a backslash before any punctuation character; the documentation lists every one, since a reader who missed `\r` in a shorter list took it for an error. Where Go's choice disagrees with the rest of `std`, `std` wins:

- **`\s` is Unicode White_Space**, the whitespace `trim` and `words` use. Go's `\s` is five ASCII characters and `ascii::is_space` six, which would make a third whitespace. `[[:space:]]` stays POSIX's ASCII six.
- **`\d`, `\w` and `\b` are ASCII**, agreeing with `T.parse`.
- **A broken UTF-8 sequence is one unit per maximal subpart**, `std::utf8`'s rule, so `.` and `utf8::count` agree; a negated class and `.` match such a unit, and the documentation says so (two readers guessed otherwise).
- **Verbose mode, `(?x)`**: White_Space outside a class is ignored, `#` to the end of the line is a comment, and a space is written `\x20` or `\ `; inside a class `#` is itself and bare whitespace is an error (`VerboseClassSpace`, fix `\x20`), because Rust and PCRE read it differently and neither reading is taken silently. `(?-x)` turns it off. With `r"""` a long pattern is lines that a diff shows one at a time. Go and RE2 have no verbose mode. In the dry run 18 of 24 writers wrote `\x20` in classes unsure what a space there would do: the documentation states the rule, not only the error's name.
- **Unicode classes and case folding are in from the start**, from tables generated from the Unicode Character Database (Unicode 15.0.0, Go 1.26's), private to `std::regex`; about 72 KB.
- **A Perl habit is an error with its position and a fix**: lookaround `(?=…)`, a backreference `\1`, a possessive `a++`, another language's `\u1234`. Go's "invalid or unsupported Perl syntax" names none.
- **A repeat with no minimum, `a{,5}`, is an error** (`RepeatWithoutMin`) whose fix names both readings: `{0,5}` for 0 to 5 repeats, `\{,5}` for the text. Python, Rust and PCRE2 read it as `{0,5}`, and Python reads `{,}` as `*`; Go reads either as the text, so a writer from those would get a pattern that silently matches something else. Other braces that start no repeat, `a{x}` or a lone `{`, are the text, as in Go.

## Limits

`Regex.compile` reads text from outside, and a program stops on memory exhaustion or a stack overflow, so every bound on a pattern is a `SyntaxError` (and a panic from `new`), never a crash. The parser is a stack machine that doesn't recurse on a pattern's nesting; what does recurse on the tree (factoring an alternation's common prefixes, the simplifier, the printer) is bounded by the nesting limit, and the worst pattern of 1 MiB takes under 5 MiB of stack in a development build and 2 MiB in a release build, inside Linux's default 8 MiB.

| Bound | Value | Kind |
|---|---|---|
| Pattern length | 1 MiB | `TooLong` |
| Nesting of groups and operators | 1,000 levels (Go's) | `TooDeep` |
| A repeat count, and the product of nested ones | 1,000 (Go's) | `RepeatSize` |
| Program size | 32 MiB: its instructions, 12 bytes each, so 2,796,202 at most, the bitsets of the classes its instructions take, and its alphabet; worked out from the tree as Go's parser does (a repeat multiplies), then checked as the program is made | `TooLarge` |
| Code points in the pattern's literals and range bounds in its classes, in all | 4,194,304 (16 MiB) | `TooLarge` |
| Capturing groups | 32 | `TooManyGroups` |
| A DFA | 4,096 states and 4 MB, and a cap on the work of building it | none: the pattern is searched without a DFA ([below](#the-engines)) |

## The engines

- **One alphabet of code-point classes.** A pattern compiles to a program over code points, as Go's does, and each code point maps to a class: two are in one class when the same instructions accept them and the pattern's assertions can't tell them apart. `\pL+` has two classes. ASCII maps through a 128-entry table. Every engine steps on classes, so case folding and range searches cost nothing during a search.
- **A DFA built whole when the pattern is made**: forward (where a match ends), over the reversed program (where it starts), and earliest (whether there is one), each within the budget in [Limits](#limits). It lives in the `Regex` and never changes, which is what lets a `Regex` be read-only. In a prototype, 99.9% of 690 source literals and 92.6% of rebar's 229 patterns fit, at 2 KB for half of them and 667 KB at most; fit is bimodal, about 1,000 states or more than 16,000.
- **Past the budget a pattern has no DFA and is searched by NFA simulation**, about 20 to 40 times slower: a cliff, stated in the documentation. Past it: 0.1% of source literals and 7.4% of rebar's patterns (dictionaries, a secret scanner's alternation, counted repetition after an unanchored start).
- **Groups come from a table one-pass engine run on the span the DFA found**, anchored at both ends, with the whole input in view for `^`, `\b` and `\B`; a pattern that isn't one-pass there gets its groups by NFA simulation over the span. 57% of source patterns with groups are one-pass on their span.
- **A literal prefix is found by the runtime's byte search.**
- **Measured on a prototype**: the line pattern above and the bot search, as hand-written Kova loops over generated tables, project to 8.0–8.2 CPU seconds for 10,000,000 lines, against 6.5–6.6 for Rust's regex and 64.9 recorded for Go's.

## Costs accepted

- **A cap of 32 capturing groups, and a `Groups` of about 0.5 KB by value.** A tokenizer written as one alternation with a group per token kind doesn't fit past 32 kinds. The size is copied wherever a `Groups` is returned.
- **A name is looked up at every read**, a hash and a scan, and a misspelt name panics at the first read of a match rather than where the pattern is made.
- **`hit.optional("agent") ?? "-"` doesn't compile yet**: `??` moves its left side, and a view can't be moved into a new value (`view-store`). The absent group's commonest use waits on `??` taking a view.
- **A habit of reading `group(1)` meets a type error**, whose fix must name the group. The dry run's writers never wrote one (0 of 24 drafts), so its recovery is unmeasured.
- **A cliff past the DFA budget**: such a pattern searches 20 to 40 times slower, and nothing warns where it is made.
- **Walking every match isn't linear in every case**: `.*[^A-Z]|[A-Z]` over a run of `A` is quadratic in every engine of this family (rebar's `quadratic` group; golang/go#11181). One search is.
- **A code-point program**: non-ASCII text costs a decode per character (24 cycles per non-ASCII character in the prototype, against Go's 15.5), a pattern naming many separate non-ASCII characters has many classes and wide DFA states, and no pattern can name a raw byte (`\xff` is U+00FF).
- **Making a pattern is slow**: 44–63 µs at the median in an untuned prototype, against Go's 3 µs; 105 ms for the slowest of rebar's that fits.
- **A pattern is checked when it is made, not when the program compiles**, though nearly every pattern is a literal: checking it earlier needs the compiler to run the pattern parser, and nothing runs at compile time ([Modules](modules.md)).
- **A program that uses `std::regex` carries two more notices**: Go's BSD-3-Clause for the translated front end and Unicode's licence for the tables.

## Alternatives considered

The dry run: 24 writers given only the API wrote a log scanner (its per-line function three calls below `main`, run in 4 tasks), a validator, a find-and-replace that swaps two groups and a lexer, under each group shape and each kind of group access; 8 readers reviewed 4 diffs each, with one bug planted per diff. Every program passed its hidden inputs.

| Idea | Why not |
|---|---|
| Groups in a value the caller owns and reuses, with no cap: `var caps = re.captures()`, `re.whole_match_into(line, mut caps)`, `caps.group(line, "host")`, as the PCRE2 API | It did no better: 12 of 12 programs passed in each shape, and neither shape caused a compile error or a panic. Its price showed in every program: all 4 log scanners took a `mut` captures parameter on the per-line function, and 48 reads passed the text again. A read against another text compiles and panics; none of its 12 writers wrote one, and 4 of 4 readers caught one planted, each by the documented panic. The cap it avoids never bit (7 groups at most) |
| Change the language first: a struct holding a view may own a list, or a view may have two sources | Dissolves the cap and the name hashes. Views in structs are deferred ([Memory](memory.md#not-yet)); this would be a reason to bring them |
| Handles: a group found once by name where the pattern is made, `let hour = re.group("hour")`, read as `hit.group(hour)` | A wrong name would panic where the pattern is made, but in the dry run names writers made no such mistake (0 of 12). Handle writers carried 31 handle fields and 40 `let`s that names writers didn't, and 4 of 12 hit a compile error building the struct that holds a pattern and its handles (the pattern moves into it before its handles are found); 2 more arranged around it before compiling |
| Read a group by number, `hit.group(1)` | A number says nothing at the read and shifts when a group is added in front |
| A search forward from a position, `first_match_at(s, at)`, beside `match_at` | Two names a word apart with different anchoring. In the dry run its 5 uses, all in the shape without a cap, stood in for `match_at` (3 lexers) or for walking every match with its groups (2) |
| A count from `replace_all_with`, or a state argument passed to its function | The loop is as short (4 of 4 writers), and a state argument is a second shape of callback |
| A replacement template, `$1` or `${name}` | Kova's own interpolation already writes text from values; a second one inside strings means `${…}` reads differently by function |
| One `matches` for some part or all | The unanchored validator stays the easy mistake, and `path::matches` already means the whole |
| A cache or pool inside `Regex`, or a `mut Regex` | Lock contention when tasks share one (both Go and Rust changed theirs); a `mut` pattern shared by tasks needs a copy per task |
| Vendoring PCRE2, RE2 or Rust's regex | [Above](#a-pattern-and-a-regex) |
| Perl syntax: backreferences, lookaround | Ties `std` to a backtracker and gives up the linear bound; the syntax is the lasting choice, the engine isn't |
| A lazy DFA in the first version, built as the input needs it | Its states change during a search and want to outlive it: a lock inside the `Regex`, or a per-task value every search is given |
| A program over bytes, as RE2 and Rust | Go's front end and compiler are over code points and carry over as they are; neither choice changes the syntax or the API |

### Not yet

- **Patterns past the DFA budget**: a literal prefilter with the anchored DFAs, which fit for the patterns measured past it; then a lazy DFA only if that falls short.
- **A bounded backtracker** for groups of patterns that aren't one-pass, if NFA simulation is too slow there.
- **A byte-based back end, wider literal search, a Latin-1 mode**, from measurements on non-ASCII text.
- **A group's offsets.** No program in the dry run needed them (6 writers looked, 0 needed).
- **Checking a constant pattern while compiling**, if the compiler ever runs code.
- **Sets of patterns, matching a stream, leftmost-longest matching** in the API.

## Open questions

### Question: Does a match say which alternative took part?

A lexer writes one alternation with a group per class of token, then asks which group took part:

```
if hit.optional("float") != null { … } else if hit.optional("int") != null { … } else if …
```

- **A: no** (recommended) — read each group with `optional`.
  + one way to ask whether a group took part; nothing new  − a chain of 4 to 6 tests per token
- **B: `hit.first_taken(names: []String) ?String`** — the first of `names` that took part.
  + one line  − a second way to ask what `optional` answers

Why A: 7 of the 8 lexer writers asked for it, and all of them wrote the chain without an error.
Confidence: medium; a tokenizer with many more groups would change it.
Easiest to reverse: A.
