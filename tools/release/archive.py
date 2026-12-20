"""Build the release archive of `kova` for this machine with the pinned Zig on the PATH.

    python3 tools/release/archive.py [--out DIR] [--optimize MODE] [PLATFORM]

PLATFORM, if given, must name this machine (linux-x86_64, linux-arm64 or macos-arm64): the build runs the
new compiler to make its hosted and written std packs and std's declarations image. `DIR/kova-<platform>.tar.gz`
(default DIR: `dist`) unpacks to one directory, `kova-<platform>/`:

    kova                    the compiler
    kova-runtime/           what it links and loads programs with, including std's packs and declarations image,
                            which every machine of the platform takes, whatever C headers it has
    LICENSE                 Kova's licence
    THIRD_PARTY_NOTICES.md  the parts from other projects, and which licence text covers each
    licenses/               those texts, verbatim

`DIR/SHA256SUMS` lists every archive in DIR. Entries are sorted, owned by root and timestamped with the
commit's time, so an archive's bytes depend only on the sources, the toolchain and where they are: the
debug info in `kova` names the directories of the checkout, of Zig and of Zig's cache (the CI runner's,
in a release; a build elsewhere names its own, the user's home included).

An optimised build of the compiler takes several GB of memory and minutes of every core: the release
workflow runs this. `--optimize Debug` builds a Linux archive in about a minute, to check its layout.
"""

import argparse
import gzip
import hashlib
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
from target_cases import host_target  # noqa: E402

# The Zig target each archive's `kova` is built for. Linux: GNU's C library, dynamically linked, from 2.34
# on, the oldest the in-memory runtime libraries `kova` loads support (`build.zig`, `gnuTarget`): `kova`
# loads them into its own process, which a static `kova` can't. macOS: from the oldest Kova supports, as the
# runtime (`src/target.zig`, `macos_min`).
MACOS_MIN = re.search(r'^pub const macos_min = "(.+)";$', (ROOT / 'src/target.zig').read_text(), re.M)[1]
PLATFORMS = {
    'linux-x86_64': 'x86_64-linux-gnu.2.34',
    'linux-arm64': 'aarch64-linux-gnu.2.34',
    'macos-arm64': f'aarch64-macos.{MACOS_MIN}',
}

# The released compiler is built as the one the benchmarks measure, without Zig's safety checks, so
# what users time is what is published. Against ReleaseSafe on one 4-vCPU x86-64 runner: a generated
# 100,000-line program's development build 0.80 s instead of 0.94, its release build 2.2 s instead of
# 3.1, `kova` 103 MiB instead of 78 (its archive 33 MiB instead of 28). The cost: a compiler bug that a
# safety check would have stopped with a message and a stack trace is undefined behaviour here, which the
# tiers' ReleaseSafe compiler can't show: the release workflow runs the cases with each archive's `kova`
# (cases.py) before it publishes.
OPTIMIZE = 'ReleaseFast'

# What a crash of a released `kova` prints, a panic and a fault (SIGSEGV and the like) alike: the line
# saying where to report it (`src/bug_report.zig`), then Zig's message and stack trace. Linux's `kova`
# keeps its DWARF, so a frame names its function and source line. The macOS `kova` keeps only its symbol
# table: Zig's Mach-O linker leaves the line information in the build's object files, which a user's Mac
# doesn't have, so a frame names its function and address and no line, as on a Mac with this archive:
#     ???:?:?: 0x10056f4fb in _main (.../kova-macos-arm64/kova)
# That is enough for a report: the line asks for the source, the command and what `kova version` prints,
# and a build of that commit with its lines, run on them, shows where the crash is. Lines in the archive would
# take a `kova.dSYM` beside `kova`, which Zig's trace reads, made by LLVM's `dsymutil` from the object
# files right after the build: about the DWARF's size (with it, x86-64 Linux's `kova` is 103 MiB and its
# archive 33; without it, the macOS ones are 26 and 17), in every download, for the rare report whose
# source doesn't reproduce the crash.

# Each licence text the archive's parts need (THIRD_PARTY_NOTICES.md says which part each covers):
# its path in the archive's `licenses/`, its source (`zig:` = in the Zig installation), and the platforms
# whose archive holds the part (None: all).
LICENSES = [
    ('zig/LICENSE', 'zig:LICENSE', None),
    ('glibc/LICENSES', 'zig:lib/libc/glibc/LICENSES', ('linux-x86_64', 'linux-arm64')),
    ('musl/COPYRIGHT', 'zig:lib/libc/musl/COPYRIGHT', None),
    ('mimalloc/LICENSE', 'vendor/mimalloc/LICENSE', None),
    ('kstash/LICENSE', 'compiler/vendor/kstash/LICENSE', None),
    ('hacl/LICENSE.txt', 'lib/std/crypto/hacl/LICENSE.txt', None),
    ('hacl/LICENSE', 'lib/std/crypto/hacl/LICENSE', None),
    ('fiat-crypto/LICENSE-MIT', 'lib/std/crypto/fiat/LICENSE-MIT', None),
    ('fiat-crypto/LICENSE-APACHE', 'lib/std/crypto/fiat/LICENSE-APACHE', None),
    ('fiat-crypto/LICENSE-BSD-1', 'lib/std/crypto/fiat/LICENSE-BSD-1', None),
    ('bearssl/LICENSE.txt', 'lib/std/crypto/bearssl/LICENSE.txt', None),
    ('mlkem-native/LICENSE', 'lib/std/crypto/mlkem/LICENSE', None),
    ('monocypher/LICENCE.md', 'lib/std/password_kdf/monocypher/LICENCE.md', None),
    ('go/LICENSE', 'lib/std/regex/LICENSE-GO', None),
    ('unicode/LICENSE', 'lib/std/unicode/LICENSE-UNICODE', None),
    # The Linux kernel's own texts (`COPYING` and `LICENSES/`, v6.12) for its user-space API headers in
    # `kova-runtime/include/`, which Zig doesn't carry.
    *((f'linux/{name}', f'tools/release/licenses/linux/{name}', None)
      for name in ('COPYING', 'GPL-2.0', 'Linux-syscall-note', 'LGPL-2.1', 'MIT', 'BSD-3-Clause')),
]


def zig_root():
    """The pinned Zig installation's top directory, which holds its `LICENSE` and `lib/`."""
    text = subprocess.run(['zig', 'env'], check=True, capture_output=True, text=True).stdout
    return Path(re.search(r'\.lib_dir = "([^"]+)"', text)[1]).parent


def commit_time():
    run = subprocess.run(['git', 'log', '-1', '--format=%ct'], cwd=ROOT, capture_output=True, text=True)
    return int(run.stdout) if run.returncode == 0 and run.stdout.strip() else 0


def build(platform, optimize, prefix):
    subprocess.run(['zig', 'build', 'install', f'-Dtarget={PLATFORMS[platform]}', '-Dcpu=baseline',
                    f'-Doptimize={optimize}', '--prefix', str(prefix), '--summary', 'none'], cwd=ROOT, check=True)


def files(platform, prefix, zig):
    """Each file of the archive: its path under the top directory, and where it comes from."""
    bin_dir = prefix / 'bin'
    for path in sorted(bin_dir.rglob('*')):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            sys.exit(f'{path}: only files and directories go in an archive')
        if path.is_file():
            yield path.relative_to(bin_dir).as_posix(), path
    yield 'LICENSE', ROOT / 'LICENSE'
    yield 'THIRD_PARTY_NOTICES.md', ROOT / 'THIRD_PARTY_NOTICES.md'
    for name, source, platforms in LICENSES:
        if platforms is None or platform in platforms:
            yield f'licenses/{name}', zig / source.removeprefix('zig:') if source.startswith('zig:') else ROOT / source


def write(archive, top, entries, mtime):
    """A gzipped tar of `entries` under `top/`, the same bytes for the same inputs."""
    names = {name: source for name, source in entries}
    dirs = {top} | {f'{top}/{parent}' for name in names for parent in map(str, Path(name).parents) if parent != '.'}

    def info(name, mode, size=0, kind=tarfile.REGTYPE):
        entry = tarfile.TarInfo(name)
        entry.mode, entry.size, entry.type, entry.mtime = mode, size, kind, mtime
        entry.uid = entry.gid = 0
        entry.uname = entry.gname = 'root'
        return entry

    with open(archive, 'wb') as raw, gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as packed, \
            tarfile.open(fileobj=packed, mode='w', format=tarfile.PAX_FORMAT) as tar:
        for name in sorted(dirs | {f'{top}/{n}' for n in names}):
            if name in dirs:
                tar.addfile(info(name, 0o755, kind=tarfile.DIRTYPE))
                continue
            source = names[name.removeprefix(top + '/')]
            data = source.read_bytes()
            tar.addfile(info(name, 0o755 if os.access(source, os.X_OK) else 0o644, len(data)), io.BytesIO(data))


def sums(out):
    lines = [f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n' for p in sorted(out.glob('kova-*.tar.gz'))]
    (out / 'SHA256SUMS').write_text(''.join(lines))


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    host = host_target()
    p.add_argument('platform', nargs='?', default=host, choices=PLATFORMS)
    p.add_argument('--out', type=Path, default=ROOT / 'dist')
    p.add_argument('--optimize', default=OPTIMIZE, choices=('Debug', 'ReleaseSafe', 'ReleaseFast', 'ReleaseSmall'))
    args = p.parse_args()
    if host not in PLATFORMS or args.platform != host:
        p.error(f'the compiler must run here to build its std packs and image: requested {args.platform}, host {host}')
    args.out.mkdir(parents=True, exist_ok=True)
    zig, mtime = zig_root(), commit_time()
    with tempfile.TemporaryDirectory(prefix='kova-release-') as scratch:
        prefix = Path(scratch)
        build(host, args.optimize, prefix)
        top = f'kova-{host}'
        entries = list(files(host, prefix, zig))
        archive = args.out / f'{top}.tar.gz'
        write(archive, top, entries, mtime)
        commit = (prefix / 'bin/kova-runtime/commit').read_text().split() or ['(none)']
        installed = sum(path.stat().st_size for _, path in entries)
        runtime = prefix / 'bin/kova-runtime'
        packs = sum(path.stat().st_size for path in runtime.glob('std-*.pack'))
        image = runtime / 'std-prefix.image'
        print(f'{archive.name}: {archive.stat().st_size / 2**20:.1f} MiB, {len(entries)} files, '
              f'kova {(prefix / "bin/kova").stat().st_size / 2**20:.1f} MiB, commit {" ".join(commit)}; '
              f'installed {installed} bytes including {packs} bytes of std packs and '
              f'{image.stat().st_size if image.is_file() else "no"} bytes of std declarations')
    sums(args.out)


if __name__ == '__main__':
    main()
