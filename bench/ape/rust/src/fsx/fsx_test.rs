use std::fs;
use std::os::unix::fs::PermissionsExt;

use crate::testutil::{TempDir, umask};

#[test]
fn write_atomic() {
    let dir = TempDir::new();
    let p = dir.path().join("task.md");
    for data in ["first\n", "second, longer\n", ""] {
        super::write_atomic(&p, data.as_bytes(), 0o664).unwrap();
        assert_eq!(fs::read_to_string(&p).unwrap(), data);
    }
    let mode = fs::metadata(&p).unwrap().permissions().mode() & 0o777;
    assert_eq!(
        mode,
        0o664 & !umask(),
        "mode {mode:o}; want 0664 less the umask"
    );
    assert_eq!(
        fs::read_dir(dir.path()).unwrap().count(),
        1,
        "left behind a temporary file"
    );
}

#[test]
fn write_atomic_fails() {
    let dir = TempDir::new();
    let missing = dir.path().join("nosuch").join("f");
    assert!(
        super::write_atomic(&missing, b"x", 0o644).is_err(),
        "no error writing into a missing dir"
    );
    // Renaming over a directory fails; the temporary file is removed.
    let p = dir.path().join("d");
    fs::create_dir(&p).unwrap();
    assert!(
        super::write_atomic(&p, b"x", 0o644).is_err(),
        "no error replacing a directory"
    );
    assert_eq!(
        fs::read_dir(dir.path()).unwrap().count(),
        1,
        "left behind a temporary file"
    );
}
