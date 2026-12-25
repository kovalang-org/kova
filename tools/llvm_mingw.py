#!/usr/bin/env python3
"""The pinned llvm-mingw, whose headers the tests of Windows' own headers read.

  python3 tools/llvm_mingw.py     fetch it into the user's cache if it isn't there, and print the folder of its programs

It is a Clang with the headers and libraries of MinGW-w64 for each of Windows' processors, on the UCRT. `kova` ships none
of it and finds a user's own by `$CC` or on the `PATH` (`src/c_build/mingw.kova`); this release is the one that is tested.
Nothing of it is ever committed. It runs on x86-64 and arm64 Linux and on a Mac.
"""

import hashlib
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import urllib.request

RELEASE = '20261215'  # Clang 23.1.8
URL = f'https://github.com/mstorsjo/llvm-mingw/releases/download/{RELEASE}/'
ARCHIVES = {
    ('Linux', 'x86_64'): ('ubuntu-22.04-x86_64', '7f4e94c4c3a22644d55d161c15c3c0cb4aae2373a83af87e460bb8c0af7058be'),
    ('Linux', 'aarch64'): ('ubuntu-22.04-aarch64', '8285046ceb5fb848bcdb8db2bdaef075725453b128ab339f8d4498140dd62eb5'),
    ('Darwin', 'arm64'): ('macos-universal', 'b4351e7d29b9b0a706802a29e9006b0c617e06608d8d781d521d463c783bf46c'),
}


def programs():
    """The folder of its programs, fetched on first use."""
    host, digest = ARCHIVES[platform.system(), platform.machine()]
    name = f'llvm-mingw-{RELEASE}-ucrt-{host}'
    cache = Path(os.environ.get('XDG_CACHE_HOME') or Path.home() / '.cache') / 'kova/llvm-mingw'
    if not (cache / name).is_dir():
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as scratch:
            archive = Path(scratch) / 'archive'
            with urllib.request.urlopen(f'{URL}{name}.tar.xz', timeout=60) as answer:
                archive.write_bytes(answer.read())
            if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
                raise SystemExit(f'llvm-mingw: wrong SHA-256 for {URL}{name}.tar.xz')
            subprocess.run(['tar', '-xf', archive, '-C', scratch], check=True)
            try:
                (Path(scratch) / name).rename(cache / name)
            except OSError:  # another run was first
                if not (cache / name).is_dir():
                    raise
    return cache / name / 'bin'


if __name__ == '__main__':
    print(programs())
