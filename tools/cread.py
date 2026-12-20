"""Verified host C dependencies for building the Kova compiler."""
import hashlib
import os
from pathlib import Path
import shlex
import sys

from bootstrap import seed

HEADER = '5277619042b82f1488ef37b1e6c0823176ccd4647420de8ed222cbb8bccdd04d'
LOCAL = ('linux-arm64', 'macos-arm64')
ARCHIVES = {
    'macos-arm64': '194fdaf5f8aee23f48f59e9b27b3cf81d3a70ed0ceb75270c0b4be41886866f9',
    'linux-arm64': 'a56b35e2870320101e44d9479f74523bd813a75bae67eece9c8f1d8c0f8b9ea4',
    'linux-x86_64': '166a66d29a941458283940fd3a2b031f4db3dc28ce89c876e24eef5e283c7885',
    'linux-x86_64-native': 'e619ceb8c3dc0f94c2f5f154b0814a371dc0ccc9bb3c3bdb11cf9af2c06b5026',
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


def reader_dirs(root, host, prefix):
    if host in LOCAL:
        # Ordinary arm64 builds still use the local prefix.
        return prefix / 'include', prefix / 'lib'
    directory = verified(root, host)
    return directory, directory


def driver(host, env, library):
    cc = env.get('CC', 'cc')
    # An earlier -L or -I can silently substitute an unverified reader.
    if host not in LOCAL and cc.split() != [cc]:
        raise SystemExit('C reader: set CC to a compiler executable without arguments')
    return cc + ' ' + shlex.quote(f'-L{library}')


def release_env(root, host):
    # No prefix, inherited flags or search paths from the bootstrap kit.
    pair = verified(root, host)
    return {'CC': driver(host, {}, pair), 'CPATH': str(pair)}


def compiler_env(root, host, prefix, env=None):
    include, library = reader_dirs(root, host, prefix)
    env = env or {}
    includes = str(include), env.get('CPATH')
    return {'CC': driver(host, env, library),
            'CPATH': os.pathsep.join(filter(None, includes))}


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
