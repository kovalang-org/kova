use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use super::args::{Flags, parse_args, usage_err};
use super::common::{ape_repo, take_lock};
use super::{EXIT_USAGE, Env, fail};
use crate::Result;
use crate::fsx;

const COMMIT_USAGE: &str =
    r#"ape commit -m "<msg>" <paths…> (files or directories; relative to the cwd, else to ape/)"#;

/// commit runs `ape commit` with its arguments (after the subcommand name): it commits exactly the paths given (a
/// directory: the files under it), as ape's own writes do, so that hand edits in ape/ never go through the shared
/// index. See SPEC.md.
pub fn commit(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    let mut flags = Flags::new(&["m"], &[]);
    let pos = parse_args(&mut flags, args, COMMIT_USAGE)?;
    let msg = flags.get("m");
    if msg.trim().is_empty() {
        return Err(usage_err(COMMIT_USAGE, "want a message (-m)"));
    }
    if pos.is_empty() {
        return Err(usage_err(COMMIT_USAGE, "want the paths to commit"));
    }
    let paths = pos
        .iter()
        .map(|p| ape_path(env, p))
        .collect::<Result<Vec<_>>>()?;

    let _lock = take_lock(env)?;
    let mut files = Vec::new();
    for p in &paths {
        files.extend(files_under(env, p)?);
    }
    let repo = ape_repo(env);
    let mut sha = String::new();
    if !files.is_empty() {
        sha = repo.commit_paths(msg, &files)?;
    }
    if sha.is_empty() {
        let _ = writeln!(env.out, "nothing to commit");
        return Ok(());
    }
    let short = repo.run(&["rev-parse", "--short", &sha]).unwrap_or(sha);
    let _ = writeln!(env.out, "{short}");
    Ok(())
}

/// ape_path is p (absolute, or relative to the cwd, or else to the ape dir) relative to the ape dir. It must name a
/// file, directory, symlink or deleted path inside the ape dir, not the ape dir itself (it would sweep up other
/// agents' edits), outside its .git. The ape dir may be reached through a symlink (a worktree's ape/); p itself may
/// no longer exist. A relative p that isn't an existing path inside the ape dir from the cwd is the ape dir's if that
/// one exists or is in its HEAD: agents in a worktree name tasks/…, and from the repo root DECISIONS.md is ape/'s
/// even when the code repo has one too.
fn ape_path(env: &Env<'_>, p: &str) -> Result<String> {
    let mut abs = fsx::clean(Path::new(p));
    if !Path::new(p).is_absolute() {
        abs = fsx::clean(&env.cwd.join(p));
        if ape_rel(env, &abs).is_none() || !lexists(&abs) {
            let alt = fsx::clean(&env.ape_dir.join(p));
            if lexists(&alt) || committed(env, &alt) {
                abs = alt;
            }
        }
    }
    let Some(rel) = ape_rel(env, &abs) else {
        let msg = format!(
            "{p} is outside {}; ape commit commits files in ape/ only",
            env.ape_dir.display()
        );
        return Err(fail(EXIT_USAGE, msg));
    };
    if rel.starts_with(".git") {
        return Err(fail(
            EXIT_USAGE,
            format!("{p} is inside ape/.git; name files in ape/"),
        ));
    }
    if rel.as_os_str().is_empty() {
        let msg = format!("{p} is ape/ itself; name the files or directories in it to commit");
        return Err(fail(EXIT_USAGE, msg));
    }
    Ok(rel.to_string_lossy().into_owned())
}

/// files_under is rel itself, or if it's a directory on disk or in the ape repo's HEAD, the files under it that may
/// differ from HEAD: in HEAD, in the index, or untracked and not ignored. Unchanged ones commit nothing.
fn files_under(env: &Env<'_>, rel: &str) -> Result<Vec<String>> {
    let repo = ape_repo(env);
    let is_dir = fs::symlink_metadata(env.ape_dir.join(rel)).is_ok_and(|m| m.is_dir());
    let tree = in_head(env, rel, "tree");
    if !tree && !is_dir {
        return Ok(vec![rel.to_string()]);
    }
    let mut lists = vec![vec![
        "ls-files",
        "-z",
        "--cached",
        "--others",
        "--exclude-standard",
        "--",
        rel,
    ]];
    if tree {
        lists.push(vec![
            "ls-tree",
            "-r",
            "-z",
            "--name-only",
            "HEAD",
            "--",
            rel,
        ]);
    }
    let mut seen = HashSet::new();
    let mut files = Vec::new();
    for mut args in lists {
        args.insert(0, "--literal-pathspecs");
        for f in repo.run(&args)?.split('\0') {
            if !f.is_empty() && seen.insert(f.to_string()) {
                files.push(f.to_string());
            }
        }
    }
    Ok(files)
}

/// ape_rel is abs relative to the ape dir (empty: the ape dir itself), None if it's outside. Symlinks are resolved in
/// abs's directory, not abs itself: a symlink in ape/ is committed as a symlink.
fn ape_rel(env: &Env<'_>, abs: &Path) -> Option<PathBuf> {
    let dir = resolve_existing(abs.parent().unwrap_or(abs));
    let abs = match abs.file_name() {
        Some(base) => dir.join(base),
        None => dir,
    };
    abs.strip_prefix(&env.ape_dir).ok().map(Path::to_path_buf)
}

/// committed reports whether abs is a file, symlink or directory in the ape repo's HEAD: a deleted task is still
/// named.
fn committed(env: &Env<'_>, abs: &Path) -> bool {
    let Some(rel) = ape_rel(env, abs).filter(|rel| !rel.as_os_str().is_empty()) else {
        return false;
    };
    let rel = rel.to_string_lossy();
    in_head(env, &rel, "blob") || in_head(env, &rel, "tree")
}

/// in_head reports whether the ape repo's HEAD has an object of type typ (blob, tree) at rel.
fn in_head(env: &Env<'_>, rel: &str, typ: &str) -> bool {
    ape_repo(env)
        .run(&["cat-file", "-t", &format!("HEAD:{rel}")])
        .is_ok_and(|got| got == typ)
}

fn lexists(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok()
}

/// resolve_existing resolves symlinks in dir's longest existing prefix and appends the rest unchanged.
fn resolve_existing(dir: &Path) -> PathBuf {
    for prefix in dir.ancestors() {
        if let Ok(resolved) = fs::canonicalize(prefix) {
            let rest = dir.strip_prefix(prefix).unwrap_or(Path::new(""));
            return if rest.as_os_str().is_empty() {
                resolved
            } else {
                resolved.join(rest)
            };
        }
    }
    dir.to_path_buf()
}
