use std::fs;
use std::path::Path;

use super::{Field, Problem, Task, UNREADABLE, file_name, id, join_ids, parse_name};
use crate::testutil::TempDir;

fn fields(kv: &[(&str, &str)]) -> Vec<Field> {
    kv.iter().map(|(k, v)| Field::new(k, v)).collect()
}

fn must_parse(name: &str, data: &str) -> Task {
    super::parse(&Path::new("/t/tasks").join(name), data.as_bytes())
        .unwrap_or_else(|err| panic!("parse({data:?}): {err}"))
}

#[test]
fn file_name_parse_name() {
    for (name, want) in [
        ("T12-foo.md", Some((12, "foo"))),
        ("T1-a.md", Some((1, "a"))),
        ("T12345-big-one.md", Some((12345, "big-one"))),
        ("T7-a1-b2-c3.md", Some((7, "a1-b2-c3"))),
        ("0012-foo.md", None),    // no T
        ("12-foo.md", None),      // no T
        ("t12-foo.md", None),     // lowercase t
        ("T012-foo.md", None),    // padded
        ("T0-foo.md", None),      // number 0
        ("T-foo.md", None),       // no number
        ("T12-Foo.md", None),     // uppercase
        ("T12-foo-.md", None),    // trailing dash
        ("T12--foo.md", None),    // double dash
        ("T12-.md", None),        // empty slug
        ("T12.md", None),         // no slug
        ("T12-foo.txt", None),    // not .md
        ("T12-foo.md.bak", None), // not .md
        ("+T12-foo.md", None),
        ("T+12-foo.md", None),
        ("T1a2-foo.md", None),
        ("foo.md", None),
        ("T99999999999999999999-x.md", None), // overflow
    ] {
        assert_eq!(parse_name(name), want, "parse_name({name})");
        if let Some((num, slug)) = want {
            assert_eq!(file_name(num, slug), name, "file_name({num}, {slug})");
        }
    }
}

#[test]
fn parse_id() {
    for (s, want) in [
        ("T12", Some(12)),
        ("t12", Some(12)),
        ("12", Some(12)),
        ("T0012", Some(12)),
        ("0012", Some(12)),
        ("T0", None),
        ("0", None),
        ("T", None),
        ("", None),
        ("TT12", None),
        ("T-1", None),
        ("T+1", None),
        ("-1", None),
        ("D12", None),
        ("T12x", None),
        ("T99999999999999999999", None),
        // Go's int is the limit, not u64's.
        ("T9223372036854775807", Some(9223372036854775807)),
        ("T9223372036854775808", None),
    ] {
        assert_eq!(super::parse_id(s), want, "super::parse_id({s})");
    }
    assert_eq!(id(12), "T12");
    assert_eq!(join_ids(&[3, 15]), "T3 T15");
}

#[test]
fn valid_slug() {
    for (s, want) in [
        ("a", true),
        ("foo", true),
        ("foo-bar", true),
        ("a1-2b-c", true),
        ("0", true),
        ("", false),
        ("-", false),
        ("-a", false),
        ("a-", false),
        ("a--b", false),
        ("Foo", false),
        ("a_b", false),
        ("a b", false),
        ("a.b", false),
        ("é", false),
    ] {
        assert_eq!(super::valid_slug(s), want, "super::valid_slug({s:?})");
    }
}

struct ParseCase {
    name: &'static str,
    data: &'static str,
    header: &'static [(&'static str, &'static str)],
    title: &'static str,
    ask: &'static str,
    body: &'static str,
    /// substring; "" = no error
    err: &'static str,
}

const PARSED: ParseCase = ParseCase {
    name: "",
    data: "",
    header: &[],
    title: "",
    ask: "",
    body: "",
    err: "",
};

#[test]
fn parse() {
    for tc in [
        ParseCase {
            name: "full",
            data: "---\nkind: bug\npri: 1\nstatus: ready\narea: a/ b/\n---\n# Fix it\nbody\n",
            header: &[
                ("kind", "bug"),
                ("pri", "1"),
                ("status", "ready"),
                ("area", "a/ b/"),
            ],
            title: "Fix it",
            body: "# Fix it\nbody\n",
            ..PARSED
        },
        ParseCase {
            name: "trimmed, split at first colon, empty value",
            data: "---\n  kind :  feat  \nfrom: me@abc:def\nneeds:\n---\n#  Title  \n",
            header: &[("kind", "feat"), ("from", "me@abc:def"), ("needs", "")],
            title: "Title",
            body: "#  Title  \n",
            ..PARSED
        },
        ParseCase {
            name: "empty header, no body",
            data: "---\n---\n",
            ..PARSED
        },
        ParseCase {
            name: "closing --- at EOF",
            data: "---\nkind: bug\n---",
            header: &[("kind", "bug")],
            ..PARSED
        },
        ParseCase {
            name: "title is the first '# ' line; '#x' and '##' are not",
            data: "---\n---\n#nospace\n## Sub\ntext\n# Real\n# Second\n",
            title: "Real",
            body: "#nospace\n## Sub\ntext\n# Real\n# Second\n",
            ..PARSED
        },
        ParseCase {
            name: "ask",
            data: "---\n---\n# T\n## Ask\n\n  Ship it? rec: yes  \nmore\n## Progress\n",
            title: "T",
            ask: "Ship it? rec: yes",
            body: "# T\n## Ask\n\n  Ship it? rec: yes  \nmore\n## Progress\n",
            ..PARSED
        },
        ParseCase {
            name: "empty ask section",
            data: "---\n---\n# T\n## Ask\n\n## Progress\nhalf done\n",
            title: "T",
            body: "# T\n## Ask\n\n## Progress\nhalf done\n",
            ..PARSED
        },
        ParseCase {
            name: "## Asking is not ## Ask",
            data: "---\n---\n# T\n## Asking\nno\n",
            title: "T",
            body: "# T\n## Asking\nno\n",
            ..PARSED
        },
        ParseCase {
            name: "--- inside the body is body",
            data: "---\nkind: bug\n---\n# T\n---\nx: y\n",
            header: &[("kind", "bug")],
            title: "T",
            body: "# T\n---\nx: y\n",
            ..PARSED
        },
        ParseCase {
            name: "CRLF",
            data: "---\r\nkind: bug\r\nneeds:\r\n---\r\n# T\r\n## Ask\r\nq?\r\n",
            header: &[("kind", "bug"), ("needs", "")],
            title: "T",
            ask: "q?",
            body: "# T\r\n## Ask\r\nq?\r\n",
            ..PARSED
        },
        ParseCase {
            name: "CRLF closed at EOF",
            data: "---\r\nkind: bug\r\n---\r",
            header: &[("kind", "bug")],
            ..PARSED
        },
        ParseCase {
            name: "no header",
            data: "# Title\n",
            err: "no header",
            ..PARSED
        },
        ParseCase {
            name: "empty file",
            data: "",
            err: "no header",
            ..PARSED
        },
        ParseCase {
            name: "only opening",
            data: "---",
            err: "no header",
            ..PARSED
        },
        ParseCase {
            name: "indented opening",
            data: " ---\n---\n",
            err: "no header",
            ..PARSED
        },
        ParseCase {
            name: "unclosed",
            data: "---\nkind: bug\n",
            err: "not closed",
            ..PARSED
        },
        ParseCase {
            name: "line without colon",
            data: "---\nkind bug\n---\n",
            err: "line 2",
            ..PARSED
        },
        ParseCase {
            name: "blank header line",
            data: "---\nkind: bug\n\n---\n",
            err: "line 3",
            ..PARSED
        },
        ParseCase {
            name: "empty key",
            data: "---\n: bug\n---\n",
            err: "line 2",
            ..PARSED
        },
        ParseCase {
            name: "duplicate key",
            data: "---\nkind: bug\nkind: feat\n---\n",
            err: r#"duplicate key "kind""#,
            ..PARSED
        },
    ] {
        let name = tc.name;
        let parsed = super::parse(Path::new("/x/tasks/T42-the-slug.md"), tc.data.as_bytes());
        if !tc.err.is_empty() {
            let err = parsed.expect_err(name);
            assert!(
                err.contains(tc.err),
                "{name}: err = {err}; want containing {:?}",
                tc.err
            );
            continue;
        }
        let c = parsed.unwrap_or_else(|err| panic!("{name}: {err}"));
        assert_eq!(
            (c.num, c.slug.as_str(), c.path.as_path()),
            (42, "the-slug", Path::new("/x/tasks/T42-the-slug.md"))
        );
        assert_eq!(c.header, fields(tc.header), "{name}: header");
        assert_eq!(
            (c.title.as_str(), c.ask.as_str()),
            (tc.title, tc.ask),
            "{name}: title, ask"
        );
        assert_eq!(String::from_utf8_lossy(&c.body), tc.body, "{name}: body");
        assert_eq!(
            String::from_utf8_lossy(&c.bytes()),
            tc.data,
            "{name}: bytes(), want the input"
        );
    }
}

#[test]
fn parse_path() {
    let err = super::parse(Path::new("/x/tasks/notes.md"), b"---\n---\n").unwrap_err();
    assert_eq!(err, "bad filename");
    // A relative path is made absolute against the working directory (read here, not changed: the tests share it).
    let c = super::parse(Path::new("tasks/T1-a.md"), b"---\n---\n").unwrap();
    assert_eq!(
        c.path,
        std::env::current_dir().unwrap().join("tasks/T1-a.md"),
        "path; want absolute"
    );
}

/// round_trip: an unmodified task renders byte for byte, with and without a trailing newline, and with
/// hand-formatted header lines.
#[test]
fn round_trip() {
    for data in [
        &b"---\nkind: bug\nstatus: new\n---\n# T\n\nbody\n"[..],
        b"---\nkind: bug\nstatus: new\n---\n# T\n\nbody",
        b"---\nkind: bug\n---\n# T",
        b"---\nkind: bug\n---\n",
        b"---\nkind: bug\n---",
        b"---\n---\n",
        b"---\nkind:bug\n  status :  new  \nfoo: bar\n---\n# T\n\n\n## Ask\nq?\n",
        b"---\nkind: bug\n---\n# T\n\ttabs \t\n\x00binary\xff\n",
        b"---\r\nkind: bug\r\nstatus: new\r\n---\r\n# T\r\n",
        b"---\r\nkind: bug\nstatus: new\r\n---\n# T\r\n",
    ] {
        let c = super::parse(Path::new("/t/T1-x.md"), data)
            .unwrap_or_else(|err| panic!("{data:?}: {err}"));
        assert_eq!(
            c.bytes(),
            data,
            "bytes() of {:?}",
            String::from_utf8_lossy(data)
        );
    }
}

#[test]
fn get() {
    let c = must_parse("T1-x.md", "---\nkind: bug\nneeds:\n---\n");
    for (key, want) in [("kind", "bug"), ("needs", ""), ("pri", "")] {
        assert_eq!(c.get(key), want, "get({key})");
    }
}

#[test]
fn set() {
    for (name, input, key, value, out) in [
        (
            "change in place",
            "---\nkind: bug\nstatus: new\n---\n# T\n",
            "kind",
            "feat",
            "---\nkind: feat\nstatus: new\n---\n# T\n",
        ),
        (
            "change keeps unknown key position",
            "---\nfoo: 1\nstatus: new\nbar: 2\n---\n",
            "status",
            "ready",
            "---\nfoo: 1\nstatus: ready\nbar: 2\n---\n",
        ),
        (
            "new known key in Keys order",
            "---\nkind: bug\nstatus: new\nfrom: a@b\n---\n",
            "pri",
            "1",
            "---\nkind: bug\npri: 1\nstatus: new\nfrom: a@b\n---\n",
        ),
        (
            "new known key after an earlier one",
            "---\nkind: bug\nstatus: new\nfrom: a@b\n---\n",
            "area",
            "x/ y/",
            "---\nkind: bug\nstatus: new\narea: x/ y/\nfrom: a@b\n---\n",
        ),
        (
            "new first key goes first",
            "---\nstatus: new\n---\n",
            "kind",
            "bug",
            "---\nkind: bug\nstatus: new\n---\n",
        ),
        (
            "new known key with only unknowns goes first",
            "---\nfoo: 1\n---\n",
            "pri",
            "2",
            "---\npri: 2\nfoo: 1\n---\n",
        ),
        (
            "new known key after known, before trailing unknown",
            "---\nkind: bug\nfoo: 1\n---\n",
            "status",
            "new",
            "---\nkind: bug\nstatus: new\nfoo: 1\n---\n",
        ),
        (
            "new last known key",
            "---\nkind: bug\nfoo: 1\n---\n",
            "from",
            "x@y",
            "---\nkind: bug\nfrom: x@y\nfoo: 1\n---\n",
        ),
        (
            "new key into empty header",
            "---\n---\n# T\n",
            "status",
            "new",
            "---\nstatus: new\n---\n# T\n",
        ),
        (
            "unknown key goes last",
            "---\nkind: bug\nstatus: new\n---\n",
            "zzz",
            "1",
            "---\nkind: bug\nstatus: new\nzzz: 1\n---\n",
        ),
        (
            "empty deletes",
            "---\nkind: bug\nneeds: 3\nstatus: new\n---\nbody",
            "needs",
            "",
            "---\nkind: bug\nstatus: new\n---\nbody",
        ),
        (
            "delete absent is a no-op",
            "---\nkind: bug\n---\n",
            "needs",
            "",
            "---\nkind: bug\n---\n",
        ),
        (
            "whitespace-only deletes",
            "---\nkind: bug\n---\n",
            "kind",
            "  ",
            "---\n---\n",
        ),
        (
            "value whitespace collapsed",
            "---\n---\n",
            "area",
            "  a/\n b/\t c/ ",
            "---\narea: a/ b/ c/\n---\n",
        ),
        (
            "untouched hand-formatted lines kept",
            "---\nkind:bug\n status :new\n---\n",
            "pri",
            "3",
            "---\nkind:bug\npri: 3\n status :new\n---\n",
        ),
        (
            "edited hand-formatted line normalised",
            "---\nkind:bug\n---\n",
            "kind",
            "feat",
            "---\nkind: feat\n---\n",
        ),
        (
            "same value keeps raw line",
            "---\nkind:bug\n---\n",
            "kind",
            "bug",
            "---\nkind:bug\n---\n",
        ),
        (
            "set into header closed at EOF",
            "---\nkind: bug\n---",
            "pri",
            "1",
            "---\nkind: bug\npri: 1\n---",
        ),
        (
            "CRLF: new and edited lines end in CRLF",
            "---\r\nkind: bug\r\nstatus: new\r\n---\r\n# T\r\n",
            "pri",
            "1",
            "---\r\nkind: bug\r\npri: 1\r\nstatus: new\r\n---\r\n# T\r\n",
        ),
        (
            "CRLF: edit in place",
            "---\r\nkind: bug\r\n---\r\n",
            "kind",
            "feat",
            "---\r\nkind: feat\r\n---\r\n",
        ),
    ] {
        let mut c = must_parse("T1-x.md", input);
        c.set(key, value);
        assert_eq!(String::from_utf8_lossy(&c.bytes()), out, "{name}");
        // The rendered task parses back to the same header.
        assert_eq!(
            must_parse("T1-x.md", out).header,
            c.header,
            "{name}: reparsed header"
        );
    }
}

#[test]
fn bytes_hand_built() {
    let c = Task {
        header: fields(&[("kind", "bug"), ("status", "new")]),
        body: b"# T\n".to_vec(),
        ..Task::default()
    };
    assert_eq!(
        String::from_utf8_lossy(&c.bytes()),
        "---\nkind: bug\nstatus: new\n---\n# T\n"
    );
}

#[test]
fn check() {
    let checks: &[(&str, &str, &[&str])] = &[
        (
            "valid ready",
            "kind: bug\npri: 1\nstatus: ready\narea: a/\n",
            &[],
        ),
        ("valid new, minimal", "kind: feat\nstatus: new\n", &[]),
        (
            "valid triage with from",
            "kind: spike\nstatus: triage\nfrom: web@3f2a9c1\n",
            &[],
        ),
        (
            "valid blocked on owner",
            "kind: chore\npri: 2\nstatus: blocked\narea: x\nneeds: owner\n",
            &[],
        ),
        (
            "valid blocked on task",
            "kind: owner\npri: 3\nstatus: blocked\narea: x\nneeds: 0007\n",
            &[],
        ),
        ("missing kind, new", "status: new\n", &[]),
        ("missing kind, triage", "status: triage\n", &[]),
        (
            "missing kind, ready",
            "pri: 1\nstatus: ready\narea: a\n",
            &["missing kind"],
        ),
        (
            "missing kind, blocked",
            "status: blocked\nneeds: owner\n",
            &["missing kind"],
        ),
        (
            "empty kind",
            "kind:\npri: 1\nstatus: ready\narea: a\n",
            &["missing kind"],
        ),
        ("bad kind", "kind: x\nstatus: new\n", &[r#"bad kind "x""#]),
        (
            "bad pri",
            "kind: bug\npri: 4\nstatus: new\n",
            &[r#"bad pri "4""#],
        ),
        (
            "bad pri word",
            "kind: bug\npri: high\nstatus: new\n",
            &[r#"bad pri "high""#],
        ),
        ("excl yes", "kind: bug\nexcl: yes\nstatus: new\n", &[]),
        (
            "bad excl",
            "kind: bug\nexcl: no\nstatus: new\n",
            &[r#"bad excl "no""#],
        ),
        ("missing status", "kind: bug\n", &["missing status"]),
        (
            "bad status",
            "kind: bug\nstatus: doing\n",
            &[r#"bad status "doing""#],
        ),
        (
            "ready without pri",
            "kind: bug\nstatus: ready\narea: a\n",
            &["ready without pri"],
        ),
        (
            "ready without area",
            "kind: bug\npri: 1\nstatus: ready\n",
            &["ready without area"],
        ),
        (
            "ready without both",
            "kind: bug\nstatus: ready\n",
            &["ready without pri", "ready without area"],
        ),
        (
            "blocked without needs",
            "kind: bug\nstatus: blocked\n",
            &["blocked without needs"],
        ),
        (
            "blocked on owner, untriaged",
            "kind: bug\nstatus: blocked\nneeds: owner\n",
            &[],
        ),
        (
            "blocked on a task without pri, area",
            "kind: bug\nstatus: blocked\nneeds: 7\n",
            &["blocked without pri", "blocked without area"],
        ),
        (
            "owner task ready without area",
            "kind: owner\npri: 2\nstatus: ready\n",
            &[],
        ),
        (
            "needs on non-blocked",
            "kind: bug\npri: 1\nstatus: ready\narea: a/\nneeds: owner\n",
            &["needs on a task that isn't blocked"],
        ),
        (
            "needs on new",
            "kind: bug\nstatus: new\nneeds: 3\n",
            &["needs on a task that isn't blocked"],
        ),
        (
            "needs itself",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 42\n",
            &["needs itself"],
        ),
        (
            "needs itself padded",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 0042\n",
            &["needs itself"],
        ),
        (
            "bad needs",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: bob\n",
            &[r#"bad needs "bob""#],
        ),
        (
            "bad needs sign",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: +3\n",
            &[r#"bad needs "+3""#],
        ),
        (
            "bad needs zero",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 0\n",
            &[r#"bad needs "0""#],
        ),
        (
            "valid needs several",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 3  05 7\n",
            &[],
        ),
        (
            "needs itself among several",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 3 42\n",
            &["needs itself"],
        ),
        (
            "bad needs owner plus task",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: owner 3\n",
            &[r#"bad needs "owner 3""#],
        ),
        (
            "bad needs comma",
            "kind: bug\npri: 1\nstatus: blocked\narea: a\nneeds: 3,5\n",
            &[r#"bad needs "3,5""#],
        ),
        (
            "unknown keys, in order",
            "kind: bug\npri: 1\nstatus: ready\narea: a/\nfoo: 1\nBar: 2\n",
            &[r#"unknown key "foo""#, r#"unknown key "Bar""#],
        ),
        (
            "everything",
            "kind: x\npri: 9\nstatus: nope\nneeds: 1\nzz: 1\n",
            &[
                r#"bad kind "x""#,
                r#"bad pri "9""#,
                r#"bad status "nope""#,
                "needs on a task that isn't blocked",
                r#"unknown key "zz""#,
            ],
        ),
    ];
    for (name, header, want) in checks {
        let c = must_parse("T42-x.md", &format!("---\n{header}---\n# Title\n"));
        assert_eq!(c.check(), *want, "{name}");
    }
    // no title
    let c = must_parse(
        "T42-x.md",
        "---\nkind: bug\npri: 1\nstatus: ready\narea: a/\n---\nbody only\n## Ask\n",
    );
    assert_eq!(c.check(), ["no title"]);
}

#[test]
fn validate() {
    let good = "---\nkind: bug\nstatus: new\n---\n# T\n";
    let tasks = [
        must_parse("T1-a.md", good),
        must_parse("T2-b.md", "---\npri: 1\nstatus: ready\narea: a\n---\n# T\n"),
        must_parse("T2-c.md", good),
        must_parse("T3-d.md", good),
    ];
    let problem = |num, file: &str, msg: &str| Problem {
        num,
        file: file.to_string(),
        msg: msg.to_string(),
    };
    let want = [
        problem(2, "T2-b.md", "missing kind"),
        problem(2, "T2-b.md", "duplicate number"),
        problem(2, "T2-c.md", "duplicate number"),
    ];
    assert_eq!(super::validate(&tasks), want);
    assert_eq!(super::validate(&[]), []);
}

#[test]
fn load() {
    // missing dir
    let tmp = TempDir::new();
    let (tasks, problems) = super::load(&tmp.path().join("nope")).unwrap();
    assert!(
        tasks.is_empty() && problems.is_empty(),
        "missing dir: {tasks:?}, {problems:?}"
    );

    // not a dir
    let f = tmp.path().join("file");
    fs::write(&f, "").unwrap();
    assert!(super::load(&f).is_err(), "want an error for a file");

    // mixed
    let dir = TempDir::new();
    let good = "---\nkind: bug\nstatus: new\n---\n# T\n";
    for (name, data) in [
        ("T10-ten.md", good),
        ("T2-two.md", good),
        ("T12345-big.md", good),
        ("T3-broken.md", "no header\n"),
        ("notes.md", good),
        ("0012-old.md", good),
        (".keep", ""),
        (".T4-hidden.md", good),
        ("README.txt", "x"),
        ("T5-x.md.orig", good),
    ] {
        fs::write(dir.path().join(name), data).unwrap();
    }
    fs::create_dir(dir.path().join("T6-dir.md")).unwrap();
    let (tasks, mut problems) = super::load(dir.path()).unwrap();
    let names: Vec<String> = tasks
        .iter()
        .map(|c| c.path.file_name().unwrap().to_string_lossy().into_owned())
        .collect();
    for (c, name) in tasks.iter().zip(&names) {
        assert_eq!(c.path, dir.path().join(name), "path");
        assert_eq!(
            c.err.is_some(),
            c.num == 3,
            "task {}: err = {:?}",
            c.num,
            c.err
        );
    }
    assert_eq!(
        names,
        ["T2-two.md", "T3-broken.md", "T10-ten.md", "T12345-big.md"]
    );
    let problem = |num, file: &str, msg: &str| Problem {
        num,
        file: file.to_string(),
        msg: msg.to_string(),
    };
    problems.sort_by(|a, b| a.file.cmp(&b.file));
    let want = [
        problem(0, "0012-old.md", "bad filename"),
        problem(3, "T3-broken.md", "no header (first line must be ---)"),
        problem(0, "notes.md", "bad filename"),
    ];
    assert_eq!(problems, want);
}

/// load_unreadable: a well-named file that doesn't parse is still a task (it counts, commands find it), and writing
/// it back changes nothing.
#[test]
fn load_unreadable() {
    let dir = TempDir::new();
    let data = "---\nkind: bug\n\nstatus: ready\n---\n# Blank line in the header\n";
    fs::write(dir.path().join("T7-blank.md"), data).unwrap();
    fs::write(
        dir.path().join("T7-dup.md"),
        "---\nkind: bug\nstatus: new\n---\n# T\n",
    )
    .unwrap();
    let (mut tasks, problems) = super::load(dir.path()).unwrap();
    assert_eq!(tasks.len(), 2);
    let c = &mut tasks[0];
    let err = c.err.clone().expect("unreadable");
    assert!(
        c.num == 7
            && c.slug == "blank"
            && c.path == dir.path().join("T7-blank.md")
            && c.title == UNREADABLE
            && c.header.is_empty()
            && err.contains("line 3"),
        "unreadable task = {c:?}"
    );
    let problem = |file: &str, msg: &str| Problem {
        num: 7,
        file: file.to_string(),
        msg: msg.to_string(),
    };
    assert_eq!(problems, [problem("T7-blank.md", &err)]);
    assert_eq!(
        c.check(),
        Vec::<String>::new(),
        "check; want none (load reports the parse error)"
    );
    c.set("pri", "1");
    assert_eq!(
        String::from_utf8_lossy(&c.bytes()),
        data,
        "bytes; want the file unchanged"
    );
    let want = [
        problem("T7-blank.md", "duplicate number"),
        problem("T7-dup.md", "duplicate number"),
    ];
    assert_eq!(super::validate(&tasks), want);
}
