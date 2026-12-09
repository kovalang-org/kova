//! Parses, edits and validates tasks: ape/tasks/T12-slug.md (SPEC.md "Task file").

use std::collections::HashMap;
use std::fmt::Write as _;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};

#[cfg(test)]
mod task_test;

/// KEYS are the known header keys, in the order ape writes them.
pub const KEYS: [&str; 7] = ["kind", "pri", "status", "area", "excl", "needs", "from"];

pub const KINDS: [&str; 5] = ["bug", "feat", "spike", "chore", "owner"];
pub const STATUSES: [&str; 4] = ["new", "triage", "ready", "blocked"];

/// Field is one header line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Field {
    pub key: String,
    pub value: String,
}

impl Field {
    pub fn new(key: &str, value: &str) -> Field {
        Field {
            key: key.to_string(),
            value: value.to_string(),
        }
    }
}

/// Task is one tasks/T12-slug.md file.
#[derive(Debug, Clone, Default)]
pub struct Task {
    pub num: u64,
    pub slug: String,
    /// absolute
    pub path: PathBuf,
    /// in file order
    pub header: Vec<Field>,
    pub title: String,
    /// first non-empty line after "## Ask"; "" if none
    pub ask: String,
    /// everything after the header's closing "---\n", byte for byte
    pub body: Vec<u8>,
    /// err is why a well-named file failed to parse. Such a task has num, slug and path, title "(unreadable)", no
    /// header and no body; bytes returns the file as read, and check reports nothing (load's Problem does).
    pub err: Option<String>,

    /// raw holds each parsed header line as written, by key. bytes reuses a line whose value is unchanged, so a
    /// hand-formatted line ("kind:bug") survives an edit to another key.
    raw: HashMap<String, RawLine>,
    /// cr: the opening line ends in CRLF, so a header line ape adds ends the same way.
    cr: bool,
    /// close_cr: the closing line ends in CRLF.
    close_cr: bool,
    /// unterminated: the file ended at the closing "---" with no newline.
    unterminated: bool,
    /// orig is an unreadable task's file, for bytes.
    orig: Vec<u8>,
}

#[derive(Debug, Clone)]
struct RawLine {
    value: String,
    line: Vec<u8>,
}

/// Problem is a validation finding, shown in the board's CHECK section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Problem {
    /// 0 if the file name has no number
    pub num: u64,
    /// base name
    pub file: String,
    pub msg: String,
}

/// id returns a task's ID: "T12". It names the task everywhere: prose, needs, the board, commits, its file
/// (file_name), its branch and worktree.
pub fn id(num: u64) -> String {
    format!("T{num}")
}

/// parse_id parses a task ID as typed: "T12", "t12" or a bare "12" (leading zeros allowed). None for anything else,
/// for 0, and above i64::MAX (the original's limit: Go's int).
pub fn parse_id(s: &str) -> Option<u64> {
    let digits = s.strip_prefix(['T', 't']).unwrap_or(s);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let n: i64 = digits.parse().ok()?;
    u64::try_from(n).ok().filter(|&n| n > 0)
}

/// file_name returns "T12-slug.md".
pub fn file_name(num: u64, slug: &str) -> String {
    format!("{}-{slug}.md", id(num))
}

/// parse_name splits "T12-slug.md" into its number and slug; None for any other name. Only the canonical spelling
/// is accepted (parse_name(file_name(n, s)) round-trips): "T012-x.md" and "12-x.md" are not tasks, so a number names
/// one file. Number 0 is rejected (Problem.num uses 0 for "no number").
pub fn parse_name(base: &str) -> Option<(u64, &str)> {
    let stem = base.strip_suffix(".md")?;
    let (id, slug) = stem.split_once('-')?;
    if !valid_slug(slug) {
        return None;
    }
    let num = parse_id(id)?;
    (file_name(num, slug) == base).then_some((num, slug))
}

/// valid_slug reports whether s is [a-z0-9]+(-[a-z0-9]+)*.
pub fn valid_slug(s: &str) -> bool {
    s.split('-').all(|part| {
        !part.is_empty()
            && part
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

const DELIM: &[u8] = b"---";

/// UNREADABLE is the title of a task whose file doesn't parse (Task.err).
pub const UNREADABLE: &str = "(unreadable)";

/// parse parses a task file's contents. path is used for num, slug and path. Lines may end in "\r\n": the "\r" is
/// not part of a header line's value, and bytes writes it back.
pub fn parse(path: &Path, data: &[u8]) -> Result<Task, String> {
    let base = path.file_name().unwrap_or_default().to_string_lossy();
    let Some((num, slug)) = parse_name(&base) else {
        return Err("bad filename".to_string());
    };
    let abs = std::path::absolute(path).map_err(|err| err.to_string())?;
    let mut c = Task {
        num,
        slug: slug.to_string(),
        path: abs,
        ..Task::default()
    };

    let (first, mut rest) = match cut_line(data) {
        (first, Some(rest)) if trim_cr(first) == DELIM => (first, rest),
        _ => return Err("no header (first line must be ---)".to_string()),
    };
    c.cr = first != DELIM;
    for n in 2.. {
        if rest.is_empty() {
            return Err("header not closed (no --- line)".to_string());
        }
        let (line, after) = cut_line(rest);
        rest = after.unwrap_or_default();
        if trim_cr(line) == DELIM {
            c.body = rest.to_vec();
            c.close_cr = line != DELIM;
            c.unterminated = after.is_none();
            break;
        }
        let text = String::from_utf8_lossy(trim_cr(line));
        let Some((key, value)) = text
            .split_once(':')
            .map(|(k, v)| (k.trim(), v.trim()))
            .filter(|(k, _)| !k.is_empty())
        else {
            return Err(format!("header line {n}: want key: value"));
        };
        if c.raw.contains_key(key) {
            return Err(format!("header line {n}: duplicate key {}", quote(key)));
        }
        c.raw.insert(
            key.to_string(),
            RawLine {
                value: value.to_string(),
                line: line.to_vec(),
            },
        );
        c.header.push(Field::new(key, value));
    }
    (c.title, c.ask) = scan_body(&c.body);
    Ok(c)
}

/// cut_line splits data at its first newline: the line before it, and what follows (None: no newline).
fn cut_line(data: &[u8]) -> (&[u8], Option<&[u8]>) {
    match data.iter().position(|&b| b == b'\n') {
        Some(i) => (&data[..i], Some(&data[i + 1..])),
        None => (data, None),
    }
}

fn trim_cr(line: &[u8]) -> &[u8] {
    line.strip_suffix(b"\r").unwrap_or(line)
}

/// scan_body finds the title (first "# " line) and the Ask (first non-empty line after "## Ask", unless that line
/// is another heading, which means the Ask section is empty).
fn scan_body(body: &[u8]) -> (String, String) {
    let (mut title, mut ask) = (String::new(), String::new());
    let (mut in_ask, mut ask_done) = (false, false);
    for line in String::from_utf8_lossy(body).split('\n') {
        let line = line.trim_end_matches([' ', '\t', '\r']);
        if title.is_empty()
            && let Some(rest) = line.strip_prefix("# ")
        {
            title = rest.trim().to_string();
        } else if !ask_done && line == "## Ask" {
            in_ask = true;
        } else if !ask_done && in_ask && !line.trim().is_empty() {
            if !line.starts_with('#') {
                ask = line.trim().to_string();
            }
            (in_ask, ask_done) = (false, true);
        }
    }
    (title, ask)
}

/// load parses every *.md in tasks_dir. Unparsable files and bad names become Problems, not errors; an unparsable
/// file with a task's name is also a Task, with err set. A missing tasks_dir is an empty list. Tasks are sorted by
/// number, then slug.
pub fn load(tasks_dir: &Path) -> io::Result<(Vec<Task>, Vec<Problem>)> {
    let entries = match fs::read_dir(tasks_dir) {
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok((Vec::new(), Vec::new())),
        entries => entries?.collect::<io::Result<Vec<_>>>()?,
    };
    let mut names = Vec::new();
    for e in entries {
        let name = e.file_name().to_string_lossy().into_owned();
        if !name.starts_with('.') && name.ends_with(".md") && !e.file_type()?.is_dir() {
            names.push(name);
        }
    }
    names.sort();
    let mut tasks = Vec::new();
    let mut problems = Vec::new();
    for name in names {
        let path = tasks_dir.join(&name);
        let data = fs::read(&path)?;
        match parse(&path, &data) {
            Ok(c) => tasks.push(c),
            Err(err) => {
                let named = parse_name(&name);
                problems.push(Problem {
                    num: named.map_or(0, |(num, _)| num),
                    file: name.clone(),
                    msg: err.clone(),
                });
                // A well-named file is still task num: it counts, holds its number, and commands find it.
                if let Some((num, slug)) = named {
                    let path = std::path::absolute(&path)?;
                    let title = UNREADABLE.to_string();
                    tasks.push(Task {
                        num,
                        slug: slug.to_string(),
                        path,
                        title,
                        err: Some(err),
                        orig: data,
                        ..Task::default()
                    });
                }
            }
        }
    }
    tasks.sort_by(|a, b| (a.num, &a.slug).cmp(&(b.num, &b.slug)));
    Ok((tasks, problems))
}

impl Task {
    /// get returns a header value, "" if absent.
    pub fn get(&self, key: &str) -> &str {
        self.header
            .iter()
            .find(|f| f.key == key)
            .map_or("", |f| &f.value)
    }

    /// set sets a header value in place; a new known key goes at its position in KEYS order, an unknown one last;
    /// value "" deletes the key.
    ///
    /// Whitespace in value is collapsed to single spaces (a header value is one trimmed line). A new known key goes
    /// after the last known key that precedes it in KEYS, or first if there is none.
    pub fn set(&mut self, key: &str, value: &str) {
        let value = value.split_whitespace().collect::<Vec<_>>().join(" ");
        if value.is_empty() {
            self.header.retain(|f| f.key != key);
        } else if let Some(f) = self.header.iter_mut().find(|f| f.key == key) {
            f.value = value;
        } else {
            let at = self.insert_at(key);
            self.header.insert(
                at,
                Field {
                    key: key.to_string(),
                    value,
                },
            );
        }
    }

    fn insert_at(&self, key: &str) -> usize {
        let Some(rank) = KEYS.iter().position(|k| *k == key) else {
            return self.header.len();
        };
        let earlier = |f: &Field| {
            KEYS.iter()
                .position(|k| *k == f.key)
                .is_some_and(|r| r < rank)
        };
        self.header.iter().rposition(earlier).map_or(0, |i| i + 1)
    }

    /// bytes renders the task: header then body unchanged. An unreadable task (err) renders as its file was read.
    pub fn bytes(&self) -> Vec<u8> {
        if self.err.is_some() {
            return self.orig.clone();
        }
        let cr = if self.cr { "\r" } else { "" };
        let mut b = Vec::new();
        b.extend_from_slice(DELIM);
        b.extend_from_slice(cr.as_bytes());
        b.push(b'\n');
        for f in &self.header {
            match self.raw.get(&f.key) {
                Some(r) if r.value == f.value => b.extend_from_slice(&r.line),
                _ => b.extend_from_slice(format!("{}: {}{cr}", f.key, f.value).as_bytes()),
            }
            b.push(b'\n');
        }
        b.extend_from_slice(DELIM);
        if self.close_cr {
            b.push(b'\r');
        }
        if !self.unterminated || !self.body.is_empty() {
            b.push(b'\n');
        }
        b.extend_from_slice(&self.body);
        b
    }

    /// check returns the task's own problems (values, required keys, unknown keys, title). See SPEC.md.
    pub fn check(&self) -> Vec<String> {
        if self.err.is_some() {
            return Vec::new();
        }
        let mut ps = Vec::new();
        let (kind, pri, status) = (self.get("kind"), self.get("pri"), self.get("status"));
        let (area, needs) = (self.get("area"), self.get("needs"));

        if kind.is_empty() {
            if status == "ready" || status == "blocked" {
                ps.push("missing kind".to_string()); // triage sets it
            }
        } else if !KINDS.contains(&kind) {
            ps.push(format!("bad kind {}", quote(kind)));
        }
        if !pri.is_empty() && !["1", "2", "3"].contains(&pri) {
            ps.push(format!("bad pri {}", quote(pri)));
        }
        let excl = self.get("excl");
        if !excl.is_empty() && excl != "yes" {
            ps.push(format!("bad excl {}", quote(excl)));
        }
        if status.is_empty() {
            ps.push("missing status".to_string());
        } else if !STATUSES.contains(&status) {
            ps.push(format!("bad status {}", quote(status)));
        } else if status == "ready"
            || (status == "blocked" && !needs.is_empty() && needs != "owner")
        {
            // Ranked work needs pri and area; a task blocked on the owner may still be in triage, and an owner task
            // touches no code.
            if pri.is_empty() {
                ps.push(format!("{status} without pri"));
            }
            if area.is_empty() && kind != "owner" {
                ps.push(format!("{status} without area"));
            }
        }
        if needs.is_empty() {
            if status == "blocked" {
                ps.push("blocked without needs".to_string());
            }
        } else if status != "blocked" {
            ps.push("needs on a task that isn't blocked".to_string());
        } else if needs != "owner" {
            match needs_nums(needs) {
                None => ps.push(format!("bad needs {}", quote(needs))),
                Some(nums) if nums.contains(&self.num) => ps.push("needs itself".to_string()),
                Some(_) => {}
            }
        }
        for f in &self.header {
            if !KEYS.contains(&f.key.as_str()) {
                ps.push(format!("unknown key {}", quote(&f.key)));
            }
        }
        if self.title.is_empty() {
            ps.push("no title".to_string());
        }
        ps
    }
}

/// needs_nums parses a needs value naming tasks: IDs separated by spaces, as parse_id reads them ("T3 t05 7" → 3 5
/// 7). None for anything else: "", "owner", a token that isn't an ID.
pub fn needs_nums(v: &str) -> Option<Vec<u64>> {
    let nums = v
        .split_whitespace()
        .map(parse_id)
        .collect::<Option<Vec<_>>>()?;
    (!nums.is_empty()).then_some(nums)
}

/// join_ids renders nums as space-separated IDs: "T3 T5".
pub fn join_ids(nums: &[u64]) -> String {
    nums.iter().map(|&n| id(n)).collect::<Vec<_>>().join(" ")
}

/// validate returns every task's problems plus duplicate numbers.
pub fn validate(tasks: &[Task]) -> Vec<Problem> {
    let mut count: HashMap<u64, usize> = HashMap::new();
    for c in tasks {
        *count.entry(c.num).or_default() += 1;
    }
    let mut ps = Vec::new();
    for c in tasks {
        let file = c
            .path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        for msg in c.check() {
            ps.push(Problem {
                num: c.num,
                file: file.clone(),
                msg,
            });
        }
        if count[&c.num] > 1 {
            ps.push(Problem {
                num: c.num,
                file,
                msg: "duplicate number".to_string(),
            });
        }
    }
    ps
}

/// quote renders s as a double-quoted string literal, as Go's %q does: `"`, `\` and characters that don't print
/// escaped.
pub fn quote(s: &str) -> String {
    let mut q = String::with_capacity(s.len() + 2);
    q.push('"');
    for c in s.chars() {
        match c {
            '"' | '\\' => {
                q.push('\\');
                q.push(c);
            }
            '\x07' => q.push_str("\\a"),
            '\x08' => q.push_str("\\b"),
            '\x0c' => q.push_str("\\f"),
            '\n' => q.push_str("\\n"),
            '\r' => q.push_str("\\r"),
            '\t' => q.push_str("\\t"),
            '\x0b' => q.push_str("\\v"),
            ' '..='~' => q.push(c),
            '\0'..='\x7f' => _ = write!(q, "\\x{:02x}", c as u32),
            _ if prints(c) => q.push(c),
            _ if (c as u32) < 0x10000 => _ = write!(q, "\\u{:04x}", c as u32),
            _ => _ = write!(q, "\\U{:08x}", c as u32),
        }
    }
    q.push('"');
    q
}

/// prints reports whether quote shows the non-ASCII character c as itself: what `str::escape_debug` leaves alone
/// after a string's first character. That is Go's `strconv.IsPrint` but for Unicode versions (Rust's tables are
/// newer) and a few default-ignorable characters (variation selectors, Hangul fillers), which Rust escapes.
/// `char::escape_debug` would also escape every combining mark, which Go shows.
fn prints(c: char) -> bool {
    let mut s = String::from(" ");
    s.push(c);
    s.escape_debug().count() == 2
}
