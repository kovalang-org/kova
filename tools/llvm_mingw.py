#!/usr/bin/env python3
"""The pinned llvm-mingw, whose headers the tests of Windows' own headers read.

  python3 tools/llvm_mingw.py     fetch it into the user's cache if it isn't there, and print the folder of its programs

It is a Clang with the headers and libraries of MinGW-w64 for each of Windows' processors, on the UCRT. `kova` ships none
of it and finds a user's own by `$CC` or on the `PATH` (`src/c_build/mingw.kova`); this release is the one that is tested.
Nothing of it is ever committed. It runs on x86-64 and arm64 Linux and Windows, and on a Mac.
"""

from pathlib import Path
import platform
import subprocess
import tempfile

import pinned

RELEASE = '20261215'  # Clang 23.1.8
URL = f'https://github.com/mstorsjo/llvm-mingw/releases/download/{RELEASE}/'
ARCHIVES = {
    ('Linux', 'x86_64'): ('ubuntu-22.04-x86_64', '7f4e94c4c3a22644d55d161c15c3c0cb4aae2373a83af87e460bb8c0af7058be'),
    ('Linux', 'aarch64'): ('ubuntu-22.04-aarch64', '8285046ceb5fb848bcdb8db2bdaef075725453b128ab339f8d4498140dd62eb5'),
    ('Windows', 'AMD64'): ('x86_64', '3a8a99a53ba23f48e8f9c41214e3170a97aeb1b0b7d9dd2eb4e2c514669a2797'),
    ('Windows', 'ARM64'): ('aarch64', '229e7ee3a76c1a8a1814691508bbd1671976262f7b63b9c260aeac3bad047bc6'),
    ('Darwin', 'arm64'): ('macos-universal', 'b4351e7d29b9b0a706802a29e9006b0c617e06608d8d781d521d463c783bf46c'),
}


def programs():
    """The folder of its programs, fetched on first use."""
    system, machine = platform.system(), platform.machine()
    if (system, machine) not in ARCHIVES:
        raise ValueError(f'no pinned llvm-mingw for {system} processor {machine}')
    host, digest = ARCHIVES[system, machine]
    name = f'llvm-mingw-{RELEASE}-ucrt-{host}'
    # Not by $XDG_CACHE_HOME: a test sets that to a cache of its own, and would fetch it at each run.
    cache = Path.home() / '.cache/kova/llvm-mingw'
    if not (cache / name).is_dir():
        file = f'{name}.{"zip" if system == "Windows" else "tar.xz"}'
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as scratch:
            archive = pinned.fetch(f'{URL}{file}', digest, Path(scratch) / 'archive')
            subprocess.run(['tar', '-xf', archive, '-C', scratch], check=True)
            try:
                (Path(scratch) / name).rename(cache / name)
            except OSError:  # another run was first
                if not (cache / name).is_dir():
                    raise
    return cache / name / 'bin'


if __name__ == '__main__':
    print(programs())
