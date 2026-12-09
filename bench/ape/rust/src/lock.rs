//! Serialises ape's write commands with flock (SPEC.md "Writes").

use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, ErrorKind};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

#[cfg(test)]
mod lock_test;

/// POLL is how often acquire retries a held lock.
const POLL: Duration = Duration::from_millis(2);

/// Lock holds the ape lock; dropping it releases it as the original's release function does: unlock, then close
/// the file. Closing alone leaves the flock held while a child process forked meanwhile still has the descriptor.
pub struct Lock {
    file: File,
}

impl Drop for Lock {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

/// acquire takes an exclusive flock on <ape_dir>/.git/ape.lock, waiting up to timeout. It returns None if the lock
/// is still held after timeout.
pub fn acquire(ape_dir: &Path, timeout: Duration) -> io::Result<Option<Lock>> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o644)
        .open(ape_dir.join(".git").join("ape.lock"))?;
    let deadline = Instant::now() + timeout;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(Some(Lock { file })),
            Err(TryLockError::WouldBlock) => {}
            Err(TryLockError::Error(err)) if err.kind() == ErrorKind::Interrupted => continue,
            Err(TryLockError::Error(err)) => return Err(err),
        }
        let now = Instant::now();
        if now >= deadline {
            return Ok(None);
        }
        thread::sleep(POLL.min(deadline - now));
    }
}
