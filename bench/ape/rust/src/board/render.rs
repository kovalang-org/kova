use std::fmt::Write as _;

use super::{Board, Column};
use crate::task;

/// WIDTH is the most columns (chars) an Ask or DONE line takes; longer ones are cut, ending "…".
pub(super) const WIDTH: usize = 120;

/// DONE_SHOWN is how many DONE 24h lines the board shows, newest first; the header counts them all, `git -C ape log`
/// has the rest.
const DONE_SHOWN: usize = 5;

const COLUMNS: [(Column, &str); 5] = [
    (Column::Owner, "OWNER"),
    (Column::Doing, "DOING"),
    (Column::New, "NEW"),
    (Column::Blocked, "BLOCKED"),
    (Column::Ready, "READY"),
];

/// render returns the board text exactly as SPEC.md specifies, ending in a newline.
pub fn render(b: &Board<'_>) -> String {
    let count = |col: Column| b.rows.iter().filter(|r| r.col == col).count();
    let mut sb = String::new();
    let _ = writeln!(
        sb,
        "ape: {} tasks · {} owner · {} doing · {} new · {} blocked · {} ready · {} done 24h",
        b.rows.len(),
        count(Column::Owner),
        count(Column::Doing),
        count(Column::New),
        count(Column::Blocked),
        count(Column::Ready),
        b.done.len()
    );
    // First: the one section that asks for action survives `ape | head`.
    section(&mut sb, "CHECK", &b.check, false); // never cut: its lines hold paths and commands to run

    for (col, name) in COLUMNS {
        if count(col) > 0 {
            sb.push_str(name);
            sb.push('\n');
        }
        for r in b.rows.iter().filter(|r| r.col == col) {
            let pri = r.task.get("pri");
            let pri = if pri.is_empty() {
                "  ".to_string()
            } else {
                format!("p{pri}")
            };
            let _ = write!(
                sb,
                "  {:<4} {:<5} {pri}  {}",
                task::id(r.task.num),
                r.task.get("kind"),
                r.task.title
            );
            if !r.marks.is_empty() {
                let _ = write!(sb, "   [{}]", r.marks.join("; "));
            }
            sb.push('\n');
            if col == Column::Owner && !r.task.ask.is_empty() {
                sb.push_str(&fit(&format!("       ? {}", r.task.ask)));
                sb.push('\n');
            }
        }
    }
    let mut done: Vec<String> = b.done.iter().take(DONE_SHOWN).cloned().collect();
    if b.done.len() > DONE_SHOWN {
        done.push(format!("+{} more", b.done.len() - DONE_SHOWN));
    }
    section(&mut sb, "DONE 24h", &done, true);
    sb
}

fn section(sb: &mut String, name: &str, lines: &[String], cut: bool) {
    if lines.is_empty() {
        return;
    }
    sb.push_str(name);
    sb.push('\n');
    for l in lines {
        let l = format!("  {l}");
        sb.push_str(if cut { fit(&l) } else { l }.as_str());
        sb.push('\n');
    }
}

/// fit cuts line to WIDTH chars, the last one "…", dropping spaces before it.
pub(super) fn fit(line: &str) -> String {
    match line.char_indices().nth(WIDTH) {
        None => line.to_string(),
        Some(_) => {
            let (cut, _) = line.char_indices().nth(WIDTH - 1).unwrap_or_default();
            format!("{}…", line[..cut].trim_end_matches(' '))
        }
    }
}
