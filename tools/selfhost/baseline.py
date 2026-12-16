"""Local oracle storage. Only a locked, completed directory rename publishes a receipt."""

from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys

KEEP_COMMITS = 3
KEEP_VARIANTS = 4
# Entries of one commit in a shared store (share): one per input and capture flags.
KEEP_ENTRIES = 64


def digest(data):
    return hashlib.sha256(json.dumps(data, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def file_digest(path):
    with path.open('rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def tool_files(roots):
    """Fingerprint a local toolchain by file identity, including in-place changes.

    This is host-local: ctime detects replacements even when an updater preserves
    size and mtime. Follow SDK/header symlinks, but visit each directory once.
    """
    h = hashlib.sha256()
    seen = {}
    stack = sorted(set(roots))
    while stack:
        path, depth = stack.pop()
        try:
            st = os.stat(path)
        except (FileNotFoundError, NotADirectoryError):
            h.update(os.fsencode(path) + b'\0missing\n')
            continue
        ino = st.st_dev, st.st_ino
        h.update(os.fsencode(path) + b'\0' + repr((*ino, st.st_mode, st.st_size, st.st_ctime_ns)).encode() + b'\n')
        if os.path.islink(path):
            h.update(os.fsencode(os.readlink(path)) + b'\0')
        if depth > seen.get(ino, 0) and stat.S_ISDIR(st.st_mode):
            seen[ino] = depth
            stack.extend((os.path.join(path, name), depth - 1) for name in sorted(os.listdir(path)))
    return h.hexdigest()


def host_inputs(env):
    def command(*argv):
        return subprocess.check_output(argv, env=env, text=True)

    paths = []
    for key in ('PATH', 'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH', 'SDKROOT', 'DEVELOPER_DIR'):
        if key not in env:
            continue
        for path in env[key].split(os.pathsep) if key not in ('SDKROOT', 'DEVELOPER_DIR') else [env[key]]:
            if not os.path.isabs(path):
                raise ValueError(f'--main requires absolute directories in {key}; use two installs otherwise')
            paths.append((path, 1 if key == 'PATH' else sys.maxsize))
    cc = env['CC'].strip() or 'cc'
    if len(cc.split()) != 1 or ('/' in cc and not os.path.isabs(cc)):
        raise ValueError('--main requires a compiler name or absolute CC without arguments; use two installs otherwise')
    if executable := shutil.which(cc, path=env['PATH']):
        paths.append((executable, 0))
    zig = command('zig', 'env')
    for field, depth in (('zig_exe', 0), ('lib_dir', sys.maxsize)):
        match = re.search(rf'^\s*\.{field} = "([^"]+)",', zig, re.M)
        if not match or not os.path.isabs(match[1]):
            raise ValueError(f'could not determine Zig {field}')
        paths.append((match[1], depth))
    paths.append((sys.executable, 0))
    paths.extend((path, sys.maxsize) for path in ('/usr/include', '/usr/local/include'))
    for path in ('/lib', '/lib64', '/usr/lib', '/usr/lib64', '/usr/local/lib'):
        root = Path(path)
        paths.append((path, 1))
        paths.extend((str(root / name), sys.maxsize) for name in ('gcc', 'clang'))
        paths.extend((str(p), 1) for p in root.glob('*-linux-*') if p.is_dir())
        for llvm in root.glob('llvm-*'):
            if llvm.is_dir():
                paths.extend((str(llvm / name), depth) for name, depth in
                             (('bin', 1), ('lib', 1), ('lib/clang', sys.maxsize)))
    paths.extend((path, 0) for path in ('/etc/ld.so.cache', '/usr/bin/cc', '/usr/bin/clang'))
    if sys.platform == 'darwin':
        paths.append((command('/usr/bin/xcrun', '--show-sdk-path').strip(), sys.maxsize))
        clang = Path(command('/usr/bin/xcrun', '--find', 'clang').strip())
        paths.extend([(str(clang.parent), 1), (str(clang.parent.parent / 'lib/clang'), sys.maxsize)])
    return dict(system=list(os.uname()), cpu=cpu_identity(env), identity=[os.geteuid(), os.getegid(), sorted(os.getgroups())],
                zig=zig, files=tool_files(paths))


def cpu_identity(env=None):
    """The host CPU as a native build sees it: model, features and microcode."""
    if sys.platform == 'linux' and Path('/proc/cpuinfo').is_file():
        return '\n'.join(line for line in Path('/proc/cpuinfo').read_text().split('\n\n', 1)[0].splitlines()
                         if line.split(':', 1)[0].strip() in ('model name', 'flags', 'Features', 'microcode'))
    if sys.platform == 'darwin':
        return subprocess.check_output(['/usr/sbin/sysctl', '-n', 'machdep.cpu.brand_string'], env=env, text=True)
    return ''


def private_store(root):
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if root.is_symlink() or root.stat().st_uid != os.geteuid() or root.stat().st_mode & 0o077:
        raise ValueError(f'baseline store must be a private directory owned by this user: {root}')


@contextmanager
def flocked(path, waiting, mode=fcntl.LOCK_EX):
    # Keep this inode: waiters may already have it open.
    with path.open('ab') as lock:
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            print(waiting, flush=True)
            fcntl.flock(lock, mode)
        yield lock


def inherited(lock):
    """A close-on-exec copy of a lock that a worker can be given, so the lock outlives a killed caller."""
    # The queue wrapper uses descriptors 7–9 for its own locks.
    return os.fdopen(fcntl.fcntl(lock, fcntl.F_DUPFD_CLOEXEC, 10), 'ab')


@contextmanager
def locked_store(root):
    private_store(root)
    # Keep one lease through comparison as well: it protects eviction and the shared input spelling.
    with flocked(root / '.lock', 'main baseline: waiting for the store') as lock:
        work = root / 'work'
        if work.exists():
            shutil.rmtree(work)  # An interrupted request could not publish this directory.
        with inherited(lock) as lease:
            work.mkdir()
            try:
                yield work, lease.fileno()
            finally:
                shutil.rmtree(work)


def prune(parent, keep, limit, idle=lambda path: True):
    entries = [p for p in parent.iterdir() if re.fullmatch(r'[0-9a-f]{40,64}', p.name) and p.is_dir() and p != keep]
    for path in sorted(entries, key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)[limit - 1:]:
        if idle(path):
            shutil.rmtree(path)


def stored(path, metadata):
    """Whether a published entry exists. Its recorded inputs must be the ones its name was derived from."""
    if not path.exists():
        return False
    if json.loads((path / 'inputs.json').read_text()) != metadata:
        raise ValueError(f'invalid baseline metadata: {path}')
    return True


def publish(staging, path, metadata):
    (staging / 'inputs.json').write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
    staging.rename(path)


def get(parent, name, staging, metadata, build):
    """Populate under the store lease. Failed builders never leave a hit."""
    path = parent / name
    if stored(path, metadata):
        print(f'main baseline: reuse {path}', flush=True)
    else:
        print(f'main baseline: capture {path}', flush=True)
        staging.mkdir()
        build(staging)
        publish(staging, path, metadata)
    os.utime(path)
    return path


def share(root, commit, name, metadata, build, dest, label):
    """Copy entry NAME of COMMIT to the new directory DEST, building it first on a miss.

    Unlike locked_store, the store lock is held only to look up, publish, evict and copy, so a hit never waits for a
    build. A per-entry lock makes concurrent misses build once; a shared commit lease keeps eviction from removing the
    commit directory under a build. build(staging, fds) returns the directory to publish, a child of staging; a worker
    it starts must inherit fds, so a killed caller cannot release them while the worker still writes.
    """
    private_store(root)
    parent, waiting = root / commit, f'{label}: waiting for the store'
    path = parent / name

    def copy():  # under the store lock, which eviction also takes
        if not stored(path, metadata):
            return False
        os.utime(path)
        os.utime(parent)
        shutil.copytree(path, dest, symlinks=True)
        return True

    def idle(old):  # under the store lock, which a lease is only taken under
        with (root / f'{old.name}.lease').open('ab') as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            os.unlink(lease.name)
            return True

    with ExitStack() as held:
        with flocked(root / '.lock', waiting):
            lease = held.enter_context(flocked(root / f'{commit}.lease', waiting, fcntl.LOCK_SH))
            parent.mkdir(exist_ok=True)
            if copy():
                return print(f'{label}: reuse {path}', flush=True)
        entry = held.enter_context(flocked(parent / f'{name}.lock', f'{label}: waiting for another capture of {path}'))
        with flocked(root / '.lock', waiting):
            if copy():
                return print(f'{label}: reuse {path}', flush=True)
        staging = parent / f'{name}.work'
        if staging.exists():
            shutil.rmtree(staging)  # An interrupted build could not publish this directory.
        staging.mkdir()
        print(f'{label}: capture {path}', flush=True)
        try:
            with inherited(lease) as a, inherited(entry) as b:
                result = build(staging, (a.fileno(), b.fileno()))
            with flocked(root / '.lock', waiting):
                publish(result, path, metadata)
                prune(parent, path, KEEP_ENTRIES)
                prune(root, parent, KEEP_COMMITS, idle)
                copy()
        finally:
            shutil.rmtree(staging)
