use std::fs;

use super::worktree_test::{WtProject, path_exists, want_exit};
use super::{EXIT_CONFLICT, EXIT_USAGE, Env, board, done, drop, pause, set, start};
use crate::task::Field;

impl WtProject {
    /// board_has panics unless the board has every line in lines.
    pub fn board_has(&self, lines: &[&str]) {
        let got = self.must_run(board, &[]);
        for l in lines {
            assert!(
                format!("\n{got}").contains(&format!("\n{l}\n")),
                "board lacks {l:?}:\n{got}"
            );
        }
    }
}

/// A task renamed after start keeps its branch and worktree: every command finds them by number.
#[test]
fn renamed_task() {
    let p = WtProject::new();
    p.task(
        "T12-old",
        "Old",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(start, &["12"]);
    let wt = p.wt("T12-old");
    p.git(&p.ape, &["mv", "tasks/T12-old.md", "tasks/T12-new.md"]);
    p.git(&p.ape, &["commit", "-q", "-m", "rename"]);

    p.board_has(&["DOING", "  T12  feat  p1  Old   [no commits]"]);
    want_exit(
        p.fails(start, &["12"]),
        EXIT_CONFLICT,
        &format!("taken: worktree {}", wt.display()),
    );
    assert_eq!(
        p.must_run(pause, &["12"]),
        "paused T12; branch ape/T12-old kept\n",
        "pause"
    );
    assert_eq!(
        p.must_run(start, &["12"]),
        format!("{}\nbranch ape/T12-old\n", wt.display()),
        "resume"
    );
    p.git(&wt, &["commit", "-q", "--allow-empty", "-m", "work"]);
    p.git(&p.root, &["merge", "-q", "--ff-only", "ape/T12-old"]);
    let out = p.must_run(done, &["12", "ok"]);
    assert!(
        out.ends_with(&format!(
            "\nremoved worktree {}, branch ape/T12-old\n",
            wt.display()
        )),
        "done: {out:?}"
    );
    assert!(!path_exists(&wt), "worktree left");
}

#[test]
fn several_branches() {
    let p = WtProject::new();
    p.task(
        "T12-a",
        "A",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.git(&p.root, &["branch", "ape/T12-a"]);
    p.git(&p.root, &["branch", "ape/T12-b"]);
    let want = "T12 has several branches: ape/T12-a, ape/T12-b; delete the stale one";
    for (cmd, args) in [
        (start as super::Command, &["12"][..]),
        (pause, &["12"]),
        (done, &["12", "x"]),
        (drop, &["12", "x"]),
    ] {
        want_exit(p.fails(cmd, args), EXIT_CONFLICT, want);
    }
    p.board_has(&["  T12: several branches: ape/T12-a, ape/T12-b; delete the stale one"]);
    assert!(path_exists(&p.ape.join("tasks/T12-a.md")), "task gone");
}

/// A worktree detached mid-rebase still makes its task DOING, and its commits aren't lost to pause or done.
#[test]
fn detached_worktree() {
    let p = WtProject::new();
    p.task(
        "T12-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(start, &["12"]);
    let wt = p.wt("T12-x");
    let commit = |file: &str, msg: &str| {
        p.write(&wt, file, &format!("{msg}\n"));
        p.git(&wt, &["add", file]);
        p.git(&wt, &["commit", "-q", "-m", msg]);
    };
    commit("src/a.go", "on branch");
    p.git(&wt, &["checkout", "-q", "--detach"]);
    commit("src/b.go", "rebased, not on the branch yet");

    p.board_has(&["DOING", "  T12  feat  p1  X   [0m since commit]"]);
    want_exit(
        p.fails(start, &["12"]),
        EXIT_CONFLICT,
        &format!("taken: worktree {}", wt.display()),
    );
    let detached = |into: &str, then: &str| {
        format!(
            "worktree {} is detached at commits not in {into}; finish the rebase (or check out its branch), then {then}",
            wt.display()
        )
    };
    want_exit(
        p.fails(pause, &["12"]),
        EXIT_CONFLICT,
        &detached("ape/T12-x", "pause"),
    );
    p.git(&p.root, &["merge", "-q", "--ff-only", "ape/T12-x"]);
    want_exit(
        p.fails(done, &["12", "ok"]),
        EXIT_CONFLICT,
        &detached("main", "done"),
    );
    assert!(
        path_exists(&wt)
            && !p
                .git(&p.root, &["branch", "--list", "ape/T12-x"])
                .is_empty(),
        "a refused done removed something"
    );

    p.git(&wt, &["branch", "-f", "ape/T12-x", "HEAD"]);
    p.git(&wt, &["checkout", "-q", "ape/T12-x"]);
    p.git(&wt, &["checkout", "-q", "--detach"]); // detached within its branch: nothing to lose
    p.must_run(pause, &["12"]);
    assert!(!path_exists(&wt), "worktree left");
}

/// A worktree deleted by hand: not DOING, CHECK says so; start prunes it and starts again.
#[test]
fn deleted_worktree() {
    let p = WtProject::new();
    p.task(
        "T7-z",
        "Z",
        &["kind: chore", "pri: 3", "status: ready", "area: docs/"],
    );
    p.must_run(start, &["7"]);
    let wt = p.wt("T7-z");
    fs::remove_dir_all(&wt).unwrap();
    let missing = format!(
        "  T7: worktree {} missing; ape pause T7 prunes it",
        wt.display()
    );
    p.board_has(&["READY", "  T7   chore p3  Z   [paused]", &missing]);
    assert_eq!(
        p.must_run(start, &["7"]),
        format!("{}\nbranch ape/T7-z\n", wt.display()),
        "start"
    );
    p.board_has(&["DOING"]);
}

/// git's own clean check follows status.showUntrackedFiles; ape's doesn't, so untracked work is never deleted.
#[test]
fn untracked_hidden_by_config() {
    let p = WtProject::new();
    p.git(&p.root, &["config", "status.showUntrackedFiles", "no"]);
    p.task(
        "T5-x",
        "X",
        &["kind: bug", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(start, &["5"]);
    let wt = p.wt("T5-x");
    p.write(&wt, "notes.txt", "precious\n");

    let dirty = |then: &str| {
        format!(
            "worktree {} has uncommitted changes; commit or stash, then {then}",
            wt.display()
        )
    };
    want_exit(p.fails(pause, &["5"]), EXIT_CONFLICT, &dirty("pause"));
    want_exit(p.fails(done, &["5", "ok"]), EXIT_CONFLICT, &dirty("done"));
    want_exit(
        p.fails(drop, &["5", "no"]),
        EXIT_CONFLICT,
        &dirty("drop (or drop --force to discard them)"),
    );
    assert!(path_exists(&wt.join("notes.txt")), "untracked file deleted");
}

/// done deletes the branch at the commit it checked against main, whatever its upstream says.
#[test]
fn done_ignores_upstream() {
    let p = WtProject::new();
    p.task(
        "T3-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.git(&p.root, &["branch", "up"]);
    p.must_run(start, &["3"]);
    let wt = p.wt("T3-x");
    p.git(&wt, &["commit", "-q", "--allow-empty", "-m", "work"]);
    p.git(&p.root, &["branch", "-q", "-u", "up", "ape/T3-x"]);
    p.git(&p.root, &["merge", "-q", "--ff-only", "ape/T3-x"]);
    p.must_run(done, &["3", "ok"]);
    assert!(
        p.git(&p.root, &["branch", "--list", "ape/*"]).is_empty()
            && !path_exists(&p.ape.join("tasks/T3-x.md")),
        "branch or task left"
    );
}

#[test]
fn locked_worktree() {
    let p = WtProject::new();
    p.task(
        "T4-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(start, &["4"]);
    let wt = p.wt("T4-x");
    p.git(&p.root, &["worktree", "lock", wt.to_str().unwrap()]);
    let want = format!(
        "worktree {} is locked; git worktree unlock it",
        wt.display()
    );
    want_exit(p.fails(pause, &["4"]), EXIT_CONFLICT, &want);
    want_exit(p.fails(drop, &["4", "x", "--force"]), EXIT_CONFLICT, &want);
    want_exit(p.fails(done, &["4", "x"]), EXIT_CONFLICT, &want);
    assert!(
        path_exists(&wt.join("ape"))
            && !p.git(&p.root, &["branch", "--list", "ape/T4-x"]).is_empty(),
        "a refusal removed something"
    );
}

/// A branch checked out in the main worktree: taken; pause, done and drop refuse.
#[test]
fn branch_in_main_worktree() {
    let p = WtProject::new();
    p.task(
        "T8-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.git(&p.root, &["checkout", "-q", "-b", "ape/T8-x"]);
    let root = p.root.display();
    want_exit(
        p.fails(start, &["8"]),
        EXIT_CONFLICT,
        &format!("taken: worktree {root}"),
    );
    let want = format!(
        "ape/T8-x is checked out in the main worktree {root}; check out another branch there first"
    );
    want_exit(p.fails(pause, &["8"]), EXIT_CONFLICT, &want);
    assert!(!path_exists(&p.wt_dir()), "start made a worktree dir");
}

#[test]
fn start_no_commits() {
    let p = WtProject::new();
    p.task(
        "T1-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.git(&p.root, &["checkout", "-q", "--orphan", "fresh"]);
    want_exit(
        p.fails(start, &["1"]),
        EXIT_USAGE,
        "code repo has no commits; commit first",
    );
    assert!(!path_exists(&p.wt_dir()), "left a -wt dir");
}

/// set, done and drop first commit the task's own hand edits, alone, as "edit(Tn): hand edits"; other dirty files
/// stay so.
#[test]
fn edited_task() {
    let p = WtProject::new();
    p.task(
        "T2-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.task("T4-z", "Z", &["kind: feat"]);
    p.task("T5-v", "V", &["kind: feat"]);
    let log = |n: &str| p.git(&p.ape, &["log", "--format=%s", n]);
    p.write(
        &p.ape,
        "tasks/T2-x.md",
        "---\nkind: feat\npri: 1\nstatus: ready\narea: src/\n---\n# X\nbody\n",
    );
    p.write(&p.ape, "PROJECT.md", "dirty\n");
    p.write(
        &p.ape,
        "tasks/T4-z.md",
        "---\nkind: feat\n---\n# Z\nother task\n",
    );

    p.must_run(set, &["2", "pri=2"]);
    assert_eq!(log("-3"), "set(T2): pri=2\nedit(T2): hand edits\ntask T5-v");
    let edit = p.git(&p.ape, &["show", "HEAD~:tasks/T2-x.md"]);
    assert!(
        edit.contains("pri: 1") && edit.ends_with("# X\nbody"),
        "edit commit holds {edit:?}"
    );
    assert_eq!(
        p.git(&p.ape, &["show", "--format=", "--name-status", "HEAD~"]),
        "M\ttasks/T2-x.md",
        "edit commit touches"
    );
    assert_eq!(
        p.git(&p.ape, &["status", "--porcelain"]),
        "M tasks/T4-z.md\n?? PROJECT.md"
    );

    // Nothing pending: no edit commit.
    p.must_run(set, &["2", "pri=3"]);
    assert_eq!(log("-2"), "set(T2): pri=3\nset(T2): pri=2");

    // An untracked task (made by hand) is added by its edit commit.
    p.write(&p.ape, "tasks/T3-y.md", "---\nstatus: new\n---\n# Y\n");
    p.must_run(set, &["3", "kind=bug"]);
    assert_eq!(log("-2"), "set(T3): kind=bug\nedit(T3): hand edits");

    // done and drop: the edits are in history, then the task goes.
    for (cmd, n, verb, name) in [
        (done as super::Command, "T2", "done", "T2-x"),
        (drop, "t5", "drop", "T5-v"),
    ] {
        p.write(
            &p.ape,
            &format!("tasks/{name}.md"),
            "---\nkind: feat\n---\n# T\n## Progress\nhalf\n",
        );
        p.must_run(cmd, &[n, "why"]);
        let id = n.to_uppercase();
        assert_eq!(
            log("-2"),
            format!("{verb}({id}): why\nedit({id}): hand edits")
        );
        let edit = p.git(&p.ape, &["show", &format!("HEAD~:tasks/{name}.md")]);
        assert!(
            edit.ends_with("## Progress\nhalf"),
            "edit commit holds {edit:?}"
        );
    }
    assert_eq!(
        p.git(&p.ape, &["status", "--porcelain"]),
        "M tasks/T4-z.md\n?? PROJECT.md"
    );
}

/// A refused set or done commits nothing, the edit included.
#[test]
fn edited_task_refused() {
    let p = WtProject::new();
    p.task(
        "T2-x",
        "X",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(start, &["2"]);
    p.write(&p.wt("T2-x"), "src/new.go", "package main\n");
    p.git(&p.wt("T2-x"), &["add", "-A"]);
    p.git(&p.wt("T2-x"), &["commit", "-q", "-m", "work"]);
    p.write(
        &p.ape,
        "tasks/T2-x.md",
        "---\nkind: feat\n---\n# X\nedited\n",
    );
    let head = p.git(&p.ape, &["rev-parse", "HEAD"]);
    want_exit(
        p.fails(set, &["2", "pri=7"]),
        EXIT_USAGE,
        r#"T2: bad pri "7"; pri is 1, 2 or 3"#,
    );
    want_exit(
        p.fails(done, &["2", "x"]),
        EXIT_CONFLICT,
        "ape/T2-x not merged into main; merge first",
    );
    assert_eq!(
        p.git(&p.ape, &["rev-parse", "HEAD"]),
        head,
        "refused done committed"
    );
    assert_eq!(p.git(&p.ape, &["status", "--porcelain"]), "M tasks/T2-x.md");
}

#[test]
fn set_unreadable() {
    let p = WtProject::new();
    p.task("T2-x", "X", &["kind: feat"]);
    p.write(&p.ape, "tasks/T2-x.md", "no header\n");
    p.git(&p.ape, &["commit", "-q", "-am", "break it"]);
    let err = p
        .fails(set, &["2", "pri=2"])
        .expect_err("no error")
        .to_string();
    assert!(
        err.starts_with("T2 is unreadable: ") && err.ends_with("; fix the file by hand"),
        "err = {err}"
    );
    want_exit(p.fails(set, &["2", "pri=2"]), EXIT_USAGE, "");
}

/// A hand edit between set reading the task and writing it isn't overwritten.
#[test]
fn set_task_changed() {
    let p = WtProject::new();
    p.task("T2-x", "X", &["kind: feat"]);
    let path = p.ape.join("tasks/T2-x.md");
    let mut out = Vec::new();
    let mut env = Env {
        cwd: p.root.clone(),
        ape_dir: p.ape.clone(),
        main_root: p.root.clone(),
        out: &mut out,
        input: None,
    };
    let hand_edit = || fs::write(&path, "---\nkind: bug\n---\n# X\n").unwrap();
    let result = super::set::set_task(&mut env, 2, &[Field::new("pri", "2")], &hand_edit);
    want_exit(
        result,
        EXIT_CONFLICT,
        "T2 changed while ape set ran; run it again",
    );
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        "---\nkind: bug\n---\n# X\n",
        "task"
    );
}
