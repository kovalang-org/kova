#!/usr/bin/env python3
"""Compile, without running, every probe C source that includes the runtime, for x86-64 and arm64 Linux.

A probe's C host binds the runtime's own names: its entries (`ENTRY(...)` in `static-runtime/layout.h`), its
structures and its inline helpers. A change to the runtime that renames or removes one breaks such a host without
touching it, and only a run of the probe would build it. This builds each one far enough to know that it still
compiles: Clang checks the source against pinned GNU/Linux headers. Run this script with --provision once to
fetch the inputs; the check itself is offline.

A source includes the runtime when it includes `layout.h` or a header under `runtime/`. It is checked once with no
defines of its own, unless its probe's `probe.sh` names it on `# c-check:` lines, one a configuration it is built
in: `# c-check: FILE.c... -DNAME[=VALUE]...`, each with the defines that choose which runtime code it binds (the I/O
backend, a library build). Exit status 1 names each source, configuration and target that fails, with clang's errors.
"""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
LIB = HERE.parents[1] / 'lib'
CACHE = Path.home() / '.cache/kova/probe-c'
PROVISION = 'python3 tests/probes/compile_c.py --provision'
POOL = 'https://snapshot.debian.org/archive/debian/20251101T000000Z/pool/main/c/cross-toolchain-base/'
# Debian architecture, glibc and Linux package digests, then their combined include tree.
TARGETS = {
    'x86_64-linux-gnu': ('amd64',
                         '54ef8425cbc7c45888981e6ef23529df4d056688a6c71a415fcc95a404522b9f',
                         'da463ddd3ee96b37c33f16da99c47b03b4e514888d3d853e73253ee73bd0d7d8',
                         '19b97537e7c890273b7f807169c0f42b1b9927d0728dcdb3b288aa901b5ca070'),
    'aarch64-linux-gnu': ('arm64',
                          '61e0b87dec4929abc9fb345ef324139498bf23ddbf0b10ca3a743b59c8ddf8bb',
                          'fd77c13fedf057038732ef1c4fc06edd753d08092fd5f92c4629551f1f69870f',
                          'c1ce562cc3ef4779db49995df2d3b72c3cb45b575bd8d7c097168677c5b90a3f'),
}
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


def tree_digest(root):
    digest = hashlib.sha256()
    for path in sorted(root.rglob('*')):
        if path.is_file():
            digest.update(str(path.relative_to(root)).encode() + b'\0' + hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def unpack(package, expected, root, provision):
    if provision and not package.exists():
        with tempfile.TemporaryDirectory(dir=CACHE) as folder:
            tmp = Path(folder) / package.name
            subprocess.run(['curl', '-q', '-fLsS', '--retry', '3', '-o', tmp, POOL + package.name], check=True)
            if hashlib.sha256(tmp.read_bytes()).hexdigest() != expected:
                raise ValueError(f'{package.name}: download SHA-256 mismatch')
            tmp.replace(package)
    if hashlib.sha256(package.read_bytes()).hexdigest() != expected:
        raise ValueError(f'{package}: SHA-256 mismatch; remove it and run {PROVISION}')
    data = subprocess.check_output(['ar', 'p', package, 'data.tar.xz'])
    # Only ordinary files from this target's include directory, never libraries or links.
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:xz') as archive:
        for member in archive:
            path = Path(member.name)
            if member.isfile() and path.parts[:3] == ('usr', root.name, 'include') and '..' not in path.parts:
                dest = root.joinpath(*path.parts[2:])
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(archive.extractfile(member).read())


def headers(tmp, provision):
    for target, (arch, libc, linux, tree) in TARGETS.items():
        root = tmp / target
        unpack(CACHE / f'libc6-dev-{arch}-cross_2.41-11cross1_all.deb', libc, root, provision)
        unpack(CACHE / f'linux-libc-dev-{arch}-cross_6.12.38-1cross1_all.deb', linux, root, provision)
        if tree_digest(root / 'include') != tree:
            raise ValueError(f'{target}: include tree SHA-256 mismatch')
        print(f'{target}: include SHA-256 {tree}')


def compiler():
    clang = shutil.which('clang')
    if not clang:
        raise ValueError('needs clang on PATH')
    # No driver configuration files, CPATH, SDKROOT or other ambient include paths.
    command = [clang, '--no-default-config']
    resources = Path(subprocess.check_output([*command, '-print-resource-dir'], env={}, text=True).strip()) / 'include'
    if not resources.is_dir():
        raise ValueError(f'missing Clang resource headers: {resources}')
    version = subprocess.check_output([*command, '--version'], env={}, text=True).splitlines()[0]
    with open(clang, 'rb') as binary:
        identity = f'{clang}: {version}, SHA-256 {hashlib.file_digest(binary, "sha256").hexdigest()}'
    identity += f'; {resources}: SHA-256 {tree_digest(resources)}'
    return identity, [*command, '-nostdinc', '-isystem', resources, '-I', LIB, '-fsyntax-only',
                      '-std=gnu11', '-D_GNU_SOURCE', '-pthread', *ERRORS]


def compile_one(command, root, source, defines, target):
    """Clang's errors for `source` with `defines` on `target`, or None if it compiles."""
    check = subprocess.run([*command, f'--target={target}', '-isystem', root / target / 'include', *defines, source],
                           env={}, capture_output=True)
    return check.stderr.decode(errors='replace') if check.returncode else None


def main():
    if sys.argv[1:] not in ([], ['--provision']):
        print('usage: compile_c.py [--provision]', file=sys.stderr)
        return 2
    provision = bool(sys.argv[1:])
    try:
        work = [(source, defines, target) for source, defines in configurations() for target in TARGETS]
        if provision:
            CACHE.mkdir(parents=True, exist_ok=True)
        elif not CACHE.exists():
            print(f'not run: probe-c: missing header cache; run {PROVISION}')
            return 125
        with tempfile.TemporaryDirectory(prefix='probe-c-') as tmp:
            root = Path(tmp)
            headers(root, provision)
            if provision:
                return 0
            identity, command = compiler()
            print(identity)
            with ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
                errors = list(pool.map(lambda job: compile_one(command, root, *job), work))
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as error:
        print(f'compile_c: {error}', file=sys.stderr)
        return 2
    failed = [(job, error) for job, error in zip(work, errors) if error is not None]
    for (source, defines, target), error in failed:
        print(f'FAIL {" ".join((str(source.relative_to(HERE)), *defines))} ({target}): no longer compiles against '
              f'the runtime\n{error.rstrip()}\n')
    sources = len({source for source, _, _ in work})
    print(f'compile_c: {sources} probe C sources, {len(work) // len(TARGETS)} configurations, {len(TARGETS)} targets: '
          + (f'{len(failed)} of {len(work)} builds failed, in probes '
             f'{", ".join(sorted({s.parent.name for (s, _, _), _ in failed}))}' if failed else f'all compile ({identity})'))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
