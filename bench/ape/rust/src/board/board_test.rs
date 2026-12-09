use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use super::render::WIDTH;
use super::{Board, Column, Conflict, State, build, render};
use crate::gitx::{Branch, LogEntry, Worktree};
use crate::task::{Field, Problem, Task};

use Column::{Blocked, Doing, New, Owner, Ready};

/// now is 2026-11-12 12:00 UTC.
fn now() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_794_484_800)
}

const MIN: u64 = 60;
const HOUR: u64 = 3600;

fn ago(secs: u64) -> SystemTime {
    now() - Duration::from_secs(secs)
}

/// mk builds a task; kv are header keys and values, a later value replacing an earlier one.
fn mk(num: u64, title: &str, kv: &[(&str, &str)]) -> Task {
    let mut c = Task::default();
    (c.num, c.slug, c.title) = (num, "s".to_string(), title.to_string());
    for (k, v) in kv {
        match c.header.iter_mut().find(|f| f.key == *k) {
            Some(f) => f.value = v.to_string(),
            None => c.header.push(Field::new(k, v)),
        }
    }
    c
}

fn with_ask(mut c: Task, ask: &str) -> Task {
    c.ask = ask.to_string();
    c
}

/// ready is a task with everything READY needs, kv added or replacing.
fn ready(num: u64, kv: &[(&str, &str)]) -> Task {
    let base = [
        ("kind", "feat"),
        ("pri", "2"),
        ("status", "ready"),
        ("area", "x/"),
    ];
    mk(num, "t", &[&base[..], kv].concat())
}

fn wt(branch: &str) -> Worktree {
    Worktree {
        path: PathBuf::from(format!("/wt/{branch}")),
        branch: branch.to_string(),
        ..Worktree::default()
    }
}

fn path_wt(path: &str) -> Worktree {
    Worktree {
        path: PathBuf::from(path),
        ..Worktree::default()
    }
}

fn br(name: &str) -> Branch {
    Branch {
        name: name.to_string(),
        last: UNIX_EPOCH,
    }
}

fn at(times: &[(&str, SystemTime)]) -> HashMap<PathBuf, SystemTime> {
    times.iter().map(|(p, t)| (PathBuf::from(p), *t)).collect()
}

fn conflict(files: &[&str], regenerated: bool) -> Conflict {
    Conflict {
        files: files.iter().map(|f| f.to_string()).collect(),
        regenerated,
    }
}

fn state() -> State {
    State::new(now())
}

type Rows = BTreeMap<u64, (Column, Vec<String>)>;

fn rows_by_num(b: &Board<'_>) -> Rows {
    b.rows
        .iter()
        .map(|r| (r.task.num, (r.col, r.marks.clone())))
        .collect()
}

fn rows(want: &[(u64, Column, &[&str])]) -> Rows {
    want.iter()
        .map(|(n, col, marks)| (*n, (*col, marks.iter().map(|m| m.to_string()).collect())))
        .collect()
}

#[test]
fn clash() {
    for (a, b, want) in [
        ("auth", "auth", true),
        ("auth/", "auth", true),
        ("auth/", "auth/session", true),
        ("auth/session/", "auth", true),
        ("auth", "authz", false),
        ("auth/a", "auth/b", false),
        ("ui/ auth/", "db/ auth/x.go", true),
        ("ui/", "db/", false),
        (".", "db/x.go", true),
        ("ui/", "./", true),
        ("", "auth", false),
        ("/", "auth", false),
        ("a/b", "a/bc", false),
    ] {
        let (a, b): (Vec<&str>, Vec<&str>) = (
            a.split_whitespace().collect(),
            b.split_whitespace().collect(),
        );
        assert_eq!(
            super::build::clash(&a, &b),
            want,
            "super::build::clash({a:?}, {b:?})"
        );
        assert_eq!(
            super::build::clash(&b, &a),
            want,
            "super::build::clash({b:?}, {a:?}) (symmetry)"
        );
    }
}

/// classify builds s and checks its rows and CHECK lines.
fn classify(name: &str, s: State, want: &[(u64, Column, &[&str])], check: &[&str]) {
    let b = build(&s);
    assert_eq!(rows_by_num(&b), rows(want), "{name}: rows");
    assert_eq!(b.check, check, "{name}: check");
}

#[test]
fn build_classify() {
    classify(
        "doing: worktree on the task's branch",
        State {
            tasks: vec![ready(1, &[])],
            worktrees: vec![wt("ape/T1-any-name")],
            last_own: at(&[("/wt/ape/T1-any-name", ago(12 * MIN))]),
            ..state()
        },
        &[(1, Doing, &["12m since commit"])],
        &[],
    );
    classify(
        "doing: no commits beyond base",
        State {
            tasks: vec![ready(1, &[])],
            worktrees: vec![wt("ape/T1-x")],
            ..state()
        },
        &[(1, Doing, &["no commits"])],
        &[],
    );
    classify(
        "doing beats you for kind owner: the owner is doing it",
        State {
            tasks: vec![
                mk(
                    1,
                    "t",
                    &[("kind", "owner"), ("status", "blocked"), ("needs", "owner")],
                ),
                mk(2, "t", &[("kind", "owner"), ("status", "ready")]),
            ],
            worktrees: vec![wt("ape/T1-x"), wt("ape/T2-x")],
            ..state()
        },
        &[(1, Doing, &["no commits"]), (2, Doing, &["no commits"])],
        &[],
    );
    classify(
        "you beats doing for needs owner: the agent waits on the owner",
        State {
            tasks: vec![
                ready(1, &[("status", "blocked"), ("needs", "owner")]),
                with_ask(
                    ready(2, &[("status", "blocked"), ("needs", "owner")]),
                    "ok?",
                ),
                ready(3, &[("area", "x/y"), ("excl", "yes")]),
            ],
            worktrees: vec![wt("ape/T1-x"), wt("ape/T2-x")],
            last_own: at(&[("/wt/ape/T2-x", ago(4 * HOUR))]),
            ..state()
        },
        &[
            (1, Owner, &["needs owner", "doing"]),
            (2, Owner, &["doing"]),
            (3, Ready, &["clashes T1, T2"]),
        ],
        &[],
    );
    classify(
        "no quiet while blocked: the agent waits",
        State {
            tasks: vec![
                ready(1, &[("status", "blocked"), ("needs", "T3")]),
                ready(2, &[("status", "blocked"), ("needs", "owner")]),
                ready(3, &[]),
            ],
            worktrees: vec![wt("ape/T1-x"), wt("ape/T2-x"), wt("ape/T3-x")],
            last_own: at(&[
                ("/wt/ape/T1-x", ago(4 * HOUR)),
                ("/wt/ape/T3-x", ago(4 * HOUR)),
            ]),
            started: at(&[("/wt/ape/T2-x", ago(4 * HOUR))]),
            ..state()
        },
        &[
            (1, Doing, &["4h since commit"]),
            (2, Owner, &["needs owner", "doing"]),
            (3, Doing, &["4h since commit"]),
        ],
        &["T3: quiet 4h (worktree, no commit)"],
    );
    classify(
        "doing beats new",
        State {
            tasks: vec![mk(1, "t", &[("status", "new")])],
            worktrees: vec![wt("ape/T1-x")],
            ..state()
        },
        &[(1, Doing, &["no commits"])],
        &[],
    );
    classify(
        "you: needs owner, kind owner, ask hides the mark",
        State {
            tasks: vec![
                ready(1, &[("status", "blocked"), ("needs", "owner")]),
                mk(2, "t", &[("kind", "owner"), ("status", "ready")]),
                with_ask(mk(3, "t", &[("kind", "owner"), ("status", "ready")]), "ok?"),
            ],
            ..state()
        },
        &[
            (1, Owner, &["needs owner"]),
            (2, Owner, &["needs owner"]),
            (3, Owner, &[]),
        ],
        &[],
    );
    classify(
        "you beats new",
        State {
            tasks: vec![mk(1, "t", &[("kind", "owner"), ("status", "new")])],
            ..state()
        },
        &[(1, Owner, &["needs owner"])],
        &[],
    );
    classify(
        "new: new, triage, from",
        State {
            tasks: vec![
                mk(1, "t", &[("status", "new")]),
                mk(2, "t", &[("status", "triage"), ("from", "web@3f2a9c1")]),
            ],
            ..state()
        },
        &[(1, New, &[]), (2, New, &["triage", "from web@3f2a9c1"])],
        &[],
    );
    classify(
        "blocked on an existing task",
        State {
            tasks: vec![
                ready(1, &[]),
                ready(2, &[("status", "blocked"), ("needs", "1")]),
            ],
            ..state()
        },
        &[(1, Ready, &[]), (2, Blocked, &["needs T1"])],
        &[],
    );
    classify(
        "blocked on a gone task",
        State {
            tasks: vec![ready(2, &[("status", "blocked"), ("needs", "0009")])],
            ..state()
        },
        &[(2, Blocked, &["needs T9 (gone)"])],
        &["T2: needs T9: all done; ape set T2 status=ready needs="],
    );
    classify(
        "blocked on dropped tasks: CHECK per dropped one, no all-done hint",
        State {
            tasks: vec![
                ready(1, &[]),
                ready(2, &[("status", "blocked"), ("needs", "1 9")]),
                ready(3, &[("status", "blocked"), ("needs", "8 9")]),
            ],
            dropped: HashMap::from([(9, true), (8, false)]),
            ..state()
        },
        &[
            (1, Ready, &[]),
            (2, Blocked, &["needs T1"]),
            (3, Blocked, &["needs T8 T9 (gone)"]),
        ],
        &[
            "T2: needs T9, dropped; ape set T2 needs=… (what replaces it), or drop T2",
            "T3: needs T9, dropped; ape set T3 needs=… (what replaces it), or drop T3",
        ],
    );
    classify(
        "blocked on several tasks: the mark lists the open ones",
        State {
            tasks: vec![
                ready(3, &[]),
                ready(7, &[]),
                ready(10, &[("status", "blocked"), ("needs", "3 5 07")]),
                ready(11, &[("status", "blocked"), ("needs", "5 3")]),
            ],
            ..state()
        },
        &[
            (3, Ready, &[]),
            (7, Ready, &[]),
            (10, Blocked, &["needs T3 T7"]),
            (11, Blocked, &["needs T3"]),
        ],
        &[],
    );
    classify(
        "blocked on several tasks, all gone",
        State {
            tasks: vec![ready(10, &[("status", "blocked"), ("needs", "3 5 7")])],
            ..state()
        },
        &[(10, Blocked, &["needs T3 T5 T7 (gone)"])],
        &["T10: needs T3 T5 T7: all done; ape set T10 status=ready needs="],
    );
    classify(
        "doing: detached worktree at the task's path (mid-rebase), any slug",
        State {
            tasks: vec![ready(1, &[]), ready(2, &[("area", "y/")])],
            worktree_dir: PathBuf::from("/wt"),
            worktrees: vec![
                Worktree {
                    detached: true,
                    ..path_wt("/wt/T1-old-name")
                },
                Worktree {
                    detached: true,
                    ..path_wt("/elsewhere/T2-x")
                },
            ],
            branches: vec![br("ape/T1-old-name"), br("ape/T2-x")],
            last_own: at(&[("/wt/T1-old-name", ago(HOUR))]),
            ..state()
        },
        &[(1, Doing, &["1h since commit"]), (2, Ready, &["paused"])],
        &[],
    );
    classify(
        "prunable worktree: not doing, paused, CHECK",
        State {
            tasks: vec![ready(1, &[])],
            worktrees: vec![Worktree {
                prunable: true,
                ..wt("ape/T1-x")
            }],
            branches: vec![br("ape/T1-x")],
            ..state()
        },
        &[(1, Ready, &["paused"])],
        &["T1: worktree /wt/ape/T1-x missing; ape pause T1 prunes it"],
    );
    classify(
        "several branches",
        State {
            tasks: vec![ready(1, &[])],
            worktrees: vec![wt("ape/T1-new")],
            branches: vec![br("ape/T1-old"), br("ape/T1-new")],
            ..state()
        },
        &[(1, Doing, &["no commits"])],
        &["T1: several branches: ape/T1-new, ape/T1-old; delete the stale one"],
    );
    classify(
        "ready: clashes when either is excl, sorted, paused",
        State {
            tasks: vec![
                ready(1, &[("area", "auth/")]),
                ready(2, &[("area", "ui/ auth/session"), ("excl", "yes")]),
                ready(3, &[("area", "db/")]),
                ready(4, &[("area", "ui/")]),
                ready(5, &[("area", "auth"), ("excl", "yes")]),
                ready(6, &[("area", "ui/x")]), // overlaps T4, neither excl: no clash
            ],
            worktrees: vec![wt("ape/T4-ui"), wt("ape/T1-auth")],
            branches: vec![
                br("ape/T1-auth"),
                br("ape/T4-ui"),
                br("ape/T2-x"),
                br("ape/T3-db"),
            ],
            ..state()
        },
        &[
            (1, Doing, &["no commits"]),
            (2, Ready, &["clashes T1, T4", "paused"]),
            (3, Ready, &["paused"]),
            (4, Doing, &["no commits"]),
            (5, Ready, &["clashes T1"]),
            (6, Ready, &[]),
        ],
        &[],
    );
    classify(
        "ready: excl on the task with a worktree; any overlap",
        State {
            tasks: vec![
                ready(1, &[("area", "."), ("excl", "yes")]),
                ready(2, &[("area", "docs/")]),
                ready(3, &[("area", "ui/")]),
            ],
            worktrees: vec![wt("ape/T1-fmt")],
            ..state()
        },
        &[
            (1, Doing, &["no commits"]),
            (2, Ready, &["clashes T1"]),
            (3, Ready, &["clashes T1"]),
        ],
        &[],
    );
    classify(
        "ready: real conflicts with a paused branch; regenerated only hidden; excl clash wins",
        State {
            tasks: vec![
                ready(1, &[("area", "a/")]),
                ready(2, &[("area", "b/")]),
                ready(3, &[("area", "x/"), ("excl", "yes")]),
                ready(4, &[("area", "x/y")]),
                ready(5, &[("area", "q/")]),
            ],
            worktrees: vec![wt("ape/T1-a"), wt("ape/T2-b"), wt("ape/T3-x")],
            branches: vec![
                br("ape/T1-a"),
                br("ape/T2-b"),
                br("ape/T3-x"),
                br("ape/T4-y"),
                br("ape/T5-q"),
            ],
            conflicts: HashMap::from([
                (
                    (4, 1),
                    conflict(&["a.go", "b.go", "c.go", "d.go", "e.go"], false),
                ),
                ((4, 2), conflict(&["gen.txt"], true)),
                ((4, 3), conflict(&["x/y/z.go"], false)),
                ((5, 2), conflict(&["go.sum"], false)),
            ]),
            ..state()
        },
        &[
            (1, Doing, &["no commits"]),
            (2, Doing, &["no commits"]),
            (3, Doing, &["no commits"]),
            (
                4,
                Ready,
                &[
                    "clashes T3",
                    "conflicts T1: a.go, b.go, c.go, +2 more",
                    "paused",
                ],
            ),
            (5, Ready, &["conflicts T2: go.sum", "paused"]),
        ],
        &[],
    );
    classify(
        "doing: conflicts with main, regenerated only said so",
        State {
            tasks: vec![
                ready(1, &[]),
                ready(2, &[("area", "y/")]),
                ready(3, &[("area", "z/")]),
            ],
            worktrees: vec![wt("ape/T1-a"), wt("ape/T2-b"), wt("ape/T3-c")],
            main_branch: "master".to_string(),
            main_conflicts: HashMap::from([
                (1, conflict(&["x/a.go"], false)),
                (2, conflict(&["corpus/e/expected.txt"], true)),
            ]),
            ..state()
        },
        &[
            (1, Doing, &["no commits", "conflicts master: x/a.go"]),
            (
                2,
                Doing,
                &[
                    "no commits",
                    "conflicts master in regenerated files only: corpus/e/expected.txt",
                ],
            ),
            (3, Doing, &["no commits"]),
        ],
        &[],
    );
    classify(
        "broken labels go to new",
        State {
            tasks: vec![
                mk(1, "t", &[]),
                mk(2, "t", &[("status", "done")]),
                mk(3, "t", &[("status", "blocked")]),
                mk(4, "t", &[("status", "blocked"), ("needs", "soon")]),
                mk(5, "t", &[("status", "blocked"), ("needs", "owner 3")]),
            ],
            ..state()
        },
        &[
            (1, New, &[]),
            (2, New, &[]),
            (3, New, &[]),
            (4, New, &[]),
            (5, New, &[]),
        ],
        &[],
    );
    classify(
        "branches and worktrees without a task; other branches ignored",
        State {
            tasks: vec![ready(1, &[])],
            worktrees: vec![
                Worktree {
                    branch: "main".to_string(),
                    ..path_wt("/main")
                },
                wt("ape/board"),
                wt("ape/T31-foo"),
                path_wt("/d"),
            ],
            branches: vec![
                br("ape/board"),
                br("ape/12-short"),
                br("ape/T31-foo"),
                br("ape/T32-bar"),
            ],
            ..state()
        },
        &[(1, Ready, &[])],
        &[
            "ape/T31-foo: worktree without a task",
            "ape/T32-bar: branch without a task",
        ],
    );
    classify(
        "problems and outdated",
        State {
            problems: vec![
                Problem {
                    num: 3,
                    file: "T3-x.md".to_string(),
                    msg: "invalid pri".to_string(),
                },
                Problem {
                    num: 0,
                    file: "notes.md".to_string(),
                    msg: "bad filename".to_string(),
                },
            ],
            outdated: true,
            ..state()
        },
        &[],
        &[
            "T3: invalid pri",
            "notes.md: bad filename",
            "_FRAMEWORK.md: outdated; run ape init",
        ],
    );
}

#[test]
fn build_since_commit() {
    for (ago_secs, mark, quiet) in [
        (0, "0m since commit", ""),
        (59 * MIN + 59, "59m since commit", ""),
        (HOUR, "1h since commit", ""),
        (3 * HOUR - 1, "2h since commit", ""),
        (
            3 * HOUR,
            "3h since commit",
            "T1: quiet 3h (worktree, no commit)",
        ),
        (
            48 * HOUR - 1,
            "47h since commit",
            "T1: quiet 47h (worktree, no commit)",
        ),
        (
            48 * HOUR,
            "2d since commit",
            "T1: quiet 2d (worktree, no commit)",
        ),
    ]
    .into_iter()
    .map(|(secs, mark, quiet)| (Some(secs), mark, quiet))
    .chain([(None, "0m since commit", "")])
    {
        // None: a commit a minute in the future
        let last = ago_secs.map_or(now() + Duration::from_secs(MIN), ago);
        let s = State {
            tasks: vec![mk(1, "t", &[("status", "ready")])],
            worktrees: vec![wt("ape/T1-x")],
            last_own: at(&[("/wt/ape/T1-x", last)]),
            ..state()
        };
        let b = build(&s);
        assert_eq!(b.rows[0].marks, [mark], "{ago_secs:?} s ago: marks");
        let want: &[&str] = if quiet.is_empty() { &[] } else { &[quiet] };
        assert_eq!(b.check, want, "{ago_secs:?} s ago: check");
    }
}

#[test]
fn build_quiet_without_commits() {
    for (ago_secs, quiet) in [
        (3 * HOUR - 1, &[][..]),
        (4 * HOUR, &["T1: quiet 4h (no commits since start)"][..]),
    ] {
        let s = State {
            tasks: vec![mk(1, "t", &[("status", "ready")])],
            worktrees: vec![wt("ape/T1-x")],
            started: at(&[("/wt/ape/T1-x", ago(ago_secs))]),
            ..state()
        };
        let b = build(&s);
        assert_eq!(b.rows[0].marks, ["no commits"], "{ago_secs} s ago: marks");
        assert_eq!(b.check, quiet, "{ago_secs} s ago: check");
    }
}

#[test]
fn resolve() {
    let wts = [
        Worktree {
            branch: "main".to_string(),
            ..path_wt("/r")
        },
        Worktree {
            branch: "ape/T12-a".to_string(),
            ..path_wt("/r-wt/T12-a")
        },
        Worktree {
            detached: true,
            ..path_wt("/r-wt/T12-b")
        }, // mid-rebase
        Worktree {
            branch: "ape/T13-c".to_string(),
            ..path_wt("/r-wt/T13-c")
        }, // its branch decides, not its path
        Worktree {
            branch: "ape/T14-d".to_string(),
            ..path_wt("/r-wt/T12-d")
        }, // likewise
        Worktree {
            detached: true,
            ..path_wt("/other/T12-e")
        }, // outside the worktree dir
        Worktree {
            branch: "ape/T12-gone".to_string(),
            prunable: true,
            ..path_wt("/r-wt/T12-gone")
        },
    ];
    let brs = [
        br("ape/T12-z"),
        br("ape/T12-a"),
        br("ape/12-short"),
        br("main"),
        br("ape/T13-c"),
    ];
    let w = super::resolve(12, Path::new("/r-wt"), &wts, &brs);
    assert_eq!(w.branches, ["ape/T12-a", "ape/T12-z"]);
    let paths: Vec<&Path> = w.worktrees.iter().map(|x| x.path.as_path()).collect();
    assert_eq!(
        paths,
        [
            Path::new("/r-wt/T12-a"),
            Path::new("/r-wt/T12-b"),
            Path::new("/r-wt/T12-gone")
        ]
    );
    assert_eq!(w.branch(), "", "branch() with several");
    assert_eq!(
        w.live().map(|l| l.path.as_path()),
        Some(Path::new("/r-wt/T12-a")),
        "live()"
    );

    let gone = [Worktree {
        branch: "ape/T40-x".to_string(),
        prunable: true,
        ..path_wt("/r-wt/T40-x")
    }];
    let w = super::resolve(40, Path::new("/r-wt"), &gone, &[br("ape/T40-x")]);
    assert!(
        w.live().is_none() && w.branch() == "ape/T40-x",
        "prunable only: {w:?}"
    );
}

#[test]
fn build_order() {
    let s = State {
        tasks: vec![
            mk(9, "t", &[("status", "ready")]),
            mk(8, "t", &[("status", "ready"), ("pri", "2")]),
            mk(7, "t", &[("status", "new")]),
            mk(6, "t", &[("status", "ready"), ("pri", "1")]),
            mk(5, "t", &[("status", "ready"), ("pri", "2")]),
            mk(4, "t", &[("status", "ready"), ("pri", "bogus")]),
            mk(3, "t", &[("kind", "owner")]),
            mk(1, "t", &[("status", "ready")]),
            mk(2, "t", &[("kind", "owner"), ("pri", "3")]),
            mk(10, "t", &[("status", "new"), ("needs", "owner")]),
            mk(
                11,
                "t",
                &[("status", "blocked"), ("needs", "owner"), ("pri", "1")],
            ),
        ],
        ..state()
    };
    let order: Vec<u64> = build(&s).rows.iter().map(|r| r.task.num).collect();
    assert_eq!(order, [11, 2, 3, 10, 7, 6, 5, 8, 1, 4, 9]);
}

#[test]
fn build_done() {
    let subjects = [
        "done(T12): login works (code abc1234)",
        "set(T3): pri=1",
        "drop(T12345): dup of T3",
        "done x y",
        "done(T4):",
        "done T5 old-style: x",
        "done(x): y",
        "done(T6) no colon",
        "dropped(T7): x",
    ];
    let done = subjects
        .iter()
        .map(|s| LogEntry {
            time: UNIX_EPOCH,
            subject: s.to_string(),
        })
        .collect();
    let s = State { done, ..state() };
    assert_eq!(
        build(&s).done,
        [
            "T12  done  login works (code abc1234)",
            "T12345 drop  dup of T3",
            "T4   done"
        ]
    );
}

#[test]
fn fit() {
    let exact = "é".repeat(WIDTH);
    assert_eq!(
        super::render::fit(&exact),
        exact,
        "fit cut a line of exactly {WIDTH} chars"
    );
    assert_eq!(
        super::render::fit(&format!("{exact}x")),
        "é".repeat(WIDTH - 1) + "…",
        "super::render::fit({WIDTH}+1 chars)"
    );
    assert_eq!(
        super::render::fit(&("a".repeat(WIDTH - 2) + "  bc")),
        "a".repeat(WIDTH - 2) + "…",
        "fit kept the spaces before …"
    );
}

/// example_state is _FRAMEWORK.md's board example.
fn example_state() -> State {
    State {
        tasks: vec![
            with_ask(
                mk(
                    3,
                    "Approve the pricing page copy",
                    &[("kind", "owner"), ("pri", "1"), ("status", "ready")],
                ),
                "Ship the shorter copy? rec: yes; the long one tested worse.",
            ),
            mk(
                4,
                "OAuth login",
                &[
                    ("kind", "feat"),
                    ("pri", "1"),
                    ("status", "ready"),
                    ("area", "auth/"),
                ],
            ),
            mk(
                5,
                "Session expires early",
                &[
                    ("kind", "bug"),
                    ("pri", "1"),
                    ("status", "ready"),
                    ("area", "auth/session.go"),
                ],
            ),
            mk(
                7,
                "Export to CSV",
                &[
                    ("kind", "feat"),
                    ("pri", "2"),
                    ("status", "blocked"),
                    ("area", "export/"),
                    ("needs", "owner"),
                ],
            ),
            mk(
                9,
                "Upgrade the test runner",
                &[
                    ("kind", "chore"),
                    ("pri", "2"),
                    ("status", "ready"),
                    ("area", "ci/"),
                ],
            ),
            mk(
                11,
                "Dark mode flickers on load",
                &[("kind", "bug"), ("status", "new"), ("from", "web@3f2a9c1")],
            ),
            mk(
                12,
                "Split auth/ into packages",
                &[
                    ("kind", "chore"),
                    ("pri", "3"),
                    ("status", "ready"),
                    ("area", "auth/"),
                    ("excl", "yes"),
                ],
            ),
        ],
        worktrees: vec![
            Worktree {
                branch: "main".to_string(),
                ..path_wt("/r")
            },
            wt("ape/T4-oauth-login"),
        ],
        branches: vec![
            br("ape/T4-oauth-login"),
            br("ape/T9-test-runner"),
            br("ape/T31-foo"),
        ],
        last_own: at(&[("/wt/ape/T4-oauth-login", ago(12 * MIN))]),
        done: vec![LogEntry {
            time: UNIX_EPOCH,
            subject: "done(T2): signup form + validation; e2e green (code 8c1d2e4)".to_string(),
        }],
        conflicts: HashMap::from([((9, 4), conflict(&["go.mod"], false))]),
        main_conflicts: HashMap::from([(4, conflict(&["auth/session.go"], false))]),
        main_branch: "main".to_string(),
        ..state()
    }
}

fn everything_state() -> State {
    let task = |num, title, kv: &[(&str, &str)]| mk(num, title, kv);
    State {
        tasks: vec![
            with_ask(
                task(1, "Pick a database", &[("kind", "owner"), ("pri", "1"), ("status", "ready")]),
                "Postgres or SQLite? rec: SQLite.",
            ),
            task(2, "Buy the domain", &[("kind", "owner"), ("status", "new")]),
            task(3, "Billing", &[("kind", "feat"), ("pri", "2"), ("status", "blocked"), ("area", "billing/"), ("needs", "owner")]),
            with_ask(
                task(4, "Payments", &[("kind", "feat"), ("pri", "1"), ("status", "blocked"), ("area", "pay/"), ("needs", "owner")]),
                "Stripe or Paddle? Stripe has the better API and docs, Paddle handles VAT as merchant of record. \
                 rec: Stripe, since we're EU-only for now and can file VAT ourselves.",
            ),
            task(5, "Invoices", &[("kind", "feat"), ("pri", "2"), ("status", "blocked"), ("area", "invoice/"), ("needs", "owner")]),
            task(6, "Sign the contract", &[("kind", "owner"), ("pri", "1"), ("status", "ready")]),
            task(10, "Login", &[("kind", "feat"), ("pri", "1"), ("status", "ready"), ("area", "auth/")]),
            task(11, "Search", &[("kind", "feat"), ("pri", "2"), ("status", "ready"), ("area", "search/ ui/")]),
            task(12, "Stale thing", &[("kind", "chore"), ("pri", "3"), ("status", "ready"), ("area", "ci/")]),
            task(13, "Unlabelled work", &[("status", "ready")]),
            task(20, "Crash on save", &[("kind", "bug"), ("status", "new"), ("from", "app@1234567")]),
            task(21, "Slow start", &[("kind", "bug"), ("status", "triage")]),
            task(22, "Odd status", &[("kind", "bug"), ("status", "later")]),
            task(30, "Reports", &[("kind", "feat"), ("pri", "2"), ("status", "blocked"), ("area", "reports/"), ("needs", "11")]),
            task(31, "Exports", &[("kind", "feat"), ("pri", "3"), ("status", "blocked"), ("area", "export/"), ("needs", "99")]),
            task(
                32,
                "Launch",
                &[("kind", "feat"), ("pri", "2"), ("status", "blocked"), ("area", "launch/"), ("needs", "10 98 30")],
            ),
            task(
                40,
                "Session fix",
                &[("kind", "bug"), ("pri", "1"), ("status", "ready"), ("area", "auth/session ui/nav"), ("excl", "yes")],
            ),
            task(41, "Resume me", &[("kind", "spike"), ("pri", "2"), ("status", "ready"), ("area", "spikes/")]),
            task(42, "Nav polish", &[("kind", "feat"), ("status", "ready"), ("area", "ui")]),
            task(43, "Refunds", &[("kind", "feat"), ("pri", "2"), ("status", "ready"), ("area", "pay/refunds")]),
        ],
        problems: vec![
            Problem {
                num: 22,
                file: "T22-odd.md".to_string(),
                msg: "status later not in new, triage, ready, blocked".to_string(),
            },
            Problem { num: 0, file: "todo.md".to_string(), msg: "bad filename".to_string() },
        ],
        worktrees: vec![
            Worktree { branch: "main".to_string(), ..path_wt("/r") },
            wt("ape/T4-payments"),
            wt("ape/T5-invoices"),
            wt("ape/T6-contract"),
            wt("ape/T10-login"),
            wt("ape/T11-search"),
            wt("ape/T12-stale"),
            wt("ape/T13-unlabelled"),
            wt("ape/T50-orphan"),
        ],
        branches: [
            "ape/T10-login",
            "ape/T11-search",
            "ape/T12-stale",
            "ape/T13-unlabelled",
            "ape/T41-resume",
            "ape/T50-orphan",
            "ape/T51-gone",
            "ape/T4-payments",
            "ape/T5-invoices",
            "ape/T6-contract",
        ]
        .into_iter()
        .map(br)
        .collect(),
        last_own: at(&[
            ("/wt/ape/T4-payments", ago(20 * MIN)),
            ("/wt/ape/T6-contract", ago(HOUR)),
            ("/wt/ape/T10-login", ago(5 * MIN)),
            ("/wt/ape/T11-search", ago(26 * HOUR)),
            ("/wt/ape/T12-stale", ago(80 * HOUR)),
        ]),
        started: at(&[("/wt/ape/T13-unlabelled", ago(4 * HOUR))]),
        done: [
            "done(T5): signup form + validation (code 8c1d2e4)",
            "drop(T6): dup of T20",
            "done(T7): CSV and JSON importers, streaming, 40 MB in 1.2 s, round-trip tests green; left: XLSX and the \
             progress bar (T44) (code 1a2b3c4)",
            "done(T8): a",
            "done(T9): b",
            "done(T14): c", // beyond the first 5
        ]
        .into_iter()
        .map(|s| LogEntry { time: UNIX_EPOCH, subject: s.to_string() })
        .collect(),
        conflicts: HashMap::from([
            ((41, 10), conflict(&["corpus/a/expected.txt"], true)),
            ((41, 11), conflict(&["search/index.go", "ui/list.go"], false)),
        ]),
        main_conflicts: HashMap::from([
            (10, conflict(&["corpus/a/expected.txt"], true)),
            (11, conflict(&["a", "b", "c", "d"], false)),
        ]),
        main_branch: "main".to_string(),
        dropped: HashMap::from([(99, true)]),
        outdated: true,
        ..state()
    }
}

/// UPDATE_GOLDEN set rewrites testdata/*.golden from what render gives.
const UPDATE_GOLDEN: &str = "APE_UPDATE_GOLDEN";

#[test]
fn render_golden() {
    for (name, s) in [
        ("empty", state()),
        ("example", example_state()),
        ("everything", everything_state()),
    ] {
        let got = render(&build(&s));
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("src/board/testdata")
            .join(format!("{name}.golden"));
        if std::env::var_os(UPDATE_GOLDEN).is_some() {
            fs::write(&path, &got).unwrap();
        }
        let want = fs::read_to_string(&path).unwrap();
        assert_eq!(
            got,
            want,
            "render mismatch for {} ({UPDATE_GOLDEN}=1 to accept)",
            path.display()
        );
    }
}

/// render_matches_framework checks the example against _FRAMEWORK.md's own board, below its first line: that line's
/// counts include tasks the example doesn't show.
#[test]
fn render_matches_framework() {
    let doc = include_str!("../../framework/_FRAMEWORK.md");
    let block = doc
        .split_once("$ ape\n")
        .and_then(|(_, rest)| rest.split_once("```"))
        .map(|(block, _)| block);
    let block = block.expect("no `$ ape` block in _FRAMEWORK.md");
    let want_body = block.split_once('\n').map_or("", |(_, body)| body);
    let got = render(&build(&example_state()));
    let got_body = got.split_once('\n').map_or("", |(_, body)| body);
    assert_eq!(got_body, want_body, "board body differs from _FRAMEWORK.md");
}
