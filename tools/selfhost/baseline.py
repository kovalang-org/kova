"""Digests and the entries of a per-user store. Only a completed directory rename publishes one."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys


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
        raise ValueError(f'store must be a private directory owned by this user: {root}')


def prune(parent, keep, limit):
    entries = [p for p in parent.iterdir() if re.fullmatch(r'[0-9a-f]{40,64}', p.name) and p.is_dir() and p != keep]
    for path in sorted(entries, key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)[limit - 1:]:
        shutil.rmtree(path)


def stored(path, metadata):
    """Whether a published entry exists. Its recorded inputs must be the ones its name was derived from."""
    if not path.exists():
        return False
    if json.loads((path / 'inputs.json').read_text()) != metadata:
        raise ValueError(f'invalid stored metadata: {path}')
    return True


def publish(staging, path, metadata):
    (staging / 'inputs.json').write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
    staging.rename(path)
