#!/usr/bin/env python3
"""Link one C program statically against the pinned x86-64 musl kit with Clang: static_musl.py SOURCE.c OUT"""

from pathlib import Path
import subprocess as sp
import sys
from tempfile import TemporaryDirectory

if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import common  # noqa: F401  (finds tools/)
from std_c_names import linux_compilers

TARGET = 'x86_64-linux-musl'


def build(source, exe):
    with TemporaryDirectory(prefix='static-musl-') as tmp:
        cc = linux_compilers(tmp)[TARGET]
        kit = Path(tmp) / TARGET
        obj = Path(tmp) / 'program.o'
        sp.run([*cc, '-march=x86-64', '-O2', '-Wall', '-Wextra', '-Werror', '-fno-pie', '-c', source,
                '-o', obj], check=True)
        libraries = [kit / name for name in ('libc.a', 'libzigc.a', 'libcompiler_rt.a')]
        sp.run(['clang', '--no-default-config', '-static', '-nostdlib', '-s', '-Wl,--gc-sections', kit / 'crt1.o', obj,
                '-Wl,--start-group', *libraries, '-Wl,--end-group', '-o', exe], check=True)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    build(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
