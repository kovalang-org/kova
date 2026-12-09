//! Runs git for ape. Every call is `git -C <dir> ...` with the environment's git.

use std::collections::HashSet;
use std::collections::hash_map::RandomState;
use std::fmt;
use std::fs;
use std::hash::{BuildHasher, Hasher};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::Result;

#[cfg(test)]
mod gitx_test;

/// Repo is a git working tree.
#[derive(Clone, Copy)]
pub struct Repo<'a> {
    pub dir: &'a Path,
}

/// GitError is a failed git command; code is its exit status (-1 if it didn't run). It keeps what git printed on
/// stdout: some commands report through their exit status and still print a result.
#[derive(Debug)]
pub struct GitError {
    args: Vec<String>,
    code: i32,
    stderr: String,
    stdout: String,
}

impl fmt::Display for GitError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.stderr.is_empty() {
            write!(f, "git {}: exit status {}", self.args.join(" "), self.code)
        } else {
            write!(f, "git {}: {}", self.args.join(" "), self.stderr)
        }
    }
}

impl std::error::Error for GitError {}

/// exit_code returns err's git exit status, or -1 if err isn't a git exit.
fn exit_code(err: &crate::Error) -> i32 {
    err.downcast_ref::<GitError>().map_or(-1, |e| e.code)
}

/// REPO_VARS point git at another repo than dir; a git hook running ape sets them for its own repo.
const REPO_VARS: [&str; 5] = [
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
];

/// Worktree is a linked or main worktree.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Worktree {
    pub path: PathBuf,
    /// short name ("ape/T12-x"); "" if detached
    pub branch: String,
    /// sha of its checked-out commit; "" on an unborn branch
    pub head: String,
    pub detached: bool,
    /// its directory is gone (git worktree prune would remove it)
    pub prunable: bool,
    /// git worktree lock: git won't remove or prune it
    pub locked: bool,
}

/// Branch is a local branch and its last commit time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Branch {
    /// short name
    pub name: String,
    pub last: SystemTime,
}

/// LogEntry is one commit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogEntry {
    pub time: SystemTime,
    pub subject: String,
}

/// COMMIT_BUDGET is how long commit_paths keeps retrying a lost race for HEAD, and how long it then tries to
/// refresh the shared index.
const COMMIT_BUDGET: Duration = Duration::from_secs(15);

impl<'a> Repo<'a> {
    pub fn new(dir: &'a Path) -> Repo<'a> {
        Repo { dir }
    }

    /// run runs git in dir and returns trimmed stdout; the error carries git's stderr.
    pub fn run(&self, args: &[&str]) -> Result<String> {
        Ok(self.run_raw(args)?.trim().to_string())
    }

    /// run_raw runs git in dir and returns untrimmed stdout.
    fn run_raw(&self, args: &[&str]) -> Result<String> {
        self.run_env(None, args)
    }

    /// run_env is run_raw with GIT_INDEX_FILE set to index, if given.
    fn run_env(&self, index: Option<&Path>, args: &[&str]) -> Result<String> {
        let mut cmd = Command::new("git");
        cmd.arg("-C").arg(self.dir).args(args);
        for v in REPO_VARS {
            cmd.env_remove(v);
        }
        cmd.env("GIT_TERMINAL_PROMPT", "0").env("LC_ALL", "C");
        #[cfg(test)]
        cmd.envs(crate::testutil::GIT_ENV);
        if let Some(index) = index {
            cmd.env("GIT_INDEX_FILE", index);
        }
        let args = || args.iter().map(|a| a.to_string()).collect();
        let out = match cmd.output() {
            Ok(out) => out,
            Err(err) => {
                return Err(Box::new(GitError {
                    args: args(),
                    code: -1,
                    stderr: err.to_string(),
                    stdout: String::new(),
                }));
            }
        };
        let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
        if out.status.success() {
            return Ok(stdout);
        }
        let code = out.status.code().unwrap_or(-1);
        let mut stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        if stderr.is_empty() && code == -1 {
            stderr = out.status.to_string();
        }
        Err(Box::new(GitError {
            args: args(),
            code,
            stderr,
            stdout,
        }))
    }

    /// worktrees lists the repo's worktrees (git worktree list --porcelain): the main one first, then the linked
    /// ones by path (git lists those in directory order, which differs by filesystem). A bare main repo isn't a
    /// worktree and is left out.
    pub fn worktrees(&self) -> Result<Vec<Worktree>> {
        let out = self.run_raw(&["worktree", "list", "--porcelain"])?;
        let mut wts = Vec::new();
        let mut linked = 0; // index of the first linked worktree in wts
        for (i, rec) in out.split("\n\n").enumerate() {
            let mut wt = Worktree::default();
            let mut bare = false;
            for line in rec.split('\n') {
                let (key, val) = line.split_once(' ').unwrap_or((line, ""));
                match key {
                    "worktree" => wt.path = PathBuf::from(val),
                    "branch" => {
                        wt.branch = val.strip_prefix("refs/heads/").unwrap_or(val).to_string()
                    }
                    "HEAD" if !val.trim_matches('0').is_empty() => wt.head = val.to_string(),
                    "detached" => wt.detached = true,
                    "prunable" => wt.prunable = true,
                    "locked" => wt.locked = true,
                    "bare" => bare = true,
                    _ => {}
                }
            }
            if !wt.path.as_os_str().is_empty() && !bare {
                wts.push(wt);
                if i == 0 {
                    linked = 1;
                }
            }
        }
        wts[linked..].sort_by(|a, b| a.path.as_os_str().cmp(b.path.as_os_str()));
        Ok(wts)
    }

    /// branches lists local branches under refs/heads/<prefix> in one call (git for-each-ref).
    pub fn branches(&self, prefix: &str) -> Result<Vec<Branch>> {
        // Full refnames, filtered here: %(refname:short) can come out as "heads/x" when a tag x exists, and
        // for-each-ref's own patterns match only whole path components.
        let out = self.run_raw(&[
            "for-each-ref",
            "--format=%(refname)%00%(committerdate:unix)",
            "refs/heads/",
        ])?;
        let mut bs = Vec::new();
        for line in out.split('\n') {
            let Some((reference, ts)) = line.split_once('\0') else {
                continue;
            };
            let Some(name) = reference.strip_prefix("refs/heads/") else {
                continue;
            };
            if !name.starts_with(prefix) {
                continue;
            }
            let last =
                unix_time(ts).map_err(|err| format!("git for-each-ref: {reference}: {err}"))?;
            bs.push(Branch {
                name: name.to_string(),
                last,
            });
        }
        Ok(bs)
    }

    /// branch_exists reports whether the local branch name exists.
    pub fn branch_exists(&self, name: &str) -> Result<bool> {
        match self.run_raw(&["rev-parse", "-q", "--verify", &format!("refs/heads/{name}")]) {
            Ok(_) => Ok(true),
            Err(err) if exit_code(&err) == 1 => Ok(false),
            Err(err) => Err(err),
        }
    }

    /// delete_branch_at deletes the local branch name if it still points at sha (else it fails and keeps it): a
    /// compare-and-swap, so a commit made to it since sha was read is never lost.
    pub fn delete_branch_at(&self, name: &str, sha: &str) -> Result<()> {
        self.run_raw(&["update-ref", "-d", &format!("refs/heads/{name}"), sha])?;
        Ok(())
    }

    /// head returns the full sha of HEAD.
    pub fn head(&self) -> Result<String> {
        self.run(&["rev-parse", "--verify", "HEAD^{commit}"])
    }

    /// current_branch returns HEAD's branch short name, "" if detached.
    pub fn current_branch(&self) -> Result<String> {
        match self.run(&["symbolic-ref", "-q", "--short", "HEAD"]) {
            Err(err) if exit_code(&err) == 1 => Ok(String::new()),
            out => out,
        }
    }

    /// is_ancestor reports whether commit a is an ancestor of (or equal to) b.
    pub fn is_ancestor(&self, a: &str, b: &str) -> Result<bool> {
        match self.run_raw(&["merge-base", "--is-ancestor", a, b]) {
            Ok(_) => Ok(true),
            Err(err) if exit_code(&err) == 1 => Ok(false),
            Err(err) => Err(err),
        }
    }

    /// merged reports whether commit a is merged into b: an ancestor of it, or merging it into b changes nothing
    /// (`git merge-tree --write-tree b a` gives b's tree), as after a squash or rebase merge. A conflict isn't
    /// merged.
    pub fn merged(&self, a: &str, b: &str) -> Result<bool> {
        if self.is_ancestor(a, b)? {
            return Ok(true);
        }
        let merged = match self.run(&["merge-tree", "--write-tree", "--no-messages", b, a]) {
            Err(err) if exit_code(&err) == 1 => return Ok(false),
            out => out?,
        };
        let tree = self.run(&["rev-parse", "--verify", &format!("{b}^{{tree}}")])?;
        Ok(merged.split('\n').next() == Some(tree.as_str()))
    }

    /// conflicts returns the paths that merging commits a and b would leave conflicted (`git merge-tree
    /// --write-tree`, nothing written to any ref or worktree), sorted; none if the merge is clean.
    pub fn conflicts(&self, a: &str, b: &str) -> Result<Vec<String>> {
        let out = match self.run_raw(&[
            "merge-tree",
            "--write-tree",
            "--name-only",
            "-z",
            "--no-messages",
            a,
            b,
        ]) {
            Ok(_) => return Ok(Vec::new()),
            Err(err) if exit_code(&err) != 1 => return Err(err),
            Err(err) => err
                .downcast::<GitError>()
                .map(|e| e.stdout)
                .unwrap_or_default(),
        };
        let mut paths: Vec<String> = out
            .split('\0')
            .skip(1)
            .filter(|p| !p.is_empty())
            .map(str::to_string)
            .collect();
        paths.sort();
        Ok(paths)
    }

    /// generated reports whether every one of paths has the attribute linguist-generated set (.gitattributes in
    /// the working tree): files a tool regenerates, so a conflict in them is resolved by regenerating, not by hand.
    pub fn generated(&self, paths: &[String]) -> Result<bool> {
        if paths.is_empty() {
            return Ok(false);
        }
        let mut args = vec!["check-attr", "-z", "linguist-generated", "--"];
        args.extend(paths.iter().map(String::as_str));
        let out = self.run_raw(&args)?;
        // path, attribute, value, repeated
        Ok(out
            .split('\0')
            .skip(2)
            .step_by(3)
            .all(|v| v == "set" || v == "true"))
    }

    /// ahead_of reports whether branch has commits not reachable from base.
    #[cfg(test)]
    pub fn ahead_of(&self, branch: &str, base: &str) -> Result<bool> {
        Ok(!self
            .run(&["rev-list", "-1", &format!("{base}..{branch}"), "--"])?
            .is_empty())
    }

    /// last_own_commit returns the time of branch's newest commit not reachable from base; None if there is none.
    pub fn last_own_commit(&self, branch: &str, base: &str) -> Result<Option<SystemTime>> {
        let out = self.run(&[
            "log",
            "-1",
            "--format=%ct",
            &format!("{base}..{branch}"),
            "--",
        ])?;
        if out.is_empty() {
            return Ok(None);
        }
        Ok(Some(unix_time(&out)?))
    }

    /// commit commits exactly paths (created, modified or deleted), as commit_paths does.
    pub fn commit(&self, msg: &str, paths: &[String]) -> Result<()> {
        self.commit_paths(msg, paths).map(|_| ())
    }

    /// commit_paths commits exactly paths (relative to dir; created, modified or deleted) with msg on top of HEAD
    /// and returns the new commit's sha. Nothing to commit in paths is not an error: it makes no commit and returns
    /// "".
    ///
    /// The tree is built in a private index (HEAD's tree plus paths' working-tree state), never in the shared one:
    /// a concurrent `git commit -- <path>` reads the shared index before it locks it and writes that stale copy
    /// back, which would wipe whatever was staged in between. HEAD moves by compare-and-swap; if another commit moved
    /// it first, the whole sequence reruns on the new HEAD, 50-250 ms later with jitter, for up to ~15 s. Hooks
    /// don't run (commit-tree): ape's commits are machine-made. Afterwards the shared index is refreshed for paths
    /// only (best effort: a failure there leaves `git status` showing paths as changed, not a wrong commit).
    pub fn commit_paths(&self, msg: &str, paths: &[String]) -> Result<String> {
        if paths.is_empty() {
            return Err("gitx: commit needs at least one path".into());
        }
        let tmp = temp_dir("gitx-index-")?;
        let index = tmp.join("index");
        let deadline = Instant::now() + COMMIT_BUDGET;
        let result = loop {
            match self.commit_once(&index, msg, paths) {
                Err(err) if contended(&err) && Instant::now() <= deadline => {
                    thread::sleep(jitter())
                }
                result => break result,
            }
        };
        let _ = fs::remove_dir_all(&tmp);
        let sha = result?;
        if !sha.is_empty() {
            self.refresh_index(paths);
        }
        Ok(sha)
    }

    /// commit_once builds the tree for paths on top of the current HEAD in the private index file index, and
    /// commits it if it differs from HEAD's tree. It returns the new commit, or "" if there was nothing to commit.
    fn commit_once(&self, index: &Path, msg: &str, paths: &[String]) -> Result<String> {
        let _ = fs::remove_file(index); // a fresh index each try: no entry survives from an older HEAD
        let head = match self.run(&["rev-parse", "-q", "--verify", "HEAD^{commit}"]) {
            Err(err) if exit_code(&err) == 1 => String::new(),
            head => head?,
        };
        let head_tree = if head.is_empty() {
            // compare with the empty tree: nothing to commit makes no empty first commit
            self.run(&["hash-object", "-t", "tree", "/dev/null"])?
        } else {
            let tree = self.run(&["rev-parse", &format!("{head}^{{tree}}")])?;
            self.run_env(Some(index), &["read-tree", &head])?;
            tree
        };
        // update-index, unlike `git add -A`, doesn't fail on a path that is neither on disk nor in the index.
        let mut args = vec!["update-index", "--add", "--remove", "--"];
        args.extend(paths.iter().map(String::as_str));
        self.run_env(Some(index), &args)?;
        let tree = self
            .run_env(Some(index), &["write-tree"])?
            .trim()
            .to_string();
        if tree == head_tree {
            return Ok(String::new());
        }
        let mut args = vec!["commit-tree", &tree, "-m", msg];
        if !head.is_empty() {
            args.extend(["-p", &head]);
        }
        let sha = self.run(&args)?;
        // The old value makes this a compare-and-swap ("" = HEAD's branch must not exist yet); a lost race fails
        // with "cannot lock ref", which contended retries.
        let subject = msg.split('\n').next().unwrap_or_default();
        self.run_raw(&[
            "update-ref",
            "-m",
            &format!("commit: {subject}"),
            "HEAD",
            &sha,
            &head,
        ])?;
        Ok(sha)
    }

    /// refresh_index stages paths' working-tree state in the shared index, so that `git status` shows them as
    /// committed. Best effort: it retries a held index.lock until the budget runs out, then gives up silently.
    fn refresh_index(&self, paths: &[String]) {
        let mut args = vec!["update-index", "--add", "--remove", "--"];
        args.extend(paths.iter().map(String::as_str));
        let deadline = Instant::now() + COMMIT_BUDGET;
        while let Err(err) = self.run_raw(&args) {
            if !contended(&err) || Instant::now() > deadline {
                return;
            }
            thread::sleep(jitter());
        }
    }

    /// log returns commits since `since` on HEAD, newest first; UNIX_EPOCH (or earlier) means all of history. A
    /// repo without commits has none.
    pub fn log(&self, since: SystemTime) -> Result<Vec<LogEntry>> {
        if !self.has_head()? {
            return Ok(Vec::new());
        }
        let mut args = vec!["log".to_string(), "--format=%ct%x00%s".to_string()];
        if let Ok(s) = since.duration_since(UNIX_EPOCH)
            && s.as_secs() > 0
        {
            args.push(format!("--since=@{}", s.as_secs()));
        }
        args.extend(["HEAD".to_string(), "--".to_string()]);
        let out = self.run_raw(&args.iter().map(String::as_str).collect::<Vec<_>>())?;
        let mut es = Vec::new();
        for line in out.split('\n') {
            let Some((ts, subject)) = line.split_once('\0') else {
                continue;
            };
            let time = unix_time(ts).map_err(|err| format!("git log: {line:?}: {err}"))?;
            es.push(LogEntry {
                time,
                subject: subject.to_string(),
            });
        }
        Ok(es)
    }

    /// has_head reports whether HEAD names a commit (false in a repo without commits).
    fn has_head(&self) -> Result<bool> {
        match self.run_raw(&["rev-parse", "-q", "--verify", "HEAD^{commit}"]) {
            Ok(_) => Ok(true),
            Err(err) if exit_code(&err) == 1 => Ok(false),
            Err(err) => Err(err),
        }
    }

    /// paths_ever_touched lists every path under dir ever present in the history of any ref (git log --all
    /// --name-only), each once, relative to the top of the tree.
    pub fn paths_ever_touched(&self, dir: &str) -> Result<Vec<String>> {
        let spec = format!(":(literal){dir}");
        let out = self.run_raw(&[
            "log",
            "--all",
            "--name-only",
            "-z",
            "--format=",
            "--no-renames",
            "--",
            &spec,
        ])?;
        let mut seen = HashSet::new();
        let mut ps = Vec::new();
        for p in out.split('\0') {
            let p = p.trim_matches('\n');
            if !p.is_empty() && seen.insert(p) {
                ps.push(p.to_string());
            }
        }
        Ok(ps)
    }
}

/// dirty lists what `git status` reports in the working tree dir, one "XY path" entry each (porcelain v1; a
/// rename's or copy's original path is left out); none means clean. Untracked files and submodules always count,
/// whatever the repo's config (status.showUntrackedFiles, diff.ignoreSubmodules) says; ignored files never do.
pub fn dirty(dir: &Path) -> Result<Vec<String>> {
    let out = Repo::new(dir).run_raw(&[
        "status",
        "--porcelain=v1",
        "-z",
        "--untracked-files=normal",
        "--ignore-submodules=none",
    ])?;
    let mut es = Vec::new();
    let mut fields = out.strip_suffix('\0').unwrap_or(&out).split('\0');
    while let Some(e) = fields.next() {
        if e.is_empty() {
            continue;
        }
        if e.get(..2).is_some_and(|xy| xy.contains(['R', 'C'])) {
            fields.next(); // -z: the original path follows as its own field
        }
        es.push(e.to_string());
    }
    Ok(es)
}

fn unix_time(s: &str) -> Result<SystemTime> {
    let n: i64 = s.trim().parse()?;
    let d = Duration::from_secs(n.unsigned_abs());
    Ok(if n < 0 {
        UNIX_EPOCH - d
    } else {
        UNIX_EPOCH + d
    })
}

fn random() -> u64 {
    RandomState::new().build_hasher().finish()
}

fn jitter() -> Duration {
    Duration::from_millis(50 + random() % 200)
}

/// contended reports whether err is another git process holding a lock ape needs (index.lock, HEAD's or its
/// branch's ref lock) or having moved HEAD since ape read it.
fn contended(err: &crate::Error) -> bool {
    let msg = err.to_string();
    msg.contains("index.lock") || msg.contains("cannot lock ref")
}

/// temp_dir makes a new directory in the system's temporary directory, named prefix plus a random suffix.
fn temp_dir(prefix: &str) -> Result<PathBuf> {
    loop {
        let dir = std::env::temp_dir().join(format!("{prefix}{:x}", random()));
        match fs::create_dir(&dir) {
            Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
            created => return Ok(created.map(|()| dir)?),
        }
    }
}
