use std::fs::{self, Permissions};
use std::io::Cursor;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use super::{Command, EXIT_CONFLICT, EXIT_NOT_FOUND, EXIT_USAGE, Env, Error};
use crate::framework;
use crate::locate;
use crate::testutil::{self, TempDir};

/// call runs cmd in cwd against an ape dir and main root (empty for init), with input as stdin, and returns what it
/// printed and its result.
fn call(
    cwd: &Path,
    ape: &Path,
    main_root: &Path,
    input: Option<String>,
    cmd: Command,
    args: &[&str],
) -> (String, crate::Result<()>) {
    let mut out = Vec::new();
    let input = input.map(|s| Box::new(Cursor::new(s)) as Box<dyn std::io::Read>);
    let mut env = Env {
        cwd: cwd.to_path_buf(),
        ape_dir: ape.to_path_buf(),
        main_root: main_root.to_path_buf(),
        out: &mut out,
        input,
    };
    let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
    let result = cmd(&mut env, &args);
    (String::from_utf8(out).unwrap(), result)
}

/// run_in runs cmd (init) in cwd and returns its output; it panics on an error.
fn run_in(cwd: &Path, cmd: Command, args: &[&str]) -> String {
    let (out, result) = call(cwd, Path::new(""), Path::new(""), None, cmd, args);
    result.unwrap_or_else(|err| panic!("{args:?}: {err}"));
    out
}

/// want_code checks result failed with code, having printed nothing; it returns the message.
fn want_code(args: &[&str], (out, result): (String, crate::Result<()>), code: u8) -> String {
    let err = result.expect_err("no error");
    let e = err
        .downcast_ref::<Error>()
        .unwrap_or_else(|| panic!("{args:?}: got {err}, want exit {code}"));
    assert_eq!(e.code, code, "{args:?}: got {err}, want exit {code}");
    assert_eq!(out, "", "{args:?}: failed but printed");
    e.msg.clone()
}

fn want_code_in(cwd: &Path, code: u8, cmd: Command, args: &[&str]) -> String {
    want_code(
        args,
        call(cwd, Path::new(""), Path::new(""), None, cmd, args),
        code,
    )
}

/// code_repo_t makes a code repo on branch main with one commit; it returns its resolved root (in the TempDir).
fn code_repo_t() -> (TempDir, PathBuf) {
    let tmp = TempDir::new();
    let root = tmp.path().join("proj");
    fs::create_dir(&root).unwrap();
    must_git(&root, &["init", "-q", "-b", "main"]);
    write_file(&root.join("README"), "hi\n");
    must_git(&root, &["add", "README"]);
    must_git(&root, &["commit", "-q", "-m", "first"]);
    (tmp, root)
}

/// Project is a code repo after ape super::init, and where commands run there.
pub struct Project {
    _tmp: TempDir,
    pub cwd: PathBuf,
    pub ape_dir: PathBuf,
    pub main_root: PathBuf,
    /// the next command's stdin
    pub input: Option<String>,
}

pub fn project() -> Project {
    let (tmp, root) = code_repo_t();
    run_in(&root, super::init, &[]);
    // Without init's task 1, so tests number their own tasks from 1.
    let ape_dir = root.join("ape");
    must_git(&ape_dir, &["rm", "-q", "tasks/T1-setup-ape.md"]);
    write_file(&ape_dir.join(".next"), "1\n");
    must_git(&ape_dir, &["commit", "-q", "--amend", "--no-edit", "-a"]);
    let (ape_dir, main_root) = locate::find_from(&root, None).unwrap();
    Project {
        _tmp: tmp,
        cwd: root,
        ape_dir,
        main_root,
        input: None,
    }
}

impl Project {
    pub fn call(&mut self, cmd: Command, args: &[&str]) -> (String, crate::Result<()>) {
        call(
            &self.cwd,
            &self.ape_dir,
            &self.main_root,
            self.input.take(),
            cmd,
            args,
        )
    }

    /// run runs cmd and returns its output; it panics on an error.
    pub fn run(&mut self, cmd: Command, args: &[&str]) -> String {
        let (out, result) = self.call(cmd, args);
        result.unwrap_or_else(|err| panic!("{args:?}: {err}"));
        out
    }

    /// want_code runs cmd and checks it fails with code; it returns the message.
    pub fn want_code(&mut self, code: u8, cmd: Command, args: &[&str]) -> String {
        want_code(args, self.call(cmd, args), code)
    }

    /// subjects is the ape repo's commit subjects, newest first.
    pub fn subjects(&self) -> Vec<String> {
        subjects(&self.ape_dir)
    }

    pub fn task_path(&self, name: &str) -> PathBuf {
        self.ape_dir.join("tasks").join(name)
    }

    pub fn head(&self) -> String {
        must_git(&self.ape_dir, &["rev-parse", "HEAD"])
    }
}

fn subjects(ape: &Path) -> Vec<String> {
    must_git(ape, &["log", "--format=%s"])
        .split('\n')
        .map(str::to_string)
        .collect()
}

pub fn must_git(dir: &Path, args: &[&str]) -> String {
    testutil::git(dir, args)
}

pub fn write_file(p: &Path, s: &str) {
    testutil::write(p, s);
}

pub fn read_file(p: &Path) -> String {
    fs::read_to_string(p).unwrap_or_else(|err| panic!("{}: {err}", p.display()))
}

pub fn exists(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}

/// start_t does what `ape start` does: branch, worktree, ape symlink. It returns the worktree path.
pub fn start_t(p: &Project, name: &str) -> PathBuf {
    let wt = locate::worktree_path(&p.main_root, name);
    must_git(
        &p.main_root,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            &format!("ape/{name}"),
            wt.to_str().unwrap(),
            "main",
        ],
    );
    symlink(&p.ape_dir, wt.join("ape")).unwrap();
    wt
}

/// commit_in commits a new file in dir.
fn commit_in(dir: &Path, file: &str) {
    write_file(&dir.join(file), &format!("{file}\n"));
    must_git(dir, &["add", file]);
    must_git(dir, &["commit", "-q", "-m", &format!("add {file}")]);
}

fn pointer() -> &'static str {
    framework::AGENTS_POINTER
}

#[test]
fn init_claude_md() {
    let (_tmp, root) = code_repo_t();
    write_file(&root.join("CLAUDE.md"), "# Claude\n");
    write_file(&root.join(".claude/CLAUDE.md"), "");
    let out = run_in(&root, super::init, &[]);
    for name in ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md"] {
        assert!(
            out.contains(&format!("{}: points at ape/\n", root.join(name).display())),
            "output lacks {name}:\n{out}"
        );
    }
    assert_eq!(
        read_file(&root.join("CLAUDE.md")),
        format!("{}\n# Claude\n", pointer())
    );
    assert_eq!(read_file(&root.join(".claude/CLAUDE.md")), pointer());
    assert!(
        out.ends_with(
            "commit .claude/CLAUDE.md, AGENTS.md and CLAUDE.md in the code repo: worktrees branch from HEAD\nnext: T1 \
             (ape/tasks/T1-setup-ape.md): move what's only yours into ape/, shared rules stay; read it before starting\n"
        ),
        "reminder:\n{out}"
    );
    must_git(&root, &["add", "-A"]);
    must_git(&root, &["commit", "-q", "-m", "ape"]);
    assert_eq!(run_in(&root, super::init, &[]), "up to date\n", "rerun");
}

#[test]
fn init_claude_imports_agents() {
    let (_tmp, root) = code_repo_t();
    write_file(&root.join("AGENTS.md"), "# Rules\n");
    write_file(&root.join("CLAUDE.md"), "@AGENTS.md\n");
    write_file(&root.join(".claude/CLAUDE.md"), "x\n@../AGENTS.md\n");
    run_in(&root, super::init, &[]);
    assert_eq!(read_file(&root.join("CLAUDE.md")), "@AGENTS.md\n");
    assert_eq!(
        read_file(&root.join(".claude/CLAUDE.md")),
        "x\n@../AGENTS.md\n"
    );

    let (_tmp2, root2) = code_repo_t();
    write_file(&root2.join("AGENTS.md"), "# Rules\n");
    symlink("AGENTS.md", root2.join("CLAUDE.md")).unwrap();
    run_in(&root2, super::init, &[]);
    assert!(
        fs::symlink_metadata(root2.join("CLAUDE.md"))
            .unwrap()
            .is_symlink(),
        "CLAUDE.md link replaced"
    );
    assert!(
        read_file(&root2.join("AGENTS.md")).starts_with(pointer()),
        "AGENTS.md lacks the pointer"
    );
}

#[test]
fn init() {
    let (_tmp, root) = code_repo_t();
    write_file(&root.join("AGENTS.md"), "# Rules\nbe nice\n");
    write_file(&root.join(".gitignore"), "/bin");

    let out = run_in(&root, super::init, &[]);
    let ape = root.join("ape");
    let (a, r) = (ape.display(), root.display());
    for want in [
        format!("{a}: created (git repo)"),
        format!("{a}/_FRAMEWORK.md: created"),
        format!("{a}/PROJECT.md: created"),
        format!("{a}/DECISIONS.md: created"),
        format!("{a}/tasks/.keep: created"),
        format!("{a}/tasks/T1-setup-ape.md: created"),
        format!("{a}/.next: created"),
        format!("{a}: committed init"),
        format!("{r}/.git/info/exclude: added /ape"),
        format!("{r}/AGENTS.md: points at ape/"),
    ] {
        assert!(
            out.contains(&format!("{want}\n")),
            "output lacks {want:?}:\n{out}"
        );
    }
    let fw = ape.join("_FRAMEWORK.md");
    assert_eq!(
        read_file(&fw),
        framework::framework_md(),
        "_FRAMEWORK.md isn't the embedded one"
    );
    assert_eq!(
        fs::metadata(&fw).unwrap().permissions().mode() & 0o777,
        0o444,
        "_FRAMEWORK.md mode"
    );
    assert_eq!(read_file(&ape.join(".next")), "2\n");
    assert_eq!(
        read_file(&ape.join("tasks/T1-setup-ape.md")),
        framework::SETUP_TASK,
        "task 1 isn't the setup task"
    );
    assert_eq!(
        must_git(&ape, &["ls-files"]),
        ".next\nDECISIONS.md\nPROJECT.md\n_FRAMEWORK.md\ntasks/.keep\ntasks/T1-setup-ape.md",
        "committed"
    );
    assert_eq!(
        must_git(&ape, &["status", "--porcelain"]),
        "",
        "ape repo dirty"
    );
    assert_eq!(read_file(&root.join(".gitignore")), "/bin");
    assert!(
        read_file(&root.join(".git/info/exclude")).ends_with("\n/ape\n"),
        "info/exclude"
    );
    let agents = read_file(&root.join("AGENTS.md"));
    assert_eq!(agents, format!("{}\n# Rules\nbe nice\n", pointer()));
    assert_eq!(
        must_git(&root, &["log", "--format=%s"]),
        "first",
        "init committed in the code repo"
    );

    // Twice: nothing changes.
    assert_eq!(
        run_in(&root, super::init, &[]),
        "up to date\ncommit AGENTS.md in the code repo: worktrees branch from HEAD\n",
        "second init"
    );
    assert_eq!(
        must_git(&ape, &["rev-list", "--count", "HEAD"]),
        "1",
        "second init committed"
    );
    assert_eq!(
        read_file(&root.join("AGENTS.md")),
        agents,
        "second init changed AGENTS.md"
    );

    // An outdated framework file and pointer block are rewritten; from a subdirectory too.
    fs::set_permissions(&fw, Permissions::from_mode(0o644)).unwrap();
    write_file(&fw, "old\n");
    fs::set_permissions(&fw, Permissions::from_mode(0o444)).unwrap();
    must_git(&ape, &["commit", "-q", "-am", "old"]);
    write_file(
        &root.join("AGENTS.md"),
        "x\n<!-- ape -->\nold pointer\n<!-- /ape -->\n\n# Rules\n",
    );
    let sub = root.join("sub");
    fs::create_dir(&sub).unwrap();
    let out = run_in(&sub, super::init, &[]);
    let want = format!(
        "{}: updated to {}\n{r}/AGENTS.md: points at ape/\ncommit AGENTS.md in the code repo: worktrees branch from HEAD\n",
        fw.display(),
        framework::VERSION
    );
    assert_eq!(out, want, "update output");
    assert_eq!(
        read_file(&fw),
        framework::framework_md(),
        "_FRAMEWORK.md not rewritten"
    );
    assert_eq!(
        fs::metadata(&fw).unwrap().permissions().mode() & 0o777,
        0o444,
        "rewritten _FRAMEWORK.md mode"
    );
    assert_eq!(
        subjects(&ape)[0],
        format!("framework: {}", framework::VERSION)
    );
    assert_eq!(
        read_file(&root.join("AGENTS.md")),
        format!("{}\nx\n# Rules\n", pointer())
    );
    assert!(
        !exists(&sub.join("ape")),
        "init from a subdirectory made ape/ there"
    );
}

/// No AGENTS.md, no info/: both created. A /ape line in .gitignore is left there, and ape/ is excluded anyway.
#[test]
fn init_no_agents_no_info() {
    let (_tmp, root) = code_repo_t();
    fs::remove_dir_all(root.join(".git/info")).unwrap();
    write_file(&root.join(".gitignore"), "/ape\n");
    run_in(&root, super::init, &[]);
    assert_eq!(read_file(&root.join("AGENTS.md")), pointer());
    assert_eq!(read_file(&root.join(".gitignore")), "/ape\n");
    assert_eq!(read_file(&root.join(".git/info/exclude")), "/ape\n");
}

/// Start right after super::init, nothing committed in the code repo: the worktree's ape link is ignored.
#[test]
fn init_then_start_clean() {
    let (_tmp, root) = code_repo_t();
    run_in(&root, super::init, &[]);
    let ape = root.join("ape");
    write_file(
        &ape.join("tasks/T2-x.md"),
        "---\nkind: chore\npri: 1\nstatus: ready\narea: x/\n---\n# X\n",
    );
    must_git(&ape, &["add", "-A"]);
    must_git(&ape, &["commit", "-q", "-m", "x"]);
    let (out, result) = call(&root, &ape, &root, None, super::start, &["2"]);
    result.unwrap();
    assert!(!out.contains("warning"), "start warned:\n{out}");
    let wt = locate::worktree_path(&root, "T2-x");
    assert_eq!(
        must_git(&wt, &["status", "--porcelain", "--untracked-files=all"]),
        "",
        "worktree status"
    );
}

#[test]
fn init_errors() {
    let not_repo = TempDir::new();
    want_code_in(not_repo.path(), EXIT_USAGE, super::init, &[]);
    assert!(
        !exists(&not_repo.path().join("ape")),
        "made ape/ outside a repo"
    );

    let (_tmp, root) = code_repo_t();
    want_code_in(&root, EXIT_USAGE, super::init, &["extra"]);

    let wt = root.parent().unwrap().join("linked");
    must_git(
        &root,
        &["worktree", "add", "-q", "-b", "other", wt.to_str().unwrap()],
    );
    let msg = want_code_in(&wt, EXIT_USAGE, super::init, &[]);
    assert!(
        msg.contains(root.to_str().unwrap()),
        "message doesn't name the main worktree: {msg}"
    );

    fs::create_dir(root.join("ape")).unwrap();
    want_code_in(&root, EXIT_USAGE, super::init, &[]);
}

#[test]
fn init_after_failed_commit() {
    let (_tmp, root) = code_repo_t();
    let ape = root.join("ape");
    // A first init whose commit failed leaves an ape repo without commits; rerunning finishes it.
    fs::create_dir(&ape).unwrap();
    must_git(&ape, &["init", "-q"]);
    write_file(&ape.join("PROJECT.md"), "mine\n");
    run_in(&root, super::init, &[]);
    assert_eq!(subjects(&ape), ["init: set up ape/"]);
    assert_eq!(
        read_file(&ape.join("PROJECT.md")),
        "mine\n",
        "overwrote PROJECT.md"
    );
}

#[test]
fn new() {
    let mut p = project();
    let out = p.run(
        super::new,
        &["login-timeout", "--kind", "bug", "--from=web@3f2a9c1"],
    );
    let path = p.task_path("T1-login-timeout.md");
    assert_eq!(out, format!("{}\n", path.display()));
    assert_eq!(
        read_file(&path),
        "---\nkind: bug\nstatus: new\nfrom: web@3f2a9c1\n---\n# login timeout\n\n"
    );
    p.run(super::new, &["--title", "Export  to\nCSV", "export"]);
    assert_eq!(
        read_file(&p.task_path("T2-export.md")),
        "---\nstatus: new\n---\n# Export to CSV\n\n"
    );
    assert_eq!(read_file(&p.ape_dir.join(".next")), "3\n");
    assert_eq!(
        p.subjects()[..2],
        ["new(T2): Export to CSV", "new(T1): login timeout"]
    );
    assert_eq!(
        must_git(&p.ape_dir, &["status", "--porcelain"]),
        "",
        "ape repo dirty"
    );

    for args in [
        &[][..],
        &["a", "b"],
        &["Bad"],
        &["a--b"],
        &["-x"],
        &["x", "--kind", "epic"],
        &["x", "--kind"],
        &["x", "--nope"],
    ] {
        p.want_code(EXIT_USAGE, super::new, args);
    }
    assert_eq!(
        read_file(&p.ape_dir.join(".next")),
        "3\n",
        "failed new changed .next"
    );
}

#[test]
fn new_labels_and_body() {
    let mut p = project();
    p.run(super::new, &["dep"]);
    p.input = Some("\nWhat happened.\n## Ask\nShip it? rec: yes.\n\n".to_string());
    p.run(
        super::new,
        &[
            "flaky",
            "--title",
            "Flaky login",
            "pri=2",
            "kind=bug",
            "area=auth/  web/",
            "status=blocked",
            "needs=1",
        ],
    );
    let want = "---\nkind: bug\npri: 2\nstatus: blocked\narea: auth/ web/\nneeds: T1\n---\n# Flaky login\n\n\
                What happened.\n## Ask\nShip it? rec: yes.\n";
    assert_eq!(read_file(&p.task_path("T2-flaky.md")), want);
    assert_eq!(p.subjects()[..2], ["new(T2): Flaky login", "new(T1): dep"]);
    assert_eq!(
        must_git(&p.ape_dir, &["status", "--porcelain"]),
        "",
        "ape repo dirty"
    );
    p.input = Some(" \n".to_string());
    p.run(super::new, &["blank", "--kind", "chore", "kind=feat"]);
    assert_eq!(
        read_file(&p.task_path("T3-blank.md")),
        "---\nkind: feat\nstatus: new\n---\n# blank\n\n"
    );

    for (code, msg, args) in [
        (EXIT_USAGE, "unknown key", &["x", "prio=1"][..]),
        (EXIT_USAGE, "bad pri", &["x", "pri=4"]),
        (
            EXIT_USAGE,
            "ready without pri, ready without area",
            &["x", "kind=bug", "status=ready"],
        ),
        (
            EXIT_USAGE,
            "needs on a task that isn't blocked",
            &["x", "needs=T1"],
        ),
        (
            EXIT_NOT_FOUND,
            "no T9",
            &["x", "status=blocked", "needs=T9"],
        ),
        (
            EXIT_USAGE,
            "can't need itself",
            &["x", "status=blocked", "needs=T4"],
        ),
    ] {
        let got = p.want_code(code, super::new, args);
        assert!(got.contains(msg), "{args:?}: {got:?} lacks {msg:?}");
    }
    assert_eq!(
        read_file(&p.ape_dir.join(".next")),
        "4\n",
        "refused new changed .next"
    );
}

#[test]
fn new_never_reuses() {
    let mut p = project();
    for s in ["a", "b", "c"] {
        p.run(super::new, &[s]);
    }
    p.run(super::drop, &["3", "gone"]);
    p.run(super::drop, &["2", "gone"]);
    p.run(super::new, &["d"]);
    assert!(
        exists(&p.task_path("T4-d.md")),
        "new after drops didn't take 4"
    );

    // Without .next: from history, though the highest tasks are deleted.
    p.run(super::drop, &["4", "gone"]);
    fs::remove_file(p.ape_dir.join(".next")).unwrap();
    p.run(super::new, &["e"]);
    assert!(
        exists(&p.task_path("T5-e.md")),
        "new without .next didn't take 5"
    );
    assert_eq!(read_file(&p.ape_dir.join(".next")), "6\n");

    // A stale .next doesn't duplicate a task in tasks/.
    write_file(&p.ape_dir.join(".next"), "2\n");
    p.run(super::new, &["f"]);
    assert!(
        exists(&p.task_path("T6-f.md")),
        "stale .next: didn't take 6"
    );

    write_file(&p.ape_dir.join(".next"), "x\n");
    p.want_code(EXIT_USAGE, super::new, &["g"]);
}

#[test]
fn set() {
    let mut p = project();
    let path = p.task_path("T1-thing.md");
    let body = "# Thing\r\nbody  with trailing spaces   \n\n## Ask\nwhy? rec: yes\n\n\n";
    write_file(
        &path,
        &format!("---\nkind:bug\nstatus: new\nzzz: keep\n---\n{body}"),
    );
    must_git(&p.ape_dir, &["add", "."]);
    must_git(&p.ape_dir, &["commit", "-q", "-m", "hand"]);

    let out = p.run(
        super::set,
        &["1", "pri=1", "status=ready", "area=web/  api/", "needs="],
    );
    let want = format!(
        "{}\nkind: bug\npri: 1\nstatus: ready\narea: web/ api/\nzzz: keep\nwarning: unknown key \"zzz\"\n",
        path.display()
    );
    assert_eq!(out, want);
    assert_eq!(
        read_file(&path),
        format!("---\nkind:bug\npri: 1\nstatus: ready\narea: web/ api/\nzzz: keep\n---\n{body}")
    );
    assert_eq!(
        p.subjects()[0],
        "set(T1): pri=1 status=ready area=web/ api/ needs="
    );

    // k= deletes; warnings for an incomplete task.
    let out = p.run(
        super::set,
        &["0001", "kind=", "status=blocked", "needs=owner"],
    );
    assert!(
        out.contains("\nwarning: missing kind\n") && !out.contains("kind:"),
        "output {out:?}"
    );
    assert_eq!(
        read_file(&path),
        format!(
            "---\npri: 1\nstatus: blocked\narea: web/ api/\nneeds: owner\nzzz: keep\n---\n{body}"
        )
    );

    // needs takes several tasks, whitespace collapsed, written as IDs.
    p.run(super::new, &["two"]);
    p.run(super::new, &["three"]);
    p.run(super::set, &["1", "needs= 2\t t3 "]);
    assert!(
        read_file(&path).contains("\nneeds: T2 T3\n"),
        "task:\n{}",
        read_file(&path)
    );

    let before = read_file(&path);
    let head = p.head();
    for args in [
        &["1"][..],
        &["x", "pri=1"],
        &["1", "pri"],
        &["1", "title=x"],
        &["1", "kind=epic"],
        &["1", "status=doing"],
        &["1", "pri=4"],
        &["1", "needs=me"],
        &["1", "needs=0"],
        &["1", "needs=owner 2"],
        &["1", "needs=2,3"],
        &["1", "pri=1", "status=nope"],
        &["1", "zzz="],
        &["1", "excl=no"],
    ] {
        p.want_code(EXIT_USAGE, super::set, args);
    }
    p.want_code(EXIT_NOT_FOUND, super::set, &["9", "pri=1"]);
    assert!(
        read_file(&path) == before && p.head() == head,
        "a failed set wrote"
    );
}

/// status=triage claims a task: a second claim is a conflict and writes nothing; other keys still set.
#[test]
fn set_triage_claim() {
    let mut p = project();
    p.run(super::new, &["bug"]);
    p.run(super::set, &["1", "status=triage"]);
    let head = p.head();
    for args in [
        &["1", "status=triage"][..],
        &["1", "kind=bug", "status=triage"],
    ] {
        assert_eq!(
            p.want_code(EXIT_CONFLICT, super::set, args),
            "T1 is already in triage"
        );
    }
    assert_eq!(p.head(), head, "a refused claim committed");
    p.run(
        super::set,
        &["1", "kind=bug", "pri=2", "area=x/", "status=ready"],
    );
    p.run(super::set, &["1", "status=triage"]); // back from ready: a claim again
}

#[test]
fn done() {
    let mut p = project();
    p.run(super::new, &["plain"]);
    let out = p.run(super::done, &["1", "nothing  to\nit"]);
    assert_eq!(
        out,
        format!("{} deleted\n", p.task_path("T1-plain.md").display())
    );
    assert!(!exists(&p.task_path("T1-plain.md")), "task still there");
    assert_eq!(p.subjects()[0], "done(T1): nothing to it");

    p.run(super::new, &["feature"]);
    let wt = start_t(&p, "T2-feature");
    commit_in(&wt, "feature.go");

    // Unmerged: refused, nothing touched.
    let msg = p.want_code(EXIT_CONFLICT, super::done, &["2", "shipped"]);
    assert!(msg.contains("not merged into main"), "message {msg:?}");
    must_git(
        &p.main_root,
        &["merge", "-q", "--ff-only", "ape/T2-feature"],
    );

    // Merged but dirty: refused, worktree and its ape link kept.
    write_file(&wt.join("scratch"), "x");
    let msg = p.want_code(EXIT_CONFLICT, super::done, &["2", "shipped"]);
    assert!(msg.contains("commit or stash"), "message {msg:?}");
    assert!(
        exists(&wt.join("ape")) && exists(&p.task_path("T2-feature.md")),
        "a refused done removed something"
    );
    fs::remove_file(wt.join("scratch")).unwrap();

    let out = p.run(super::done, &["2", "shipped"]);
    let want = format!(
        "{} deleted\nremoved worktree {}, branch ape/T2-feature\n",
        p.task_path("T2-feature.md").display(),
        wt.display()
    );
    assert_eq!(out, want);
    assert!(
        !exists(&wt) && !exists(&p.task_path("T2-feature.md")),
        "worktree or task left"
    );
    assert!(
        exists(&p.ape_dir.join("_FRAMEWORK.md")),
        "removing the worktree followed its ape link"
    );
    assert_eq!(
        must_git(&p.main_root, &["branch", "--list", "ape/*"]),
        "",
        "branch left"
    );
    let short = must_git(&p.main_root, &["rev-parse", "--short", "HEAD"]);
    assert_eq!(p.subjects()[0], format!("done(T2): shipped (code {short})"));
    assert_eq!(
        must_git(&p.ape_dir, &["status", "--porcelain"]),
        "",
        "ape repo dirty"
    );

    p.want_code(EXIT_NOT_FOUND, super::done, &["2", "again"]);
    p.run(super::new, &["x"]);
    for args in [
        &["3"][..],
        &["3", "  "],
        &["3", "a", "b"],
        &["x", "y"],
        &["3", "y", "--force"],
    ] {
        p.want_code(EXIT_USAGE, super::done, args);
    }
}

#[test]
fn done_merged_branch_no_worktree() {
    let mut p = project();
    p.run(super::new, &["paused"]);
    let wt = start_t(&p, "T1-paused");
    commit_in(&wt, "a");
    must_git(
        &p.main_root,
        &["worktree", "remove", "--force", wt.to_str().unwrap()],
    );
    must_git(&p.main_root, &["merge", "-q", "--ff-only", "ape/T1-paused"]);
    let out = p.run(super::done, &["1", "ok"]);
    assert!(
        out.ends_with("\nremoved branch ape/T1-paused\n"),
        "output {out:?}"
    );
}

/// A squash merge edited at merge time isn't merged by the tree check; --code names it, and is the sha recorded
/// though HEAD moved past it.
#[test]
fn done_code() {
    let mut p = project();
    p.run(super::new, &["edited"]);
    let wt = start_t(&p, "T1-edited");
    commit_in(&wt, "a.go");
    let root = p.main_root.clone();
    must_git(&root, &["merge", "-q", "--squash", "ape/T1-edited"]);
    write_file(&root.join("a.go"), "edited at merge\n");
    must_git(&root, &["commit", "-q", "-am", "squash"]);
    let squash = must_git(&root, &["rev-parse", "--short", "HEAD"]);
    commit_in(&root, "later.go");
    let other = must_git(&root, &["rev-parse", "HEAD"]);

    p.want_code(EXIT_CONFLICT, super::done, &["1", "ok"]);
    let branch_tip = must_git(&root, &["rev-parse", "ape/T1-edited"]);
    let suffixed = format!("ok (code {squash})");
    for args in [
        &["1", "ok", "--code", "nope"][..],
        &["1", "ok", "--code", &branch_tip], // squashed: not in main
        &["1", &suffixed],
    ] {
        p.want_code(EXIT_USAGE, super::done, args);
    }
    p.run(super::done, &["1", "ok", "--code", &squash]);
    assert_eq!(p.subjects()[0], format!("done(T1): ok (code {squash})"));
    assert!(
        !exists(&wt) && must_git(&root, &["branch", "--list", "ape/*"]).is_empty(),
        "worktree or branch left"
    );

    // Without a branch (an ape/-only task, or work done on main), --code is still recorded.
    p.run(super::new, &["onmain"]);
    p.run(super::done, &["2", "ok", &format!("--code={other}")]);
    assert_eq!(
        p.subjects()[0],
        format!("done(T2): ok (code {})", &other[..squash.len()])
    );
}

/// A squash merge (or a forge's) leaves the branch's tip out of main's history; done and drop take it as merged.
#[test]
fn finish_squash_merged() {
    let mut p = project();
    let root = p.main_root.clone();
    for (i, verb) in [super::done as Command, super::drop]
        .into_iter()
        .enumerate()
    {
        let name = format!("T{}-sq", i + 1);
        p.run(super::new, &["sq"]);
        let wt = start_t(&p, &name);
        commit_in(&wt, &format!("a{i}.go"));
        commit_in(&wt, &format!("b{i}.go"));
        must_git(&root, &["merge", "-q", "--squash", &format!("ape/{name}")]);
        must_git(&root, &["commit", "-q", "-m", "squash"]);
        let n = (i + 1).to_string();
        p.run(verb, &[&n, "ok"]);
        assert!(
            !exists(&wt) && must_git(&root, &["branch", "--list", "ape/*"]).is_empty(),
            "task {n}: worktree or branch left"
        );
    }

    // Squashed, then more work on the branch: not merged.
    p.run(super::new, &["more"]);
    let wt = start_t(&p, "T3-more");
    commit_in(&wt, "c.go");
    must_git(&root, &["merge", "-q", "--squash", "ape/T3-more"]);
    must_git(&root, &["commit", "-q", "-m", "squash"]);
    commit_in(&wt, "d.go");
    p.want_code(EXIT_CONFLICT, super::done, &["3", "ok"]);
    p.want_code(EXIT_CONFLICT, super::drop, &["3", "ok"]);
}

#[test]
fn drop() {
    let mut p = project();
    p.run(super::new, &["idea"]);
    let wt = start_t(&p, "T1-idea");
    commit_in(&wt, "half.go");
    write_file(&wt.join("dirty"), "x");

    let msg = p.want_code(EXIT_CONFLICT, super::drop, &["1", "not worth it"]);
    assert!(msg.contains("--force"), "message {msg:?}");
    assert!(
        exists(&wt) && exists(&p.task_path("T1-idea.md")),
        "a refused drop removed something"
    );
    p.run(super::drop, &["1", "not worth it", "--force"]);
    assert!(
        !exists(&wt) && !exists(&p.task_path("T1-idea.md")),
        "worktree or task left"
    );
    assert!(
        exists(&p.ape_dir.join("_FRAMEWORK.md")),
        "removing the worktree followed its ape link"
    );
    assert_eq!(
        must_git(&p.main_root, &["branch", "--list", "ape/*"]),
        "",
        "branch left"
    );
    assert_eq!(p.subjects()[0], "drop(T1): not worth it");

    // A branch with nothing unmerged goes without --force; a dirty worktree still needs it.
    p.run(super::new, &["empty"]);
    let wt = start_t(&p, "T2-empty");
    write_file(&wt.join("dirty"), "x");
    p.want_code(EXIT_CONFLICT, super::drop, &["2", "dup of T1"]);
    fs::remove_file(wt.join("dirty")).unwrap();
    p.run(super::drop, &["2", "dup of T1"]);
    assert!(
        !exists(&wt) && must_git(&p.main_root, &["branch", "--list", "ape/*"]).is_empty(),
        "worktree or branch left"
    );

    p.want_code(EXIT_NOT_FOUND, super::drop, &["2", "again"]);
    p.run(super::new, &["x"]);
    for args in [
        &["3"][..],
        &["3", ""],
        &["3", "a", "--forse"],
        &["--force", "3"],
    ] {
        p.want_code(EXIT_USAGE, super::drop, args);
    }
}

/// write_tasks writes and commits tasks by hand: name → header lines (without ---), title "# <name>".
fn write_tasks(p: &Project, tasks: &[(&str, &str)]) {
    for (name, header) in tasks {
        write_file(
            &p.task_path(&format!("{name}.md")),
            &format!("---\n{header}---\n# {name}\n"),
        );
    }
    must_git(&p.ape_dir, &["add", "."]);
    must_git(&p.ape_dir, &["commit", "-q", "-m", "hand"]);
}

const BLOCKED_ON: &str = "kind: feat\npri: 2\nstatus: blocked\narea: x/\nneeds: ";

/// done releases what waited on it in its own commit; drop releases nothing and says who still needs it.
#[test]
fn done_releases() {
    let mut p = project();
    write_tasks(
        &p,
        &[
            ("T1-base", "kind: feat\npri: 1\nstatus: ready\narea: x/\n"),
            ("T2-next", &format!("{BLOCKED_ON}T1\n")),
            ("T3-two", &format!("{BLOCKED_ON}T1 T4\n")),
            ("T4-other", "kind: feat\npri: 1\nstatus: ready\narea: y/\n"),
            ("T5-owner", &format!("{BLOCKED_ON}owner\n")),
            ("T6-edited", &format!("{BLOCKED_ON}T1\n")),
            ("T7-broken", "needs: T1\n"),
            ("T8-notready", "kind: feat\nstatus: triage\nneeds: T1\n"),
        ],
    );
    write_file(&p.task_path("T7-broken.md"), "needs: T1\nno header\n");
    must_git(&p.ape_dir, &["commit", "-q", "-am", "break T7"]);
    write_file(
        &p.task_path("T6-edited.md"),
        &format!("---\n{BLOCKED_ON}T1\n---\n# T6-edited\nhand edit\n"),
    );
    let before_owner = read_file(&p.task_path("T5-owner.md"));
    let before_broken = read_file(&p.task_path("T7-broken.md"));

    let out = p.run(super::done, &["1", "landed"]);
    assert_eq!(
        out,
        format!(
            "{} deleted\nreleased: T2 T6\n",
            p.task_path("T1-base.md").display()
        )
    );
    for (name, want) in [
        (
            "T2-next",
            "---\nkind: feat\npri: 2\nstatus: ready\narea: x/\n---\n# T2-next\n".to_string(),
        ),
        ("T3-two", format!("---\n{BLOCKED_ON}T4\n---\n# T3-two\n")),
        (
            "T6-edited",
            "---\nkind: feat\npri: 2\nstatus: ready\narea: x/\n---\n# T6-edited\nhand edit\n"
                .to_string(),
        ),
        (
            "T8-notready",
            "---\nkind: feat\nstatus: triage\n---\n# T8-notready\n".to_string(),
        ),
        ("T5-owner", before_owner),
        ("T7-broken", before_broken),
    ] {
        assert_eq!(
            read_file(&p.task_path(&format!("{name}.md"))),
            want,
            "{name}"
        );
    }
    assert_eq!(
        p.subjects()[..2],
        ["done(T1): landed", "edit(T6): hand edits"]
    );
    let files = must_git(&p.ape_dir, &["show", "--name-only", "--format=", "HEAD"]);
    let want = "tasks/T1-base.md\ntasks/T2-next.md\ntasks/T3-two.md\ntasks/T6-edited.md\ntasks/T8-notready.md";
    assert_eq!(files, want, "done commit");
    assert_eq!(
        must_git(&p.ape_dir, &["status", "--porcelain"]),
        "",
        "ape repo dirty"
    );

    // drop: T3 keeps needing T4, and the board says it was dropped.
    let out = p.run(super::drop, &["4", "not needed"]);
    let want = format!(
        "{} deleted\nstill needed by T3: ape set their needs to what replaces it, or drop them\n",
        p.task_path("T4-other.md").display()
    );
    assert_eq!(out, want);
    assert_eq!(
        must_git(&p.ape_dir, &["show", "--name-only", "--format=", "HEAD"]),
        "tasks/T4-other.md",
        "drop commit"
    );
    assert!(
        read_file(&p.task_path("T3-two.md")).contains("\nneeds: T4\n"),
        "drop released T3"
    );
    let board = p.run(super::board, &[]);
    for line in [
        "  T3   feat  p2  T3-two   [needs T4 (gone)]",
        "  T3: needs T4, dropped; ape set T3 needs=… (what replaces it), or drop T3",
    ] {
        assert!(
            board.contains(&format!("\n{line}\n")),
            "board lacks {line:?}:\n{board}"
        );
    }
}

/// set needs=… names open tasks only, never the task itself, and never closes a loop.
#[test]
fn set_needs_checks() {
    let mut p = project();
    write_tasks(
        &p,
        &[
            ("T1-a", "kind: feat\npri: 1\nstatus: ready\narea: x/\n"),
            ("T2-b", &format!("{BLOCKED_ON}T1\n")),
            ("T3-c", &format!("{BLOCKED_ON}T2\n")),
            ("T4-d", "kind: feat\npri: 1\nstatus: ready\narea: x/\n"),
            ("T5-e", "kind: feat\npri: 1\nstatus: ready\narea: x/\n"),
        ],
    );
    p.run(super::done, &["4", "landed"]);
    p.run(super::drop, &["5", "no"]);
    let head = p.head();
    let no_t9 = format!("no T9 in {}", p.ape_dir.join("tasks").display());
    for (code, args, msg) in [
        (
            EXIT_USAGE,
            &["1", "status=blocked", "needs=1"][..],
            "T1 can't need itself",
        ),
        (
            EXIT_USAGE,
            &["1", "needs=T4"],
            "T4 is done; nothing to wait for",
        ),
        (
            EXIT_USAGE,
            &["1", "needs=5"],
            "T5 was dropped; need what replaces it",
        ),
        (EXIT_NOT_FOUND, &["1", "needs=9"], &no_t9),
        (
            EXIT_USAGE,
            &["1", "needs=T3"],
            "needs would loop: T1 → T3 → T2 → T1; drop one of them",
        ),
        (
            EXIT_USAGE,
            &["2", "needs=T3 T1"],
            "needs would loop: T2 → T3 → T2; drop one of them",
        ),
    ] {
        assert_eq!(p.want_code(code, super::set, args), msg, "{args:?}");
    }
    assert_eq!(p.head(), head, "a refused set committed");
    p.run(super::set, &["3", "needs=T1 T2"]); // no loop: fine
    p.run(super::set, &["1", "needs=owner", "status=blocked"]);
    p.run(super::set, &["1", "needs=", "status=ready"]);
}
