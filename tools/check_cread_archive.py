#!/usr/bin/env python3
"""Check pinned C readers; --rebuild also checks the independent producer in two clean roots."""
import argparse
import filecmp
from pathlib import Path
import platform
import shutil
import subprocess

import cread

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / 'vendor/cread'


def rebuild(work, variant):
    copies = []
    for name in ('first', 'shifted-source'):
        source = shutil.copytree(VENDOR / 'source', work / name)
        shutil.copytree(ROOT / 'vendor/aro', source / 'vendor/aro')
        subprocess.run(['sh', 'build.sh', variant], cwd=source, check=True)
        copies.append(source)
    for name in ('binding.zig', 'libkova_cread.a', 'kova_cread.h'):
        if not filecmp.cmp(*(d / name for d in copies), shallow=False):
            raise SystemExit(f'C reader: {name} differs across source and cache paths in {work}')
    print('C reader builds are byte-identical across source and cache paths')
    return copies[0]


def probe(work, reader, *, cross=False):
    # A cross rebuild must link against the floor, but only the native check
    # runs the consumer. No Zig installation is needed for the latter.
    cc = ['zig', 'cc', '-target', 'aarch64-linux-gnu.2.34', '-mcpu=baseline'] if cross else ['cc']
    subprocess.run([*cc, '-I', reader, VENDOR / 'probe.c', reader / 'libkova_cread.a', '-lm', '-o', 'probe'],
                   cwd=work, check=True)
    if cross:
        return
    (work / 'unit.h').write_text('#include "nested.h"\n')
    (work / 'nested.h').write_text('#include <stddef.h>\nsize_t example_func(void);\n')
    subprocess.run(['./probe'], cwd=work, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scratch', type=Path)
    parser.add_argument('--rebuild', choices=cread.ARCHIVES)
    args = parser.parse_args()
    work = args.scratch.resolve() / 'cread'
    work.mkdir(parents=True)
    for variant in cread.ARCHIVES:
        reader = cread.verified(ROOT, variant)
        archive = (reader / 'libkova_cread.a').read_bytes()
        for header in (ROOT / 'vendor/aro/include').glob('*.h'):
            if header.read_bytes() not in archive:
                raise SystemExit(f'C reader: {header.name} not embedded in {variant}')
    native = {'x86_64': 'linux-x86_64', 'aarch64': 'linux-arm64'}.get(platform.machine())
    if platform.system() == 'Linux' and native:
        probe(work, cread.verified(ROOT, native))
    if args.rebuild:
        if platform.system() != 'Linux' or native != 'linux-x86_64':
            parser.error('rebuild on x86-64 Linux')
        built = rebuild(work, args.rebuild)
        probe(work, built, cross=args.rebuild == 'linux-arm64')
        for name in ('libkova_cread.a', 'kova_cread.h'):
            if not filecmp.cmp(built / name, VENDOR / args.rebuild / name, shallow=False):
                raise SystemExit(f'C reader: rebuilt {name} differs from the pin')


if __name__ == '__main__':
    main()
