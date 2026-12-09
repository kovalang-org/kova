use std::fs;

use super::common::{
    ape_repo, code_repo, commit_edits, find_task, rel_path, subject, tasks_dir, write_task,
};
use super::worktree::{check_removable, remove_worktree, task_work, tip};
use super::{EXIT_CONFLICT, EXIT_USAGE, Env, fail};
use crate::Result;
use crate::gitx::Repo;
use crate::task::{self, Task};

/// finish is done and drop: task n's branch (if any) and any detached worktree of it must be merged into the main
/// root's HEAD (gitx's merged: squash merges count), unless force, and its worktrees clean; only then do its
/// worktrees, its branch and the task go, in one ape commit "<verb>(T12): <text>[ (code <sha>)]", after one
/// "edit(T12): hand edits" of the task's pending hand edits, if any. code (done --code) is the commit that merged the
/// task: it must be in the main root's HEAD, stands for the branch's merge check, and is the sha recorded (else
/// HEAD's, with a branch). done also releases the tasks that need n, in that same commit (release); drop leaves them
/// blocked and names them. A refusal leaves everything as it was.
pub fn finish(
    env: &mut Env<'_>,
    verb: &str,
    n: u64,
    text: &str,
    force: bool,
    code: &str,
) -> Result<()> {
    let c = find_task(env, n)?;
    let w = task_work(env, n)?;
    let repo = code_repo(env);
    let branch = w.branch();
    let mut head = String::new();
    if !branch.is_empty() || !w.worktrees.is_empty() || !code.is_empty() {
        head = repo.head()?;
    }
    let into = main_branch(repo);
    let mut code = code.to_string();
    if !code.is_empty() {
        let given = code;
        code = repo
            .run(&[
                "rev-parse",
                "--verify",
                "-q",
                &format!("{given}^{{commit}}"),
            ])
            .map_err(|_| {
                fail(
                    EXIT_USAGE,
                    format!("--code {given} isn't a commit in the code repo"),
                )
            })?;
        if !repo.is_ancestor(&code, &head)? {
            let msg = format!(
                "--code {given} isn't in {into}; name the commit that merged {}",
                task::id(n)
            );
            return Err(fail(EXIT_USAGE, msg));
        }
    }
    let sha = tip(repo, branch)?;
    if !branch.is_empty() && !force && code.is_empty() && !repo.merged(&sha, &head)? {
        let msg = if verb == "drop" {
            format!(
                "{branch} has commits not in {into}; merge them, or drop --force to discard them"
            )
        } else {
            format!("{branch} not merged into {into}; merge first")
        };
        return Err(fail(EXIT_CONFLICT, msg));
    }
    let then = if verb == "drop" {
        "drop (or drop --force to discard them)"
    } else {
        "done"
    };
    for wt in &w.worktrees {
        check_removable(env, wt, force, &head, &into, then)?;
    }

    let mut gone = Vec::new(); // what went besides the task, for the output
    for wt in &w.worktrees {
        remove_worktree(repo, wt, force)?;
        gone.push(format!("worktree {}", wt.path.display()));
    }
    if !branch.is_empty() {
        // At the commit checked above: a commit made to it since fails this instead of being lost.
        repo.delete_branch_at(branch, &sha)?;
        gone.push(format!("branch {branch}"));
        if verb == "done" && code.is_empty() {
            code = head;
        }
    }
    let mut suffix = String::new();
    if !code.is_empty() {
        suffix = format!(" (code {})", repo.run(&["rev-parse", "--short", &code])?);
    }
    // Last, so that a refusal commits nothing and a hand edit has the least time to land after it and be lost.
    commit_edits(env, &c)?;
    let mut needers = needed_by(env, n)?;
    let mut paths = vec![rel_path(env, &c.path)];
    let mut released = Vec::new();
    if verb == "done" {
        released = release(env, n, &mut needers)?;
        paths.extend(needers.iter().map(|d| rel_path(env, &d.path)));
    }
    fs::remove_file(&c.path)?;
    ape_repo(env).commit(&subject(verb, n, &format!("{text}{suffix}")), &paths)?;
    let _ = writeln!(env.out, "{} deleted", c.path.display());
    if !gone.is_empty() {
        let _ = writeln!(env.out, "removed {}", gone.join(", "));
    }
    if !released.is_empty() {
        let _ = writeln!(env.out, "released: {}", task::join_ids(&released));
    }
    if verb == "drop" && !needers.is_empty() {
        let nums: Vec<u64> = needers.iter().map(|d| d.num).collect();
        let ids = task::join_ids(&nums);
        let _ = writeln!(
            env.out,
            "still needed by {ids}: ape set their needs to what replaces it, or drop them"
        );
    }
    Ok(())
}

/// needed_by returns the readable tasks whose needs name task n.
fn needed_by(env: &Env<'_>, n: u64) -> Result<Vec<Task>> {
    let (tasks, _) = task::load(&tasks_dir(env))?;
    let needs_n = |d: &Task| task::needs_nums(d.get("needs")).is_some_and(|nums| nums.contains(&n));
    Ok(tasks
        .into_iter()
        .filter(|d| d.err.is_none() && d.num != n && needs_n(d))
        .collect())
}

/// release takes n out of each needer's needs, after committing its pending hand edits; one left with no needs and
/// status blocked becomes ready. It writes the files (the caller commits them) and returns the tasks made ready.
fn release(env: &Env<'_>, n: u64, needers: &mut [Task]) -> Result<Vec<u64>> {
    let mut released = Vec::new();
    for d in needers {
        commit_edits(env, d)?;
        let mut nums = task::needs_nums(d.get("needs")).unwrap_or_default();
        nums.retain(|&m| m != n);
        d.set("needs", &task::join_ids(&nums));
        if d.get("needs").is_empty() && d.get("status") == "blocked" {
            d.set("status", "ready");
            released.push(d.num);
        }
        write_task(d)?;
    }
    Ok(released)
}

/// main_branch names the main root's branch for messages ("HEAD" if detached).
fn main_branch(code: Repo<'_>) -> String {
    match code.current_branch() {
        Ok(b) if !b.is_empty() => b,
        _ => "HEAD".to_string(),
    }
}
