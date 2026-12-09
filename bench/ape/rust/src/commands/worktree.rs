use std::fs;
use std::path::Path;

use super::common::code_repo;
use super::{EXIT_CONFLICT, EXIT_USAGE, Env, fail};
use crate::Result;
use crate::board::{self, BRANCH_PREFIX, Work};
use crate::fsx;
use crate::gitx::{self, Repo, Worktree};
use crate::locate;
use crate::task;

use super::common::parse_num;

/// APE_LINK is the name of the symlink to the ape dir inside a task's worktree.
pub const APE_LINK: &str = "ape";

/// task_work finds task n's branch and worktrees as the board does (board::resolve); several branches is a
/// conflict.
pub fn task_work(env: &Env<'_>, n: u64) -> Result<Work> {
    let code = code_repo(env);
    let wts = code.worktrees()?;
    let brs = code.branches(BRANCH_PREFIX)?;
    let w = board::resolve(n, &locate::worktree_path(&env.main_root, ""), &wts, &brs);
    if w.branches.len() > 1 {
        let msg = format!(
            "{} has several branches: {}; delete the stale one",
            task::id(n),
            w.branches.join(", ")
        );
        return Err(fail(EXIT_CONFLICT, msg));
    }
    Ok(w)
}

/// tip is branch's commit; "" for no branch.
pub fn tip(code: Repo<'_>, branch: &str) -> Result<String> {
    if branch.is_empty() {
        return Ok(String::new());
    }
    code.run(&[
        "rev-parse",
        "--verify",
        &format!("refs/heads/{branch}^{{commit}}"),
    ])
}

/// check_removable fails unless removing wt loses nothing: it isn't the main worktree nor locked, and unless force,
/// a detached HEAD (mid-rebase, say) is merged into keep (gitx's merged) (a commit; named keep_name in messages) and
/// nothing is uncommitted (a conflict whose message ends "commit or stash, then <then>"). A worktree deleted by hand
/// can go. The ape link doesn't count as uncommitted.
pub fn check_removable(
    env: &Env<'_>,
    wt: &Worktree,
    force: bool,
    keep: &str,
    keep_name: &str,
    then: &str,
) -> Result<()> {
    if wt.prunable {
        return Ok(());
    }
    let path = wt.path.display();
    if same_path(&wt.path, &env.main_root) {
        let msg = format!(
            "{} is checked out in the main worktree {path}; check out another branch there first",
            wt.branch
        );
        return Err(fail(EXIT_CONFLICT, msg));
    }
    if wt.locked {
        return Err(fail(
            EXIT_CONFLICT,
            format!("worktree {path} is locked; git worktree unlock it"),
        ));
    }
    if force {
        return Ok(());
    }
    if wt.detached && !wt.head.is_empty() {
        let kept = !keep.is_empty() && code_repo(env).merged(&wt.head, keep)?;
        if !kept {
            let msg = format!(
                "worktree {path} is detached at commits not in {keep_name}; finish the rebase (or check out its \
                 branch), then {then}"
            );
            return Err(fail(EXIT_CONFLICT, msg));
        }
    }
    let dirt = gitx::dirty(&wt.path)?;
    if dirt.iter().any(|e| *e != format!("?? {APE_LINK}")) {
        let msg = format!("worktree {path} has uncommitted changes; commit or stash, then {then}");
        return Err(fail(EXIT_CONFLICT, msg));
    }
    Ok(())
}

/// remove_worktree removes wt, which check_removable passed (with the same force); one deleted by hand is pruned.
/// The ape link goes first: git refuses to remove a worktree with an untracked file, which the link is when the code
/// repo doesn't ignore it (start warned), and git mustn't follow it either way.
pub fn remove_worktree(code: Repo<'_>, wt: &Worktree, force: bool) -> Result<()> {
    if wt.prunable {
        code.run(&["worktree", "prune"])?;
        return Ok(());
    }
    let link = wt.path.join(APE_LINK);
    let target = fs::read_link(&link).ok();
    if target.is_some() {
        fs::remove_file(&link)?;
    }
    let path = wt.path.to_string_lossy();
    let args: &[&str] = if force {
        &["worktree", "remove", "--force", &path]
    } else {
        &["worktree", "remove", &path]
    };
    if let Err(err) = code.run(args) {
        if let Some(target) = target {
            let _ = std::os::unix::fs::symlink(target, &link); // put it back; the worktree stays usable
        }
        return Err(err);
    }
    Ok(())
}

/// same_path compares two paths after resolving symlinks.
pub fn same_path(a: &Path, b: &Path) -> bool {
    match (fs::canonicalize(a), fs::canonicalize(b)) {
        (Ok(ra), Ok(rb)) => ra == rb,
        _ => fsx::clean(a) == fsx::clean(b),
    }
}

/// one_num parses args that must be exactly one task number.
pub fn one_num(cmd: &str, args: &[String]) -> Result<u64> {
    match args {
        [id] => parse_num(id),
        _ => Err(fail(EXIT_USAGE, format!("usage: ape {cmd} <id>"))),
    }
}
