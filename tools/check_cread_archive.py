#!/usr/bin/env python3
"""Compare the installed C reader against a build with shifted source and cache paths."""

import filecmp
from pathlib import Path
import shutil
import subprocess
import sys


def main(scratch):
    root = Path(__file__).resolve().parents[1]
    shifted = scratch / 'shifted-checkout'
    shifted.mkdir()
    for name in ('build.zig', 'build.zig.zon', 'build_runtime.zig'):
        shutil.copy2(root / name, shifted / name)
    for name in ('docs', 'lib', 'src', 'tools', 'vendor'):
        shutil.copytree(root / name, shifted / name)

    archives = []
    for source, cache, install in ((root, root / '.zig-cache', scratch / 'original-install'),
                                   (shifted, scratch / 'shifted-cache', scratch / 'shifted-install')):
        subprocess.run(['zig', 'build', 'c-reader', '-j3', '--cache-dir', str(cache),
                        '--prefix', str(install)], cwd=source, check=True)
        archives.append(install / 'lib/libkova_cread.a')
    if not filecmp.cmp(*archives, shallow=False):
        raise SystemExit(f'C reader archives differ: {archives[0]} and {archives[1]}')
    print('C reader archives are byte-identical across checkout and cache paths')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
