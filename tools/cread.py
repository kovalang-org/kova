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
    'macos-arm64': 'd22bbc044309ce475b969f230badc00917c15e586353e77ab21b1d82158c8e41',
    'linux-arm64': '5d3610ce47e2ede6dc8019db3e57ca726ffdc1eb4cb8899d34ac4eb1130a6b11',
    'linux-x86_64': 'b58ae8fc8168f5b2499c6f33992e7f9bc1452a5415fdd4c0c462a2f38fb0e5c3',
    'windows-arm64': '3cf737e2428c7e01aa3637dd3e0fa351101a8475dfdf5ae477bc0ece3ef8a4d7',
    'windows-x86_64': 'e67a9effc09c2c974a55d9849982c64d01b17b2d750aab95e18d030af508cd72',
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
