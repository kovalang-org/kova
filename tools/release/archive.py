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
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import build_runtime  # noqa: E402
from macos_target import MACOS_MIN  # noqa: E402
from release import version  # noqa: E402
from target_cases import host_target  # noqa: E402

# The Zig target each archive's `kova` is built for. Linux: GNU's C library, dynamically linked, from 2.34
# on, the oldest the in-memory runtime libraries `kova` loads support (`build.zig`, `gnuTarget`): `kova`
# loads them into its own process, which a static `kova` can't. macOS: from the oldest Kova supports, as the
# runtime (`target::MACOS_MIN`).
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

# Archive name to verbatim text. Zig 0.17.1's LICENSE and musl COPYRIGHT
# already accompany Aro and std's libm; only the glibc text needs a copy.
LICENSES = {
    'zig/LICENSE': 'vendor/aro/LICENSE',
    'glibc/LICENSES': 'tools/release/licenses/glibc/LICENSES',
    'musl/COPYRIGHT': 'lib/std/math/musl/COPYRIGHT',
    'mimalloc/LICENSE': 'vendor/mimalloc/LICENSE',
    'kstash/LICENSE': 'vendor/kstash/LICENSE',
    'hacl/LICENSE.txt': 'lib/std/crypto/hacl/LICENSE.txt',
    'hacl/LICENSE': 'lib/std/crypto/hacl/LICENSE',
    'fiat-crypto/LICENSE-MIT': 'lib/std/crypto/fiat/LICENSE-MIT',
    'fiat-crypto/LICENSE-APACHE': 'lib/std/crypto/fiat/LICENSE-APACHE',
    'fiat-crypto/LICENSE-BSD-1': 'lib/std/crypto/fiat/LICENSE-BSD-1',
    'bearssl/LICENSE.txt': 'lib/std/crypto/bearssl/LICENSE.txt',
    'mlkem-native/LICENSE': 'lib/std/crypto/mlkem/LICENSE',
    'monocypher/LICENCE.md': 'lib/std/password_kdf/monocypher/LICENCE.md',
    'go/LICENSE': 'lib/std/regex/LICENSE-GO',
    'unicode/LICENSE': 'lib/std/unicode/LICENSE-UNICODE',
    **{f'linux/{name}': f'tools/release/licenses/linux/{name}'
       for name in ('COPYING', 'GPL-2.0', 'Linux-syscall-note', 'LGPL-2.1', 'MIT', 'BSD-3-Clause')},
}


def check_components(root):
    # The reader and static link bundles share licences with Aro and musl.
    vendors = {p.name for p in (root / 'vendor').iterdir() if p.is_dir()}
    package = tomllib.loads((root / 'compiler/kova.toml').read_text())
    if (vendors != {'aro', 'cread', 'kstash', 'mimalloc', 'runtime'} or set(package['deps']) != {'kstash'}
            or set(package['c']['libs']) != {'kova_cread', 'm'}):
        raise ValueError('compiler dependencies changed; review THIRD_PARTY_NOTICES.md')
    for directory in ('vendor', 'lib/std', 'lib/runtime', 'tools/release/licenses'):
        for path in (root / directory).rglob('*'):
            if directory != 'tools/release/licenses' and not re.match(r'LICEN[CS]E|COPYRIGHT|COPYING|NOTICE', path.name, re.I):
                continue
            if path.is_file() and str(path.relative_to(root)) not in LICENSES.values():
                raise ValueError(f'unaccounted licence: {path}')


def notices(platform, prefix):
    check_components(ROOT)
    entries = {'LICENSE': ROOT / 'LICENSE', 'THIRD_PARTY_NOTICES.md': ROOT / 'THIRD_PARTY_NOTICES.md'}
    entries.update({f'licenses/{name}': ROOT / source for name, source in LICENSES.items()})
    # Both architectures and the C reader use these common support notices.
    target = build_runtime.TARGET
    bundle = ROOT / build_runtime.bundle(target)
    if build_runtime.digest(bundle) != build_runtime.PINS[target]:
        raise ValueError(f'wrong runtime bundle digest: {bundle}')
    with tarfile.open(bundle) as tar:
        for name in ('musl-NOTICES', 'compiler-rt/LICENSE.TXT', 'compiler-rt/CREDITS.TXT'):
            path = prefix / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(tar.extractfile(f'{target}/{name}').read())
            entries[f'licenses/{name}'] = path
    sums = ''.join(f'{build_runtime.digest(path)}  {name}\n' for name, path in sorted(entries.items()))
    if sums != (ROOT / 'tools/release/notices.sha256').read_text():
        raise ValueError('release notices changed; check paths and texts against tools/release/notices.sha256')
    if platform == 'macos-arm64':
        del entries['licenses/glibc/LICENSES']
    return entries.items()


def commit_time():
    run = subprocess.run(['git', 'log', '-1', '--format=%ct'], cwd=ROOT, capture_output=True, text=True)
    return int(run.stdout) if run.returncode == 0 and run.stdout.strip() else 0


def build(platform, optimize, prefix):
    subprocess.run(['zig', 'build', 'install', f'-Dtarget={PLATFORMS[platform]}', '-Dcpu=baseline',
                    f'-Doptimize={optimize}', '--prefix', str(prefix), '--summary', 'none'], cwd=ROOT, check=True)


def check_macos_link(path, *, native):
    # Kova's native linker writes the deployment target as the SDK too.
    # The external linker building the compiler may use a newer SDK.
    text = subprocess.check_output(['xcrun', 'vtool', '-show-build', path], text=True)
    # Keep malformed fields too: a second, incomplete command must not disappear.
    fields = [parts for line in text.splitlines() if (parts := line.split())
              and parts[0] in ('cmd', 'platform', 'minos', 'sdk')]
    expected = [['cmd', 'LC_BUILD_VERSION'], ['platform', 'MACOS'], ['minos', MACOS_MIN]]
    if fields[:-1] != expected or len(fields[-1]) != 2 or fields[-1][0] != 'sdk':
        raise ValueError(f'{path}: expected one macOS {MACOS_MIN} build version, got {fields}')
    sdk = fields[-1][1]
    if (not re.fullmatch(r'[0-9]+\.[0-9]+(?:\.[0-9]+)?', sdk) or (native and sdk != MACOS_MIN)
            or tuple(map(int, sdk.split('.'))) < tuple(map(int, MACOS_MIN.split('.')))):
        raise ValueError(f'{path}: unexpected SDK {sdk} for macOS {MACOS_MIN}')
    print(f'{path.name}: macOS {MACOS_MIN}, SDK {sdk}')


def files(platform, prefix):
    """Each file of the archive: its path under the top directory, and where it comes from."""
    bin_dir = prefix / 'bin'
    for path in sorted(bin_dir.rglob('*')):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            sys.exit(f'{path}: only files and directories go in an archive')
        if path.is_file():
            yield path.relative_to(bin_dir).as_posix(), path
    yield from notices(platform, prefix)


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
    release, commit = version.checkout(ROOT)
    mtime = commit_time()
    with tempfile.TemporaryDirectory(prefix='kova-release-') as scratch:
        prefix = Path(scratch)
        build(host, args.optimize, prefix)
        version.check_install(prefix, release, commit)
        if host == 'macos-arm64':
            compiler = prefix / 'bin/kova'
            check_macos_link(compiler, native=False)
            subprocess.run([compiler, 'build', f'--out-dir={prefix}', ROOT / 'tests/cases/programs/hello'], check=True)
            check_macos_link(prefix / 'hello', native=True)
        top = f'kova-{host}'
        entries = list(files(host, prefix))
        archive = args.out / f'{top}.tar.gz'
        write(archive, top, entries, mtime)
        installed = sum(path.stat().st_size for _, path in entries)
        runtime = prefix / 'bin/kova-runtime'
        packs = sum(path.stat().st_size for path in runtime.glob('std-*.pack'))
        image = runtime / 'std-prefix.image'
        print(f'{archive.name}: {archive.stat().st_size / 2**20:.1f} MiB, {len(entries)} files, '
              f'kova {(prefix / "bin/kova").stat().st_size / 2**20:.1f} MiB, commit {commit}; '
              f'installed {installed} bytes including {packs} bytes of std packs and '
              f'{image.stat().st_size if image.is_file() else "no"} bytes of std declarations')
    sums(args.out)


if __name__ == '__main__':
    main()
