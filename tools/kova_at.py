#!/usr/bin/env python3
"""Print the install prefix of an optimised kova built from a commit, building it once per host.

    tools/kova_at.py REF [--optimize ReleaseFast|ReleaseSafe]   → kova-base/<sha9>-<mode> in /var/tmp
    tools/kova_at.py --prune DAYS                               remove installs unused for DAYS days

The prefix holds bin/kova and REVISION (full sha, mode, `zig VERSION` on three lines), the stamp
bench/baseline_pair.py reads; it is written last, so a prefix without a matching stamp is unfinished
and is rebuilt. A missing install is built from a detached worktree of the commit (on a shared host,
tools/shared_host.py, through `tools/heavy.sh build`), under a per-install lock: concurrent callers for
the same commit wait for that one build instead of starting their own. The key is the commit, so REF naming this checkout's HEAD with
uncommitted changes to tracked files is refused. A hit refreshes the stamp's mtime, which --prune reads.
"""

import argparse
import fcntl
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

from shared_host import SHARED_HOST

ROOT = Path(__file__).resolve().parent.parent
BASE = Path('/var/tmp') / 'kova-base'
MODES = ('ReleaseFast', 'ReleaseSafe')
NAME = re.compile(r'[0-9a-f]{9}-(?:%s)' % '|'.join(MODES))


def git(*args, cwd=ROOT):
    return sp.run(['git', '-C', str(cwd), *args], check=True, capture_output=True, text=True).stdout.strip()


def resolve(ref, root=ROOT):
    """REF's full commit sha; refuses HEAD's commit while this checkout has uncommitted tracked changes."""
    try:
        sha = git('rev-parse', '--verify', '--quiet', f'{ref}^{{commit}}', cwd=root)
    except sp.CalledProcessError:
        raise SystemExit(f'kova_at: {ref} names no commit') from None
    if sha == git('rev-parse', 'HEAD', cwd=root) and git('status', '--porcelain', '--untracked-files=no', cwd=root):
        raise SystemExit(f'kova_at: {root} has uncommitted changes and {ref} is its HEAD; '
                         'an install is keyed by commit, so commit them first')
    return sha


def complete(prefix, sha, mode):
    stamp = prefix / 'REVISION'
    try:
        lines = stamp.read_text().splitlines()
    except (OSError, UnicodeDecodeError):
        return False
    return lines[:2] == [sha, mode] and (prefix / 'bin/kova').is_file()


def build(sha, mode, prefix):
    """Installs kova at SHA into PREFIX from a throwaway detached worktree, through heavy.sh's build tokens on a
    shared host."""
    scratch = Path(tempfile.mkdtemp(prefix='kova-at-', dir='/var/tmp'))
    tree = scratch / 'src'
    try:
        git('worktree', 'add', '--detach', str(tree), sha)
        queue = [str(ROOT / 'tools/heavy.sh'), 'build', '--'] if SHARED_HOST else []
        script = (tree / 'build.zig').read_text()
        # Older revisions need an explicit request for the installed std artifacts.
        options = [f'-D{name}=true' for name in ('std-pack', 'std-prefix-image') if f'b.option(bool, "{name}",' in script]
        helper = tree / 'tools/zig_reference.py'
        build = [sys.executable, '-B', helper] if helper.exists() else ['zig', 'build']
        sp.run([*queue, *build, '-j5', f'-Doptimize={mode}', *options,
                '--prefix', str(prefix)], cwd=tree, check=True, stdout=sys.stderr)
    finally:
        if tree.exists():
            sp.run(['git', '-C', str(ROOT), 'worktree', 'remove', '--force', str(tree)], stdout=sys.stderr)
        shutil.rmtree(scratch, ignore_errors=True)


def zig_version():
    return sp.run(['zig', 'version'], check=True, capture_output=True, text=True).stdout.strip()


def lock_path(base, name):
    return base / f'.{name}.lock'  # never deleted: a waiter may hold the inode open


def install(sha, mode, *, base=BASE, builder=build, zig=zig_version):
    """The prefix of a complete install of SHA in MODE, built at most once across concurrent callers."""
    base.mkdir(parents=True, exist_ok=True)
    name = f'{sha[:9]}-{mode}'
    prefix = base / name
    if not complete(prefix, sha, mode):
        with open(lock_path(base, name), 'w') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print(f'kova_at: waiting for another caller building {name}', file=sys.stderr)
                fcntl.flock(lock, fcntl.LOCK_EX)
            if not complete(prefix, sha, mode):
                stamp = prefix / 'REVISION'
                stamp.unlink(missing_ok=True)  # a stale or foreign stamp must not outlive a failed build
                print(f'kova_at: building {name} (about 10 minutes)', file=sys.stderr)
                builder(sha, mode, prefix)
                if not (prefix / 'bin/kova').is_file():
                    raise SystemExit(f'kova_at: the build left no {prefix}/bin/kova')
                tmp = prefix / 'REVISION.tmp'
                tmp.write_text(f'{sha}\n{mode}\nzig {zig()}\n')
                tmp.replace(stamp)
    os.utime(prefix / 'REVISION')
    return prefix


def prune(days, *, base=BASE, now=None):
    """Removes installs whose stamp (or, unfinished, directory) is older than DAYS; skips any being built."""
    cutoff = (now or time.time()) - days * 86400
    removed = []
    for prefix in sorted(base.iterdir()) if base.is_dir() else ():
        if not (prefix.is_dir() and NAME.fullmatch(prefix.name)):
            continue
        stamp = prefix / 'REVISION'
        if (stamp if stamp.is_file() else prefix).stat().st_mtime >= cutoff:
            continue
        with open(lock_path(base, prefix.name), 'w') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            shutil.rmtree(prefix)
            removed.append(prefix)
    return removed


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('ref', nargs='?', help='commit-ish to build (refused if it is HEAD with uncommitted changes)')
    p.add_argument('--optimize', choices=MODES, default='ReleaseFast')
    p.add_argument('--prune', type=float, metavar='DAYS', help=f'remove installs in {BASE} unused for DAYS days')
    args = p.parse_args(argv)
    if (args.ref is None) == (args.prune is None):
        p.error('give REF or --prune DAYS')
    if args.prune is not None:
        for prefix in prune(args.prune):
            print(f'removed {prefix}')
        return
    try:
        print(install(resolve(args.ref), args.optimize))
    except sp.CalledProcessError as e:
        raise SystemExit(f'kova_at: {" ".join(map(str, e.cmd))} failed (exit {e.returncode})') from None
    except FileNotFoundError as e:
        if e.filename not in ('git', 'zig'):
            raise
        raise SystemExit(f'kova_at: {e.filename} is not on PATH; it builds Kova with git and Zig (the version in '
                         'build.zig.zon, minimum_zig_version)') from None


if __name__ == '__main__':
    main()
