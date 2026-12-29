"""Share compiler caches, not dependencies or test results. Prebuild shared std C outside case budgets."""

from dataclasses import dataclass
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import time

import case_watch
from case_program import command, lines, plain, variable, words


SHARED = ('obj', 'std-c', 'std-prefix')
SANITIZERS = {'--sanitize', '--sanitize=thread'}


def generation(fallback):
    root = Path('/var/tmp') / 'kova-cases-cache'
    current = int(time.time()) // (2 * 86400)
    shared = root / str(current)
    try:
        for directory in (root, shared):
            directory.mkdir(mode=0o700, exist_ok=True)
            info = directory.lstat()
            if info.st_uid != os.getuid() or info.st_mode != (stat.S_IFDIR | 0o700):
                return fallback
        for old in root.iterdir():
            if old.name.isdecimal() and int(old.name) < current - 1:
                shutil.rmtree(old, ignore_errors=True)
    except OSError:
        return fallback
    return shared


def link(tmp, shared):
    cache = tmp / 'cache/kova'
    cache.mkdir(parents=True)
    for name in SHARED:
        (cache / name).symlink_to(shared / name)


def share_cache(case, tmp, shared):
    """Return whether the case shares caches rather than testing a private one."""
    for file in ('tests.txt', 'runs.txt'):
        for line in lines(case / file):
            for word in words(line):
                if variable(word):
                    key, value = plain(word).split('=', 1)
                    if key == 'KOVA_CACHE_MIB' or (key in ('HOME', 'XDG_CACHE_HOME') and value):
                        return False
    link(tmp, shared)
    return True


def warmups(cases, mode):
    if mode == 'release-compile':
        return {(True, '')} if any((case / 'host.c').is_file() for case in cases) else set()
    if mode != 'ordinary':
        return {(False, '--sanitize')} if cases and mode == 'sanitized-runtime' else set()
    wanted = set()
    for case in cases:
        for file in ('tests.txt', 'runs.txt', 'host.txt'):
            if file == 'host.txt' and not (case / 'host.c').is_file():
                continue
            if file == 'host.txt' and not (case / file).exists():
                wanted.add((True, '--sanitize'))
            for line in lines(case / file):
                if not line.lstrip().startswith('#'):
                    wanted.update((file == 'host.txt', flag) for flag in SANITIZERS.intersection(line.split(' ')))
    return wanted


@dataclass
class Build:
    kova: Path
    label: str
    flags: list
    index: int
    env: dict

    def __call__(self, path, work):
        (work / 'active').write_text(self.label)
        tmp = path.parent
        argv = [self.kova, 'build', f'--out-dir={tmp}/out-{self.index}', *self.flags, path]
        if sys.platform == 'darwin':
            code, out, err = command(argv, tmp, self.env)
        else:
            result = subprocess.run(argv, cwd=tmp, env=self.env, capture_output=True)
            code, out, err = result.returncode, result.stdout, result.stderr
        if code:
            print(f'{self.label} failed; cases compile their own: {out + err!r}', file=sys.stderr, flush=True)
        return code == 0


def warm(kova, cases, tmp, mode):
    shared = generation(tmp / 'shared')
    for name in SHARED:
        (shared / name).mkdir(exist_ok=True, parents=True)
    wanted = warmups(cases, mode)
    if not wanted:
        return shared
    link(tmp, shared)
    (tmp / 'main.kova').write_text('fn main() {}\n')
    (tmp / 'library/src').mkdir(parents=True)
    (tmp / 'library/kova.toml').write_text('name = "warm"\nversion = "0.1.0"\n')
    (tmp / 'library/src/warm.kova').write_text('// Does nothing.\nexport c fn warm_nothing() {}\n')
    env = dict(os.environ, TMPDIR=str(tmp), XDG_CACHE_HOME=str(tmp / 'cache'), LC_ALL='C', KOVA_INTERNAL_EVERY_STD_C='1')
    info = kova.stat()
    identity = info.st_ino, info.st_size, info.st_mtime_ns, env.get('CC'), env.get('PATH')
    for index, (library, flag) in enumerate(sorted(wanted)):
        key = hashlib.sha256(repr((identity, library, flag)).encode()).hexdigest()
        with (shared / f'warm-{key}').open('a+') as stamp:
            fcntl.flock(stamp, fcntl.LOCK_EX)
            if os.fstat(stamp.fileno()).st_size:
                continue
            source = 'library' if library else 'main.kova'
            flags = ['--release'] + ([flag] if flag else [])
            label = f"shared C: build {' '.join(flags)} ({source})"

            build = Build(kova, label, flags, index, env)
            # A stuck compiler or detached child here is no less serious than in a case.
            for _, result in case_watch.guarded(1, [tmp / source], build):
                if result is None:
                    raise RuntimeError(f'{label}: warmup worker failed')
                built, timing = result
                if built:
                    print(f"{label}: {timing['wall_us']/1e6:.1f}s wall, {timing['cpu_us']/1e6:.1f}s CPU", file=sys.stderr)
                    stamp.write('built\n')
    return shared
