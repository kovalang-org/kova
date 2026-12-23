---
id: regular-expressions
title: Regular Expressions
section: recipes
summary: std::regex: make a pattern once, whole or part matches, groups read by name or number, every match, replacing with groups, a tokenizer, and what a search costs
aliases: [group by number, numbered group, group offsets, SubexpNames, capture_names, regex, regexp, regular expression, pattern, re, match, capture, captures, group, named group, findall, sub, gsub, replace, re2, pcre]
section_aliases:
  groups: ["regular-expressions#captures", "regular-expressions#named-groups"]
  replacing: ["regular-expressions#sub", "regular-expressions#replace"]
---

# Regular Expressions

- [Making a Pattern](#making-a-pattern): Make each pattern once, `Regex.new(r"…")`, and pass it down; `Regex.compile` for text met at run time.
- [Whole or Part](#whole-or-part): `matches_whole` and `whole_…` cover all of the text; `found_in`, `first_…` and `all_…` find a part.
- [Groups](#groups): Read a group by name, `hit.group("hour")`; `optional` for one that can be missing; `numbered` for a pattern met at run time.
- [Replacing](#replacing): `replace_all` puts in text as it is; `replace_all_with` builds each replacement from the groups.
- [A Tokenizer](#a-tokenizer): A loop of `match_at` or `groups_at`, each starting where the last match ended.
- [Costs](#costs): Making a pattern costs far more than a search; a few patterns are searched much more slowly.

`std::regex` reads RE2's syntax, as Go's `regexp` does, and a search takes time linear in its text for every pattern: there are no backreferences and no lookaround. Matching is leftmost-first, as in Go, Rust, Python and Perl. Offsets are bytes. `kova doc std::regex` lists the syntax, with `\s` as Unicode's White_Space and verbose mode, `(?x)`. `\w` and `\b` read Unicode's word characters, letters, marks and digits of every script, as Rust's and Perl's do: Go's are ASCII's, which `(?-u)` gives, for protocol text. `\d` is ASCII's `0`–`9`, the digits `T.parse` reads: Python's `\d` is a digit of any script, which is `\p{Nd}` here. `(?i)` folds one character to one, so `(?i)straße` doesn't match `STRASSE`; `unicode::equal_ignore_case` compares the two equal.

## Making a Pattern

- Write a pattern raw, `r"\d+\.\d+"`, so its backslashes are its own; over lines with `r"""` and `(?x)`, where whitespace is ignored, `#` starts a comment and a space is `\x20`.
- `Regex.new(pattern)` is for a pattern written in the source: a bad one panics where it is made, naming the byte and the fix. `Regex.compile(pattern)` returns `Regex!SyntaxError` for text met at run time.
- A `Regex` never changes once made and holds no cache: share it between functions and tasks as any value read. Make it once, where the program starts or where a value that holds it is made, never once per line.

```kova
import std::regex
import std::testing

struct Patterns {
    version: regex::Regex,
}

fn Patterns.new() Patterns {
    let version: regex::Regex = regex::Regex.new(r"""
        (?x)
        v? (?P<major> \d+ ) \. (?P<minor> \d+ )     # v1.2
        (?: \. (?P<patch> \d+ ) )?                  # .3, maybe
        """)
    return Patterns{ version: own version }
}

test "a pattern made once, a bad one met at run time" {
    let p: Patterns = Patterns.new()
    testing::expect(p.version.matches_whole("v1.20.3"))
    let bad: regex::Regex!regex::SyntaxError = regex::Regex.compile("a(b")
    testing::expect(bad.error != null)
}
```

## Whole or Part

| Call | Gives |
|---|---|
| `re.matches_whole(s)` | whether the pattern matches all of `s` |
| `re.found_in(s)` | whether it matches some part of `s` |
| `re.whole_match(s)`, `re.first_match(s)` | `?Match`: the match of all of `s`, the leftmost |
| `re.match_at(s, at)` | `?Match` that starts at byte `at`, the pattern seeing all of `s` |
| `for m in re.all_matches(s)` | every match, left to right, none overlapping |
| `for piece in re.split(s)` | the text between matches |

A `Match` is a view of the searched text: `m.text`, `m.start`, `m.end`. A validator wants the whole: `found_in` on `"v1.2x"` is true where `matches_whole` is false.

```kova
import std::regex
import std::testing

test "whole and part" {
    let number: regex::Regex = regex::Regex.new(r"\d+")
    testing::expect(!number.matches_whole("v12"))
    testing::expect(number.found_in("v12"))
    testing::expect(number.first_match("v12, 7") == regex::Match{ text: "12", start: 1, end: 3 })
    var found: List<String> = List<String>.new()
    for m in number.all_matches("1 22 333") {
        found->push(m.text.clone())
    }
    testing::expect(found.join(",") == "1,22,333")
}
```

## Groups

- `whole_groups`, `first_groups`, `groups_at` and `all_groups` find what `whole_match`, `first_match`, `match_at` and `all_matches` find, as a `Groups`: a view of the text that also holds each group's position.
- A group is read by its name: `hit.group("major")` is a `String` view. A group that can be missing from a match (inside `?`, `*` or `{0,n}`, or on one side of `|`) is read with `hit.optional("patch")`, a `?String`, null where it took no part.
- A group inside a repeat holds the last repeat it took part in, as in Go and Python: `(?:(?P<w>\w+),?)+` over `x,yy,zzz` reads `zzz`. For every one, loop over `all_groups` of the group's own pattern.
- A name the pattern hasn't panics, naming the groups it has; so does `group` of a group that can be missing, whether or not it took part. The first test that reads a match finds either. Name the groups you read, `(?P<name>…)` or `(?<name>…)`.
- For a pattern met at run time, whose names the program can't know, `hit.numbered(g)` is group `g` as a `?Match`: its text, `start` and `end` in the searched text, null where it took no part (an empty match is not null). Groups count from 1 in the order of their opening parentheses, named or not, and 0 is the whole match, as in Go, Rust and Python. `re.group_names()` gives each group's name at its number, null for one without and for 0, so its length is one more than the count of groups. A number the pattern hasn't panics: test one a user typed, as in `$1`, with `n < re.group_names().len()` first.
- A pattern has at most 32 capturing groups (`TooManyGroups`): write a group you don't read as `(?:…)`, which doesn't capture. A `Groups` is about half a kilobyte; a search that reads no group is cheaper with the `Match` forms.

```kova
import std::regex
import std::testing

test "groups by name" {
    let version: regex::Regex = regex::Regex.new(
        r"v?(?P<major>\d+)\.(?P<minor>\d+)(?:\.(?P<patch>\d+))?",
    )
    let hit: ?regex::Groups = version.whole_groups("v1.20")
    if hit == null {
        panic("not a version")
    }
    testing::expect(hit.group("major") == "1")
    testing::expect(hit.group("minor") == "20")
    let patch: ?String = hit.optional("patch")
    testing::expect(patch == null)
    var majors: List<String> = List<String>.new()
    for m in version.all_groups("1.2 and v3.4.5") {
        majors->push(m.group("major").clone())
    }
    testing::expect(majors.join(",") == "1,3")
}

test "the groups of a pattern met at run time, by number" {
    let given: regex::Regex = try regex::Regex.compile(r"(\w+)=(?<value>\d+)?")
    var found: List<String> = List<String>.new()
    let names: []?String = given.group_names()
    for m in given.all_groups("a=1, b=") {
        for g in 1..<names.len() {
            let part: ?regex::Match = m.numbered(g)
            if part == null {
                found->push("${names[g] ?? "-"} none")
            } else {
                found->push("${names[g] ?? "-"} ${part.start}..${part.end}")
            }
        }
    }
    testing::expect(found.join(", ") == "- 0..1, value 2..3, - 5..6, value none")
}
```

## Replacing

- `re.replace_all(s, new)` puts `new` in place of each match, as text: `$1` and `${x}` in it are themselves.
- `re.replace_all_with(s, write)` calls `write` with each match's groups and a `String` to append the replacement to; the text between matches is kept.
- An anonymous function changes nothing outside itself, so a replacement that also counts, or keeps other state, is a loop over `all_groups` that copies the text between matches.

```kova
import std::regex
import std::testing

test "replacements from groups, and a count" {
    let date: regex::Regex = regex::Regex.new(r"(?P<d>\d{2})/(?P<m>\d{2})/(?P<y>\d{4})")
    let text: String = "from 01/02/2026 to 03/04/2026"
    let iso: String = date.replace_all_with(text, fn(m: regex::Groups, out: mut String) {
        out->append("${m.group("y")}-${m.group("m")}-${m.group("d")}")
    })
    testing::expect(iso == "from 2026-02-01 to 2026-04-03")
    testing::expect(date.replace_all(text, "<date>") == "from <date> to <date>")

    var out: String = ""
    var kept: usize = 0
    var replaced: usize = 0
    for m in date.all_groups(text) {
        out->append(text[kept..<m.start])
        out->append("${m.group("y")}-${m.group("m")}-${m.group("d")}")
        kept = m.end
        replaced += 1
    }
    out->append(text[kept..])
    testing::expect(out == iso)
    testing::expect(replaced == 2)
}
```

## A Tokenizer

`match_at(s, at)` and `groups_at(s, at)` find a match that starts at `at`, and the pattern sees all of `s`: `^` and `\A` still mean the start of `s`, and `\b` looks at the byte before `at`. A tokenizer is a loop of them, one pattern with a group per kind of token, each search starting where the last match ended.

```kova
import std::regex
import std::testing

test "a tokenizer" {
    let token: regex::Regex = regex::Regex.new(
        r"(?P<num>\d+)|(?P<name>[a-z]+)|(?P<op>[-+*/()])|\x20+",
    )
    let src: String = "(x1 + 42)*y"
    var kinds: List<String> = List<String>.new()
    var at: usize = 0
    for at < src.len() {
        let m: ?regex::Groups = token.groups_at(src, at)
        if m == null {
            panic("no token at ${at}")
        }
        if m.optional("num") != null {
            kinds->push("num")
        } else if m.optional("name") != null {
            kinds->push("name")
        } else if m.optional("op") != null {
            kinds->push("op")
        }
        at = m.end
    }
    testing::expect(kinds.join(" ") == "op name num op num op op name")
}
```

## Costs

- Making a pattern parses it and builds its DFAs: tens of microseconds for a short pattern, up to tens of milliseconds for a long one, against well under a microsecond for a search of a short line. Make it once.
- A search reads its text a character at a time through a DFA. A pattern whose DFA would pass its budget (4 MB, and 4096 states or a cap on the time to build it, both up to 8 times that for a long pattern) has none, and its searches run some 20 to 40 times slower: mostly long alternations of words, and counted repeats after a start that can be anywhere, as `a.{20}b` searched for in a text.
- Groups cost a second pass over the match alone: a table read per character where at each character one path can go on (`(\d+)-(\d+)`, most patterns written by hand), else a slower simulation of the pattern (`(.*) (.*)`).
- One search is linear in its text, but walking every match isn't always: `.*[^A-Z]|[A-Z]` over a run of `A` takes time quadratic in its length.
