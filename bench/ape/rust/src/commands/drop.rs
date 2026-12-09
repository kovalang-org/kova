use super::Env;
use super::args::Flags;
use super::common::take_lock;
use super::done::num_and_text;
use super::finish::finish;
use crate::Result;

const DROP_USAGE: &str = r#"ape drop <id> "<reason>" [--force]"#;

/// drop runs `ape drop` with its arguments (after the subcommand name). See SPEC.md.
pub fn drop(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    let mut flags = Flags::new(&[], &["force"]);
    let (n, reason) = num_and_text(&mut flags, args, DROP_USAGE, "reason")?;
    let _lock = take_lock(env)?;
    finish(env, "drop", n, &reason, flags.is_set("force"), "")
}
