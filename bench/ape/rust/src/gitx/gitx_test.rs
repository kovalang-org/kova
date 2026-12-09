use std::fs;
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::{COMMIT_BUDGET, Repo, Worktree, contended, jitter};
use crate::testutil::{TempDir, git_env, helper_child};

/// new_repo makes an empty repo on branch main.
fn new_repo() -> TempDir {
    let dir = TempDir::new();
    let r = Repo::new(dir.path());
    git(r, &["init", "-q", "-b", "main"]);
    git(r, &["config", "user.name", "t"]);
    git(r, &["config", "user.email", "t@t"]);
    dir
}

fn git(r: Repo<'_>, args: &[&str]) -> String {
    r.run(args).unwrap_or_else(|err| panic!("{err}"))
}

fn write(r: Repo<'_>, name: &str, content: &str) {
    crate::testutil::write(&r.dir.join(name), content);
}

/// commit_all writes files and commits everything.
fn commit_all(r: Repo<'_>, msg: &str, files: &[&str]) {
    for f in files {
        write(r, f, &format!("{msg}\n"));
    }
    git(r, &["add", "-A"]);
    git(r, &["commit", "-q", "--allow-empty", "-m", msg]);
}

fn count(r: Repo<'_>) -> usize {
    git(r, &["rev-list", "--count", "HEAD"]).parse().unwrap()
}

fn paths(ps: &[&str]) -> Vec<String> {
    ps.iter().map(|p| p.to_string()).collect()
}

fn sorted_lines(s: &str) -> Vec<&str> {
    let mut l: Vec<&str> = s.split('\n').collect();
    l.sort();
    l
}

fn recent(t: SystemTime) -> bool {
    let now = SystemTime::now();
    let d = now.duration_since(t).unwrap_or_else(|e| e.duration());
    d < Duration::from_secs(60)
}

#[test]
fn run_error() {
    let dir = new_repo();
    let err = Repo::new(dir.path())
        .run(&["rev-parse", "--verify", "nosuchref"])
        .unwrap_err();
    assert!(
        err.to_string().contains("fatal: Needed a single revision"),
        "err = {err}, want git's stderr"
    );
}

#[test]
fn commit_exact_paths() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["mod.md", "del.md", "other.md"]);
    write(r, "tasks/new.md", "new\n");
    write(r, "mod.md", "changed\n");
    fs::remove_file(dir.path().join("del.md")).unwrap();
    write(r, "staged.md", "staged\n");
    git(r, &["add", "staged.md"]);
    write(r, "other.md", "unstaged change\n");

    r.commit("one", &paths(&["tasks/new.md", "mod.md", "del.md"]))
        .unwrap();
    let got = git(r, &["show", "--name-status", "--format=%s", "HEAD"]);
    let want = "one\n\nM\tmod.md\nD\tdel.md\nA\ttasks/new.md";
    assert_eq!(sorted_lines(&got), sorted_lines(want), "HEAD:\n{got}");
    assert_eq!(
        git(r, &["status", "--porcelain"]),
        "M other.md\nA  staged.md",
        "status after commit"
    );
}

#[test]
fn commit_nothing() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md", "gone.md"]);
    git(r, &["rm", "-q", "gone.md"]);
    git(r, &["commit", "-q", "-m", "rm"]);
    write(r, "staged.md", "x\n");
    git(r, &["add", "staged.md"]);
    // Unchanged, already deleted, never existed: nothing to commit, and other staged files don't count.
    r.commit("none", &paths(&["a.md", "gone.md", "never.md"]))
        .unwrap();
    assert_eq!(count(r), 2);
}

#[test]
fn commit_in_empty_repo() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    write(r, "a.md", "a\n");
    write(r, "b.md", "b\n");
    r.commit("init", &paths(&["a.md"])).unwrap();
    assert_eq!(git(r, &["ls-tree", "--name-only", "HEAD"]), "a.md");
}

#[test]
fn commit_waits_for_index_lock() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    let lock = dir.path().join(".git").join("index.lock");
    fs::write(&lock, "").unwrap();
    let remover = thread::spawn(move || {
        thread::sleep(Duration::from_millis(500));
        fs::remove_file(lock).unwrap();
    });
    write(r, "a.md", "changed\n");
    r.commit("after lock", &paths(&["a.md"])).unwrap();
    assert_eq!(git(r, &["log", "-1", "--format=%s"]), "after lock");
    // The commit doesn't need the shared index; its refresh waited for the lock.
    assert_eq!(
        git(r, &["status", "--porcelain"]),
        "",
        "status after commit"
    );
    remover.join().unwrap();
}

#[test]
fn commit_paths() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    let sha = r.commit_paths("none", &paths(&["never.md"])).unwrap();
    assert_eq!(
        sha, "",
        "commit_paths with nothing to commit in an empty repo"
    );
    assert!(
        !r.has_head().unwrap(),
        "nothing to commit in an empty repo made a commit"
    );
    write(r, "a.md", "a\n");
    let sha = r.commit_paths("first\n\nbody", &paths(&["a.md"])).unwrap();
    assert_eq!(
        sha,
        git(r, &["rev-parse", "HEAD"]),
        "commit_paths in an empty repo"
    );
    let sha = r.commit_paths("again", &paths(&["a.md"])).unwrap();
    assert_eq!(sha, "", "commit_paths with nothing to commit");
    assert_eq!(git(r, &["log", "-1", "--format=%B"]), "first\n\nbody");
    assert!(
        r.commit_paths("x", &[]).is_err(),
        "commit_paths without paths: no error"
    );
}

/// commit_ignores_shared_index: what's staged in the shared index, for paths or others, never reaches the commit;
/// paths are committed as they are on disk.
#[test]
fn commit_ignores_shared_index() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    write(r, "a.md", "staged\n");
    git(r, &["add", "a.md"]);
    write(r, "a.md", "on disk\n");
    write(r, "b.md", "staged too\n");
    git(r, &["add", "b.md"]);
    r.commit("one", &paths(&["a.md"])).unwrap();
    assert_eq!(git(r, &["show", "HEAD:a.md"]), "on disk");
    assert_eq!(git(r, &["ls-tree", "--name-only", "HEAD"]), "a.md");
    assert_eq!(git(r, &["status", "--porcelain"]), "A  b.md");
}

#[test]
fn commit_concurrent() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["base.md"]);
    const N: usize = 10;
    let names: Vec<String> = (0..N).map(|i| format!("tasks/{i:04}.md")).collect();
    for name in &names {
        write(r, name, "x\n");
    }
    thread::scope(|scope| {
        let committers: Vec<_> = names
            .iter()
            .map(|name| {
                scope.spawn(move || {
                    r.commit(&format!("c {name}"), std::slice::from_ref(name))
                        .map_err(|e| e.to_string())
                })
            })
            .collect();
        for (i, c) in committers.into_iter().enumerate() {
            c.join()
                .unwrap()
                .unwrap_or_else(|err| panic!("commit {i}: {err}"));
        }
    });
    assert_eq!(count(r), N + 1);
    assert_eq!(git(r, &["status", "--porcelain"]), "", "left uncommitted");
}

/// commit_with_hand_commits races commit against `git commit -- <path>` processes, each retried on contention as a
/// person would: every commit lands, with its content.
#[test]
fn commit_with_hand_commits() {
    for round in 0..3 {
        let dir = new_repo();
        let r = Repo::new(dir.path());
        const N: usize = 8;
        let hand = |i: usize| format!("hand/{i}.md");
        for i in 0..N {
            write(r, &hand(i), "old\n");
        }
        commit_all(r, "init", &[]);
        for i in 0..N {
            write(r, &hand(i), &format!("hand {i}\n"));
            write(r, &format!("ape/{i}.md"), &format!("ape {i}\n"));
        }
        let errs: Vec<String> = thread::scope(|scope| {
            let mut committers = Vec::new();
            for i in 0..N {
                committers.push(
                    scope.spawn(move || r.commit(&format!("ape {i}"), &[format!("ape/{i}.md")])),
                );
                committers.push(scope.spawn(move || {
                    let deadline = Instant::now() + COMMIT_BUDGET;
                    loop {
                        match r.run(&["commit", "-q", "-m", &format!("hand {i}"), "--", &hand(i)]) {
                            Err(err) if contended(&err) && Instant::now() <= deadline => {
                                thread::sleep(jitter())
                            }
                            result => return result.map(|_| ()),
                        }
                    }
                }));
            }
            committers
                .into_iter()
                .filter_map(|c| c.join().unwrap().err().map(|e| e.to_string()))
                .collect()
        });
        assert!(errs.is_empty(), "round {round}: {errs:?}");
        assert_eq!(
            count(r),
            2 * N + 1,
            "round {round}:\n{}",
            git(r, &["log", "--format=%s"])
        );
        for i in 0..N {
            for f in [hand(i), format!("ape/{i}.md")] {
                let want = format!("{} {i}", f.split('/').next().unwrap());
                assert_eq!(
                    git(r, &["show", &format!("HEAD:{f}")]),
                    want,
                    "round {round}: HEAD:{f}"
                );
            }
        }
    }
}

#[test]
fn branch_exists_and_delete_branch_at() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    let old = git(r, &["rev-parse", "HEAD"]);
    git(r, &["branch", "ape/T1-a"]);
    git(r, &["tag", "ape/T2-b"]); // a tag isn't a branch
    for (name, want) in [
        ("ape/T1-a", true),
        ("main", true),
        ("ape/T2-b", false),
        ("nosuch", false),
    ] {
        assert_eq!(
            r.branch_exists(name).unwrap(),
            want,
            "branch_exists({name})"
        );
    }

    git(r, &["switch", "-q", "ape/T1-a"]);
    commit_all(r, "work", &["b.md"]);
    git(r, &["switch", "-q", "main"]);
    assert!(
        r.delete_branch_at("ape/T1-a", &old).is_err(),
        "delete_branch_at with a stale sha: no error"
    );
    assert!(
        r.branch_exists("ape/T1-a").unwrap(),
        "delete_branch_at with a stale sha deleted the branch"
    );
    r.delete_branch_at("ape/T1-a", &git(r, &["rev-parse", "ape/T1-a"]))
        .unwrap();
    assert!(!r.branch_exists("ape/T1-a").unwrap(), "branch still there");
}

#[test]
fn dirty() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md", "old.md", ".gitignore"]);
    write(r, ".gitignore", "*.log\n");
    git(r, &["commit", "-qam", "ignore"]);
    assert_eq!(
        super::dirty(dir.path()).unwrap(),
        Vec::<String>::new(),
        "clean"
    );
    // Config that would hide untracked files from a plain `git status`.
    git(r, &["config", "status.showUntrackedFiles", "no"]);
    write(r, "new dir/n.md", "n\n");
    write(r, "x.log", "ignored\n");
    assert_eq!(
        super::dirty(dir.path()).unwrap(),
        ["?? new dir/"],
        "untracked"
    );
    write(r, "a.md", "changed\n");
    git(r, &["mv", "old.md", "renamed.md"]);
    let mut es = super::dirty(dir.path()).unwrap();
    es.sort();
    assert_eq!(es, [" M a.md", "?? new dir/", "R  renamed.md"]);
    assert!(
        super::dirty(&dir.path().join("nosuch")).is_err(),
        "dirty of a missing dir: no error"
    );
}

#[test]
fn worktrees_and_branches() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    let wt_dir = TempDir::new();
    let feat = wt_dir.path().join("T12-x");
    let det = wt_dir.path().join("det");
    let (feat_arg, det_arg) = (feat.to_str().unwrap(), det.to_str().unwrap());
    git(
        r,
        &["worktree", "add", "-q", "-b", "ape/T12-x", feat_arg, "main"],
    );
    git(r, &["worktree", "add", "-q", "--detach", det_arg, "main"]);
    git(r, &["worktree", "lock", "--reason", "usb disk", det_arg]);
    git(r, &["branch", "ape/T31-foo"]);
    git(r, &["branch", "wip"]);
    git(r, &["tag", "ape/T12-x"]); // makes %(refname:short) ambiguous

    let gone = wt_dir.path().join("gone");
    git(
        r,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "ape/T40-gone",
            gone.to_str().unwrap(),
            "main",
        ],
    );
    fs::remove_dir_all(&gone).unwrap();
    let head = git(r, &["rev-parse", "HEAD"]);

    let wt = |path: &Path, branch: &str| Worktree {
        path: path.to_path_buf(),
        branch: branch.to_string(),
        head: head.clone(),
        ..Worktree::default()
    };
    let want = [
        wt(dir.path(), "main"),
        wt(&feat, "ape/T12-x"),
        Worktree {
            detached: true,
            locked: true,
            ..wt(&det, "")
        },
        Worktree {
            prunable: true,
            ..wt(&gone, "ape/T40-gone")
        },
    ];
    assert_eq!(r.worktrees().unwrap(), want);

    let bs = r.branches("ape/").unwrap();
    for b in &bs {
        assert!(recent(b.last), "{}: last = {:?}", b.name, b.last);
    }
    let names: Vec<&str> = bs.iter().map(|b| b.name.as_str()).collect();
    assert_eq!(names, ["ape/T12-x", "ape/T31-foo", "ape/T40-gone"]);
}

#[test]
fn refs() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    let base = git(r, &["rev-parse", "HEAD"]);
    git(r, &["branch", "ape/T1-a"]);

    let head = r.head().unwrap();
    assert!(head == base && head.len() == 40, "head = {head}");
    assert_eq!(r.current_branch().unwrap(), "main");
    assert!(
        !r.ahead_of("ape/T1-a", "main").unwrap(),
        "ahead_of before commit"
    );
    assert_eq!(
        r.last_own_commit("ape/T1-a", "main").unwrap(),
        None,
        "last_own_commit before commit"
    );

    git(r, &["switch", "-q", "ape/T1-a"]);
    commit_all(r, "work", &["b.md"]);
    git(r, &["switch", "-q", "main"]);
    assert!(r.ahead_of("ape/T1-a", "main").unwrap(), "ahead_of");
    let last = r
        .last_own_commit("ape/T1-a", "main")
        .unwrap()
        .expect("last own commit");
    assert!(recent(last), "last_own_commit = {last:?}");
    assert!(
        !r.is_ancestor("ape/T1-a", "main").unwrap(),
        "is_ancestor(branch, main) before merge"
    );
    assert!(
        r.is_ancestor("main", "ape/T1-a").unwrap(),
        "is_ancestor(main, branch)"
    );
    assert!(
        r.is_ancestor("main", "main").unwrap(),
        "is_ancestor(main, main)"
    );
    assert!(
        r.is_ancestor("nosuch", "main").is_err(),
        "is_ancestor of a missing ref: no error"
    );

    git(r, &["switch", "-q", "--detach", "main"]);
    assert_eq!(r.current_branch().unwrap(), "", "current_branch detached");
}

#[test]
fn merged() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    commit_all(r, "init", &["a.md"]);
    git(r, &["switch", "-q", "-c", "ape/T1-a"]);
    commit_all(r, "one", &["b.md"]);
    commit_all(r, "two", &["c.md"]);
    git(r, &["switch", "-q", "main"]);
    commit_all(r, "other", &["d.md"]);
    let merged = |a: &str, b: &str, want: bool| {
        assert_eq!(r.merged(a, b).unwrap(), want, "merged({a}, {b})")
    };
    merged("main~1", "main", true); // ancestor
    merged("ape/T1-a", "main", false);

    git(r, &["merge", "-q", "--squash", "ape/T1-a"]);
    git(r, &["commit", "-q", "-m", "squash"]);
    merged("ape/T1-a", "main", true);
    commit_all(r, "later", &["a.md", "d.md"]); // main moves on elsewhere: merging still changes nothing
    merged("ape/T1-a", "main", true);

    git(r, &["rm", "-q", "c.md"]); // the branch's change undone on main: merging brings it back
    git(r, &["commit", "-q", "-m", "revert c"]);
    merged("ape/T1-a", "main", false);

    git(r, &["switch", "-q", "ape/T1-a"]); // a conflict isn't merged
    commit_all(r, "clash", &["a.md"]);
    git(r, &["switch", "-q", "main"]);
    merged("ape/T1-a", "main", false);

    assert!(
        r.merged("nosuch", "main").is_err(),
        "merged of a missing ref: no error"
    );
}

#[test]
fn log() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    assert_eq!(r.log(UNIX_EPOCH).unwrap(), [], "empty repo");
    let old = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        - 48 * 3600;
    write(r, "a.md", "old\n");
    git(r, &["add", "-A"]);
    git_env(
        dir.path(),
        &[("GIT_COMMITTER_DATE", &format!("@{old} +0000"))],
        &["commit", "-q", "-m", "old"],
    );
    commit_all(r, "done(T1): a", &["b.md"]);
    commit_all(r, "drop(T2): b", &["c.md"]);

    let es = r
        .log(SystemTime::now() - Duration::from_secs(24 * 3600))
        .unwrap();
    let subjects: Vec<&str> = es.iter().map(|e| e.subject.as_str()).collect();
    assert_eq!(subjects, ["drop(T2): b", "done(T1): a"]);
    assert!(recent(es[0].time), "time = {:?}", es[0].time);
    let all = r.log(UNIX_EPOCH).unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(all[2].time, UNIX_EPOCH + Duration::from_secs(old));
}

#[test]
fn paths_ever_touched() {
    let dir = new_repo();
    let r = Repo::new(dir.path());
    assert_eq!(
        r.paths_ever_touched("tasks").unwrap(),
        Vec::<String>::new(),
        "empty repo"
    );
    commit_all(r, "1", &["tasks/T1-a.md", "tasks/T2-b.md", "README.md"]);
    git(r, &["rm", "-q", "tasks/T1-a.md"]);
    git(r, &["commit", "-q", "-m", "2"]);
    git(r, &["mv", "tasks/T2-b.md", "tasks/T3-c.md"]);
    git(r, &["commit", "-q", "-m", "3"]);

    let mut ps = r.paths_ever_touched("tasks").unwrap();
    ps.sort();
    assert_eq!(ps, ["tasks/T1-a.md", "tasks/T2-b.md", "tasks/T3-c.md"]);
}

/// A git hook runs ape with GIT_DIR and friends set for the hook's repo; gitx works on its dir regardless. The
/// checks run in a child process of this test binary with those variables set (a test can't set its own
/// environment: the tests run in parallel threads of one process).
#[test]
fn ignores_repo_env() {
    if let Some(dirs) = std::env::var_os("APE_GITX_REPO_ENV") {
        let dirs = dirs.into_string().unwrap();
        let (mine, other) = dirs.split_once('\n').unwrap();
        return ignores_repo_env_child(Path::new(mine), Path::new(other));
    }
    let (mine, other) = (new_repo(), new_repo());
    let r = Repo::new(mine.path());
    commit_all(r, "mine", &["a.md"]);
    commit_all(Repo::new(other.path()), "other", &["b.md"]);
    let git_dir = other.path().join(".git");
    let s = |p: &Path| p.to_str().unwrap().to_string();
    let env = [
        (
            "APE_GITX_REPO_ENV",
            format!("{}\n{}", s(mine.path()), s(other.path())),
        ),
        ("GIT_DIR", s(&git_dir)),
        ("GIT_WORK_TREE", s(other.path())),
        ("GIT_INDEX_FILE", s(&git_dir.join("index"))),
        ("GIT_COMMON_DIR", s(&git_dir)),
        ("GIT_OBJECT_DIRECTORY", s(&git_dir.join("objects"))),
    ];
    let env: Vec<(&str, &str)> = env.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let out = helper_child("gitx::gitx_test::ignores_repo_env", &env)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success() && stdout.contains("1 passed"),
        "child:\n{stdout}"
    );
}

fn ignores_repo_env_child(mine: &Path, other: &Path) {
    let (r, other) = (Repo::new(mine), Repo::new(other));
    assert!(
        std::env::var_os("GIT_DIR").is_some(),
        "the child runs without GIT_DIR"
    );
    let want = git(r, &["rev-parse", "HEAD"]);
    assert_eq!(r.head().unwrap(), want);
    write(r, "c.md", "c\n");
    r.commit("add c", &paths(&["c.md"])).unwrap();
    assert_eq!(git(r, &["log", "-1", "--format=%s"]), "add c");
    assert_eq!(super::dirty(mine).unwrap(), Vec::<String>::new());
    assert_eq!(
        git(other, &["log", "-1", "--format=%s"]),
        "other",
        "other repo's last commit"
    );
}
