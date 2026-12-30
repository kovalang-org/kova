#!/usr/bin/env python3
"""Verify and run a bootstrap seed, or build a release from it, without its build tree."""
import argparse
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile


ASSETS = Path('bin/kova-runtime')
MUSL = ASSETS / 'x86_64-linux-musl'
RUNTIMES = {'x86_64': MUSL, 'aarch64': ASSETS / 'aarch64-linux-musl', 'arm64': ASSETS / 'aarch64-macos'}
SYSTEM = {'PATH': '/usr/bin', 'LC_ALL': 'C'}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def host(*, minimum=(2, 34)):
    system = platform.system(), platform.machine()
    if system == ('Darwin', 'arm64'):
        return {'os': system[0], 'arch': system[1], 'macos': platform.mac_ver()[0]}
    require(system in (('Linux', 'x86_64'), ('Linux', 'aarch64')), f'unsupported seed host: {system}')
    libc = os.confstr('CS_GNU_LIBC_VERSION')
    require(libc and libc.startswith('glibc ') and tuple(map(int, libc.split()[1].split('.'))) >= minimum,
            f'seed requires glibc >= {minimum[0]}.{minimum[1]}, found {libc}')
    return {'os': system[0], 'arch': system[1], 'libc': libc}


@cache
def report_fallback(name):
    print(f'compiler tools: {name} unavailable; using the system linker', file=sys.stderr)


def linker(search=SYSTEM['PATH']):
    directory = os.environ.get('KOVA_TOOL_LINKER_DIR')
    if directory:
        ld = Path(directory).absolute() / 'ld'
        if ld.is_file() and os.access(ld, os.X_OK):
            return ld
        report_fallback(ld)
    elif found := shutil.which('ld.lld', path=search):
        return Path(found).absolute()
    else:
        report_fallback('ld.lld')
    return None


def tools():
    if sys.platform == 'darwin':
        names = ['cc', 'ld']
    else:
        names = ['cc', 'as']
        if shutil.which('ld.lld', path=SYSTEM['PATH']):
            names.append('ld.lld')
    return {name: subprocess.check_output([name, '-v' if name == 'ld' else '--version'], env=SYSTEM,
                                          stderr=subprocess.STDOUT, text=True).splitlines()[0]
            for name in names}


def inventory(root):
    files = {}
    for path in sorted(root.rglob('*')):
        name = str(path.relative_to(root))
        require(not path.is_symlink(), f'unexpected seed symlink: {name}')
        if not path.is_dir() and name != 'manifest.json':
            require(path.is_file(), f'not a regular file: {name}')
            files[name] = [digest(path), path.stat().st_mode & 0o777]
    return files


def runtime_id(root, arch='x86_64'):
    # The static linker falls back to reading archives when even one input is newer.
    directory = root / RUNTIMES[arch]
    inputs = [p for p in directory.iterdir() if p.suffix in ('.a', '.o')]
    for index in directory.glob('*.idx'):
        stamp = index.stat()
        for path in inputs:
            data = path.stat()
            require(data.st_mtime_ns <= stamp.st_mtime_ns and data.st_ctime_ns <= stamp.st_ctime_ns,
                    f'stale {index.name}: {path.name} newer; capture again')
    with (directory / 'runtime-dev.idx').open('rb') as f:
        header = f.read(40)
    require(len(header) == 40 and header.startswith(b'KOVARIX\x03'), 'invalid runtime-dev.idx')
    return header[8:].hex()


def verify(root, pin):
    root = root.resolve(strict=True)
    require(':' not in str(root), 'seed path cannot contain a search path separator')
    path = root / 'manifest.json'
    require(not path.is_symlink() and digest(path) == pin, 'seed manifest digest mismatch')
    manifest = json.loads(path.read_text())
    # A seed pins the ABI it needs, not the SDK that produced it.
    expected_host = manifest['host']
    if 'minimum_glibc' in expected_host:
        current = host(minimum=tuple(map(int, expected_host['minimum_glibc'].split('.'))))
        require(current['os'] == 'Linux' and current['arch'] == expected_host['arch'],
                f'wrong seed host: expected {expected_host}')
    else:
        current = host()
        require(current['os'] == 'Darwin' and current['arch'] == expected_host['arch'] and
                tuple(map(int, current['macos'].split('.'))) >= tuple(map(int, expected_host['minimum_macos'].split('.'))),
                f'wrong seed host: expected {expected_host}')
    files = inventory(root)
    expected = manifest['files']
    for name in files.keys() | expected.keys():
        require(files.get(name) == expected.get(name), f'missing, unexpected or changed seed file: {name}')
    require(runtime_id(root, manifest['host']['arch']) == manifest['runtime_id'], 'runtime identity mismatch')
    return manifest


def environment(root, pin, work):
    # The compiler has no Git dependency, and nothing may fetch one.
    root = root.resolve(strict=True)
    manifest = verify(root, pin)
    # Use the usual Linux development linker; GCC looks for ld on PATH.
    system = SYSTEM.copy()
    if manifest['host']['os'] == 'Linux':
        if ld := linker():
            (work / 'ld').symlink_to(ld)
    if manifest['host']['arch'] != 'x86_64':
        system['ZERO_AR_DATE'] = '1'
    kit = root / 'kit'
    # CC splits on spaces. Use the temporary directory even if the seed path contains spaces.
    (work / 'kit').symlink_to(kit)
    return dict(system, PATH=f'{work}:/usr/bin', HOME=str(work), TMPDIR=str(work),
                CC=f'cc -L{work}/kit/lib', CPATH=f'{kit}/include',
                LIBRARY_PATH=f'{kit}/lib',
                KOVA=str(root / 'bin/kova'), KOVA_SELFHOST_RUNTIME_BIN=str(root / 'bin'),
                KOVA_SELFHOST_RUNTIME_ID=manifest['runtime_id'],
                KOVA_SELFHOST_STD_PREFIX=str(root / ASSETS / 'std-prefix.image'),
                KOVA_SELFHOST_STD_SOURCE=str(root / 'lib/std'), GIT_ALLOW_PROTOCOL='none')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    shadow = commands.add_parser('shadow-release', help='check a release build from the public Linux seed')
    shadow.add_argument('source', help='full Git commit ID')
    shadow.add_argument('proof', type=Path, help='new output directory')
    install = commands.add_parser('install-release', help='materialize a checked Linux build with cross assets')
    install.add_argument('proof', type=Path)
    install.add_argument('release_sha256', help='digest printed by shadow-release')
    install.add_argument('darwin', type=Path, help='verified SDK transfer directory')
    install.add_argument('darwin_sha256', help='manifest digest from the macOS build job')
    install.add_argument('kits', type=Path, help='Linux release kits tarball')
    install.add_argument('kits_sha256', help='digest from the Linux kits build job')
    install.add_argument('dest', type=Path, help='new directory for kova and kova-runtime')
    run = commands.add_parser('run')
    run.add_argument('seed', type=Path)
    run.add_argument('sha256')
    run.add_argument('args', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command in ('shadow-release', 'install-release'):
        tools_dir = Path(__file__).resolve().parents[1]
        sys.path[:0] = [str(tools_dir), str(tools_dir / 'gate')]
        from bootstrap import release_seed
        if args.command == 'install-release':
            release_seed.install(args.proof.resolve(), args.release_sha256, (args.darwin, args.darwin_sha256),
                                 args.dest.absolute(), kits=(args.kits, args.kits_sha256))
            return 0
        print(release_seed.shadow(args.source, args.proof.resolve()))
        return 0
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
        env = environment(args.seed, args.sha256, Path(tmp))
        return subprocess.call([env['KOVA'], *args.args], env=env)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'seed: {error}')
