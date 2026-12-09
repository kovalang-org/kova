use std::collections::HashMap;
use std::fs::{self, File};
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use super::{Conflict, build};
use crate::framework;
use crate::testutil::{TempDir, write};

/// now is 2026-11-12 12:00 UTC.
fn now() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_794_484_800)
}

fn git_t(dir: &Path, args: &[&str]) {
    crate::testutil::git(
        dir,
        &[&["-c", "user.name=t", "-c", "user.email=t@t"], args].concat(),
    );
}

/// collect runs collect on a real code repo with an ape dir: a worktree without an own commit gets started
/// (its creation time), one with a commit doesn't; an unreadable task still counts and keeps its worktree's task.
#[test]
fn collect() {
    let tmp = TempDir::new();
    let (root, ape) = (tmp.path().join("repo"), tmp.path().join("repo").join("ape"));
    fs::create_dir_all(ape.join("tasks")).unwrap();
    write(&ape.join("_FRAMEWORK.md"), &framework::framework_md());
    write(
        &ape.join("tasks/T1-fresh.md"),
        "---\nkind: bug\npri: 1\nstatus: ready\narea: a/\n---\n# A\n",
    );
    write(
        &ape.join("tasks/T2-busy.md"),
        "---\nkind: bug\n\nstatus: ready\n---\n# Blank line\n",
    );
    git_t(&ape, &["init", "-q", "-b", "main"]);
    git_t(&root, &["init", "-q", "-b", "main"]);
    git_t(&root, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let (fresh, busy) = (
        tmp.path().join("repo-wt/T1-fresh"),
        tmp.path().join("repo-wt/T2-busy"),
    );
    git_t(
        &root,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "ape/T1-fresh",
            fresh.to_str().unwrap(),
        ],
    );
    git_t(
        &root,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "ape/T2-busy",
            busy.to_str().unwrap(),
        ],
    );
    git_t(&busy, &["commit", "-q", "--allow-empty", "-m", "work"]);
    let created = UNIX_EPOCH + Duration::from_secs(1_794_466_800); // 2026-11-12 07:00 UTC
    // The admin dir is named after the worktree's basename here; collect asks git for it.
    let commondir = File::options()
        .write(true)
        .open(root.join(".git/worktrees/T1-fresh/commondir"))
        .unwrap();
    commondir.set_modified(created).unwrap();
    // Activity in the worktree (an index write) doesn't move its creation time.
    write(&fresh.join("f"), "x");
    git_t(&fresh, &["add", "f"]);

    let s = super::collect(&ape, &root, now()).unwrap();
    assert!(
        s.tasks.len() == 2 && s.tasks[1].err.is_some(),
        "tasks = {:?}; want 2, the second unreadable",
        s.tasks
    );
    assert_eq!(
        s.started.get(&fresh),
        Some(&created),
        "started[{}]",
        fresh.display()
    );
    assert!(
        !s.started.contains_key(&busy) && s.last_own.contains_key(&busy),
        "ape/T2-busy: started = {:?}, last_own = {:?}; want no started, a last_own",
        s.started,
        s.last_own
    );
    let b = build(&s);
    assert!(
        !b.check
            .iter()
            .any(|l| l == "ape/T2-busy: worktree without a task"),
        "unreadable task lost its worktree: {:?}",
        b.check
    );
}

/// collect_conflicts runs the merge checks on real branches: a DOING task against main (real and regenerated-only
/// conflicts), a paused READY task against a DOING one, a clean pair; and dropped from the ape repo's log.
#[test]
fn collect_conflicts() {
    let tmp = TempDir::new();
    let (root, ape) = (tmp.path().join("repo"), tmp.path().join("repo").join("ape"));
    fs::create_dir_all(ape.join("tasks")).unwrap();
    let ready = "---\nkind: bug\npri: 1\nstatus: ready\narea: a/\n---\n# A\n";
    for name in ["T1-real", "T2-gen", "T3-paused", "T4-clean"] {
        write(&ape.join("tasks").join(format!("{name}.md")), ready);
    }
    write(
        &ape.join("tasks/T5-blocked.md"),
        "---\nkind: bug\npri: 1\nstatus: blocked\narea: a/\nneeds: T8 T9\n---\n# B\n",
    );
    git_t(&ape, &["init", "-q", "-b", "main"]);
    git_t(
        &ape,
        &["commit", "-q", "--allow-empty", "-m", "done(T8): landed"],
    );
    git_t(
        &ape,
        &[
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "drop(T9): never mind",
        ],
    );

    git_t(&root, &["init", "-q", "-b", "trunk"]);
    write(&root.join("f"), "one\n");
    write(&root.join("gen.txt"), "one\n");
    write(&root.join(".gitattributes"), "gen.txt linguist-generated\n");
    git_t(&root, &["add", "f", "gen.txt", ".gitattributes"]);
    git_t(&root, &["commit", "-q", "-m", "init"]);
    let edit = |dir: &Path, file: &str, text: &str| {
        write(&dir.join(file), text);
        git_t(dir, &["add", file]);
        git_t(dir, &["commit", "-q", "-m", text]);
    };
    let wt = |name: &str| {
        let p = tmp.path().join("repo-wt").join(name);
        git_t(
            &root,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                &format!("ape/{name}"),
                p.to_str().unwrap(),
            ],
        );
        p
    };
    edit(&wt("T1-real"), "f", "real\n");
    edit(&wt("T2-gen"), "gen.txt", "gen\n");
    git_t(&root, &["branch", "ape/T3-paused"]);
    edit(&wt("T4-clean"), "other", "x\n");
    git_t(&root, &["checkout", "-q", "ape/T3-paused"]);
    edit(&root, "f", "paused\n");
    git_t(&root, &["checkout", "-q", "trunk"]);
    edit(&root, "f", "main\n");
    edit(&root, "gen.txt", "main\n");

    let s = super::collect(&ape, &root, now()).unwrap();
    let conflict = |file: &str, regenerated| Conflict {
        files: vec![file.to_string()],
        regenerated,
    };
    let want_main = HashMap::from([(1, conflict("f", false)), (2, conflict("gen.txt", true))]);
    assert_eq!(
        (&s.main_conflicts, s.main_branch.as_str()),
        (&want_main, "trunk"),
        "main_conflicts"
    );
    assert_eq!(
        s.conflicts,
        HashMap::from([((3, 1), conflict("f", false))]),
        "conflicts"
    );
    assert_eq!(s.dropped, HashMap::from([(8, false), (9, true)]), "dropped");
}
