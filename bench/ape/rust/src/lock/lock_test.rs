use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Child, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::testutil::{TempDir, helper_child, umask};

/// HELPER_ENV set makes the helper test the subprocess the cross-process test runs: "hold" or "try".
const HELPER_ENV: &str = "APE_LOCK_HELPER";

/// helper: "hold" takes the lock, prints "locked", and holds it until stdin closes; "try" tries for 100 ms and exits
/// 0 (got it), 2 (timeout) or 1 (other error). Without APE_LOCK_HELPER it does nothing.
#[test]
fn helper() {
    let Some(mode) = std::env::var_os(HELPER_ENV) else {
        return;
    };
    let dir = std::env::var_os("APE_LOCK_DIR").expect("APE_LOCK_DIR");
    let code = match mode.to_str() {
        Some("hold") => match super::acquire(Path::new(&dir), Duration::from_secs(5)) {
            Ok(Some(held)) => {
                println!("locked");
                let _ = std::io::stdin().read_to_end(&mut Vec::new());
                drop(held);
                0
            }
            other => {
                eprintln!("{:?}", other.err());
                1
            }
        },
        Some("try") => match super::acquire(Path::new(&dir), Duration::from_millis(100)) {
            Ok(Some(_)) => 0,
            Ok(None) => 2,
            Err(err) => {
                eprintln!("{err}");
                1
            }
        },
        _ => 1,
    };
    std::process::exit(code);
}

fn ape_dir() -> TempDir {
    let dir = TempDir::new();
    fs::create_dir(dir.path().join(".git")).unwrap();
    dir
}

#[test]
fn acquire() {
    let dir = ape_dir();
    let held = super::acquire(dir.path(), Duration::from_secs(1))
        .unwrap()
        .expect("lock");
    let mode = fs::metadata(dir.path().join(".git").join("ape.lock"))
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o644 & !umask(), "lock file mode {mode:o}");

    for timeout in [
        Duration::ZERO,
        Duration::from_millis(30),
        Duration::from_millis(150),
    ] {
        let start = Instant::now();
        let second = super::acquire(dir.path(), timeout).unwrap();
        assert!(
            second.is_none(),
            "second super::acquire({timeout:?}) while held got the lock"
        );
        assert!(
            start.elapsed() >= timeout,
            "super::acquire({timeout:?}) gave up after {:?}",
            start.elapsed()
        );
    }

    drop(held);
    let again = super::acquire(dir.path(), Duration::ZERO).unwrap();
    assert!(again.is_some(), "acquire after release: no lock");
}

/// acquire_waits: a waiter gets the lock once the holder releases it within the timeout.
#[test]
fn acquire_waits() {
    let dir = ape_dir();
    let held = super::acquire(dir.path(), Duration::ZERO)
        .unwrap()
        .expect("lock");
    let releaser = thread::spawn(move || {
        thread::sleep(Duration::from_millis(100));
        drop(held);
    });
    let start = Instant::now();
    let waiter = super::acquire(dir.path(), Duration::from_secs(10)).unwrap();
    assert!(waiter.is_some(), "waiter: no lock");
    let waited = start.elapsed();
    assert!(
        waited >= Duration::from_millis(80),
        "waiter got the lock after {waited:?}, before the holder released it"
    );
    releaser.join().unwrap();
}

#[test]
fn acquire_no_git_dir() {
    let dir = TempDir::new();
    assert!(
        super::acquire(dir.path(), Duration::from_secs(1)).is_err(),
        "want an open error"
    );
}

#[test]
fn cross_process() {
    let dir = ape_dir();
    let lock_dir = dir.path().to_str().unwrap();
    let spawn = |mode: &str| {
        let mut cmd = helper_child(
            "lock::lock_test::helper",
            &[(HELPER_ENV, mode), ("APE_LOCK_DIR", lock_dir)],
        );
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap()
    };
    let try_lock = || {
        let mut cmd = helper_child(
            "lock::lock_test::helper",
            &[(HELPER_ENV, "try"), ("APE_LOCK_DIR", lock_dir)],
        );
        cmd.stdout(Stdio::null()).status().unwrap().code()
    };
    // wait_locked reads the holder's stdout up to its "locked" line (the test harness prints its own lines first).
    let wait_locked = |holder: &mut Child| {
        let out = BufReader::new(holder.stdout.take().unwrap());
        assert!(
            out.lines().map_while(Result::ok).any(|l| l == "locked"),
            "holder never said locked"
        );
    };

    // child holds, parent waits
    let mut holder = spawn("hold");
    wait_locked(&mut holder);
    assert!(
        super::acquire(dir.path(), Duration::from_millis(100))
            .unwrap()
            .is_none(),
        "parent got the lock the child holds"
    );
    assert_eq!(try_lock(), Some(2), "second child while the first holds");
    drop(holder.stdin.take()); // the holder releases and exits
    let held = super::acquire(dir.path(), Duration::from_secs(5)).unwrap();
    assert!(
        held.is_some(),
        "parent acquire after the child released: no lock"
    );
    drop(held);
    assert!(holder.wait().unwrap().success(), "holder failed");

    // parent holds, child waits
    let held = super::acquire(dir.path(), Duration::ZERO)
        .unwrap()
        .expect("lock");
    assert_eq!(try_lock(), Some(2), "child while the parent holds");
    drop(held);
    assert_eq!(try_lock(), Some(0), "child after the parent released");

    // lock dies with its holder: stdin kept open, so it never releases on its own
    let mut holder = spawn("hold");
    wait_locked(&mut holder);
    holder.kill().unwrap();
    holder.wait().unwrap();
    assert!(
        super::acquire(dir.path(), Duration::from_secs(5))
            .unwrap()
            .is_some(),
        "acquire after the holder was killed"
    );
}
