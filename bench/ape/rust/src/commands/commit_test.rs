use std::fs;

use super::EXIT_USAGE;
use super::write_test::{Project, must_git, project, start_t, write_file};

#[test]
fn commit() {
    let mut p = project();
    let ape = p.ape_dir.clone();
    write_file(&ape.join("ref/old.md"), "old\n");
    write_file(&ape.join("ref/gone.md"), "gone\n");
    must_git(&ape, &["add", "ref"]);
    must_git(&ape, &["commit", "-q", "-m", "ref"]);
    write_file(&ape.join("ref/old.md"), "changed\n");
    fs::remove_file(ape.join("ref/gone.md")).unwrap();
    write_file(&ape.join("ref/new.md"), "new\n");
    write_file(&ape.join("staged.md"), "staged\n");
    must_git(&ape, &["add", "staged.md"]);
    write_file(&ape.join("PROJECT.md"), "not named\n");

    // From the main root (ape/...), from inside ape/ (relative), and absolute.
    p.cwd = ape.join("ref");
    let old = p.main_root.join("ape/ref/old.md");
    let out = p.run(
        super::commit,
        &["-m", "notes", "new.md", old.to_str().unwrap(), "gone.md"],
    );
    let sha = out.strip_suffix('\n').unwrap_or_default();
    assert!(
        sha.len() >= 7 && sha.bytes().all(|b| b.is_ascii_hexdigit()),
        "printed {out:?}, want a short sha"
    );
    assert_eq!(
        out,
        format!("{}\n", must_git(&ape, &["rev-parse", "--short", "HEAD"])),
        "printed, HEAD is"
    );
    let got = must_git(&ape, &["show", "--name-status", "--format=%s", "HEAD"]);
    assert_eq!(got, "notes\n\nD\tref/gone.md\nA\tref/new.md\nM\tref/old.md");
    assert_eq!(
        must_git(&ape, &["status", "--porcelain"]),
        "M PROJECT.md\nA  staged.md",
        "status"
    );

    let n = p.subjects().len();
    assert_eq!(
        p.run(super::commit, &["-m", "again", "new.md", "gone.md"]),
        "nothing to commit\n"
    );
    assert_eq!(p.subjects().len(), n, "nothing to commit made a commit");
}

/// commit_through_worktree_link: from a worktree, ape/ is a symlink to the main root's; paths through it count as
/// inside the ape dir.
#[test]
fn commit_through_worktree_link() {
    let mut p = project();
    let ape = p.ape_dir.clone();
    let wt = start_t(&p, "T1-x");
    write_file(&ape.join("tasks/T1-x.md"), "---\nstatus: new\n---\n# x\n");
    p.cwd = wt.clone();
    p.run(super::commit, &["-m", "task", "ape/tasks/T1-x.md"]);
    p.cwd = wt.join("ape/tasks");
    write_file(&ape.join("ref/new dir/n.md"), "n\n");
    p.run(super::commit, &["-m", "note", "../ref/new dir/n.md"]);
    assert_eq!(p.subjects()[..2], ["note", "task"]);

    // Not found from the cwd → relative to the ape dir: an agent in its worktree names tasks/….
    p.cwd = wt.clone();
    write_file(
        &ape.join("tasks/T1-x.md"),
        "---\nstatus: new\n---\n# x, edited\n",
    );
    p.run(super::commit, &["-m", "edit", "tasks/T1-x.md"]);
    assert_eq!(
        must_git(&ape, &["show", "--name-only", "--format=%s", "HEAD"]),
        "edit\n\ntasks/T1-x.md"
    );
    // Both exist, the cwd's outside ape/ (the worktree's README): ape/'s wins.
    write_file(&ape.join("README"), "ape's\n");
    p.run(super::commit, &["-m", "readme", "README"]);
    assert_eq!(
        must_git(&ape, &["show", "--name-only", "--format=%s", "HEAD"]),
        "readme\n\nREADME"
    );
}

/// commit_prefers_ape: from the main root, a relative path that resolves outside ape/ is ape/'s when it exists there
/// or is in its HEAD.
#[test]
fn commit_prefers_ape() {
    let mut p = project();
    let (ape, root) = (p.ape_dir.clone(), p.main_root.clone());
    write_file(&root.join("DECISIONS.md"), "code's\n");
    write_file(&ape.join("DECISIONS.md"), "ape's, edited\n");
    write_file(&ape.join("ref/gone.md"), "gone\n");
    must_git(&ape, &["add", "ref"]);
    must_git(&ape, &["commit", "-q", "-m", "ref"]);
    fs::remove_file(ape.join("ref/gone.md")).unwrap();
    write_file(&root.join("ref/gone.md"), "code's\n");

    p.run(
        super::commit,
        &["-m", "both", "DECISIONS.md", "ref/gone.md"],
    );
    let got = must_git(&ape, &["show", "--name-status", "--format=%s", "HEAD"]);
    assert_eq!(got, "both\n\nM\tDECISIONS.md\nD\tref/gone.md");
    // Neither in ape/ nor in its HEAD: still the code repo's, refused.
    p.want_code(EXIT_USAGE, super::commit, &["-m", "x", "ref/gone.md"]);
}

/// A directory is the files under it that differ from HEAD: new (in new subdirectories too), edited, deleted;
/// ignored ones and other directories' changes stay out.
#[test]
fn commit_directory() {
    let mut p = project();
    let ape = p.ape_dir.clone();
    write_file(&ape.join("ref/audit/old.md"), "old\n");
    write_file(&ape.join("ref/audit/gone.md"), "gone\n");
    write_file(&ape.join("ref/kept/k.md"), "k\n");
    write_file(&ape.join("ref/dead/d.md"), "d\n");
    must_git(&ape, &["add", "ref"]);
    must_git(&ape, &["commit", "-q", "-m", "ref"]);
    write_file(&ape.join("ref/audit/old.md"), "changed\n");
    fs::remove_file(ape.join("ref/audit/gone.md")).unwrap();
    write_file(&ape.join("ref/audit/new/n*.md"), "n\n");
    write_file(&ape.join("ref/audit/x.log"), "ignored\n");
    write_file(&ape.join(".gitignore"), "*.log\n");
    write_file(&ape.join("ref/other.md"), "not named\n");
    fs::remove_dir_all(ape.join("ref/dead")).unwrap();

    p.cwd = p.main_root.clone();
    p.run(
        super::commit,
        &["-m", "audit", "ape/ref/audit/", "ref/kept", "ref/dead"],
    );
    let got = must_git(&ape, &["show", "--name-status", "--format=%s", "HEAD"]);
    assert_eq!(
        got,
        "audit\n\nD\tref/audit/gone.md\nA\tref/audit/new/n*.md\nM\tref/audit/old.md\nD\tref/dead/d.md"
    );
    assert_eq!(
        must_git(&ape, &["status", "--porcelain"]),
        "?? .gitignore\n?? ref/other.md",
        "status"
    );
    assert_eq!(
        p.run(super::commit, &["-m", "again", "ref/audit", "ref/kept"]),
        "nothing to commit\n"
    );
}

#[test]
fn commit_refuses() {
    let mut p: Project = project();
    write_file(&p.ape_dir.join("ref/a.md"), "a\n");
    let n = p.subjects().len();
    let further_out = p.main_root.parent().unwrap().to_str().unwrap().to_string();
    for args in [
        &["ape/ref/a.md"][..],                  // no message
        &["-m", " ", "ape/ref/a.md"],           // blank message
        &["-m", "x"],                           // no paths
        &["-m", "x", "README"],                 // in the code repo
        &["-m", "x", "ape/../README"],          // the same, spelt through ape/
        &["-m", "x", &further_out],             // further out
        &["-m", "x", "ape"],                    // the ape dir itself
        &["-m", "x", "ape/.git/config"],        // ape's git dir
        &["-m", "x", "ape/ref/a.md", "nope/b"], // one bad path refuses all
    ] {
        p.want_code(EXIT_USAGE, super::commit, args);
    }
    assert_eq!(p.subjects().len(), n, "a refused commit committed");
}
