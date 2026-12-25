#!/usr/bin/env python3
"""Print the install prefix of an optimised kova of a commit, building it once per host.

    tools/kova_at.py REF                   → kova-base/<sha9>-first in /var/tmp, or <sha9>-release if there is one
    tools/kova_at.py --release-exact REF   → kova-base/<sha9>-release: the compiler a release of REF has
    tools/kova_at.py --prune DAYS          remove installs unused for DAYS days, and what killed builds left

By default the newest install of an ancestor of the commit builds its compiler once. That one runs the commit's source
and builds what the commit's release builds, but the ancestor's code generator made it: use it for what a commit
accepts, reports and generates. To measure the compiler itself, its speed, memory or size, use --release-exact; the
benchmarks refuse the other. Without an ancestor's install, if that build fails, or for a commit whose recipe can't
stop there, the default is the exact one too.

The exact build is the commit's own release build (tools/bootstrap/release_seed.py). An ancestor's install, if there is
one, builds the first of three compilers, and the proof that releases need is left out: about a minute, for the same
compiler. Without an ancestor's install, or if that fails, it is the whole checked build: from the public
bootstrap seed, fetched if missing, the compiler builds itself until two generations agree. Both need Python 3.12, git,
the seed and the system's C tools, no Zig. So REF must have that recipe: commits before a4e19c5de, whose installs can't
be sealed as a release's, are refused.

The exact install starts and builds as fast as a downloaded release: same compiler, same seal on its files.

The prefix holds bin/kova, bin/kova-runtime and REVISION (full sha, `release` or `first`, `seed MANIFEST` on three
lines), the stamp bench/baseline_pair.py reads; it is written last, so a prefix without a matching stamp is unfinished
and is rebuilt. On Linux it links for both Linux targets, and for macOS too if the macOS archives are cached or
KOVA_REMOTE_HOST names a Mac to build them; on a Mac, for macOS alone. A missing install is built from a detached
worktree of the commit (on a shared host, tools/shared_host.py, through `tools/heavy.sh build`), under a per-install
lock: concurrent callers for the same commit wait for that one build instead of starting their own. The key is the
commit, so REF naming this checkout's HEAD with uncommitted changes to tracked files is refused. A hit refreshes the
stamp's mtime, which --prune reads.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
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
MODE = 'release'
FIRST = 'first'  # the commit's compiler, built once, by an ancestor's
RECIPE = 'tools/bootstrap/release_seed.py'
SEAL = 'bin/kova-runtime/snapshot/seal'
NAME = re.compile(r'[0-9a-f]{9}-(?:release|first|ReleaseFast|ReleaseSafe)')  # the last two: older installs, built with Zig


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


def buildable(sha, root=ROOT):
    """Refuses a commit whose release recipe doesn't start from the public seed or can't seal an install by content."""
    shown = sp.run(['git', '-C', str(root), 'show', f'{sha}:{RECIPE}'], capture_output=True, text=True)
    if shown.returncode or 'def shadow(' not in shown.stdout or 'distribution=True' not in shown.stdout:
        raise SystemExit(f'kova_at: {sha[:9]} predates release installs from the public bootstrap seed (a4e19c5de); '
                         'build it by hand from its own checkout')


def stops_at_first(sha, root=ROOT):
    """Whether SHA's recipe can build its first compiler alone."""
    shown = sp.run(['git', '-C', str(root), 'show', f'{sha}:{RECIPE}'], capture_output=True, text=True)
    return 'def first(' in shown.stdout


def complete(prefix, sha, mode=MODE):
    try:
        lines = (prefix / 'REVISION').read_text().splitlines()
        released = (prefix / SEAL).read_text().startswith('sha256:')  # installs made before they were sealed so: no
    except (OSError, UnicodeDecodeError):
        return False
    return released and lines[:2] == [sha, mode] and (prefix / 'bin/kova').is_file()


@contextlib.contextmanager
def ancestor(sha, base, root=ROOT):
    """The newest complete install in BASE of an ancestor of SHA, or None, kept from --prune meanwhile."""
    installed = {path.name for mode in (MODE, FIRST) for path in base.glob(f'*-{mode}')}
    for parent in git('rev-list', sha, cwd=root).splitlines()[1:] if installed else ():
        for mode in (MODE, FIRST):
            name = f'{parent[:9]}-{mode}'
            if name in installed:
                with open(lock_path(base, name), 'w') as lock:
                    with contextlib.suppress(BlockingIOError):
                        fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        if complete(base / name, parent, mode):
                            yield base / name
                            return
    yield None


class NoAncestor(Exception):
    """No ancestor of the commit has an install that could build its first compiler."""


def build(sha, prefix):
    """Installs kova at SHA into PREFIX from a throwaway detached worktree, through heavy.sh's build tokens on a
    shared host. PREFIX's name says which compiler. Returns the manifest digest of the seed it started from."""
    buildable(sha)
    mode = prefix.name.rpartition('-')[2]
    scratch = Path(tempfile.mkdtemp(prefix='kova-at-', dir=prefix.parent))
    tree = scratch / 'src'
    try:
        git('worktree', 'add', '--detach', str(tree), sha)
        queue = [str(ROOT / 'tools/heavy.sh'), 'build', '--'] if SHARED_HOST else []
        # The release recipe takes the system's linker; a workflow's macOS archives belong to its own commit.
        env = {k: v for k, v in os.environ.items() if k not in ('KOVA_TOOL_LINKER_DIR', 'GITHUB_ACTIONS')}
        with ancestor(sha, prefix.parent) as near:
            if mode == FIRST and not near:
                raise NoAncestor
            sp.run([*queue, sys.executable, '-B', str(Path(__file__).resolve()), '_build', mode, str(tree), sha, str(scratch),
                    *([str(near)] if near else [])], cwd=tree, env=env, check=True, stdout=sys.stderr)
        if prefix.exists():
            shutil.rmtree(prefix)
        (scratch / 'install').rename(prefix)
        return (scratch / 'seed').read_text()
    finally:
        if tree.exists():
            sp.run(['git', '-C', str(ROOT), 'worktree', 'remove', '--force', str(tree)], stdout=sys.stderr)
        shutil.rmtree(scratch, ignore_errors=True)


def compiler(release_seed, sha, proof, near):
    """SHA's release compiler, built in PROOF: from NEAR, an ancestor's install, or else by the whole checked build."""
    if near and hasattr(release_seed, 'local'):  # an older commit's recipe has only the whole build
        try:
            return release_seed.local(sha, proof, near / 'bin/kova')
        except (sp.CalledProcessError, OSError, ValueError) as e:
            print(f'kova_at: {near.name} could not build {sha[:9]}: {e}\n'
                  'kova_at: building it from the seed', flush=True)
            shutil.rmtree(proof, ignore_errors=True)
    release_seed.shadow(sha, proof)
    return proof / 'C/kova'


def build_in(mode, tree, sha, out, near=None):
    """In TREE, SHA's checkout, with its own modules: its release build, bound to its runtime as OUT/install."""
    sys.path[:0] = [str(tree / 'tools'), str(tree / 'tools/gate')]
    from bootstrap import release_seed, seed
    import native_assets
    import seed_build
    import verify_switch
    import workflow

    pin = seed_build.PUBLIC[workflow.host_target()].manifest
    try:
        builder = seed_build.location(pin)
    except ValueError:
        workflow.install_seed()  # with the Git dependency an older compiler has
    else:
        if hasattr(seed, 'compiler_deps'):
            sp.run([sys.executable, '-I', '-S', tree / 'tools/bootstrap/seed.py', 'deps', builder, pin], check=True)
    proof = out / 'proof'
    with ThreadPoolExecutor(1) as pool:
        darwin = pool.submit(native_assets.darwin, tree, out) if sys.platform == 'linux' else None
        binary = (release_seed.first(sha, proof, near / 'bin/kova') if mode == FIRST
                  else compiler(release_seed, sha, proof, near))
    install, source = proof / 'reference', proof / 'source'
    try:
        if not darwin:
            raise native_assets.remote_run.NotRun('only a Linux install links for other systems')
        darwin = darwin.result()
    except native_assets.remote_run.NotRun as e:
        print(f'kova_at: no macOS links: {e}')
        binary.rename(install / 'bin/kova')
        verify_switch.bind_driver(install / 'bin/kova', install / seed.ASSETS)
    else:
        native, install = install, out / 'target'
        (install / 'bin').mkdir(parents=True)
        binary.rename(install / 'bin/kova')
        verify_switch.cross_install(source, native, install, darwin)  # binds the compiler too
    # Sealed by content, as a release's archive is: kova maps std's images only then. By the files' inodes it copies them,
    # which made small builds up to 11% slower than a user's.
    assets = install / seed.ASSETS
    snapshot = assets / 'snapshot'
    for name in ('seal', 'headers', 'runtime', 'sources'):
        (snapshot / name).unlink()
    verify_switch.pin_files(assets, snapshot, verify_switch.std_inputs(snapshot), distribution=True)
    install.rename(out / 'install')
    (out / 'seed').write_text(pin)


def lock_path(base, name):
    return base / f'.{name}.lock'  # never deleted: a waiter may hold the inode open


def install(sha, *, mode=MODE, base=BASE, builder=build):
    """The prefix of a complete install of SHA, built at most once across concurrent callers."""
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
                about = 'less than a minute' if mode == FIRST else 'about 1 minute from an ancestor, 4 from the seed'
                print(f'kova_at: building {name} ({about})', file=sys.stderr)
                seed = builder(sha, prefix)
                if not (prefix / 'bin/kova').is_file():
                    raise SystemExit(f'kova_at: the build left no {prefix}/bin/kova')
                tmp = prefix / 'REVISION.tmp'
                tmp.write_text(f'{sha}\n{mode}\nseed {seed}\n')
                tmp.replace(stamp)
    os.utime(prefix / 'REVISION')
    return prefix


def install_any(sha, *, root=ROOT, base=BASE, builder=build):
    """The prefix of a kova that behaves as SHA's: its exact install if there is one, else its first compiler's, else,
    where that can't be built, the exact one, built now."""
    if not complete(base / f'{sha[:9]}-{MODE}', sha) and stops_at_first(sha, root):
        try:
            return install(sha, mode=FIRST, base=base, builder=builder)
        except NoAncestor:
            print(f'kova_at: no install of an ancestor of {sha[:9]}: building the exact one', file=sys.stderr)
        except sp.CalledProcessError as e:
            print(f'kova_at: an ancestor could not build {sha[:9]} (exit {e.returncode}): building the exact one',
                  file=sys.stderr)
    return install(sha, base=base, builder=builder)


def prune(days, *, base=BASE, now=None):
    """Removes installs whose stamp (or, unfinished, directory) is older than DAYS; skips any being built. Also what
    a killed build left: a scratch directory a day old or more is no running build's."""
    now = now or time.time()
    cutoff = now - days * 86400
    dead = min(cutoff, now - 86400)
    removed = [path for path in sorted(base.glob('kova-at-*')) if path.stat().st_mtime < dead]
    for scratch in removed:
        shutil.rmtree(scratch)  # Git drops its worktree's record by itself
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
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ['_build']:
        return build_in(argv[1], Path(argv[2]), argv[3], Path(argv[4]), *map(Path, argv[5:]))
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('ref', nargs='?', help='commit-ish to build (refused if it is HEAD with uncommitted changes)')
    p.add_argument('--release-exact', action='store_true',
                   help="the compiler a release of REF has, to measure the compiler's own speed, memory or size")
    p.add_argument('--prune', type=float, metavar='DAYS', help=f'remove installs in {BASE} unused for DAYS days')
    args = p.parse_args(argv)
    if (args.ref is None) == (args.prune is None):
        p.error('give REF or --prune DAYS')
    if args.release_exact and args.ref is None:
        p.error('--release-exact needs REF')
    if args.prune is not None:
        for prefix in prune(args.prune):
            print(f'removed {prefix}')
        return
    try:
        print((install if args.release_exact else install_any)(resolve(args.ref)))
    except sp.CalledProcessError as e:
        raise SystemExit(f'kova_at: {" ".join(map(str, e.cmd))} failed (exit {e.returncode})') from None
    except FileNotFoundError as e:
        if e.filename != 'git':
            raise
        raise SystemExit('kova_at: git is not on PATH') from None


if __name__ == '__main__':
    main()
