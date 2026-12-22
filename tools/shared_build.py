#!/usr/bin/env python3
"""Install the compiler from a per-user store of installs, built once per set of Zig build inputs.

  shared_build.py [--root DIR] [--store DIR] [--into DIR] COMMAND...

COMMAND runs `zig build STEP... [-DNAME=VALUE...]`, maybe behind a queue prefix (heavy.sh); it must not
name a prefix. Checkouts of the same compiler sources install the same compiler, so the first one to
miss runs COMMAND with `--prefix` into the store and publishes the install by renaming its directory;
each one, that one too, then copies the stored install into its own zig-out (or --into's directory), file by
file, as Zig's install does (a new inode renamed over the old one; a reflink where the filesystem has them).

The key is everything that changes what the build writes: the bytes of every file under the build's
inputs (INPUTS: tracked, untracked or ignored, since Zig reads them all), COMMAND's arguments after
`zig build`, the Zig toolchain (`zig env`, which names the native target, and its files), the host CPU
a native build targets, KOVA_ and ZIG_ build environment variables, and the install format. A miss whose inputs
change during its build is installed but not published. `kova-runtime/commit`, the one installed file
that describes the checkout rather than its sources, is written for each checkout as build.zig does.
A stored Debug compiler's debug information names the source paths of the checkout that built it.
"""

import argparse
from contextlib import contextmanager
import fcntl
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# A caller that imports this as tools.shared_build has only the root on its path.
sys.path[:0] = [str(ROOT / 'tools/selfhost'), str(ROOT / 'tools')]
import zig_reference  # noqa: E402
import baseline  # noqa: E402

STORE = Path('/var/tmp') / f'kova-build-{os.geteuid()}'
KEEP = 6  # installs, the most recently used; each is about half a gigabyte, shared with zig-out where reflinked
# Keep the last compatible script digest as the format ID so existing installs remain usable.
# Bump for incompatible stored layouts, not edits to this script: the actual build recipe
# (build.zig and friends) and the identities computed below are themselves in the key.
INSTALL_FORMAT = '6a51aab314791e12ba2f47495973724703bb9bcefbecc398f82867eb4ee31943'
# What build.zig and build_runtime.zig read for the steps fast installs, as (path, file name pattern under it).
# tools/test_shared_build.py checks that every path either build file names is one of these or is listed there
# as read only by other steps.
INPUTS = (('tools/zig_reference.py', '*'), ('build.zig', '*'), ('build.zig.zon', '*'), ('build_runtime.zig', '*'), ('docs', '*'), ('lib', '*'),
          ('src', '*'), ('vendor', '*'), ('tools', '*.zig'))
COMMIT = 'bin/kova-runtime/commit'
# build.zig's installCommit, verbatim.
COMMIT_SCRIPT = ('top=$(git rev-parse --show-prefix 2>/dev/null) && [ -z "$top" ] || exit 0\n'
                 'git rev-parse HEAD 2>/dev/null && { git diff --quiet HEAD -- 2>/dev/null || echo modified; } || true\n')
FICLONE = 0x40049409
FS_IOC_GETFLAGS = 0x80086601
FS_VERITY_FL = 0x00100000
FS_IOC_ENABLE_VERITY = 0x40806685  # version 1, SHA-256, 4 KiB blocks, as tools/seal_static_runtime.zig


def sources(root, inputs=INPUTS):
    """A digest of the build's inputs under `root`: every path, its kind, executable bit and bytes."""
    h = hashlib.sha256()
    for top, pattern in inputs:
        start = root / top
        if not start.is_dir():
            h.update(top.encode() + b'\0' + (file_bytes(start) if start.exists() else b'missing') + b'\n')
            continue
        seen = set()
        for path, dirs, files in os.walk(start, followlinks=True):
            st = os.stat(path)
            rel = os.path.relpath(path, root)
            if pattern == '*':  # under a filtered top, only the matching files: a tool's __pycache__ is no input
                h.update(os.fsencode(rel) + b'/\n')
            if (st.st_dev, st.st_ino) in seen:  # a link back up the tree: walk each directory once
                dirs.clear()
                continue
            seen.add((st.st_dev, st.st_ino))
            dirs.sort()
            for name in sorted(files):
                if fnmatch.fnmatchcase(name, pattern):
                    h.update(os.fsencode(os.path.join(rel, name)) + b'\0' + file_bytes(Path(path, name)) + b'\n')
    return h.hexdigest()


def file_bytes(path):
    """A file's identity for the key: a link's target, whether it runs, and a digest of its bytes."""
    link = os.fsencode(os.readlink(path)) if path.is_symlink() else b''
    try:
        executable = os.stat(path).st_mode & 0o111 != 0
        digest = baseline.file_digest(path)
    except OSError as error:
        return link + b'\0' + repr(error.errno).encode()
    return link + b'\0' + repr(executable).encode() + digest.encode()


def toolchain(env):
    zig = subprocess.check_output(['zig', 'env'], env=env, text=True)
    paths = []
    for field, depth in (('zig_exe', 0), ('lib_dir', sys.maxsize)):
        match = re.search(rf'^\s*\.{field} = "([^"]+)",', zig, re.M)
        if not match:
            raise ValueError(f'zig env names no {field}')
        paths.append((match[1], depth))
    if env.get('GITHUB_ACTIONS') != 'true' or env.get('SHARD') != 'zig-reference':
        return dict(zig=zig, files=baseline.tool_files(paths), cpu=baseline.cpu_identity(env), system=list(os.uname()))
    # Each fresh runner unpacks the toolchain anew. Compare its actual bytes,
    # not host-local inode numbers, timestamps or an ephemeral machine name.
    system = os.uname()
    files = sources(Path('/'), [(path, '*') for path, _ in paths])
    return dict(zig=zig, files=files, cpu=baseline.cpu_identity(env),
                system=[system.sysname, system.release, system.version, system.machine])


def inputs(root, args, env):
    """The key's inputs, as stored beside an install."""
    return dict(args=args, sources=sources(root), toolchain=toolchain(env),
                # These configure the self-hosted checker, not the Zig build.
                env={k: v for k, v in sorted(env.items())
                     if k.startswith(('KOVA_', 'ZIG_')) and not k.startswith('KOVA_SELFHOST_')},
                recipe=INSTALL_FORMAT)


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
    with source.open('rb') as src, target.open('xb') as dst:
        try:
            fcntl.ioctl(dst, FICLONE, src.fileno())
        except OSError:
            shutil.copyfileobj(src, dst, 1 << 20)
    shutil.copystat(source, target)


def sealed(path):
    """Whether fs-verity guards `path` (tools/seal_static_runtime.zig enables it on static link inputs)."""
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
            pass  # like the installer: a filesystem without fs-verity reads such files instead of mapping them


def materialize(install, prefix, root):
    """Copy `install` into `prefix` file by file, each whole, as Zig's install replaces one; leave other files."""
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


def prune(store, key):
    """Keep `key`'s install and those used last, KEEP in all; drop the staging of builds that stopped. Skipped
    while another process copies from the store."""
    with flock(store / '.lock', fcntl.LOCK_EX) as held:
        if not held:
            return
        baseline.prune(store, store / key, KEEP)
        for stage in store.glob('stage-*'):
            with flock(bucket(store, stage.name.removeprefix('stage-')), fcntl.LOCK_EX) as free:
                if free:
                    shutil.rmtree(stage)


def bucket(store, key):
    """The lock one build of `key` holds; a few files, never removed, so that every holder locks the same inode."""
    locks = store / 'locks'
    locks.mkdir(exist_ok=True)
    return locks / key[:2]


def is_input(path):
    """Whether the build reads `path`, relative to the checkout: a change to it is another key."""
    return any((path == top or path.startswith(top + '/')) and fnmatch.fnmatchcase(path.rsplit('/', 1)[-1], pattern)
               for top, pattern in INPUTS)


def run(command, root, store, env, prefix=None):
    starts = [i for i in range(len(command) - 1) if command[i:i + 2] == ['zig', 'build']]
    if not starts:
        raise ValueError('the command runs no `zig build`')
    args = command[starts[0] + 2:]
    if any(a in ('-p', '--prefix') or a.startswith('--prefix=') for a in args):
        raise ValueError('the command names its own prefix; the store chooses it')
    baseline.private_store(store)
    # Priority applies only to candidate slots, and the linker override only to native builds.
    # Keep both out of Zig's environment as well as the key.
    env = {k: v for k, v in env.items() if k not in ('KOVA_LANDING', 'KOVA_TOOL_LINKER_DIR')}
    metadata = inputs(root, args, env)
    key = baseline.digest(metadata)
    status = install(command, root, store, env, args, metadata, key, prefix or root / 'zig-out')
    prune(store, key)
    return status


def install(command, root, store, env, args, metadata, key, prefix):
    """Install `key` into `prefix` from the store, after building and storing it on a miss."""
    entry, stage = store / key, store / f'stage-{key}'
    with flock(bucket(store, key), fcntl.LOCK_EX, wait=f'shared build: waiting for another build of {key[:12]}'):
        with flock(store / '.lock', fcntl.LOCK_SH, wait='shared build: waiting for the store'):
            if entry.is_dir():
                if json.loads((entry / 'inputs.json').read_text()) != metadata:
                    raise ValueError(f'stored install does not match its key: {entry}')
                os.utime(entry)
                materialize(entry / 'install', prefix, root)
                print(f'shared build: hit {key[:12]}: installed {entry} without building', flush=True)
                return 0
        if stage.exists():
            shutil.rmtree(stage)  # a build of this key that stopped
        stage.mkdir()
        try:
            with zig_reference.checkout(root) as checkout:
                status = subprocess.run([*command, '--prefix', str(stage / 'install')], cwd=checkout, env=env).returncode
            if status:
                return status
            if inputs(root, args, env) != metadata:
                materialize(stage / 'install', prefix, root)
                print(f'shared build: miss {key[:12]}: built; inputs changed during the build, not stored', flush=True)
                return 0
            (stage / 'inputs.json').write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
            with flock(store / '.lock', fcntl.LOCK_SH, wait='shared build: waiting for the store'):
                stage.rename(entry)
                materialize(entry / 'install', prefix, root)
            print(f'shared build: miss {key[:12]}: built and stored at {entry}', flush=True)
            return 0
        finally:
            if stage.exists():
                shutil.rmtree(stage)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', type=Path, default=ROOT, help='the checkout to build and install into')
    parser.add_argument('--store', type=Path, default=STORE, help='private per-user store of installs')
    parser.add_argument('--into', type=Path, help="the install's directory (default: the checkout's zig-out)")
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    return run(args.command, args.root.resolve(), args.store.absolute(), dict(os.environ),
               args.into and args.into.absolute())


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f'shared_build.py: {exc}')
