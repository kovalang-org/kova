"""Verified host C dependencies for building the Kova compiler."""
import hashlib
import os
from pathlib import Path
import shlex
import shutil
import sys

from bootstrap import seed

HEADER = '5277619042b82f1488ef37b1e6c0823176ccd4647420de8ed222cbb8bccdd04d'
ARCHIVES = {
    'macos-arm64': 'f168b0e52eadccd8ba9ed9070e132a35cb48774a4d3a01ddfb31eaaaafb52de7',
    'linux-arm64': '1d57dc6952a4d40de3025d724ae03a301d80f5a914a33aeb6915fd1840e46b38',
    'linux-x86_64': 'fecb2e591d8bf10b3dfa93e6bb331f9092b9a74fe109d923fe202e97b13a7e69',
    'windows-arm64': '68632231cf6656b72b42416daf532ae2d87f134866000ebd76e005aa06221d9d',
    'windows-x86_64': 'fbb85e5cd0efa800c3cb6a2f94f535f862722bd140f9d5ada4e9ded536404725',
}


def verified(root, variant):
    directory = root / 'vendor/cread' / variant
    for name, expected in [('kova_cread.h', HEADER), ('libkova_cread.a', ARCHIVES[variant])]:
        path = directory / name
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise SystemExit(f'C reader: missing or wrong SHA-256 for {path}; restore the pinned header and archive')
    # -lkova_cread prefers a shared library in the same directory.
    for name in ('libkova_cread.so', 'libkova_cread.dylib', 'libkova_cread.tbd'):
        if (directory / name).exists():
            raise SystemExit(f'C reader: remove {name} shadowing the pinned archive in {directory}')
    return directory


def driver(env, library):
    cc = env.get('CC', 'cc')
    # An earlier -L or -I can silently substitute an unverified reader.
    if cc.split() != [cc]:
        raise SystemExit('C reader: set CC to a compiler executable without arguments')
    return cc + ' ' + shlex.quote(f'-L{library}')


def release_env(root, host):
    # No prefix, inherited flags or search paths from the bootstrap kit.
    pair = verified(root, host)
    return {'CC': driver({}, pair), 'CPATH': str(pair)}


def compiler_env(root, host, prefix=None, env=None):
    """The pinned reader with the caller's C compiler and search path. `prefix`, an install, is not read: no install
    carries a reader."""
    reader = verified(root, host)
    env = env or {}
    # Match the development driver's preference without lowering the pinned archive's priority.
    if host == 'linux-x86_64' and 'CC' not in env and shutil.which('clang', path=env.get('PATH')):
        env = env | {'CC': 'clang'}
    return {'CC': driver(env, reader),
            'CPATH': os.pathsep.join(filter(None, (str(reader), env.get('CPATH'))))}


def tool_env(env):
    """Link development tools only, not the programs they compile or record."""
    if sys.platform != 'linux':
        return env
    ld = seed.linker(os.environ.get('PATH'))
    if not ld:
        return env
    if ld.name == 'ld':
        return dict(env, PATH=f'{ld.parent}{os.pathsep}{os.environ.get("PATH", "")}')
    return dict(env, CC=env.get('CC', 'cc') + ' -fuse-ld=lld')


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('variant', choices=ARCHIVES)
    print(verified(Path(__file__).resolve().parents[1], parser.parse_args().variant))
