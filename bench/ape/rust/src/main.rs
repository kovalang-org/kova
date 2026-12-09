//! Command ape is the CLI of APE, Agentic Plaintext Engineering. See framework/_FRAMEWORK.md.

mod board;
mod commands;
mod framework;
mod fsx;
mod gitx;
mod locate;
mod lock;
mod task;
#[cfg(test)]
mod testutil;

use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::PathBuf;
use std::process::ExitCode;

/// An unforeseen failure (git's, the file system's). A command's own refusals are a `commands::Error` inside it.
pub type Error = Box<dyn std::error::Error + Send + Sync>;
pub type Result<T> = std::result::Result<T, Error>;

const USAGE: &str = "ape: a task board + project memory for AI agents, in ape/ (markdown + git).
https://github.com/AaronCQL/ape
usage:
  ape                          board
  ape new <slug> [--title \"…\"] [k=v...]   body on stdin
  ape set <id> k=v...
  ape start <id>
  ape pause <id>
  ape done <id> \"<summary>\" [--code <sha>]
  ape drop <id> \"<reason>\" [--force]
  ape commit -m \"<msg>\" <paths…>
  ape init
  ape version
details: ape/_FRAMEWORK.md (ape init writes it)";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    ExitCode::from(run(&args))
}

fn run(args: &[String]) -> u8 {
    let (sub, rest) = match args.split_first() {
        Some((sub, rest)) => (sub.as_str(), rest),
        None => ("", args),
    };
    let cmd: commands::Command = match sub {
        "-h" | "--help" | "help" => {
            let _ = writeln!(io::stdout(), "{USAGE}");
            return 0;
        }
        "version" | "--version" => {
            let _ = writeln!(io::stdout(), "ape {}", framework::VERSION);
            return 0;
        }
        "" => commands::board,
        "new" => commands::new,
        "set" => commands::set,
        "start" => commands::start,
        "pause" => commands::pause,
        "done" => commands::done,
        "drop" => commands::drop,
        "init" => commands::init,
        "commit" => commands::commit,
        _ => return fail(&format!("unknown command {}; run 'ape help'", task::quote(sub)).into()),
    };
    let cwd = match getwd() {
        Ok(cwd) => cwd,
        Err(err) => return fail(&err.into()),
    };
    let mut stdout = io::stdout();
    let mut env = commands::Env {
        cwd,
        ape_dir: PathBuf::new(),
        main_root: PathBuf::new(),
        out: &mut stdout,
        input: piped_stdin(),
    };
    if sub != "init" {
        match locate::find(&env.cwd) {
            Ok((ape_dir, main_root)) => (env.ape_dir, env.main_root) = (ape_dir, main_root),
            Err(_) => {
                return fail(&commands::fail(
                    commands::EXIT_NOT_FOUND,
                    "no ape/ found here or above; run 'ape init' in the repo root".to_string(),
                ));
            }
        }
    }
    match cmd(&mut env, rest) {
        Ok(()) => 0,
        Err(err) => fail(&err),
    }
}

/// fail prints err as one line on stderr and returns its exit code (commands::report). Like the usage and version
/// lines, it ignores a failed write: println! and eprintln! would panic.
fn fail(err: &Error) -> u8 {
    let (msg, code) = commands::report(err);
    let _ = writeln!(io::stderr(), "ape: {msg}");
    code
}

/// getwd is the working directory as the shell named it: $PWD when that is this directory (so a path through a
/// worktree's `ape` link keeps the link's name), else the kernel's symlink-free one.
fn getwd() -> io::Result<PathBuf> {
    let dot = std::fs::metadata(".")?;
    if let Some(pwd) = std::env::var_os("PWD").map(PathBuf::from)
        && pwd.is_absolute()
        && let Ok(meta) = std::fs::metadata(&pwd)
        && meta.dev() == dot.dev()
        && meta.ino() == dot.ino()
    {
        return Ok(pwd);
    }
    std::env::current_dir()
}

/// piped_stdin is stdin when it's a pipe or a file (not a terminal or /dev/null): a heredoc, a pipe, a file.
fn piped_stdin() -> Option<Box<dyn Read>> {
    let fd = io::stdin().as_fd().try_clone_to_owned().ok()?;
    let meta = File::from(fd).metadata().ok()?;
    if meta.file_type().is_char_device() {
        return None;
    }
    Some(Box::new(io::stdin()))
}
