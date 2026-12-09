use std::path::Path;

use super::{BRANCH_PREFIX, branch_num};
use crate::gitx::{Branch, Worktree};

/// Work is what task n has in the code repo (SPEC.md "Task's branch and worktree"): the board and every command
/// find it the same way, by number, whatever the task's current slug.
#[derive(Debug)]
pub struct Work {
    /// local ape/T12-* branches with n's number, sorted; more than one is a conflict
    pub branches: Vec<String>,
    /// worktrees on such a branch, or at <wt_dir>/T12-* with n's number on no task's branch (detached mid-rebase,
    /// say). Prunable ones (directory deleted by hand) are included.
    pub worktrees: Vec<Worktree>,
}

/// resolve finds task n's Work among the code repo's worktrees and branches; wt_dir is where `ape start` puts
/// worktrees (locate::worktree_path(main_root, "")).
pub fn resolve(n: u64, wt_dir: &Path, wts: &[Worktree], brs: &[Branch]) -> Work {
    let mut branches: Vec<String> = brs
        .iter()
        .filter(|b| branch_num(&b.name) == Some(n))
        .map(|b| b.name.clone())
        .collect();
    branches.sort();
    let num = |wt: &Worktree| match branch_num(&wt.branch) {
        None if wt.path.parent() == Some(wt_dir) => {
            let base = wt.path.file_name().unwrap_or_default().to_string_lossy();
            branch_num(&format!("{BRANCH_PREFIX}{base}"))
        }
        m => m,
    };
    let worktrees = wts
        .iter()
        .filter(|wt| num(wt) == Some(n))
        .cloned()
        .collect();
    Work {
        branches,
        worktrees,
    }
}

impl Work {
    /// branch is the task's branch: "" if it has none or several.
    pub fn branch(&self) -> &str {
        match self.branches.as_slice() {
            [b] => b,
            _ => "",
        }
    }

    /// live is the first worktree whose directory exists: the one that makes the task DOING.
    pub fn live(&self) -> Option<&Worktree> {
        self.worktrees.iter().find(|wt| !wt.prunable)
    }
}
