//! Classifies tasks into columns and renders the board (SPEC.md "State" and "Board output").

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, SystemTime};

use crate::Result;
use crate::framework;
use crate::gitx::{Branch, LogEntry, Repo, Worktree};
use crate::locate;
use crate::task::{self, Problem, Task};

mod build;
mod render;
mod resolve;

pub use build::{BRANCH_PREFIX, branch_num, build};
pub use render::render;
pub use resolve::{Work, resolve};

#[cfg(test)]
mod board_test;
#[cfg(test)]
mod collect_test;

/// State is everything the board is computed from. collect fills it; tests build it by hand.
pub struct State {
    pub tasks: Vec<Task>,
    /// from task::load and task::validate
    pub problems: Vec<Problem>,
    pub worktrees: Vec<Worktree>,
    /// local branches under ape/
    pub branches: Vec<Branch>,
    /// where ape start puts worktrees (resolve's wt_dir)
    pub worktree_dir: PathBuf,
    /// a DOING task's worktree path → the time of its HEAD's newest commit not on the main root's HEAD (absent:
    /// none).
    pub last_own: HashMap<PathBuf, SystemTime>,
    /// worktree path → when it was created, for those without last_own (the quiet check's age when there's no own
    /// commit). Absent if git or the file system can't tell.
    pub started: HashMap<PathBuf, SystemTime>,
    /// ape repo commits from the last 24 h, newest first
    pub done: Vec<LogEntry>,
    /// _FRAMEWORK.md differs from the embedded one
    pub outdated: bool,
    pub now: SystemTime,
    /// {a READY task with a branch, a task with a worktree} → what merging their commits conflicts in; only pairs
    /// that conflict.
    pub conflicts: HashMap<(u64, u64), Conflict>,
    /// a task with a worktree and own commits → what merging it into the main root's HEAD (main_branch) conflicts
    /// in; only those that conflict.
    pub main_conflicts: HashMap<u64, Conflict>,
    pub main_branch: String,
    /// tasks named in a blocked task's needs that are gone: true if `ape drop` closed them.
    pub dropped: HashMap<u64, bool>,
}

/// Conflict is what a merge of two commits would conflict in (git merge-tree).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Conflict {
    /// sorted
    pub files: Vec<String>,
    /// every one is linguist-generated (.gitattributes): regenerate, don't resolve
    pub regenerated: bool,
}

/// Column is one of the board's sections.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Column {
    Owner,
    Doing,
    New,
    Blocked,
    Ready,
}

/// Row is one task on the board.
#[derive(Debug)]
pub struct Row<'a> {
    pub task: &'a Task,
    pub col: Column,
    /// in display order, e.g. "clashes T4", "paused", "12m since commit"
    pub marks: Vec<String>,
}

/// Board is the classified state.
#[derive(Debug)]
pub struct Board<'a> {
    /// grouped by col (Owner..Ready), each group sorted as SPEC.md says
    pub rows: Vec<Row<'a>>,
    /// rendered DONE lines, without the leading two spaces
    pub done: Vec<String>,
    /// rendered CHECK lines, without the leading two spaces
    pub check: Vec<String>,
}

impl State {
    /// new is an empty state at now.
    pub fn new(now: SystemTime) -> State {
        State {
            tasks: Vec::new(),
            problems: Vec::new(),
            worktrees: Vec::new(),
            branches: Vec::new(),
            worktree_dir: PathBuf::new(),
            last_own: HashMap::new(),
            started: HashMap::new(),
            done: Vec::new(),
            outdated: false,
            now,
            conflicts: HashMap::new(),
            main_conflicts: HashMap::new(),
            main_branch: String::new(),
            dropped: HashMap::new(),
        }
    }
}

/// collect reads the ape dir and both repos into a State. Git calls: a fixed few, plus one per task with a worktree
/// (last_own: build reads it only for those), and one more for each of those without an own commit (started); merge
/// checks (conflicts, main_conflicts: one merge-tree per pair, run in parallel); and one log search when a blocked
/// task needs a task that's gone (dropped).
pub fn collect(ape_dir: &Path, main_root: &Path, now: SystemTime) -> Result<State> {
    let mut s = State::new(now);
    s.worktree_dir = locate::worktree_path(main_root, "");
    let (tasks, problems) = task::load(&ape_dir.join("tasks"))?;
    s.problems = problems;
    s.problems.extend(task::validate(&tasks));
    s.tasks = tasks;

    let code = Repo::new(main_root);
    s.worktrees = code.worktrees()?;
    s.branches = code.branches(BRANCH_PREFIX)?;
    let mut head = String::new();
    let mut working = BTreeMap::new(); // task with a worktree → its HEAD
    let mut paused = BTreeMap::new(); // READY task with a branch and no worktree → its branch
    let mut own = Vec::new(); // tasks with a worktree and commits of their own: checked against main
    for c in &s.tasks {
        let work = resolve(c.num, &s.worktree_dir, &s.worktrees, &s.branches);
        let live = work.live();
        if live.is_none() && !work.branch().is_empty() && c.get("status") == "ready" {
            paused.insert(c.num, format!("refs/heads/{}", work.branch()));
        }
        let Some(w) = live.filter(|w| !w.head.is_empty()) else {
            continue;
        };
        working.insert(c.num, w.head.clone());
        if head.is_empty() {
            head = code.head()?;
        }
        match code.last_own_commit(&w.head, &head)? {
            Some(t) => {
                s.last_own.insert(w.path.clone(), t);
                own.push(c.num);
            }
            None => {
                if let Some(t) = worktree_created(&w.path) {
                    s.started.insert(w.path.clone(), t);
                }
            }
        }
    }
    s.collect_conflicts(code, &head, &own, &working, &paused)?;
    s.collect_dropped(ape_dir)?;

    s.done = Repo::new(ape_dir).log(now - Duration::from_secs(24 * 3600))?;
    // Unreadable or missing counts as outdated: init rewrites it either way.
    let fw = fs::read(ape_dir.join("_FRAMEWORK.md"));
    s.outdated = fw.is_err() || fw.is_ok_and(|fw| fw != framework::framework_md().as_bytes());
    Ok(s)
}

/// MERGERS is how many merge checks run at once.
const MERGERS: usize = 8;

/// Merge is one merge check: commits a and b; key {0, n} is n against main.
struct Merge<'a> {
    a: &'a str,
    b: &'a str,
    key: (u64, u64),
}

impl State {
    /// collect_conflicts fills conflicts (each paused READY task against each task with a worktree) and
    /// main_conflicts (each of own, against head), running the merges in parallel.
    fn collect_conflicts(
        &mut self,
        code: Repo<'_>,
        head: &str,
        own: &[u64],
        working: &BTreeMap<u64, String>,
        paused: &BTreeMap<u64, String>,
    ) -> Result<()> {
        let mut jobs = Vec::new();
        for n in own {
            jobs.push(Merge {
                a: head,
                b: &working[n],
                key: (0, *n),
            });
        }
        for (&r, br) in paused {
            for (&n, h) in working {
                jobs.push(Merge {
                    a: br,
                    b: h,
                    key: (r, n),
                });
            }
        }
        if !own.is_empty() {
            let b = code.current_branch()?;
            self.main_branch = if b.is_empty() { "HEAD".to_string() } else { b };
        }
        let next = AtomicUsize::new(0);
        let mut results: Vec<(usize, Result<Conflict>)> = thread::scope(|scope| {
            let workers: Vec<_> = (0..jobs.len().min(MERGERS))
                .map(|_| {
                    scope.spawn(|| {
                        let mut done = Vec::new();
                        loop {
                            let i = next.fetch_add(1, Ordering::Relaxed);
                            let Some(j) = jobs.get(i) else { return done };
                            done.push((i, merge_check(code, j.a, j.b)));
                        }
                    })
                })
                .collect();
            workers
                .into_iter()
                .flat_map(|w| w.join().expect("merge check panicked"))
                .collect()
        });
        results.sort_by_key(|(i, _)| *i);
        for (i, c) in results {
            let c = c?;
            let key = jobs[i].key;
            if c.files.is_empty() {
                continue;
            }
            if key.0 == 0 {
                self.main_conflicts.insert(key.1, c);
            } else {
                self.conflicts.insert(key, c);
            }
        }
        Ok(())
    }

    /// collect_dropped fills dropped: of the tasks blocked tasks need, those gone because they were dropped.
    fn collect_dropped(&mut self, ape_dir: &Path) -> Result<()> {
        let open: Vec<u64> = self.tasks.iter().map(|c| c.num).collect();
        let mut gone = Vec::new();
        for c in &self.tasks {
            if let Some(nums) = task::needs_nums(c.get("needs"))
                && c.get("status") == "blocked"
            {
                gone.extend(nums.into_iter().filter(|n| !open.contains(n)));
            }
        }
        for (n, verb) in closed(ape_dir, &gone)? {
            self.dropped.insert(n, verb == "drop");
        }
        Ok(())
    }
}

/// merge_check is what merging commits a and b conflicts in.
fn merge_check(code: Repo<'_>, a: &str, b: &str) -> Result<Conflict> {
    let files = code.conflicts(a, b)?;
    let regenerated = !files.is_empty() && code.generated(&files)?;
    Ok(Conflict { files, regenerated })
}

/// closed returns how each of nums, tasks no longer in tasks/, was closed: "done" or "drop", from the newest such
/// commit in the ape repo; absent if none (never filed, or deleted by hand). One git call; none for no nums.
pub fn closed(ape_dir: &Path, nums: &[u64]) -> Result<HashMap<u64, String>> {
    let mut closed = HashMap::new();
    if nums.is_empty() {
        return Ok(closed);
    }
    let alt: Vec<String> = nums.iter().map(u64::to_string).collect();
    let repo = Repo::new(ape_dir);
    if !repo
        .run(&["rev-parse", "-q", "--verify", "HEAD^{commit}"])
        .is_ok_and(|head| !head.is_empty())
    {
        return Ok(closed); // no commits yet
    }
    let grep = format!(r"--grep=^(done|drop)\([Tt]?0*({})\):", alt.join("|"));
    let out = repo.run(&["log", "--format=%s", "-E", &grep, "HEAD", "--"])?;
    for line in out.lines() {
        let (verb, rest) = line.split_once('(').unwrap_or((line, ""));
        let id = rest.split_once(')').map_or(rest, |(id, _)| id);
        if let Some(n) = task::parse_id(id) {
            // newest first: numbers are never reused, so this is how it ended
            closed.entry(n).or_insert_with(|| verb.to_string());
        }
    }
    Ok(closed)
}

/// worktree_created returns when the linked worktree at path was created: the mtime of `commondir` in its admin dir
/// (<common dir>/worktrees/<name>, from `git rev-parse --git-dir` there). git writes that file once, at `worktree
/// add`; the admin dir's own mtime moves with every index or HEAD write. None for a main worktree or one git can't
/// read (deleted by hand).
fn worktree_created(path: &Path) -> Option<SystemTime> {
    let git_dir = Repo::new(path)
        .run(&["rev-parse", "--path-format=absolute", "--git-dir"])
        .ok()?;
    fs::metadata(Path::new(&git_dir).join("commondir"))
        .ok()?
        .modified()
        .ok()
}
