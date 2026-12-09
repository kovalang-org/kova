use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

use super::{NotFound, find_from};
use crate::testutil::{TempDir, git};

/// Project is <tmp>/repo (a git repo with ape/ in it) and a linked worktree <tmp>/repo-wt/T12-x whose `ape` links to
/// it; root is the resolved main root.
struct Project {
    _tmp: TempDir,
    root: PathBuf,
    wt: PathBuf,
}

fn setup() -> Project {
    let tmp = TempDir::new();
    let root = tmp.path().join("repo");
    fs::create_dir_all(root.join("src").join("deep")).unwrap();
    fs::create_dir_all(root.join("ape").join("tasks")).unwrap();
    fs::write(root.join("ape").join("_FRAMEWORK.md"), "").unwrap();
    git(&root, &["init", "-q", "-b", "main"]);
    git(
        &root,
        &[
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "init",
        ],
    );
    let wt = super::worktree_path(&root, "T12-x");
    git(
        &root,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "ape/T12-x",
            wt.to_str().unwrap(),
        ],
    );
    fs::create_dir_all(wt.join("src")).unwrap();
    symlink(root.join("ape"), wt.join("ape")).unwrap();
    Project {
        _tmp: tmp,
        root,
        wt,
    }
}

fn find_unset(cwd: &Path) -> crate::Result<(PathBuf, PathBuf)> {
    find_from(cwd, None)
}

/// find_from_each checks find from each cwd (as given, symlinks unresolved, as a shell's $PWD keeps them).
fn find_from_each(ape: &Path, root: &Path, cwds: &[(&str, PathBuf)]) {
    for (name, cwd) in cwds {
        let got =
            find_unset(cwd).unwrap_or_else(|err| panic!("{name}: find({}): {err}", cwd.display()));
        assert_eq!(
            got,
            (ape.to_path_buf(), root.to_path_buf()),
            "{name}: find({})",
            cwd.display()
        );
    }
}

#[test]
fn find() {
    let p = setup();
    let ape = p.root.join("ape");
    find_from_each(
        &ape,
        &p.root,
        &[
            ("root", p.root.clone()),
            ("nested subdir", p.root.join("src").join("deep")),
            ("inside ape", ape.clone()),
            ("inside ape/tasks", ape.join("tasks")),
            ("worktree", p.wt.clone()),
            ("worktree subdir", p.wt.join("src")),
            ("via worktree's ape", p.wt.join("ape").join("tasks")),
        ],
    );
    assert_eq!(
        super::ape_dir(&p.wt).unwrap(),
        ape,
        "ape_dir from the worktree"
    );
}

/// find_ape_elsewhere: the main root's `ape` is a symlink to a directory outside the repo (its own git repo). The
/// main root is still the code repo's, not the ape dir's parent.
#[test]
fn find_ape_elsewhere() {
    let p = setup();
    let ape = p.root.parent().unwrap().join("notes").join("ape");
    fs::create_dir_all(ape.parent().unwrap()).unwrap();
    fs::rename(p.root.join("ape"), &ape).unwrap();
    git(&ape, &["init", "-q"]);
    symlink(&ape, p.root.join("ape")).unwrap();
    find_from_each(
        &ape,
        &p.root,
        &[
            ("root", p.root.clone()),
            ("nested subdir", p.root.join("src").join("deep")),
            ("via root's ape", p.root.join("ape").join("tasks")),
            ("worktree", p.wt.join("src")),
            ("via worktree's ape", p.wt.join("ape").join("tasks")),
            ("worktree's ape itself", p.wt.join("ape")),
            ("via root's ape, itself", p.root.join("ape")),
        ],
    );
}

#[test]
fn ape_dir_not_found() {
    let p = setup();
    let err = find_unset(p.root.parent().unwrap()).unwrap_err();
    assert!(err.is::<NotFound>(), "err = {err}, want NotFound");
    // An ape/ without _FRAMEWORK.md isn't one.
    let other = p.root.parent().unwrap().join("other");
    fs::create_dir_all(other.join("ape").join("tasks")).unwrap();
    let err = find_unset(&other.join("ape").join("tasks")).unwrap_err();
    assert!(
        err.is::<NotFound>(),
        "ape/ without _FRAMEWORK.md: err = {err}, want NotFound"
    );
}

#[test]
fn find_env() {
    let p = setup();
    let ape = p.root.join("ape");
    let env = Some(OsString::from(p.wt.join("ape")));
    // Outside any repo: the ape dir's parent.
    let outside = TempDir::new();
    assert_eq!(
        find_from(outside.path(), env.clone()).unwrap(),
        (ape.clone(), p.root.clone()),
        "outside a repo"
    );
    // In a repo: that repo's main root, wherever $APE_DIR points.
    let other = p.root.parent().unwrap().join("other");
    fs::create_dir_all(other.join("sub")).unwrap();
    git(&other, &["init", "-q"]);
    assert_eq!(
        find_from(&other.join("sub"), env.clone()).unwrap(),
        (ape.clone(), other),
        "in another repo"
    );
    assert_eq!(
        find_from(&p.wt.join("src"), env).unwrap().1,
        p.root,
        "in a linked worktree"
    );
    let no_framework = Some(OsString::from(p.root.join("src")));
    assert!(
        find_from(&p.root, no_framework).is_err(),
        "$APE_DIR without _FRAMEWORK.md: no error"
    );
}

#[test]
fn worktree_path() {
    assert_eq!(
        super::worktree_path(Path::new("/a/repo"), "T12-x"),
        Path::new("/a/repo-wt/T12-x")
    );
}
