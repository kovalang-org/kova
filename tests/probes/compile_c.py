#!/usr/bin/env python3
"""Compile, without running, every probe C source that includes the runtime, for x86-64 and arm64 Linux.

A probe's C host binds the runtime's own names: its entries (`ENTRY(...)` in `static-runtime/layout.h`), its
structures and its inline helpers. A change to the runtime that renames or removes one breaks such a host without
touching it, and only a run of the probe would build it. This builds each one far enough to know that it still
compiles: the pinned Zig's C preprocessor against its glibc headers for the target, then clang's syntax check of the
result, about 0.1 CPU-s a source and target.

A source includes the runtime when it includes `layout.h` or a header under `runtime/`. It is checked once with no
defines of its own, unless its probe's `probe.sh` names it on `# c-check:` lines, one a configuration it is built
in: `# c-check: FILE.c... -DNAME[=VALUE]...`, each with the defines that choose which runtime code it binds (the I/O
backend, a library build). Exit status 1 names each source, configuration and target that fails, with clang's errors.
"""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
LIB = HERE.parents[1] / 'lib'
TARGETS = ('x86_64-linux-gnu', 'aarch64-linux-gnu')
INCLUDES_RUNTIME = re.compile(r'^\s*#\s*include\s*"(?:[^"]*/)?(?:layout\.h|runtime/[^"]+)"', re.M)
# Errors alone: a warning the probe's own build turns into an error is that build's to find; these are the ones a
# changed name or type makes.
ERRORS = ('-Wno-everything', '-Werror=implicit-function-declaration', '-Werror=incompatible-pointer-types',
          '-Werror=int-conversion', '-ferror-limit=5')


def header_lines(script, key):
    """The values of `script`'s `# key:` header lines, which end at its first line that is not a comment."""
    values = []
    for line in script.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith('#'):
            break
        if line.startswith(f'# {key}:'):
            values.append(line.split(':', 1)[1].split())
    return values


def configurations(root=HERE):
    """Each (source, defines) to compile: a runtime source as its probe's `# c-check:` lines name it, else alone."""
    sources = sorted(p for p in root.glob('*/*.c') if INCLUDES_RUNTIME.search(p.read_text()))
    named = {}
    for script in sorted(root.glob('*/probe.sh')):
        for words in header_lines(script, 'c-check'):
            files = [w for w in words if w.endswith('.c')]
            defines = tuple(w for w in words if not w.endswith('.c'))
            if bad := [w for w in defines if not w.startswith('-D')]:
                raise ValueError(f'{script.relative_to(root)}: `# c-check:` takes sources and -D defines, not {bad}')
            if not files:
                raise ValueError(f'{script.relative_to(root)}: a `# c-check:` line names no source')
            for name in files:
                source = script.parent / name
                if source not in sources:
                    raise ValueError(f'{script.relative_to(root)}: `# c-check:` names {name}, which is no C source '
                                     'there that includes the runtime')
                named.setdefault(source, []).append(defines)
    return [(source, defines) for source in sources for defines in named.get(source, [()])]


def compile_one(zig, clang, source, defines, target):
    """clang's errors for `source` with `defines` on `target`, or None if it compiles."""
    preprocess = subprocess.run([zig, 'cc', '-target', target, '-E', '-std=gnu11', '-D_GNU_SOURCE', '-pthread',
                                 '-I', str(LIB), *defines, str(source)], capture_output=True)
    if preprocess.returncode:
        return preprocess.stderr.decode(errors='replace')
    check = subprocess.run([clang, f'--target={target}', '-fsyntax-only', '-std=gnu11', *ERRORS, '-x', 'cpp-output',
                            '-'], input=preprocess.stdout, capture_output=True)
    return check.stderr.decode(errors='replace') if check.returncode else None


def main():
    zig, clang = shutil.which('zig'), shutil.which('clang')
    if not zig or not clang:
        print(f'compile_c: needs zig and clang on PATH (missing {"zig" if not zig else "clang"})', file=sys.stderr)
        return 2
    try:
        work = [(source, defines, target) for source, defines in configurations() for target in TARGETS]
    except ValueError as error:
        print(f'compile_c: {error}', file=sys.stderr)
        return 2
    with ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
        errors = list(pool.map(lambda job: compile_one(zig, clang, *job), work))
    failed = [(job, error) for job, error in zip(work, errors) if error is not None]
    for (source, defines, target), error in failed:
        print(f'FAIL {" ".join((str(source.relative_to(HERE)), *defines))} ({target}): no longer compiles against '
              f'the runtime\n{error.rstrip()}\n')
    sources = len({source for source, _, _ in work})
    print(f'compile_c: {sources} probe C sources, {len(work) // len(TARGETS)} configurations, {len(TARGETS)} targets: '
          + (f'{len(failed)} of {len(work)} builds failed, in probes '
             f'{", ".join(sorted({s.parent.name for (s, _, _), _ in failed}))}' if failed else 'all compile'))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
