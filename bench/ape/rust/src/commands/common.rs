use std::path::{Path, PathBuf};
use std::time::Duration;

use super::{EXIT_CONFLICT, EXIT_NOT_FOUND, EXIT_USAGE, Env, fail};
use crate::Result;
use crate::board::BRANCH_PREFIX;
use crate::fsx;
use crate::gitx::Repo;
use crate::lock::{self, Lock};
use crate::task::{self, Task, quote};

/// LOCK_TIMEOUT is how long a write command waits for another ape process (SPEC.md "Writes").
const LOCK_TIMEOUT: Duration = Duration::from_secs(30);

/// take_lock takes the ape lock; the command holds it until the Lock drops.
pub fn take_lock(env: &Env<'_>) -> Result<Lock> {
    match lock::acquire(&env.ape_dir, LOCK_TIMEOUT)? {
        Some(held) => Ok(held),
        None => Err(fail(
            EXIT_CONFLICT,
            format!(
                "lock held >{LOCK_TIMEOUT:?}: {}; another ape is stuck or slow",
                env.ape_dir.join(".git").join("ape.lock").display()
            ),
        )),
    }
}

/// ape_repo is the ape dir's own git repo.
pub fn ape_repo<'a>(env: &'a Env<'_>) -> Repo<'a> {
    Repo::new(&env.ape_dir)
}

/// code_repo is the code repo's main worktree.
pub fn code_repo<'a>(env: &'a Env<'_>) -> Repo<'a> {
    Repo::new(&env.main_root)
}

/// tasks_dir is <ape>/tasks.
pub fn tasks_dir(env: &Env<'_>) -> PathBuf {
    env.ape_dir.join("tasks")
}

/// parse_num parses a task ID argument: "T12", "t12" or "12".
pub fn parse_num(s: &str) -> Result<u64> {
    task::parse_id(s).ok_or_else(|| {
        fail(
            EXIT_USAGE,
            format!("{} isn't a task ID; IDs look like T12", quote(s)),
        )
    })
}

/// find_task loads task n, or fails with EXIT_NOT_FOUND.
pub fn find_task(env: &Env<'_>, n: u64) -> Result<Task> {
    let (tasks, _) = task::load(&tasks_dir(env))?;
    tasks.into_iter().find(|c| c.num == n).ok_or_else(|| {
        fail(
            EXIT_NOT_FOUND,
            format!("no {} in {}", task::id(n), tasks_dir(env).display()),
        )
    })
}

/// branch_name is the task's branch, ape/T12-slug.
pub fn branch_name(c: &Task) -> String {
    format!("{BRANCH_PREFIX}{}-{}", task::id(c.num), c.slug)
}

/// rel_path is p relative to the ape dir, for commits.
pub fn rel_path(env: &Env<'_>, p: &Path) -> String {
    p.strip_prefix(&env.ape_dir)
        .unwrap_or(p)
        .to_string_lossy()
        .into_owned()
}

/// subject is an ape commit's message: "<verb>(T12): <text>", Conventional Commits with the task's ID as scope.
pub fn subject(verb: &str, n: u64, text: &str) -> String {
    format!("{verb}({}): {text}", task::id(n))
}

/// commit_edits commits task c's own pending hand edits (tracked or not; that file only) on their own, as
/// "edit(T12): hand edits", so that a command that then rewrites or deletes it neither folds them into its commit
/// nor loses them. Nothing pending: no commit.
pub fn commit_edits(env: &Env<'_>, c: &Task) -> Result<()> {
    ape_repo(env).commit(
        &subject("edit", c.num, "hand edits"),
        &[rel_path(env, &c.path)],
    )
}

/// write_task writes c to its path.
pub fn write_task(c: &Task) -> Result<()> {
    Ok(fsx::write_atomic(&c.path, &c.bytes(), 0o644)?)
}
