use std::fs;
use std::path::{Path, PathBuf};

use super::{Command, EXIT_CONFLICT, EXIT_NOT_FOUND, EXIT_USAGE, Env, Error};
use crate::framework;
use crate::locate;
use crate::testutil::{self, TempDir};

/// WtProject is a code repo with an ape dir set up by hand (as `ape init` would leave it), for start/pause/board.
pub struct WtProject {
    _tmp: TempDir,
    /// main root, symlink-free
    pub root: PathBuf,
    pub ape: PathBuf,
}

impl WtProject {
    pub fn new() -> WtProject {
        let tmp = TempDir::new();
        let root = tmp.path().join("repo");
        let ape = root.join("ape");
        let p = WtProject {
            _tmp: tmp,
            root,
            ape,
        };
        p.write(&p.root, ".gitignore", "/ape\n");
        p.write(&p.root, "src/main.go", "package main\n");
        p.git(&p.root, &["init", "-q", "-b", "main"]);
        p.git(&p.root, &["add", "-A"]);
        p.git(&p.root, &["commit", "-q", "-m", "code"]);

        p.write(&p.ape, "_FRAMEWORK.md", &framework::framework_md());
        p.write(&p.ape, "tasks/.keep", "");
        p.git(&p.ape, &["init", "-q", "-b", "main"]);
        p.git(&p.ape, &["add", "-A"]);
        p.git(&p.ape, &["commit", "-q", "-m", "init"]);
        p
    }

    pub fn write(&self, dir: &Path, name: &str, content: &str) {
        testutil::write(&dir.join(name), content);
    }

    pub fn git(&self, dir: &Path, args: &[&str]) -> String {
        testutil::git(dir, args)
    }

    /// task writes and commits tasks/<name>.md with header lines kv ("status: ready", ...) and a title.
    pub fn task(&self, name: &str, title: &str, kv: &[&str]) {
        let body = format!("---\n{}\n---\n# {title}\n", kv.join("\n"));
        self.write(&self.ape, &format!("tasks/{name}.md"), &body);
        self.git(&self.ape, &["add", "-A"]);
        self.git(&self.ape, &["commit", "-q", "-m", &format!("task {name}")]);
    }

    /// run runs cmd from the main root and returns what it printed, and its result.
    pub fn run(&self, cmd: Command, args: &[&str]) -> (String, crate::Result<()>) {
        let mut out = Vec::new();
        let mut env = Env {
            cwd: self.root.clone(),
            ape_dir: self.ape.clone(),
            main_root: self.root.clone(),
            out: &mut out,
            input: None,
        };
        let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
        let result = cmd(&mut env, &args);
        (String::from_utf8(out).unwrap(), result)
    }

    /// must_run runs cmd and panics on an error.
    pub fn must_run(&self, cmd: Command, args: &[&str]) -> String {
        let (out, result) = self.run(cmd, args);
        result.unwrap_or_else(|err| panic!("{args:?}: {err}"));
        out
    }

    /// fails runs cmd and returns its error.
    pub fn fails(&self, cmd: Command, args: &[&str]) -> crate::Result<()> {
        self.run(cmd, args).1
    }

    pub fn wt(&self, name: &str) -> PathBuf {
        locate::worktree_path(&self.root, name)
    }

    /// wt_dir is where start puts worktrees: <root>-wt.
    pub fn wt_dir(&self) -> PathBuf {
        locate::worktree_path(&self.root, "")
    }
}

/// want_exit checks result is an Error with code (and, if msg isn't "", that message).
pub fn want_exit(result: crate::Result<()>, code: u8, msg: &str) {
    let err = result.expect_err("no error");
    let e = err
        .downcast_ref::<Error>()
        .unwrap_or_else(|| panic!("err = {err}, want exit {code}"));
    assert_eq!(e.code, code, "err = {err}, want exit {code}");
    if !msg.is_empty() {
        assert_eq!(e.msg, msg);
    }
}

pub fn path_exists(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}

#[test]
fn start() {
    let p = WtProject::new();
    p.task(
        "T12-login",
        "Login",
        &["kind: feat", "pri: 1", "status: ready", "area: src/"],
    );

    let out = p.must_run(super::start, &["12"]);
    let wt = p.wt("T12-login");
    assert_eq!(out, format!("{}\nbranch ape/T12-login\n", wt.display()));
    assert_eq!(
        p.git(&wt, &["rev-parse", "--abbrev-ref", "HEAD"]),
        "ape/T12-login",
        "worktree's branch"
    );
    assert_eq!(
        p.git(&wt, &["rev-parse", "HEAD"]),
        p.git(&p.root, &["rev-parse", "HEAD"]),
        "branch at main's HEAD"
    );
    assert_eq!(fs::read_link(wt.join("ape")).unwrap(), p.ape, "ape link");
    assert_eq!(
        locate::ape_dir(&wt.join("src")).unwrap(),
        p.ape,
        "locate::ape_dir from the worktree"
    );
    assert_eq!(
        p.git(&wt, &["status", "--porcelain"]),
        "",
        "fresh worktree not clean"
    );

    want_exit(
        p.fails(super::start, &["12"]),
        EXIT_CONFLICT,
        &format!("taken: worktree {}", wt.display()),
    );
}

#[test]
fn start_refuses() {
    let p = WtProject::new();
    p.task("T1-idea", "Idea", &["kind: feat", "status: new"]);
    p.task(
        "T2-approve",
        "Approve",
        &["kind: owner", "pri: 1", "status: ready"],
    );
    p.task(
        "T3-wait",
        "Wait",
        &[
            "kind: feat",
            "pri: 1",
            "status: blocked",
            "area: x",
            "needs: 1",
        ],
    );

    for (args, code, msg) in [
        (&["1"][..], EXIT_USAGE, "T1 is new; triage it"),
        (
            &["3"],
            EXIT_USAGE,
            "T3 needs 1; once that's resolved: ape set T3 status=ready needs=",
        ),
        (
            &["2"],
            EXIT_USAGE,
            "T2 is kind owner; only the owner can do it",
        ),
        (&["9"], EXIT_NOT_FOUND, ""),
        (&["x"], EXIT_USAGE, ""),
        (&[], EXIT_USAGE, ""),
        (&["1", "2"], EXIT_USAGE, ""),
    ] {
        want_exit(p.fails(super::start, args), code, msg);
    }
    assert!(
        !path_exists(&p.wt_dir()),
        "a refused start made a worktree dir"
    );
}

#[test]
fn start_resumes_paused() {
    let p = WtProject::new();
    p.task(
        "T4-csv",
        "CSV",
        &["kind: feat", "pri: 2", "status: ready", "area: src/"],
    );
    p.must_run(super::start, &["4"]);
    let wt = p.wt("T4-csv");
    p.write(&wt, "src/csv.go", "package main\n");
    p.git(&wt, &["add", "-A"]);
    p.git(&wt, &["commit", "-q", "-m", "csv"]);
    let sha = p.git(&wt, &["rev-parse", "HEAD"]);

    assert_eq!(
        p.must_run(super::pause, &["4"]),
        "paused T4; branch ape/T4-csv kept\n"
    );
    assert!(!path_exists(&wt), "worktree still there after pause");
    assert_eq!(
        p.git(&p.root, &["rev-parse", "ape/T4-csv"]),
        sha,
        "branch moved"
    );

    p.git(
        &p.root,
        &["commit", "-q", "--allow-empty", "-m", "main moves on"],
    );
    p.must_run(super::start, &["4"]);
    assert_eq!(
        p.git(&wt, &["rev-parse", "HEAD"]),
        sha,
        "resumed elsewhere than the paused branch"
    );
    assert!(
        path_exists(&wt.join("src/csv.go")) && path_exists(&wt.join("ape/_FRAMEWORK.md")),
        "resumed worktree lacks the earlier commit or the ape link"
    );
}

#[test]
fn pause_dirty() {
    let p = WtProject::new();
    p.task(
        "T5-x",
        "X",
        &["kind: bug", "pri: 1", "status: ready", "area: src/"],
    );
    p.must_run(super::start, &["5"]);
    let wt = p.wt("T5-x");
    let want = format!(
        "worktree {} has uncommitted changes; commit or stash, then pause",
        wt.display()
    );

    p.write(&wt, "src/main.go", "package changed\n");
    want_exit(p.fails(super::pause, &["5"]), EXIT_CONFLICT, &want);
    p.git(&wt, &["checkout", "--", "src/main.go"]);

    p.write(&wt, "new.txt", "untracked\n");
    want_exit(p.fails(super::pause, &["5"]), EXIT_CONFLICT, &want);
    assert!(
        path_exists(&wt.join("ape")),
        "a refused pause removed the ape link"
    );
    fs::remove_file(wt.join("new.txt")).unwrap();

    p.must_run(super::pause, &["5"]);
    assert!(!path_exists(&wt), "worktree still there");
    assert!(
        path_exists(&p.ape.join("_FRAMEWORK.md")),
        "removing the worktree touched the ape dir behind the link"
    );
    want_exit(
        p.fails(super::pause, &["5"]),
        EXIT_USAGE,
        "T5 has no worktree; nothing to pause",
    );
    want_exit(p.fails(super::pause, &["6"]), EXIT_NOT_FOUND, "");
}

/// A code repo that doesn't ignore ape/: start warns, pause still works (the link is untracked, not ignored).
#[test]
fn ape_not_ignored() {
    let p = WtProject::new();
    p.git(&p.root, &["rm", "-q", ".gitignore"]);
    p.git(&p.root, &["commit", "-q", "-m", "no ignore"]);
    p.task(
        "T6-y",
        "Y",
        &["kind: chore", "pri: 3", "status: ready", "area: docs/"],
    );

    let out = p.must_run(super::start, &["6"]);
    assert!(
        out.ends_with(
            "\nwarning: ape/ not ignored by the code repo; run ape init in the main worktree\n"
        ),
        "out = {out:?}, want the warning"
    );
    p.must_run(super::pause, &["6"]);
    assert!(!path_exists(&p.wt("T6-y")), "worktree still there");
}

#[test]
fn pause_deleted_worktree() {
    let p = WtProject::new();
    p.task(
        "T7-z",
        "Z",
        &["kind: chore", "pri: 3", "status: ready", "area: docs/"],
    );
    p.must_run(super::start, &["7"]);
    fs::remove_dir_all(p.wt("T7-z")).unwrap();
    p.must_run(super::pause, &["7"]);
    assert!(
        !p.git(&p.root, &["worktree", "list"]).contains("T7-z"),
        "worktree still registered"
    );
    p.must_run(super::start, &["7"]); // and it can be started again
}
