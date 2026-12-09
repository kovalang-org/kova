use super::args::{Flags, one_line, parse_args, usage_err};
use super::common::{parse_num, take_lock};
use super::finish::finish;
use super::{EXIT_USAGE, Env, fail};
use crate::Result;

const DONE_USAGE: &str = r#"ape done <id> "<summary>" [--code <sha>]"#;

/// done runs `ape done` with its arguments (after the subcommand name). See SPEC.md.
pub fn done(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    let mut flags = Flags::new(&["code"], &[]);
    let (n, summary) = num_and_text(&mut flags, args, DONE_USAGE, "summary")?;
    if has_code_suffix(&summary) {
        return Err(fail(
            EXIT_USAGE,
            "summary ends in (code …); done adds it: give the sha as --code <sha>".to_string(),
        ));
    }
    let _lock = take_lock(env)?;
    finish(env, "done", n, &summary, false, flags.get("code"))
}

/// num_and_text parses `<id> "<text>"` plus flags; text is made one line and must not be empty.
pub fn num_and_text(
    flags: &mut Flags,
    args: &[String],
    usage: &str,
    what: &str,
) -> Result<(u64, String)> {
    let pos = parse_args(flags, args, usage)?;
    if pos.len() != 2 {
        let msg = format!(
            "want a task ID and a quoted {what}, got {} arguments",
            pos.len()
        );
        return Err(usage_err(usage, &msg));
    }
    let n = parse_num(&pos[0])?;
    let text = one_line(&pos[1]);
    if text.is_empty() {
        return Err(usage_err(usage, &format!("empty {what}")));
    }
    Ok((n, text))
}

/// has_code_suffix reports whether s ends in "(code …)", no parenthesis inside: the suffix done appends, which a
/// summary ending in one would record twice.
pub fn has_code_suffix(s: &str) -> bool {
    let Some(rest) = s.strip_suffix(')') else {
        return false;
    };
    rest.rfind(['(', ')'])
        .is_some_and(|i| rest[i..].starts_with("(code "))
}
