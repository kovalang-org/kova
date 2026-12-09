use super::common::{code_repo, find_task, take_lock};
use super::worktree::{check_removable, one_num, remove_worktree, task_work, tip};
use super::{EXIT_USAGE, Env, fail};
use crate::Result;
use crate::task;

/// pause runs `ape pause` with its arguments (after the subcommand name). See SPEC.md.
pub fn pause(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    let n = one_num("pause", args)?;
    let _lock = take_lock(env)?;
    pause_task(env, n)
}

fn pause_task(env: &mut Env<'_>, n: u64) -> Result<()> {
    find_task(env, n)?;
    let w = task_work(env, n)?;
    if w.worktrees.is_empty() {
        return Err(fail(
            EXIT_USAGE,
            format!("{} has no worktree; nothing to pause", task::id(n)),
        ));
    }
    let code = code_repo(env);
    let branch = w.branch();
    let keep = tip(code, branch)?;
    let keep_name = if branch.is_empty() {
        "a branch"
    } else {
        branch
    };
    for wt in &w.worktrees {
        check_removable(env, wt, false, &keep, keep_name, "pause")?;
    }
    for wt in &w.worktrees {
        remove_worktree(code, wt, false)?;
    }
    if branch.is_empty() {
        let _ = writeln!(env.out, "paused {}", task::id(n));
    } else {
        let _ = writeln!(env.out, "paused {}; branch {branch} kept", task::id(n));
    }
    Ok(())
}
