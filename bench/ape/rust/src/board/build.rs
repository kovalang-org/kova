use std::collections::{HashMap, HashSet};
use std::time::{Duration, SystemTime};

use super::{Board, Column, Conflict, Row, State, resolve};
use crate::task::{self, Task};

/// QUIET_AFTER is how long a DOING task's branch may go without a commit before CHECK says so.
const QUIET_AFTER: Duration = Duration::from_secs(3 * 3600);

/// build classifies s. Pure: no I/O.
pub fn build(s: &State) -> Board<'_> {
    let by_num: HashSet<u64> = s.tasks.iter().map(|c| c.num).collect();

    let mut check: Vec<String> = s
        .problems
        .iter()
        .map(|p| {
            if p.num == 0 {
                format!("{}: {}", p.file, p.msg)
            } else {
                format!("{}: {}", task::id(p.num), p.msg)
            }
        })
        .collect();

    // Worktrees and branches without a task; a task's own are resolve's.
    let mut in_worktree = HashSet::new();
    for w in &s.worktrees {
        let Some(n) = branch_num(&w.branch) else {
            continue;
        };
        in_worktree.insert(w.branch.as_str());
        if !by_num.contains(&n) {
            check.push(format!("{}: worktree without a task", w.branch));
        }
    }
    for br in &s.branches {
        if let Some(n) = branch_num(&br.name)
            && !in_worktree.contains(br.name.as_str())
            && !by_num.contains(&n)
        {
            check.push(format!("{}: branch without a task", br.name));
        }
    }

    let mut rows = Vec::new();
    let mut task_checks = Vec::new();
    let mut paused = HashMap::new();
    let mut working = HashSet::new(); // has a worktree: DOING, or OWNER marked doing
    for c in &s.tasks {
        let id = task::id(c.num);
        let (status, needs, kind) = (c.get("status"), c.get("needs"), c.get("kind"));
        let needs_nums = task::needs_nums(needs);
        let work = resolve(c.num, &s.worktree_dir, &s.worktrees, &s.branches);
        if work.branches.len() > 1 {
            task_checks.push(format!(
                "{id}: several branches: {}; delete the stale one",
                work.branches.join(", ")
            ));
        }
        for w in work.worktrees.iter().filter(|w| w.prunable) {
            task_checks.push(format!(
                "{id}: worktree {} missing; ape pause {id} prunes it",
                w.path.display()
            ));
        }
        let live = work.live();
        paused.insert(c.num, live.is_none() && !work.branches.is_empty());
        let mut since = String::new(); // DOING's mark
        // Quiet finds stalled agents; a blocked task's agent is waiting, as the board already shows.
        let waiting = status == "blocked" && !needs.is_empty();
        if let Some(live) = live {
            working.insert(c.num);
            match s.last_own.get(&live.path) {
                None => {
                    since = "no commits".to_string();
                    if let Some(&start) = s.started.get(&live.path) {
                        let d = elapsed(s.now, start);
                        if !waiting && d >= QUIET_AFTER {
                            task_checks
                                .push(format!("{id}: quiet {} (no commits since start)", age(d)));
                        }
                    }
                }
                Some(&last) => {
                    let d = elapsed(s.now, last);
                    since = format!("{} since commit", age(d));
                    if !waiting && d >= QUIET_AFTER {
                        task_checks.push(format!("{id}: quiet {} (worktree, no commit)", age(d)));
                    }
                }
            }
        }
        let doing = live.is_some();
        let (col, marks) = if doing && (needs != "owner" || kind == "owner") {
            let mut marks = vec![since];
            if let Some(mc) = s.main_conflicts.get(&c.num) {
                let main = if s.main_branch.is_empty() {
                    "HEAD"
                } else {
                    &s.main_branch
                };
                marks.push(conflict_mark(main, mc));
            }
            (Column::Doing, marks)
        } else if needs == "owner" || kind == "owner" {
            // Includes an agent's own task waiting on the owner's answer.
            let mut marks = Vec::new();
            if c.ask.is_empty() {
                marks.push("needs owner".to_string());
            }
            if doing {
                marks.push("doing".to_string());
            }
            (Column::Owner, marks)
        } else if status == "new" || status == "triage" {
            let mut marks = Vec::new();
            if status == "triage" {
                marks.push("triage".to_string());
            }
            if !c.get("from").is_empty() {
                marks.push(format!("from {}", c.get("from")));
            }
            (Column::New, marks)
        } else if let Some(nums) = needs_nums.filter(|_| status == "blocked") {
            // The mark lists the tasks still open; none left → all of them, for CHECK's hint.
            let all = task::join_ids(&nums);
            let open: Vec<u64> = nums
                .iter()
                .copied()
                .filter(|n| by_num.contains(n))
                .collect();
            // A dropped task never landed: what needed it waits until it's pointed elsewhere.
            let mut dropped = false;
            for &n in &nums {
                if !by_num.contains(&n) && s.dropped.get(&n) == Some(&true) {
                    dropped = true;
                    task_checks.push(format!(
                        "{id}: needs {}, dropped; ape set {id} needs=… (what replaces it), or drop {id}",
                        task::id(n)
                    ));
                }
            }
            let mark = if !open.is_empty() {
                format!("needs {}", task::join_ids(&open))
            } else {
                if !dropped {
                    task_checks.push(format!(
                        "{id}: needs {all}: all done; ape set {id} status=ready needs="
                    ));
                }
                format!("needs {all} (gone)")
            };
            (Column::Blocked, vec![mark])
        } else if status == "ready" {
            (Column::Ready, Vec::new())
        } else {
            // Labels too broken to place (missing or unknown status, blocked without a usable needs): CHECK
            // already lists the problem; NEW is where triage fixes it.
            (Column::New, Vec::new())
        };
        rows.push(Row {
            task: c,
            col,
            marks,
        });
    }
    check.extend(task_checks);
    if s.outdated {
        check.push("_FRAMEWORK.md: outdated; run ape init".to_string());
    }

    // A READY task against every task with a worktree: areas overlapping with either one excl clash; else, when both
    // have a branch, a real merge conflict (outside regenerated files) shows.
    let ready_marks: Vec<(usize, Vec<String>)> = rows
        .iter()
        .enumerate()
        .filter(|(_, r)| r.col == Column::Ready)
        .map(|(i, r)| {
            (
                i,
                ready_marks(s, r.task, &rows, &working, paused[&r.task.num]),
            )
        })
        .collect();
    for (i, marks) in ready_marks {
        rows[i].marks.extend(marks);
    }

    rows.sort_by_key(|r| (r.col, pri_key(r.task), r.task.num));

    let done = s
        .done
        .iter()
        .filter_map(|e| done_line(&e.subject))
        .collect();
    Board { rows, done, check }
}

/// ready_marks are a READY task's clashes and conflicts with the tasks with a worktree, then `paused`.
fn ready_marks(
    s: &State,
    c: &Task,
    rows: &[Row<'_>],
    working: &HashSet<u64>,
    paused: bool,
) -> Vec<String> {
    let area: Vec<&str> = c.get("area").split_whitespace().collect();
    let excl = c.get("excl") == "yes";
    let mut with = Vec::new();
    let mut conflicts = Vec::new();
    for d in rows {
        // rows are in number order here
        let n = d.task.num;
        if !working.contains(&n) {
            continue;
        }
        let d_area: Vec<&str> = d.task.get("area").split_whitespace().collect();
        if (excl || d.task.get("excl") == "yes") && clash(&area, &d_area) {
            with.push(n);
        } else if let Some(mc) = s.conflicts.get(&(c.num, n)).filter(|mc| !mc.regenerated) {
            conflicts.push(conflict_mark(&task::id(n), mc));
        }
    }
    with.dedup();
    let mut marks = Vec::new();
    if !with.is_empty() {
        marks.push(format!(
            "clashes {}",
            task::join_ids(&with).replace(' ', ", ")
        ));
    }
    marks.extend(conflicts);
    if paused {
        marks.push("paused".to_string());
    }
    marks
}

/// SHOWN_FILES is how many conflicting files a mark names; the rest are counted.
const SHOWN_FILES: usize = 3;

/// conflict_mark renders a Conflict with what ("T4", "main"): "conflicts T4: a.go, b.go, c.go, +2 more", or for
/// regenerated files only "conflicts main in regenerated files only: x".
fn conflict_mark(with: &str, c: &Conflict) -> String {
    let shown = &c.files[..c.files.len().min(SHOWN_FILES)];
    let more = if c.files.len() > SHOWN_FILES {
        format!(", +{} more", c.files.len() - SHOWN_FILES)
    } else {
        String::new()
    };
    let regenerated = if c.regenerated {
        " in regenerated files only"
    } else {
        ""
    };
    format!("conflicts {with}{regenerated}: {}{more}", shown.join(", "))
}

/// clash reports whether two area token lists clash (SPEC.md "State").
pub fn clash(a: &[&str], b: &[&str]) -> bool {
    a.iter().any(|x| {
        b.iter().any(|y| {
            let (x, y) = (x.trim_end_matches('/'), y.trim_end_matches('/'));
            !x.is_empty()
                && !y.is_empty()
                && (x == "." || y == "." || x == y || is_under(x, y) || is_under(y, x))
        })
    })
}

/// is_under reports whether path x is inside directory y.
fn is_under(x: &str, y: &str) -> bool {
    x.strip_prefix(y).is_some_and(|rest| rest.starts_with('/'))
}

/// BRANCH_PREFIX starts every branch ape creates: ape/T12-slug.
pub const BRANCH_PREFIX: &str = "ape/";

/// branch_num parses the task number from "ape/T12-slug"; None for any other branch. A worktree on such a branch
/// makes T12 DOING (SPEC.md "State").
pub fn branch_num(branch: &str) -> Option<u64> {
    let (id, slug) = branch.strip_prefix(BRANCH_PREFIX)?.split_once('-')?;
    if slug.is_empty() || !id.starts_with('T') {
        return None;
    }
    task::parse_id(id)
}

/// pri_key orders by pri ascending, no (or unparsable) pri last.
fn pri_key(c: &Task) -> i64 {
    let pri = c.get("pri");
    if pri.is_empty() || !pri.bytes().all(|b| b.is_ascii_digit()) {
        return 1 << 30;
    }
    pri.parse().unwrap_or(1 << 30)
}

/// elapsed is the time from then to now; zero if then is later.
fn elapsed(now: SystemTime, then: SystemTime) -> Duration {
    now.duration_since(then).unwrap_or_default()
}

/// age renders d as Nm under an hour, Nh under 48 h, else Nd.
fn age(d: Duration) -> String {
    let mins = d.as_secs() / 60;
    if mins < 60 {
        format!("{mins}m")
    } else if mins < 48 * 60 {
        format!("{}h", mins / 60)
    } else {
        format!("{}d", mins / (24 * 60))
    }
}

/// done_line renders a "done(T12): text" or "drop(T12): text" subject; None for any other subject.
fn done_line(subject: &str) -> Option<String> {
    let (verb, rest) = subject.split_once('(')?;
    if verb != "done" && verb != "drop" {
        return None;
    }
    let (id, text) = rest.split_once("):")?;
    let n = task::parse_id(id)?;
    Some(
        format!("{:<4} {verb:<5} {}", task::id(n), text.trim())
            .trim_end_matches(' ')
            .to_string(),
    )
}
