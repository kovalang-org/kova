use std::fs;
use std::io::ErrorKind;

use super::common::{branch_name, code_repo, find_task, take_lock};
use super::worktree::{APE_LINK, one_num, task_work};
use super::{EXIT_CONFLICT, EXIT_USAGE, Env, fail};
use crate::Result;
use crate::board::BRANCH_PREFIX;
use crate::fsx;
use crate::gitx::Repo;
use crate::locate;
use crate::task;

/// start runs `ape start` with its arguments (after the subcommand name). See SPEC.md.
pub fn start(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    let n = one_num("start", args)?;
    let _lock = take_lock(env)?;
    start_task(env, n)
}

fn start_task(env: &mut Env<'_>, n: u64) -> Result<()> {
    let c = find_task(env, n)?;
    let code = code_repo(env);
    // A worktree deleted by hand would still hold its branch.
    code.run(&["worktree", "prune"])?;
    let w = task_work(env, n)?;
    if let Some(wt) = w.live() {
        return Err(fail(
            EXIT_CONFLICT,
            format!("taken: worktree {}", wt.path.display()),
        ));
    }
    let id = task::id(n);
    let needs = c.get("needs");
    if !needs.is_empty() {
        let msg =
            format!("{id} needs {needs}; once that's resolved: ape set {id} status=ready needs=");
        return Err(fail(EXIT_USAGE, msg));
    }
    let status = c.get("status");
    if status != "ready" {
        let status = if status.is_empty() {
            "without a status"
        } else {
            status
        };
        return Err(fail(EXIT_USAGE, format!("{id} is {status}; triage it")));
    }
    if c.get("kind") == "owner" {
        return Err(fail(
            EXIT_USAGE,
            format!("{id} is kind owner; only the owner can do it"),
        ));
    }

    // A paused branch is resumed under its own name, whatever the task's slug is now.
    let paused = !w.branch().is_empty();
    let branch = if paused {
        w.branch().to_string()
    } else {
        branch_name(&c)
    };
    let path = locate::worktree_path(
        &env.main_root,
        branch.strip_prefix(BRANCH_PREFIX).unwrap_or(&branch),
    );
    match fs::symlink_metadata(&path) {
        Ok(_) => {
            let msg = format!(
                "{} exists but isn't a worktree of {branch}; move it away, then start",
                path.display()
            );
            return Err(fail(EXIT_CONFLICT, msg));
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    let mut base = String::new();
    if !paused {
        base = match code.head() {
            Ok(head) => head,
            Err(err) => {
                if let Ok(b) = code.current_branch()
                    && !b.is_empty()
                    && code.branch_exists(&b).is_ok_and(|exists| !exists)
                {
                    return Err(fail(
                        EXIT_USAGE,
                        "code repo has no commits; commit first".to_string(),
                    ));
                }
                return Err(err);
            }
        };
    }
    fsx::create_dir_all(path.parent().unwrap_or(&path))?;
    let path_arg = path.to_string_lossy();
    if paused {
        code.run(&["worktree", "add", "-q", &path_arg, &branch])?;
    } else {
        code.run(&["worktree", "add", "-q", "-b", &branch, &path_arg, &base])?;
    }
    if let Err(err) = std::os::unix::fs::symlink(&env.ape_dir, path.join(APE_LINK)) {
        let msg = format!(
            "worktree {} created, but linking ape/ into it failed: {err}; link it by hand",
            path.display()
        );
        return Err(fail(EXIT_CONFLICT, msg));
    }

    let _ = writeln!(env.out, "{}\nbranch {branch}", path.display());
    // check-ignore prints the path when it's ignored; anything else (not ignored, or git failing) gets the warning.
    if Repo::new(&path)
        .run(&["check-ignore", APE_LINK])
        .ok()
        .as_deref()
        != Some(APE_LINK)
    {
        let _ = writeln!(
            env.out,
            "warning: ape/ not ignored by the code repo; run ape init in the main worktree"
        );
    }
    Ok(())
}
