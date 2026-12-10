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
  var out: String = ""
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
- **A `Groups` carries a key of each group's name beside its position**, because a `Groups` is returned as a view of the searched text alone and can't also view the `Regex` that holds the names. A name of up to 8 bytes is its own key (7 bits a byte and its length); a longer one's key is its first 4 bytes and a 35-bit hash of the whole. A read makes the name's key and compares it with at most 32. The key holds enough of each name for the panic on a name the pattern hasn't to list the names it has (`no group named \`hots\`; the pattern's groups are \`host\`, \`hour\`, \`user…\``), as a hash alone couldn't; of the group names in the dry run's programs none was longer than 8 bytes. Two names of one pattern with one key, long names that share their first 4 bytes and their hash (a chance of 1 in 2^35 for such a pair), are refused where the pattern is made (`NameClash`), so no read finds the wrong one of them; a misspelt long name finds another group only where its key is that group's, by the same chance, and else panics.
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
| A match read with its groups | under 4 GiB: a `Groups` counts its groups' positions from the match's start in 32 bits | a panic |
| A DFA, each of the three | 4,096 states; 4 MB, its transitions and what building it holds (the states' instruction lists, the reversed program, an entry per instruction); 8,388,608 steps of building it | none: the searches it serves backtrack, or run NFA simulation ([below](#the-engines)) |
| The backtracker's set of tried steps, in one search | 262,144 bits (32 KB, Go's): a bit for each byte of the text searched, and one more, for each instruction where two threads can meet | none: that search runs NFA simulation |

## The engines

- **One alphabet of code-point classes.** A pattern compiles to a program over code points, as Go's does, and each code point maps to a class: two are in one class when the same instructions accept them and the pattern's assertions can't tell them apart. `\pL+` has two classes. ASCII maps through a 128-entry table, the rest of U+0080..U+FFFF through a table of blocks of 64 code points (a block all of one class is stored once for its class), and the code points above it by a search of the classes' ranges. Every engine steps on classes, so case folding and range searches cost nothing during a search.
- **A DFA built whole when the pattern is made**: forward, leftmost-first (where a match ends), over the reversed program, leftmost-longest (where the match that ends there starts), and earliest (whether there is one, stopping at the first match), each within the budget in [Limits](#limits). They live in the `Regex` and never change, which is what lets a `Regex` be read-only. `found_in` runs the earliest DFA; `first_match`, `all_matches`, `split` and `replace_all` the forward one, then the reverse one back from the end it found; `match_at` the forward one alone, anchored; `matches_whole` and `whole_match` the reverse one alone, from the end of the text, asking whether a match starts at 0, so a whole match needs no fourth DFA. Each DFA steps on classes; a state's next state is one table read, and a state entered just after a match is numbered below the rest, so the loop tests one bound per character.
- **A state holds the instructions its threads go on from, in order of priority, and their empty steps run once the next character is known**, as in NFA simulation, so `\b`, `^` and `$` see the same context in both engines and the DFA agrees with NFA simulation on every pattern. With the instructions the state holds what its assertions can tell of the character before it (a word character, a line feed, the start of the text), whether a match ended just before it, and whether the unanchored start is still being tried. RE2's DFA runs the empty steps it can before the next character and reruns those an assertion held back, which can reorder threads: on `(?:\b|a)+` over `aa_aaaa` such a DFA matches `aa`, where Go's `regexp` and `std::regex` match the empty text at 0, the first alternative's empty match taking priority. Threads that meet past steps that go one way whatever the context are one thread, a thread that matches whatever comes cuts those after it, and in the earliest DFA it ends the search; with these the state counts are within a few percent of a prototype built RE2's way (2,029 DFAs compared, 5 past 10%, none crossing the budget).
- **The budget counts work as well as states and bytes**, as RE2 charges its states' instruction lists to its memory budget: at the cliff it is time to build that binds, not memory. A step of building is an instruction reached while following a state's empty steps, a thread tried on a class, or an instruction of a state looked up, about 2.5 to 5 ns each. 8,388,608 steps (about 25 to 40 ms per DFA) is the knee: every DFA of rebar's and of 690 source literals that fits 4,096 states fits it, the largest at 5.8 million (rebar's date pattern, reversed), while a pattern past the budget gives up in about 100 ms at most for all three DFAs, where a states budget alone took 30 ms to 21 s in the prototype. The cap is checked at each class a state steps on, not once a state: one state of 40,000 threads over 20,000 classes is 800 million steps by itself (3.6 seconds when checked once a state). A cap shared by the three DFAs would save at most two thirds of that 100 ms, and would let the order they are built in decide which of them a pattern gets: the reverse DFA of `a.{20}b` fits, its forward one doesn't.
- **Past the budget a search backtracks over a short text, else runs NFA simulation**, about 20 to 40 times slower than the DFA: a cliff, stated in the documentation. Each DFA is built or not on its own, and a search uses the DFAs it needs where all of them are built. Fit: 212 of the 227 rebar and regex-logs patterns that compile have all three (93.4%), and 689 of 690 source literals (99.9%), as the prototype found. Past it: dictionaries, a secret scanner's alternation, counted repetition after an unanchored start (`X.{n}Y`), one URL pattern.
- **Groups come from a table one-pass engine**, RE2's design: where at each character at most one thread can go on, a table by node and class gives the next node, the assertions on the way to it and the groups that start or end before the character, one read a character as in a DFA. It runs anchored at both ends, with the whole input in view for `^`, `\b` and `\B`: on the span a DFA found, and alone for `whole_groups`, which then needs no DFA. RE2 takes one-pass patterns of up to 4 groups, packing an action in 32 bits; this table takes any number. Of 418 rebar and source patterns with groups, 237 (57%) are one-pass; the regex-logs line pattern's table has 76 nodes and takes 22 KB.
- **The groups of a pattern that isn't one-pass come from Go's bounded backtracker**, on the same span, anchored at both ends with the whole input in view: it follows one thread at a time, depth first in order of priority, so the first match it reaches is the leftmost-first one, and marks each step it has tried (an instruction at a position) in a bitset made for that search, so it never tries one twice and stays linear. Go runs it where its program has at most 500 instructions and the bitset, a bit per instruction and position, fits 256 Ki bits; past it, NFA simulation, as here. Three changes to Go's make it several times faster, each removing work rather than speeding it: the bitset has a row only for the instructions two threads can reach by different ways (a loop's head, where an alternation's sides join), since one reached by one way alone is reached at a position at most once, which leaves 1 row in 6 at the median and makes most steps test nothing; at a choice, a way whose first character can't be the next one isn't tried, where Go's tries it and comes back; and a loop of one character, `[^ ]+` or `.*?`, runs in place, a character a turn, rather than through its choice at each character. Of 180 rebar and source patterns with groups that aren't one-pass, 179 have a bitset that fits a match of 10,000 characters, against 88 by Go's rule. It also runs the searches of a pattern without DFAs over a short text, where it is 2 to 5 times faster than NFA simulation on log lines.
- **A literal prefix is found by the runtime's byte search**, and the forward and earliest DFAs skip the same way: where their unanchored start, one state whatever comes before it, is left only on 1 to 3 ASCII bytes (a literal prefix's first, both cases of `(?i)a`, the first bytes of `ab|cd`), a search jumps from it to the next of those bytes, since every other character, non-ASCII and broken UTF-8 included, leads back to it; `(?i)k` doesn't skip, as `k` folds to the Kelvin sign.
- **Measured**: on regex-logs' lines, `matches_whole` of the line pattern takes 0.51 µs a line (220 bytes; 10,700 instructions) by the reverse DFA, against 9.1 to 9.9 µs by NFA simulation; `found_in` of `(?i)bot|crawler|spider` 0.16 µs on ASCII agent strings (79 bytes) and 0.22 µs on strings with 18% non-ASCII characters, against 3.7 and 3.9. Hand-written loops over generated tables in a prototype took 0.12 to 0.17 µs for the bot search and project to 8.0–8.2 CPU seconds for 10,000,000 lines of both pieces, against 6.5–6.6 for Rust's regex and 64.9 recorded for Go's. The DFA loops spend 37 (bot) to 49 (line) instructions a byte where the prototype's spent 23 with constant tables and 34 with tables as slices: of the 43 the reverse loop runs per ASCII byte, about 17 reload or store the headers of the text and the tables, which can't change during the loop, and 9 check indexes and overflows the compiler could prove safe. Both are compiler work, not the engine's, and every loop over a slice pays them. The whole regex-logs program (10,000,000 lines, the line pattern's `whole_groups` and five group reads a line, then `found_in` of the bot pattern on the agent) takes 13.6 to 14.5 CPU seconds on one worker, where Rust's regex took 8.8 to 10.2 on the same host in the same hour (6.9 recorded on a quieter one): 1.40 to 1.54 times. A line costs about 4,800 cycles: the one-pass table about a third, and copies of the `Groups` (about 0.5 KB, copied whole at calls and returns) and the name lookups about another third, much of it compiler work again. Around the table, a match copies a table its pattern holds, with the keys of its names, and sets the spans of its own groups alone; an assertion of the text's start or end is a test of the position, and a line's or a word's edge reads the bytes beside it, with no character decoded; and a name's key shifts the bits made so far, testing for ASCII once. Against filling all 32 groups and their keys per match, decoding the character before the end for `\z`, and a key a byte at a time, these took a line from 19,200 to 17,200 instructions and from 4,550 to 3,890 cycles on one worker (Rust's regex: 10,200 and 3,060), and from 7,670 to 6,890 cycles with 12 workers (Rust's: 4,630). With 12 workers sharing one `Regex` it takes 18.5 CPU seconds, Rust's 10.5. Wrapping PCRE2 without its JIT took 40.7. Groups of a pattern that isn't one-pass, rebar's `11-unstructured-to-json/extract` (log lines read whole with five groups, a lazy `(.*?)` and a starred group of bracketed fields): 70.6 MB/s, where Go's `regexp` read 52.4 on the same host in the same hour (1.35 times), Rust's regex 81.9 in an earlier run, and NFA simulation over the span 8.85; the backtracker takes 2.4 steps a character there.

## Costs accepted

- **A cap of 32 capturing groups, and a `Groups` of about 0.5 KB by value.** A tokenizer written as one alternation with a group per token kind doesn't fit past 32 kinds. The size is copied wherever a `Groups` is returned.
- **A name is looked up at every read**, its key made and compared with each group's, and a misspelt name panics at the first read of a match rather than where the pattern is made.
- **`hit.optional("agent") ?? "-"` doesn't compile yet**: `??` moves its left side, and a view can't be moved into a new value (`view-store`). The absent group's commonest use waits on `??` taking a view.
- **A habit of reading `group(1)` meets a type error**, whose fix must name the group. The dry run's writers never wrote one (0 of 24 drafts), so its recovery is unmeasured.
- **A cliff past the DFA budget**: such a pattern searches 20 to 40 times slower, and nothing warns where it is made.
- **Walking every match isn't linear in every case**: `.*[^A-Z]|[A-Z]` over a run of `A` is quadratic in every engine of this family (rebar's `quadratic` group; golang/go#11181). One search is.
- **A code-point program**: non-ASCII text costs a decode per character, done inline for characters of two and three bytes: on rebar's DFA rows over Cyrillic and Chinese text 9 to 16 cycles a byte (Rust's regex, a byte DFA: 0.3 to 8), about 1.6 times an ASCII byte of the same pattern shape (`letters-ru` against `letters-en`), where Rust's costs 1.1 times. The class table takes 2 KB a pattern and 128 bytes a block stored: a `Regex` of `\pL+` takes 40 KB, 18 KB without it. A pattern naming many separate non-ASCII characters has many classes and wide DFA states, and no pattern can name a raw byte (`\xff` is U+00FF).
- **Making a pattern is slow**: 27 µs at the median over rebar's patterns and source literals (8 to 10 µs of it the program, the rest the three DFAs), 150 µs at the 90th percentile, against Go's 3 µs; the regex-logs line pattern 230 µs, the bot pattern 45 µs; 25 ms for the slowest of rebar's that fits (its date pattern), and up to 100 ms building DFAs for a pattern past the budget before giving up.
- **A `Regex` can take 12 MB**: three DFAs of up to 4 MB each, though most take a few KB (the regex-logs line pattern's 22.5 KB, the bot pattern's 3.7 KB); one of 1,000 classes and 1,000 states is 4 MB. Building a DFA holds its table twice for a moment, as its states are renumbered: 21 MB at the peak for a pattern whose DFAs take 8 MB.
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
