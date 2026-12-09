use std::collections::{HashMap, HashSet};
use std::fs;

use super::args::{one_line, usage_err};
use super::common::{
    ape_repo, commit_edits, find_task, parse_num, rel_path, subject, take_lock, tasks_dir,
    write_task,
};
use super::{EXIT_CONFLICT, EXIT_NOT_FOUND, EXIT_USAGE, Env, fail};
use crate::Result;
use crate::board;
use crate::task::{self, Field, KEYS, KINDS, STATUSES, Task, quote};

const SET_USAGE: &str =
    "ape set <id> k=v... (keys: kind pri status area excl needs from; k= deletes k)";

/// set runs `ape set` with its arguments (after the subcommand name). See SPEC.md.
pub fn set(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    if args.len() < 2 {
        return Err(usage_err(SET_USAGE, "want a task ID and at least one k=v"));
    }
    let n = parse_num(&args[0])?;
    let labels = parse_labels(&args[1..], SET_USAGE)?;
    let _lock = take_lock(env)?;
    set_task(env, n, &labels, &|| {})
}

/// set_task is set under the lock; after_read runs between reading the task and checking it's unchanged (tests make
/// a hand edit there).
pub fn set_task(env: &mut Env<'_>, n: u64, labels: &[Field], after_read: &dyn Fn()) -> Result<()> {
    let id = task::id(n);
    let c = find_task(env, n)?;
    if let Some(err) = &c.err {
        return Err(fail(
            EXIT_USAGE,
            format!("{id} is unreadable: {err}; fix the file by hand"),
        ));
    }
    // Hand edits don't take the lock: the task is parsed from these bytes, and written only if the file still holds
    // them.
    let read = fs::read(&c.path)?;
    let mut c = task::parse(&c.path, &read).map_err(|err| {
        fail(
            EXIT_USAGE,
            format!("{id} is unreadable: {err}; fix the file by hand"),
        )
    })?;
    // Triage is a claim: another agent's set status=triage on a task in triage loses.
    if c.get("status") == "triage"
        && labels
            .iter()
            .any(|l| l.key == "status" && l.value == "triage")
    {
        return Err(fail(EXIT_CONFLICT, format!("{id} is already in triage")));
    }
    apply_labels(env, &mut c, labels)?;
    // After the read: an edit landing in between goes into this commit and fails the check below, instead of being
    // folded into set's commit.
    commit_edits(env, &c)?;
    after_read();
    if fs::read(&c.path).ok().as_ref() != Some(&read) {
        return Err(fail(
            EXIT_CONFLICT,
            format!("{id} changed while ape set ran; run it again"),
        ));
    }
    write_task(&c)?;
    let pairs: Vec<String> = labels
        .iter()
        .map(|l| format!("{}={}", l.key, l.value))
        .collect();
    ape_repo(env).commit(
        &subject("set", n, &pairs.join(" ")),
        &[rel_path(env, &c.path)],
    )?;
    let _ = writeln!(env.out, "{}", c.path.display());
    for f in &c.header {
        let _ = writeln!(env.out, "{}: {}", f.key, f.value);
    }
    for p in c.check() {
        let _ = writeln!(env.out, "warning: {p}");
    }
    Ok(())
}

/// parse_labels parses k=v arguments (set's and new's): known keys only; a value is made one line, needs IDs written
/// as ape writes them ("3 t5" → "T3 T5").
pub fn parse_labels(args: &[String], usage: &str) -> Result<Vec<Field>> {
    let mut labels = Vec::new();
    for a in args {
        let Some((k, v)) = a.split_once('=') else {
            return Err(usage_err(usage, &format!("{} isn't k=v", quote(a))));
        };
        if !KEYS.contains(&k) {
            return Err(fail(
                EXIT_USAGE,
                format!("unknown key {}; keys are {}", quote(k), KEYS.join(" ")),
            ));
        }
        let mut v = one_line(v);
        if k == "needs"
            && let Some(nums) = task::needs_nums(&v)
        {
            v = task::join_ids(&nums);
        }
        labels.push(Field {
            key: k.to_string(),
            value: v,
        });
    }
    Ok(labels)
}

/// apply_labels sets labels on c, then refuses values outside their sets (check_values) and, if needs was given, a
/// needs that names c, a closed task or a loop (check_needs). Nothing is written.
pub fn apply_labels(env: &Env<'_>, c: &mut Task, labels: &[Field]) -> Result<()> {
    for l in labels {
        c.set(&l.key, &l.value);
    }
    check_values(c)?;
    if labels.iter().any(|l| l.key == "needs") {
        check_needs(env, c)?;
    }
    Ok(())
}

/// check_values rejects a task whose kind, status, pri, excl or needs holds a value outside its set (SPEC.md "Task
/// file"). The rest of check (missing keys, combinations) are warnings: set builds a task up one key at a time.
fn check_values(c: &Task) -> Result<()> {
    let bad = |key: &str, want: &str| {
        Err(fail(
            EXIT_USAGE,
            format!(
                "{}: bad {key} {}; {want}",
                task::id(c.num),
                quote(c.get(key))
            ),
        ))
    };
    let (kind, status, pri, excl, needs) = (
        c.get("kind"),
        c.get("status"),
        c.get("pri"),
        c.get("excl"),
        c.get("needs"),
    );
    if !kind.is_empty() && !KINDS.contains(&kind) {
        return bad("kind", &format!("kind is one of {}", KINDS.join(" ")));
    }
    if !status.is_empty() && !STATUSES.contains(&status) {
        return bad(
            "status",
            &format!("status is one of {}", STATUSES.join(" ")),
        );
    }
    if !pri.is_empty() && !["1", "2", "3"].contains(&pri) {
        return bad("pri", "pri is 1, 2 or 3");
    }
    if !excl.is_empty() && excl != "yes" {
        return bad("excl", "excl is yes, or excl= to remove it");
    }
    if !needs.is_empty() && needs != "owner" && task::needs_nums(needs).is_none() {
        return bad("needs", r#"needs is owner, or task IDs: needs="T3 T5""#);
    }
    Ok(())
}

/// check_needs rejects needs naming c itself, a task not open in tasks/ (done, dropped, never filed), or one that
/// (through needs) already waits on c: a cycle.
fn check_needs(env: &Env<'_>, c: &Task) -> Result<()> {
    let Some(nums) = task::needs_nums(c.get("needs")) else {
        return Ok(()); // owner, or none
    };
    let (tasks, _) = task::load(&tasks_dir(env))?;
    // open task → the tasks it needs
    let mut needs: HashMap<u64, Vec<u64>> = tasks
        .iter()
        .map(|t| (t.num, task::needs_nums(t.get("needs")).unwrap_or_default()))
        .collect();
    let id = task::id(c.num);
    for &m in &nums {
        if m == c.num {
            return Err(fail(EXIT_USAGE, format!("{id} can't need itself")));
        }
        if needs.contains_key(&m) {
            continue;
        }
        let closed = board::closed(&env.ape_dir, &[m])?;
        let msg = match closed.get(&m).map(String::as_str) {
            Some("done") => format!("{} is done; nothing to wait for", task::id(m)),
            Some("drop") => format!("{} was dropped; need what replaces it", task::id(m)),
            _ => {
                let msg = format!("no {} in {}", task::id(m), tasks_dir(env).display());
                return Err(fail(EXIT_NOT_FOUND, msg));
            }
        };
        return Err(fail(EXIT_USAGE, msg));
    }
    needs.insert(c.num, nums);
    if let Some(path) = cycle(c.num, &needs) {
        let ids = task::join_ids(&path).replace(' ', " → ");
        return Err(fail(
            EXIT_USAGE,
            format!("needs would loop: {ids}; drop one of them"),
        ));
    }
    Ok(())
}

/// cycle returns a path n → … → n through needs, None if there is none.
fn cycle(n: u64, needs: &HashMap<u64, Vec<u64>>) -> Option<Vec<u64>> {
    let mut path = Vec::new();
    walk(n, n, needs, &mut HashSet::new(), &mut path).then_some(path)
}

/// walk extends path with m and, depth first, the tasks m needs; true once it is back at n.
fn walk(
    m: u64,
    n: u64,
    needs: &HashMap<u64, Vec<u64>>,
    seen: &mut HashSet<u64>,
    path: &mut Vec<u64>,
) -> bool {
    path.push(m);
    if m == n && path.len() > 1 {
        return true;
    }
    if seen.insert(m) {
        for &k in needs.get(&m).into_iter().flatten() {
            if walk(k, n, needs, seen, path) {
                return true;
            }
        }
    }
    path.pop();
    false
}
