use std::fs;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use super::worktree_test::{WtProject, want_exit};
use super::{EXIT_USAGE, pause, start};
use crate::board::{build, collect, render};
use crate::testutil::git_env;

/// The board end to end: board::collect on real repos, then build and render.
#[test]
fn board() {
    let p = WtProject::new();
    p.task(
        "T2-signup-form",
        "Signup form",
        &["kind: feat", "pri: 1", "status: ready", "area: web/"],
    );
    p.task(
        "T3-pricing",
        "Approve the pricing page copy\n## Ask\nShip the shorter copy? rec: yes.",
        &["kind: owner", "pri: 1", "status: ready"],
    );
    p.task(
        "T4-oauth",
        "OAuth login",
        &["kind: feat", "pri: 1", "status: ready", "area: src/auth"],
    );
    p.task(
        "T5-session",
        "Session expires early",
        &[
            "kind: bug",
            "pri: 1",
            "status: ready",
            "area: src/",
            "excl: yes",
        ],
    );
    p.task(
        "T9-runner",
        "Upgrade the test runner",
        &["kind: chore", "pri: 2", "status: ready", "area: tools/"],
    );
    p.task(
        "T11-dark",
        "Dark mode flickers",
        &["kind: bug", "status: new", "from: web@3f2a9c1"],
    );
    p.task(
        "T12-wait",
        "Waits on 11",
        &[
            "kind: feat",
            "pri: 2",
            "status: blocked",
            "area: x/",
            "needs: 11",
        ],
    );
    p.task(
        "T13-orphan",
        "Waits on a gone task",
        &[
            "kind: feat",
            "pri: 3",
            "status: blocked",
            "area: y/",
            "needs: 99",
        ],
    );

    p.must_run(start, &["4"]);
    p.must_run(start, &["9"]);
    let runner = p.wt("T9-runner");
    p.write(&runner, "tools/run.sh", "echo\n");
    p.git(&runner, &["add", "-A"]);
    p.git(&runner, &["commit", "-q", "-m", "runner"]);
    p.must_run(pause, &["9"]);
    p.git(&p.root, &["branch", "ape/T31-foo"]);
    p.git(&p.ape, &["rm", "-q", "tasks/T2-signup-form.md"]);
    p.git(
        &p.ape,
        &[
            "commit",
            "-q",
            "-m",
            "done(T2): form + validation (code 8c1d2e4)",
        ],
    );

    let want = "ape: 7 tasks · 1 owner · 1 doing · 1 new · 2 blocked · 2 ready · 1 done 24h
CHECK
  ape/T31-foo: branch without a task
  T13: needs T99: all done; ape set T13 status=ready needs=
OWNER
  T3   owner p1  Approve the pricing page copy
       ? Ship the shorter copy? rec: yes.
DOING
  T4   feat  p1  OAuth login   [no commits]
NEW
  T11  bug       Dark mode flickers   [from web@3f2a9c1]
BLOCKED
  T12  feat  p2  Waits on 11   [needs T11]
  T13  feat  p3  Waits on a gone task   [needs T99 (gone)]
READY
  T5   bug   p1  Session expires early   [clashes T4]
  T9   chore p2  Upgrade the test runner   [paused]
DONE 24h
  T2   done  form + validation (code 8c1d2e4)
";
    assert_eq!(p.must_run(super::board, &[]), want);

    // A commit on the DOING branch, 4 h before "now": its age, and quiet in CHECK.
    let auth = p.wt("T4-oauth");
    let at = UNIX_EPOCH + Duration::from_secs(1_767_323_040); // 2026-01-02 03:04 UTC
    git_env(
        &auth,
        &[("GIT_COMMITTER_DATE", "2026-01-02T03:04:00Z")],
        &["commit", "-q", "--allow-empty", "-m", "wip"],
    );
    let s = collect(&p.ape, &p.root, at + Duration::from_secs(4 * 3600)).unwrap();
    assert_eq!(s.last_own.get(&auth), Some(&at), "last_own");
    let got = render(&build(&s));
    for line in [
        "  T4   feat  p1  OAuth login   [4h since commit]",
        "  T4: quiet 4h (worktree, no commit)",
    ] {
        assert!(
            got.split('\n').any(|l| l == line),
            "board lacks {line:?}:\n{got}"
        );
    }

    // Bad labels and an outdated (then missing) _FRAMEWORK.md show in CHECK; the board still renders.
    p.write(
        &p.ape,
        "tasks/T14-bad.md",
        "---\nkind: nope\nstatus: ready\n---\n# Bad\n",
    );
    p.write(&p.ape, "_FRAMEWORK.md", "old\n");
    let got = p.must_run(super::board, &[]);
    assert!(
        got.contains("\n  T14: ")
            && got.contains("\n  _FRAMEWORK.md: outdated; run ape init\nOWNER\n"),
        "board:\n{got}"
    );
    fs::remove_file(p.ape.join("_FRAMEWORK.md")).unwrap();
    assert!(
        collect(&p.ape, &p.root, SystemTime::now())
            .unwrap()
            .outdated,
        "missing _FRAMEWORK.md: not outdated"
    );

    want_exit(p.fails(super::board, &["extra"]), EXIT_USAGE, "");
}

/// Both repos without commits (a fresh `git init` + `ape init` before its commit): an empty board, no error.
#[test]
fn board_empty() {
    let p = WtProject::new();
    p.git(&p.root, &["update-ref", "-d", "HEAD"]);
    p.git(&p.ape, &["update-ref", "-d", "HEAD"]);
    let want = "ape: 0 tasks · 0 owner · 0 doing · 0 new · 0 blocked · 0 ready · 0 done 24h\n";
    assert_eq!(p.must_run(super::board, &[]), want);
}
