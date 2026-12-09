//! File-system helpers ape's writes share, and the lexical path cleaning Go's filepath does.

use std::collections::hash_map::RandomState;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::hash::{BuildHasher, Hasher};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

#[cfg(test)]
mod fsx_test;

/// write_atomic writes data to path so that a reader, or a crash, sees either the old file or the whole new one:
/// it writes a temporary file in path's directory, syncs it, and renames it over path. perm is applied as
/// write_file applies it (less the umask), also when path already exists.
pub fn write_atomic(path: &Path, data: &[u8], perm: u32) -> io::Result<()> {
    let (tmp, mut f) = create_temp(path, perm)?;
    let written = f.write_all(data).and_then(|()| f.sync_all());
    drop(f);
    let result = written.and_then(|()| fs::rename(&tmp, path));
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// create_temp creates a new file next to path, with perm less the umask.
fn create_temp(path: &Path, perm: u32) -> io::Result<(PathBuf, File)> {
    let dir = path.parent().unwrap_or(Path::new(""));
    let base = path.file_name().unwrap_or_default().to_string_lossy();
    loop {
        let random = RandomState::new().build_hasher().finish();
        let name = dir.join(format!(".{base}.tmp{random:x}"));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(perm)
            .open(&name)
        {
            Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
            opened => return opened.map(|f| (name, f)),
        }
    }
}

/// write_file writes data to path, creating it with perm less the umask (an existing file keeps its mode).
pub fn write_file(path: &Path, data: &[u8], perm: u32) -> io::Result<()> {
    OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(perm)
        .open(path)?
        .write_all(data)
}

/// create_dir_all makes path and any missing parents, each 0755 less the umask.
pub fn create_dir_all(path: &Path) -> io::Result<()> {
    DirBuilder::new().recursive(true).mode(0o755).create(path)
}

/// clean is path with `.` and doubled slashes dropped and each `..` taking out the name before it, read as text,
/// symlinks unresolved; "." if nothing is left.
pub fn clean(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in path.components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => match out.components().next_back() {
                Some(Component::Normal(_)) => {
                    out.pop();
                }
                Some(Component::RootDir) => {}
                _ => out.push(".."),
            },
            c => out.push(c),
        }
    }
    if out.as_os_str().is_empty() {
        out.push(".");
    }
    out
}
