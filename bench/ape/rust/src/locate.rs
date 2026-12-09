//! Finds the ape dir and the code repo's main root (SPEC.md "Finding the ape dir").

use std::ffi::OsString;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

use crate::Result;
use crate::fsx;
use crate::gitx::Repo;

#[cfg(test)]
mod locate_test;

/// NotFound means no ape dir was found from cwd upwards (and $APE_DIR is unset).
#[derive(Debug)]
pub struct NotFound;

impl fmt::Display for NotFound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("no ape/ found")
    }
}

impl std::error::Error for NotFound {}

/// find returns the resolved (symlink-free, absolute) ape dir for cwd and the code repo's main root (SPEC.md
/// "Finding the ape dir"). The main root comes from git, not from where the ape dir resolves to: `ape` may be a
/// symlink to a directory outside the repo.
pub fn find(cwd: &Path) -> Result<(PathBuf, PathBuf)> {
    find_from(cwd, std::env::var_os("APE_DIR"))
}

/// find_from is find with $APE_DIR's value given (None or empty: unset). The tests call it rather than find: they
/// can't set or unset a variable in their own process.
pub fn find_from(cwd: &Path, ape_dir_env: Option<OsString>) -> Result<(PathBuf, PathBuf)> {
    let cwd = fsx::clean(&std::path::absolute(cwd)?);
    if let Some(env) = ape_dir_env.filter(|e| !e.is_empty()) {
        let d = fsx::clean(&cwd.join(&env));
        if !d.join("_FRAMEWORK.md").exists() {
            return Err(format!("$APE_DIR={} has no _FRAMEWORK.md", env.to_string_lossy()).into());
        }
        let ape_dir = fs::canonicalize(&d)?;
        let parent = ape_dir.parent().unwrap_or(&ape_dir).to_path_buf();
        return Ok((ape_dir, main_root_of(&cwd, &parent)));
    }
    // Walk the path as given (not resolved first), so a worktree's `ape` symlink is found by name.
    for d in cwd.ancestors() {
        // Inside ape/: git there is the ape repo's, so ask from its parent (still the path as given).
        if d.file_name().is_some_and(|n| n == "ape")
            && d.join("_FRAMEWORK.md").exists()
            && (d.join("tasks").exists() || d.join(".git").exists())
        {
            let parent = d.parent().unwrap_or(d);
            return Ok((fs::canonicalize(d)?, main_root_of(parent, parent)));
        }
        let a = d.join("ape");
        if a.join("_FRAMEWORK.md").exists() {
            return Ok((fs::canonicalize(&a)?, main_root_of(d, d)));
        }
    }
    Err(Box::new(NotFound))
}

/// main_root_of returns the main worktree of the code repo holding dir, resolved: the parent of
/// `git rev-parse --path-format=absolute --git-common-dir` when that ends in /.git. Outside a repo (or with a
/// bare or separate git dir) it's fallback, resolved.
fn main_root_of(dir: &Path, fallback: &Path) -> PathBuf {
    let common = Repo::new(dir).run(&["rev-parse", "--path-format=absolute", "--git-common-dir"]);
    let common = common.as_deref().map(Path::new);
    let root = match common {
        Ok(common) if common.file_name().is_some_and(|n| n == ".git") => {
            common.parent().unwrap_or(common)
        }
        _ => fallback,
    };
    fs::canonicalize(root).unwrap_or_else(|_| root.to_path_buf())
}

/// ape_dir returns find's ape dir, as if $APE_DIR were unset.
#[cfg(test)]
pub fn ape_dir(cwd: &Path) -> Result<PathBuf> {
    find_from(cwd, None).map(|(ape_dir, _)| ape_dir)
}

/// worktree_path returns <dirname(main_root)>/<basename(main_root)>-wt/<name>.
pub fn worktree_path(main_root: &Path, name: &str) -> PathBuf {
    let mut base = main_root.file_name().unwrap_or_default().to_os_string();
    base.push("-wt");
    main_root
        .parent()
        .unwrap_or(main_root)
        .join(base)
        .join(name)
}
