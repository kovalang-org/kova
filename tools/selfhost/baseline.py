"""Local oracle storage. Only a locked, completed directory rename publishes a receipt."""

from contextlib import contextmanager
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
    cpu = ''
    if sys.platform == 'linux' and Path('/proc/cpuinfo').is_file():
        cpu = '\n'.join(line for line in Path('/proc/cpuinfo').read_text().split('\n\n', 1)[0].splitlines()
                        if line.split(':', 1)[0].strip() in ('model name', 'flags', 'Features', 'microcode'))
    if sys.platform == 'darwin':
        cpu = command('/usr/sbin/sysctl', '-n', 'machdep.cpu.brand_string')
        paths.append((command('/usr/bin/xcrun', '--show-sdk-path').strip(), sys.maxsize))
        clang = Path(command('/usr/bin/xcrun', '--find', 'clang').strip())
        paths.extend([(str(clang.parent), 1), (str(clang.parent.parent / 'lib/clang'), sys.maxsize)])
    return dict(system=list(os.uname()), cpu=cpu, identity=[os.geteuid(), os.getegid(), sorted(os.getgroups())],
                zig=zig, files=tool_files(paths))


@contextmanager
def locked_store(root):
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if root.is_symlink() or root.stat().st_uid != os.geteuid() or root.stat().st_mode & 0o077:
        raise ValueError(f'baseline store must be a private directory owned by this user: {root}')
    # Keep this inode: waiters may already have it open. Keep one lease through
    # comparison as well: it protects eviction and the shared input spelling.
    with (root / '.lock').open('ab') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print('main baseline: waiting for the store', flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        work = root / 'work'
        if work.exists():
            shutil.rmtree(work)  # An interrupted request could not publish this directory.
        # The queue wrapper uses descriptors 7–9 for its own locks.
        with os.fdopen(fcntl.fcntl(lock, fcntl.F_DUPFD_CLOEXEC, 10), 'ab') as lease:
            work.mkdir()
            try:
                yield work, lease.fileno()
            finally:
                shutil.rmtree(work)


def prune(parent, keep, limit):
    entries = [p for p in parent.iterdir() if re.fullmatch(r'[0-9a-f]{40,64}', p.name) and p.is_dir() and p != keep]
    for path in sorted(entries, key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)[limit - 1:]:
        shutil.rmtree(path)


def get(parent, name, staging, metadata, build):
    """Populate under the store lease. Failed builders never leave a hit."""
    path = parent / name
    if path.exists():
        if json.loads((path / 'inputs.json').read_text()) != metadata:
            raise ValueError(f'invalid baseline metadata: {path}')
        print(f'main baseline: reuse {path}', flush=True)
    else:
        print(f'main baseline: capture {path}', flush=True)
        staging.mkdir()
        build(staging)
        (staging / 'inputs.json').write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
        staging.rename(path)
    os.utime(path)
    return path
