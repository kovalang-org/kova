"""Pack a checked release install of `kova` for this machine into its release archive.

    python3 tools/release/archive.py [--out DIR] INSTALL

INSTALL holds the `kova` and `kova-runtime/` that `tools/bootstrap/seed.py install-release` published from
the checked-out commit, on this platform. linux.sh and macos.py build one with the pinned Kova seed, check it
and pack it: the release workflow runs those. `DIR/kova-<platform>.tar.gz` (default DIR: `dist`) unpacks to one
directory, `kova-<platform>/`:

    kova                    the compiler
    kova-runtime/           what it links and loads programs with, including std's packs and declarations image,
                            which every machine of the platform takes, whatever C headers it has, std's and the
                            runtime's sources, the docs `kova doc` prints and the digests `kova verify` checks
    LICENSE                 Kova's licence
    THIRD_PARTY_NOTICES.md  the parts from other projects, and which licence text covers each
    licenses/               those texts, verbatim

`DIR/SHA256SUMS` lists every archive in DIR. Entries are sorted, owned by root and timestamped with the
commit's time, so an archive's bytes depend only on the sources, the seed and the C toolchain.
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
import time
import tomllib
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools'), str(ROOT / 'tools/gate')]
import verify_switch  # noqa: E402
import build_android  # noqa: E402
import build_darwin  # noqa: E402
import build_runtime  # noqa: E402
import build_windows  # noqa: E402
from macos_target import MACOS_MIN  # noqa: E402
from release import kits, version  # noqa: E402
from target_cases import host_target  # noqa: E402

PLATFORMS = ('linux-x86_64', 'linux-arm64', 'macos-arm64')

# Archive name to verbatim text. Zig 0.17.1's LICENSE and musl COPYRIGHT
# already accompany Aro and std's libm. The glibc and GCC texts are those of the
# packages Containerfile.linux-* pins, whose start-up files the Linux links take.
LICENSES = {
    'bionic/NOTICES': 'tools/release/licenses/bionic/NOTICES',
    'zig/LICENSE': 'vendor/aro/LICENSE',
    'glibc/LICENSES': 'tools/release/licenses/glibc/LICENSES',
    'gcc/COPYING3': 'tools/release/licenses/gcc/COPYING3',
    'gcc/COPYING.RUNTIME': 'tools/release/licenses/gcc/COPYING.RUNTIME',
    'musl/COPYRIGHT': 'lib/std/math/musl/COPYRIGHT',
    'mimalloc/LICENSE': 'vendor/mimalloc/LICENSE',
    'hacl/LICENSE.txt': 'lib/std/crypto/hacl/LICENSE.txt',
    'hacl/LICENSE': 'lib/std/crypto/hacl/LICENSE',
    'fiat-crypto/LICENSE-MIT': 'lib/std/crypto/fiat/LICENSE-MIT',
    'fiat-crypto/LICENSE-APACHE': 'lib/std/crypto/fiat/LICENSE-APACHE',
    'fiat-crypto/LICENSE-BSD-1': 'lib/std/crypto/fiat/LICENSE-BSD-1',
    'sha-intrinsics/LICENSE-INTEL': 'lib/std/crypto/sha-intrinsics/LICENSE-INTEL',
    'sha-intrinsics/LICENSE-MBEDTLS': 'lib/std/crypto/sha-intrinsics/LICENSE-MBEDTLS',
    'bearssl/LICENSE.txt': 'lib/std/crypto/bearssl/LICENSE.txt',
    'mlkem-native/LICENSE': 'lib/std/crypto/mlkem/LICENSE',
    'monocypher/LICENCE.md': 'lib/std/password_kdf/monocypher/LICENCE.md',
    'chromium/LICENSE': 'lib/std/checksum/LICENSE-CHROMIUM',
    'adler/LICENSE': 'lib/std/checksum/LICENSE-ADLER',
    'go/LICENSE': 'lib/std/regex/LICENSE-GO',
    'unicode/LICENSE': 'lib/std/unicode/LICENSE-UNICODE',
    **{f'linux/{name}': f'tools/release/licenses/linux/{name}'
       for name in ('COPYING', 'GPL-2.0', 'Linux-syscall-note', 'LGPL-2.1', 'MIT', 'BSD-3-Clause')},
}
LINUX_ONLY = ('glibc/LICENSES', 'gcc/COPYING3', 'gcc/COPYING.RUNTIME')


def check_components(root):
    # The reader and static link bundles share licences with Aro and musl.
    vendors = {p.name for p in (root / 'vendor').iterdir() if p.is_dir()}
    package = tomllib.loads((root / 'kova.toml').read_text())
    if (vendors != {'aro', 'cread', 'mimalloc', 'runtime'} or 'deps' in package
            or set(package['c']['libs']) != {'kova_cread', 'm'}):
        raise ValueError('compiler dependencies changed; review THIRD_PARTY_NOTICES.md')
    for directory in ('vendor', 'lib/std', 'lib/runtime', 'tools/release/licenses'):
        for path in (root / directory).rglob('*'):
            if directory != 'tools/release/licenses' and not re.match(r'LICEN[CS]E|COPYRIGHT|COPYING|NOTICE', path.name, re.I):
                continue
            if path.is_file() and str(path.relative_to(root)) not in LICENSES.values():
                raise ValueError(f'unaccounted licence: {path}')


def notices(platform, scratch):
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
            path = scratch / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(tar.extractfile(f'{target}/{name}').read())
            entries[f'licenses/{name}'] = path
    # Even an inline function from a Windows header can contribute to every distribution.
    with tarfile.open(ROOT / 'vendor/runtime/windows-headers.tar.xz') as tar:
        for name in ('COPYING', 'DISCLAIMER', 'DISCLAIMER.PD', 'include/pthread_compat.h'):
            data = tar.extractfile(f'windows/{name}').read()
            if name.endswith('.h'):
                name, data = 'winpthreads-NOTICES', data.split(b'#ifndef', 1)[0]
            path = scratch / name
            path.write_bytes(data)
            entries[f'licenses/mingw-w64/{name}'] = path
    sums = ''.join(f'{build_runtime.digest(path)}  {name}\n' for name, path in sorted(entries.items()))
    if sums != (ROOT / 'tools/release/notices.sha256').read_text():
        raise ValueError('release notices changed; check paths and texts against tools/release/notices.sha256')
    if not platform.startswith('linux-'):
        for name in LINUX_ONLY:
            del entries[f'licenses/{name}']
    return entries.items()


def commit_time():
    run = subprocess.run(['git', 'log', '-1', '--format=%ct'], cwd=ROOT, capture_output=True, text=True)
    return int(run.stdout) if run.returncode == 0 and run.stdout.strip() else 0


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


def files(platform, install, scratch):
    """Each file of the archive: its path under the top directory, and where it comes from."""
    for path in sorted(install.rglob('*')):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f'{path}: only files and directories go in an archive')
        if path.is_file():
            yield path.relative_to(install).as_posix(), path
    yield from notices(platform, scratch)


def build_paths(work):
    # Cross kits can come from a different runner. Include home directories on both hosts and the
    # Linux build container's private tree, not just this checkout and staging directory.
    paths = {f'/{name}/' for name in ('home', 'Users', 'root', 'private/var/folders', 'work/proof')}
    paths.update((str(ROOT), str(work.resolve())))
    if runner := os.environ.get('RUNNER_TEMP'):
        paths.add(runner)
    return tuple(path.encode(encoding) for path in paths for encoding in ('utf-8', 'utf-16le'))


def contents(source, forbidden):
    data = source.read_bytes()
    if any(path in data for path in forbidden):
        raise ValueError(f'{source.name}: contains a build machine path')
    return data


def write(archive, top, entries, mtime, forbidden):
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
            data = contents(source, forbidden)
            tar.addfile(info(name, 0o755 if os.access(source, os.X_OK) else 0o644, len(data)), io.BytesIO(data))


def write_zip(archive, top, entries, mtime, forbidden):
    # Zip timestamps are local by default. Don't let the builder's zone or file modes into the archive.
    with zipfile.ZipFile(archive, 'x') as packed:
        for name, source in sorted(entries):
            entry = zipfile.ZipInfo(f'{top}/{name}', time.gmtime(mtime)[:6])
            packed.writestr(entry, contents(source, forbidden), zipfile.ZIP_DEFLATED, 9)


def sums(out):
    paths = [*out.glob('kova-*.tar.gz'), *out.glob('kova-*.zip')]
    lines = [f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n' for p in sorted(paths)]
    (out / 'SHA256SUMS').write_text(''.join(lines))


def checked_runtime(install):
    """Never ship or re-seal a cross kit with extra, changed or missing members."""
    _, commit = version.checkout(ROOT)
    runtime = install / 'kova-runtime'
    if (runtime / 'commit').read_text() != commit + '\n':
        raise ValueError(f'{install}: not built from the checked-out commit {commit}')
    if (runtime / 'snapshot/manifest').read_text() != verify_switch.runtime_manifest(runtime):
        raise ValueError(f'{install}: runtime differs from its manifest')
    kits.check_mobile(runtime, build_android.TARGETS, 'Android')
    for target in build_windows.TARGETS.values():
        for name in build_windows.INSTALL:
            member = runtime / target.runtime / f'libkova-{name}.a'
            if not member.is_file() or not member.stat().st_size:
                raise ValueError(f'missing Windows archive: {member}')
    return commit


def pack(platform, install, out):
    """Write the archive of `install`, built from the checked-out commit, whose time its entries carry."""
    commit = checked_runtime(install)
    runtime = install / 'kova-runtime'
    if platform == 'macos-arm64':
        kits.check_mobile(runtime, build_darwin.IOS, 'iOS')
    with tempfile.TemporaryDirectory(prefix='kova-release-') as scratch:
        entries = list(files(platform, install, Path(scratch)))
        windows = platform.startswith('windows-')
        suffix, writer = ('.zip', write_zip) if windows else ('.tar.gz', write)
        binary = install / ('kova.exe' if windows else 'kova')
        archive = out / f'kova-{platform}{suffix}'
        writer(archive, f'kova-{platform}', entries, commit_time(), build_paths(install.parent))
        installed = sum(path.stat().st_size for _, path in entries)
    packs = sum(path.stat().st_size for path in runtime.glob('std-*.pack'))
    print(f'{archive.name}: {archive.stat().st_size / 2**20:.1f} MiB, {len(entries)} files, '
          f'kova {binary.stat().st_size / 2**20:.1f} MiB, commit {commit}; '
          f'installed {installed} bytes including {packs} bytes of std packs and '
          f'{(runtime / "std-prefix.image").stat().st_size} bytes of std declarations')
    return archive


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('install', type=Path)
    p.add_argument('--out', type=Path, default=ROOT / 'dist')
    args = p.parse_args()
    host = host_target()
    if host not in PLATFORMS:
        p.error(f'no release archive for {host}')
    args.out.mkdir(parents=True, exist_ok=True)
    pack(host, args.install, args.out)
    sums(args.out)


if __name__ == '__main__':
    main()
