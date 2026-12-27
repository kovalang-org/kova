"""Verified host C dependencies for building the Kova compiler."""
import hashlib
import os
from pathlib import Path
import shlex
import sys

from bootstrap import seed

HEADER = '5277619042b82f1488ef37b1e6c0823176ccd4647420de8ed222cbb8bccdd04d'
ARCHIVES = {
    'macos-arm64': '3d63d1946baf8d67c90ec7600aa615d57fcbaa30cbad7e00dcdfd58719705ee4',
    'linux-arm64': 'db227739ce771d7f01ec5f7da606ec21e9ccac8e4c42367f07ea233c5be94c94',
    'linux-x86_64': 'fa5a248b398f20c7a325f81cb1ca3b2d84ec93bf7d05722d66b6ea27d9c5a527',
    'windows-arm64': 'fa33487412f0776ae10034af8434913574b0ccb6ac6ffcc8c3a75b58cb5a0f80',
    'windows-x86_64': '4d020f72dea253a1827b66859ce8314cd358f2d62edb392505932d7d08212c1b',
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
