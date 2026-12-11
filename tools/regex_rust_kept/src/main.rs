//! Writes what Rust's `regex` answers for the syntax `std::regex` reads otherwise than Go and
//! Rust has: `\s` and `\S` as Unicode's White_Space, verbose mode, `(?x)`, `\w`, `\W`, `\b` and
//! `\B` by Unicode's word characters, and `(?-u)`, which makes them, `\s` and `(?i)` ASCII's. The
//! records are those of `regex_go_diff.go` with three fields, `f` (the leftmost-first match and its
//! groups), `w` (the match of the whole text) and `a` (every match with its groups). The patterns
//! keep to what both read alike: no `\d` outside `(?-u)` (Unicode's in Rust, ASCII's in
//! `std::regex`), in verbose mode no space or `#` inside a class (read otherwise by each), and
//! under `(?-u)` nothing that matches a byte alone in Rust (`.`, a negated class). The texts keep
//! to characters Unicode assigned by 16.0.0, which both crates' tables agree on.
use regex::Regex;

const PATTERNS: &[&str] = &[
    r"\s",
    r"\S",
    r"\s+",
    r"\S+",
    r"[\s]",
    r"[^\s]",
    r"[\S]",
    r"[^\S]",
    r"a\sb",
    r"(\S+)\s+(\S+)",
    r"^\s*(\S*)\s*$",
    r"[\sa]+",
    r"[^\sa]+",
    r"[\s\S]",
    r"(?i)\s",
    r"(?m)^\s*$",
    "(?x) a b c",
    "(?x) a # comment\n b",
    r"(?x) a \  b",
    r"(?x) a \x20 b",
    "(?x)\ta\tb\n",
    "(?x) ( a | b ) +",
    "(?x) (?P<word> [a-z]+ ) \\x20 (?P<num> [0-9]+ )",
    "(?x: a b ) c d",
    "a (?x: b c ) d",
    "(?x) a (?-x: b c) d",
    "(?x) a (?-x) b c",
    "(?x) [a-c] + [\\#] x",
    "(?x) \\# a",
    "(?x) a{ 2 }",
    "(?x) a{2,3}",
    "(?x) \\s + x",
    "(?x)\u{3000}a\u{a0}b\u{2028}",
    "(?x) a # comment with \\s and ( and [\n (b)",
    "(?xi) A B",
    "(?x) ^ a $",
    r"\w+",
    r"\W+",
    r"\b",
    r"\B",
    r"\b\w+\b",
    r"\w\b",
    r"\b\w",
    r"\B\w+",
    r"(\w+)\s+(\w+)",
    r"[\w-]+",
    r"[^\w\s]+",
    r"(?i)\w+",
    r"(?i)k+",
    r"(?-u:\w)+",
    r"(?-u:\b)\w+",
    r"(?-u:\b)",
    r"(?-u:\B)",
    r"\b(?-u:\w+)\b",
    r"(?-u:\d)+",
    r"(?-u:\s)+",
    r"(?i-u)k+",
    r"(?i-u)s",
    r"(?i-u)é",
    r"(?i-u:ab)c",
    r"(?-u)\w(?u:\w)",
];

const TEXTS: &[&str] = &[
    "",
    " ",
    "a b",
    "ab",
    "abc",
    "a\tb",
    "a\u{a0}b",
    "a\u{2028}b",
    "\u{3000}x\u{3000}",
    "\u{85}\u{1680}\u{2000}\u{200a}\u{202f}\u{205f}",
    "\u{200b}\u{feff}",
    "\x0b\x0c\r\n",
    " \t word 123 \n",
    "aab",
    "ababab",
    "aaa#x",
    "#a",
    "a b c d",
    "abcd",
    "acd",
    "AB",
    "ab 42",
    "x  \u{2003} x",
    "héllo wörld",
    "日本語 テキスト",
    "e\u{301}x e",
    "a\u{200d}b a\u{200c}c",
    "\u{663}\u{664} 45",
    "naïve_café",
    "Kk\u{212a} Ss\u{17f}",
    "x_y-z",
    "ΣΑΣ σας",
    "AB ab Éé",
];

fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            '\r' => out.push_str("\\r"),
            ' '..='~' => out.push(c),
            c if (c as u32) < 0x80 => out.push_str(&format!("\\x{:02x}", c as u32)),
            c if (c as u32) < 0x10000 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push_str(&format!("\\U{:08x}", c as u32)),
        }
    }
    out.push('"');
    out
}

fn groups(re: &Regex, t: &str) -> String {
    match re.captures(t) {
        None => "-".to_string(),
        Some(c) => written(&c),
    }
}

fn written(c: &regex::Captures) -> String {
    (0..c.len())
        .map(|i| match c.get(i) {
            Some(m) => format!("{}-{}", m.start(), m.end()),
            None => "-".to_string(),
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn main() {
    for p in PATTERNS {
        let re = Regex::new(p).unwrap_or_else(|e| panic!("{p:?}: {e}"));
        let whole = Regex::new(&format!(r"\A(?:{p})\z")).unwrap();
        println!("p {}", quote(p));
        for t in TEXTS {
            let all: Vec<String> = re.captures_iter(t).map(|c| written(&c)).collect();
            println!("t {}\tf={}\tw={}\ta={}", quote(t), groups(&re, t), groups(&whole, t), all.join(";"));
        }
    }
}
