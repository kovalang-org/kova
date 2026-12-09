//! Helpers the unit tests share.

use std::collections::hash_map::RandomState;
use std::fs::{self, DirBuilder};
use std::hash::{BuildHasher, Hasher};
use std::io::ErrorKind;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// TempDir is a new directory under the system's temporary directory, symlinks resolved; removed on drop.
pub struct TempDir(PathBuf);

impl TempDir {
    pub fn new() -> TempDir {
        let tmp = fs::canonicalize(std::env::temp_dir()).expect("temp dir");
        loop {
            let dir = tmp.join(format!(
                "ape-test-{:x}",
                RandomState::new().build_hasher().finish()
            ));
            match fs::create_dir(&dir) {
                Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
                created => return created.map(|()| TempDir(dir)).expect("temp dir"),
            }
        }
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// umask is the process's file mode creation mask, read off a new directory made with mode 0777. The tests read it
/// rather than set it: it's process-wide, and they run in parallel threads; std has no call that reads it.
pub fn umask() -> u32 {
    let dir = TempDir::new();
    let probe = dir.path().join("probe");
    DirBuilder::new()
        .mode(0o777)
        .create(&probe)
        .expect("probe dir");
    let mode = fs::metadata(&probe)
        .expect("probe dir")
        .permissions()
        .mode();
    !mode & 0o777
}

/// write writes data to p, making its directory first.
pub fn write(p: &Path, data: &str) {
    fs::create_dir_all(p.parent().expect("parent")).expect("mkdir");
    fs::write(p, data).expect("write");
}

/// GIT_ENV is the environment of every git the tests run, theirs and the program's (`gitx`): no user or system
/// configuration, attributes or ignore files (hooks, signing, default branch), and a fixed identity. Go's tests set
/// these in their own process; Rust's tests share one process across threads, so they go on each command instead.
pub const GIT_ENV: [(&str, &str); 8] = [
    ("GIT_CONFIG_GLOBAL", "/dev/null"),
    ("GIT_CONFIG_NOSYSTEM", "1"),
    ("HOME", "/dev/null"),
    ("XDG_CONFIG_HOME", "/dev/null"),
    ("GIT_AUTHOR_NAME", "t"),
    ("GIT_AUTHOR_EMAIL", "t@t"),
    ("GIT_COMMITTER_NAME", "t"),
    ("GIT_COMMITTER_EMAIL", "t@t"),
];

/// git runs git in dir with extra environment variables and returns its trimmed stdout; it panics on failure.
pub fn git_env(dir: &Path, env: &[(&str, &str)], args: &[&str]) -> String {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .envs(GIT_ENV)
        .envs(env.iter().copied())
        .output()
        .expect("run git");
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

/// git runs git in dir and returns its trimmed stdout; it panics on failure.
pub fn git(dir: &Path, args: &[&str]) -> String {
    git_env(dir, &[], args)
}

/// helper_child runs the test named test in a child process of this test binary, with env set: a test that needs a
/// process of its own (its environment, or a lock it holds) checks for one of these variables to know it's the
/// child.
pub fn helper_child(test: &str, env: &[(&str, &str)]) -> std::process::Command {
    let mut cmd = std::process::Command::new(std::env::current_exe().expect("test binary"));
    cmd.args([
        "--exact",
        test,
        "--nocapture",
        "--test-threads=1",
        "--quiet",
    ])
    .envs(env.iter().copied());
    cmd
}
