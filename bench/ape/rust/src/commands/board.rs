use std::time::SystemTime;

use super::{EXIT_USAGE, Env, fail};
use crate::Result;

/// board runs bare `ape`, the board with its arguments (after the subcommand name). See SPEC.md. It only reads, so
/// it takes no lock.
pub fn board(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    if !args.is_empty() {
        return Err(fail(
            EXIT_USAGE,
            "the board takes no arguments; run 'ape -h'".to_string(),
        ));
    }
    let s = crate::board::collect(&env.ape_dir, &env.main_root, SystemTime::now())?;
    env.out
        .write_all(crate::board::render(&crate::board::build(&s)).as_bytes())?;
    Ok(())
}
