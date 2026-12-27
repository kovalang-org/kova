"""Stores of finished installs shared by a user's checkouts: their locks, copies and eviction."""

from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

from executable import copy_executable

sys.path.insert(0, str(Path(__file__).with_name('selfhost')))
import baseline  # noqa: E402

STORE = Path('/var/tmp') / f'kova-build-{os.geteuid()}'
KEEP = 6  # installs, the most recently used; each is about half a gigabyte, shared with its copies where reflinked
COMMIT = 'bin/kova-runtime/commit'  # the one file that describes the checkout rather than its sources
COMMIT_SCRIPT = ('top=$(git rev-parse --show-prefix 2>/dev/null) && [ -z "$top" ] || exit 0\n'
                 'git rev-parse HEAD 2>/dev/null && { git diff --quiet HEAD -- 2>/dev/null || echo modified; } || true\n')
FICLONE = 0x40049409
FS_IOC_GETFLAGS = 0x80086601
FS_VERITY_FL = 0x00100000
FS_IOC_ENABLE_VERITY = 0x40806685  # version 1, SHA-256, 4 KiB blocks


@contextmanager
def flock(path, mode, *, wait=None):
    """`path` locked in `mode`, printing `wait` first when another holds it; with `wait` None, yields False
    instead of waiting."""
    with path.open('ab') as lock:
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            if wait is None:
                yield False
                return
            print(wait, flush=True)
            fcntl.flock(lock, mode)
        yield True


def clone(source, target):
    if source.stat().st_mode & 0o111:
        # Reserve the new name exclusively, as 'xb' does below, without a writer.
        os.close(os.open(target, os.O_CREAT | os.O_EXCL | os.O_RDONLY, 0o600))
        copy_executable(source, target)
        return
    with source.open('rb') as src, target.open('xb') as dst:
        try:
            fcntl.ioctl(dst, FICLONE, src.fileno())
        except OSError:
            shutil.copyfileobj(src, dst, 1 << 20)
    shutil.copystat(source, target)


def sealed(path):
    """Whether fs-verity guards `path` (`seal` enables it on static link inputs)."""
    if sys.platform != 'linux':
        return False
    try:
        with path.open('rb') as file:
            flags = struct.unpack('l', fcntl.ioctl(file, FS_IOC_GETFLAGS, bytes(8)))[0]
    except OSError:
        return False
    return flags & FS_VERITY_FL != 0


def seal(path):
    with path.open('rb') as file:
        try:
            fcntl.ioctl(file, FS_IOC_ENABLE_VERITY, struct.pack('<3I29I', 1, 1, 4096, *[0] * 29))
        except OSError:
            pass  # a filesystem without fs-verity reads such files instead of mapping them


def materialize(install, prefix, root):
    """Copy `install` into `prefix` file by file, each replaced whole; leave other files."""
    for path, dirs, files in os.walk(install):
        rel = Path(path).relative_to(install)
        (prefix / rel).mkdir(parents=True, exist_ok=True)
        # As in the CI tarball, install crt1.o and lib*.a before runtime-*.idx.
        # A newer input ctime invalidates the index even when the mtime was preserved.
        for name in sorted(files):
            source, target = Path(path, name), prefix / rel / name
            staged = target.with_name(f'.{name}.shared-{os.getpid()}')
            staged.unlink(missing_ok=True)
            if (rel / name).as_posix() == COMMIT:
                staged.write_bytes(subprocess.run(['sh', '-c', COMMIT_SCRIPT], cwd=root, stdout=subprocess.PIPE,
                                                  stdin=subprocess.DEVNULL, check=True).stdout)
            elif source.is_symlink():
                staged.symlink_to(os.readlink(source))
            else:
                clone(source, staged)
                if sealed(source):
                    seal(staged)
            staged.replace(target)


def prune(store, key, keep=KEEP):
    """Keep `key`'s install and those used last, `keep` in all; drop the staging of builds that stopped. Skipped
    while another process copies from the store."""
    with flock(store / '.lock', fcntl.LOCK_EX) as held:
        if not held:
            return
        baseline.prune(store, store / key, keep)
        for stage in store.glob('stage-*'):
            with flock(bucket(store, stage.name.removeprefix('stage-')), fcntl.LOCK_EX) as free:
                if free:
                    shutil.rmtree(stage)


def bucket(store, key):
    """The lock one build of `key` holds; a few files, never removed, so that every holder locks the same inode."""
    locks = store / 'locks'
    locks.mkdir(exist_ok=True)
    return locks / key[:2]
