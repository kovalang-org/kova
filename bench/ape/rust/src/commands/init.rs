use std::fs::{self, Permissions};
use std::io::ErrorKind;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use super::args::usage_err;
use super::common::{ape_repo, code_repo, take_lock};
use super::worktree::same_path;
use super::{EXIT_USAGE, Env, fail};
use crate::Result;
use crate::framework;
use crate::fsx;
use crate::gitx::Repo;

/// init runs `ape init` with its arguments (after the subcommand name). See SPEC.md.
pub fn init(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    if !args.is_empty() {
        return Err(usage_err("ape init", "init takes no arguments"));
    }
    let root = init_root(&env.cwd)?;
    env.ape_dir = root.join("ape");
    env.main_root = root.clone();
    let mut changed = false;

    match fs::metadata(env.ape_dir.join(".git")) {
        Err(err) if err.kind() == ErrorKind::NotFound => {
            if env.ape_dir.exists() {
                let msg = format!(
                    "{} exists but isn't a git repo; move it aside, or git init it, and rerun",
                    env.ape_dir.display()
                );
                return Err(fail(EXIT_USAGE, msg));
            }
            fsx::create_dir_all(&env.ape_dir)?;
            ape_repo(env).run(&["init", "-q"])?;
            let ape_dir = env.ape_dir.clone();
            note(env, &mut changed, &ape_dir, "created (git repo)");
        }
        Err(err) => return Err(err.into()),
        Ok(_) => {}
    }

    let fresh = {
        let _lock = take_lock(env)?;
        write_ape(env, &mut changed)?
    };

    // The common dir's info/exclude covers every worktree with no commit: a worktree started before a .gitignore
    // line is committed would otherwise not ignore its ape link. init_root made root/.git the common dir.
    let exclude = root.join(".git").join("info").join("exclude");
    let mut old = read_if_exists(&exclude)?.unwrap_or_default();
    if !has_line(&old, "/ape") {
        if !old.is_empty() && !old.ends_with(b"\n") {
            old.push(b'\n');
        }
        fsx::create_dir_all(exclude.parent().unwrap_or(&exclude))?;
        old.extend_from_slice(b"/ape\n");
        fsx::write_file(&exclude, &old, 0o644)?;
        note(env, &mut changed, &exclude, "added /ape");
    }

    // AGENTS.md always; CLAUDE.md files only if present: Claude Code reads them instead of AGENTS.md.
    let mut pointed = vec!["AGENTS.md"];
    for name in ["CLAUDE.md", ".claude/CLAUDE.md"] {
        if root.join(name).exists() && !reads_agents(&root, name) {
            pointed.push(name);
        }
    }
    for name in &pointed {
        let p = root.join(name);
        let old = read_if_exists(&p)?;
        let updated = with_pointer(old.as_deref().unwrap_or_default());
        if Some(&updated) != old.as_ref() {
            fsx::write_file(&p, &updated, 0o644)?;
            note(env, &mut changed, &p, "points at ape/");
        }
    }

    if !changed {
        let _ = writeln!(env.out, "up to date");
    }
    let mut args = vec!["status", "--porcelain", "--"];
    args.extend(&pointed);
    let out = code_repo(env).run(&args).unwrap_or_default();
    // "XY path"; our paths have no spaces
    let dirty: Vec<&str> = out
        .lines()
        .filter_map(
            |l| match l.split_whitespace().collect::<Vec<_>>().as_slice() {
                [_, .., last] => Some(*last),
                _ => None,
            },
        )
        .collect();
    if let Some((last, rest)) = dirty.split_last() {
        let list = if rest.is_empty() {
            last.to_string()
        } else {
            format!("{} and {last}", rest.join(", "))
        };
        let _ = writeln!(
            env.out,
            "commit {list} in the code repo: worktrees branch from HEAD"
        );
    }
    if fresh {
        let _ = writeln!(
            env.out,
            "next: T1 (ape/tasks/T1-setup-ape.md): move what's only yours into ape/, shared rules stay; read it before \
             starting"
        );
    }
    Ok(())
}

/// note prints what init changed at path.
fn note(env: &mut Env<'_>, changed: &mut bool, path: &Path, what: &str) {
    let _ = writeln!(env.out, "{}: {what}", path.display());
    *changed = true;
}

/// write_ape brings the ape repo up to date under the lock: with no commit yet (new, or a first init whose commit
/// failed), it scaffolds what's missing and commits it all (true: a fresh ape/); else it rewrites an outdated
/// _FRAMEWORK.md and commits that.
fn write_ape(env: &mut Env<'_>, changed: &mut bool) -> Result<bool> {
    if ape_repo(env).head().is_ok() {
        if write_framework(env)? {
            let fw = env.ape_dir.join("_FRAMEWORK.md");
            note(
                env,
                changed,
                &fw,
                &format!("updated to {}", framework::VERSION),
            );
            let msg = format!("framework: {}", framework::VERSION);
            ape_repo(env).commit(&msg, &["_FRAMEWORK.md".to_string()])?;
        }
        return Ok(false);
    }
    let files: [(&str, &str); 5] = [
        ("PROJECT.md", framework::PROJECT_MD),
        ("DECISIONS.md", framework::DECISIONS_MD),
        ("tasks/.keep", ""),
        ("tasks/T1-setup-ape.md", framework::SETUP_TASK),
        (".next", "2\n"),
    ];
    let mut paths = vec!["_FRAMEWORK.md".to_string()];
    if write_framework(env)? {
        let fw = env.ape_dir.join("_FRAMEWORK.md");
        note(env, changed, &fw, "created");
    }
    for (name, data) in files {
        let p = env.ape_dir.join(name);
        paths.push(name.to_string());
        if p.exists() {
            continue;
        }
        fsx::create_dir_all(p.parent().unwrap_or(&p))?;
        fsx::write_file(&p, data.as_bytes(), 0o644)?;
        note(env, changed, &p, "created");
    }
    ape_repo(env).commit("init: set up ape/", &paths)?;
    let ape_dir = env.ape_dir.clone();
    note(env, changed, &ape_dir, "committed init");
    Ok(true)
}

/// reads_agents reports whether root/name already brings in AGENTS.md (a link to it, or an `@AGENTS.md` import
/// line), so the pointer there would be read twice.
fn reads_agents(root: &Path, name: &str) -> bool {
    let p = root.join(name);
    if let (Ok(target), Ok(agents)) = (
        fs::canonicalize(&p),
        fs::canonicalize(root.join("AGENTS.md")),
    ) && target == agents
    {
        return true;
    }
    let Ok(data) = fs::read(&p) else { return false };
    // AGENTS.md relative to name's directory
    let rel = "../".repeat(Path::new(name).components().count() - 1) + "AGENTS.md";
    String::from_utf8_lossy(&data)
        .lines()
        .map(str::trim)
        .any(|f| f == format!("@{rel}") || f == format!("@./{rel}"))
}

/// init_root is the code repo's main root, which must be cwd's worktree (SPEC.md "init").
fn init_root(cwd: &Path) -> Result<PathBuf> {
    let out = Repo::new(cwd)
        .run(&[
            "rev-parse",
            "--path-format=absolute",
            "--git-common-dir",
            "--show-toplevel",
        ])
        .map_err(|_| {
            fail(
                EXIT_USAGE,
                "not in a git work tree; run ape init in your code repo's root".to_string(),
            )
        })?;
    let (common, top) = out.split_once('\n').unwrap_or((&out, ""));
    let common = Path::new(common);
    let root = match common.parent() {
        Some(root) if common.file_name().is_some_and(|n| n == ".git") && !top.is_empty() => root,
        _ => {
            let msg = format!(
                "{} isn't a normal repo's .git; run ape init in a repo with a main worktree",
                common.display()
            );
            return Err(fail(EXIT_USAGE, msg));
        }
    };
    if !same_path(root, Path::new(top)) {
        let msg = format!(
            "{top} is a linked worktree; run ape init in the main worktree {}",
            root.display()
        );
        return Err(fail(EXIT_USAGE, msg));
    }
    Ok(root.to_path_buf())
}

/// write_framework writes _FRAMEWORK.md (read-only) if it differs from this version's; true reports a write.
fn write_framework(env: &Env<'_>) -> Result<bool> {
    let p = env.ape_dir.join("_FRAMEWORK.md");
    let want = framework::framework_md();
    let old = read_if_exists(&p)?;
    if old.as_deref() == Some(want.as_bytes()) {
        return Ok(false);
    }
    if old.is_some() {
        fs::set_permissions(&p, Permissions::from_mode(0o644))?;
    }
    fsx::write_file(&p, want.as_bytes(), 0o444)?;
    fs::set_permissions(&p, Permissions::from_mode(0o444))?;
    Ok(true)
}

/// read_if_exists reads p; None for a missing file.
fn read_if_exists(p: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(p) {
        Ok(data) => Ok(Some(data)),
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err.into()),
    }
}

fn has_line(data: &[u8], line: &str) -> bool {
    String::from_utf8_lossy(data)
        .split('\n')
        .any(|l| l.trim() == line)
}

/// with_pointer returns an instructions file's content starting with the ape pointer block: an existing block (from
/// "<!-- ape -->" to "<!-- /ape -->", perhaps an older version's, anywhere) is replaced, else the block is prepended.
fn with_pointer(old: &[u8]) -> Vec<u8> {
    const OPEN: &[u8] = b"<!-- ape -->\n";
    const CLOSE: &[u8] = b"<!-- /ape -->";
    let mut rest = old.to_vec();
    if let Some(i) = find(old, OPEN, 0)
        && (i == 0 || old[i - 1] == b'\n')
        && let Some(j) = find(old, CLOSE, i)
    {
        let mut end = j + CLOSE.len();
        // its newline and one blank line
        for _ in 0..2 {
            if old.get(end) == Some(&b'\n') {
                end += 1;
            }
        }
        rest = [&old[..i], &old[end..]].concat();
    }
    let pointer = framework::AGENTS_POINTER.as_bytes();
    if rest.is_empty() {
        return pointer.to_vec();
    }
    [pointer, b"\n", &rest].concat()
}

/// find is the index of needle's first occurrence in haystack at or after from.
fn find(haystack: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    haystack[from..]
        .windows(needle.len())
        .position(|w| w == needle)
        .map(|i| i + from)
}
