//! ape's subcommands (SPEC.md "Commands").

use std::fmt;
use std::io::{Read, Write};
use std::path::PathBuf;

mod args;
mod board;
mod commit;
mod common;
mod done;
mod drop;
mod finish;
mod init;
mod new;
mod pause;
mod set;
mod start;
mod worktree;

pub use board::board;
pub use commit::commit;
pub use done::done;
pub use drop::drop;
pub use init::init;
pub use new::new;
pub use pause::pause;
pub use set::set;
pub use start::start;

#[cfg(test)]
mod args_test;
#[cfg(test)]
mod board_test;
#[cfg(test)]
mod commands_test;
#[cfg(test)]
mod commit_test;
#[cfg(test)]
mod done_test;
#[cfg(test)]
mod resolve_test;
#[cfg(test)]
mod worktree_test;
#[cfg(test)]
mod write_test;

/// Env is what every command runs against.
pub struct Env<'a> {
    pub cwd: PathBuf,
    /// resolved; empty for init
    pub ape_dir: PathBuf,
    /// empty for init
    pub main_root: PathBuf,
    /// where a command reports what it did. A failed write there (a closed or full stdout) doesn't fail a command
    /// that writes files: its work is done and committed either way. The board, which only prints, returns it.
    pub out: &'a mut dyn Write,
    /// stdin if it's a pipe or a file (new reads a task's body from it), else None
    pub input: Option<Box<dyn Read>>,
}

/// Command is a subcommand, run with its arguments (after the subcommand name).
pub type Command = fn(&mut Env<'_>, &[String]) -> crate::Result<()>;

// Exit codes (SPEC.md "Writes").
pub const EXIT_USAGE: u8 = 1;
pub const EXIT_CONFLICT: u8 = 2;
pub const EXIT_NOT_FOUND: u8 = 3;

/// Error is a failure with its exit code; msg is printed as "ape: <msg>".
#[derive(Debug)]
pub struct Error {
    pub code: u8,
    pub msg: String,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.msg)
    }
}

impl std::error::Error for Error {}

/// fail is an Error with code.
pub fn fail(code: u8, msg: String) -> crate::Error {
    Box::new(Error { code, msg })
}

/// report returns the line ape prints for err (after "ape: ") and the exit code: an Error's own code, else
/// EXIT_USAGE. The line is always one line: a multi-line message (git's stderr) has its lines trimmed and joined
/// with "; ".
pub fn report(err: &crate::Error) -> (String, u8) {
    let code = err.downcast_ref::<Error>().map_or(EXIT_USAGE, |e| e.code);
    let msg = err.to_string();
    let lines: Vec<&str> = msg
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    (lines.join("; "), code)
}
