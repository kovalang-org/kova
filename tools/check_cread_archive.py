#!/usr/bin/env python3
"""Check pinned C readers; --rebuild also checks the independent producer in two clean roots."""
import argparse
import filecmp
from pathlib import Path
import platform
import shutil
import struct
import subprocess

import cread
from macos_target import MACOS_MIN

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


def check_macos(archive):
    # Checking the executable alone misses a newer deployment target in an object.
    members = subprocess.check_output(['ar', 't', archive], text=True).splitlines()
    if members[:1] == ['__.SYMDEF']:  # Some archivers hide the index.
        members.pop(0)
    if sorted(members) != ['compiler_rt.o', 'kova_cread_zcu.o']:
        raise SystemExit(f'{archive}: unexpected members {members}')
    major, minor = map(int, MACOS_MIN.split('.'))
    for name in members:
        obj = subprocess.check_output(['ar', 'p', archive, name])
        magic, cpu, subtype, kind, count = struct.unpack_from('<5I', obj)
        if (magic, cpu, subtype, kind) != (0xfeedfacf, 0x100000c, 0, 1):
            raise SystemExit(f'{archive}({name}): expected a thin arm64 Mach-O object')
        versions = []
        offset = 32
        for _ in range(count):
            cmd, size = struct.unpack_from('<II', obj, offset)
            if cmd == 0x32:  # LC_BUILD_VERSION: platform, minimum OS
                versions.append(struct.unpack_from('<II', obj, offset + 8))
            offset += size
        if versions != [(1, major << 16 | minor << 8)]:
            raise SystemExit(f'{archive}({name}): expected one macOS {MACOS_MIN} build version, got {versions}')


def probe(work, reader, *, cross=None):
    # A cross rebuild must link against the floor, but only the native check
    # runs the consumer. No Zig installation is needed for the latter.
    cc = ['cc']
    if cross:
        cc = ['zig', 'cc', '-target', cross, '-mcpu=baseline']
    elif platform.system() == 'Darwin':
        cc.append(f'-mmacosx-version-min={MACOS_MIN}')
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
    check_macos(VENDOR / 'macos-arm64/libkova_cread.a')
    native = {('Linux', 'x86_64'): 'linux-x86_64', ('Linux', 'aarch64'): 'linux-arm64',
              ('Darwin', 'arm64'): 'macos-arm64'}.get((platform.system(), platform.machine()))
    if native:
        probe(work, cread.verified(ROOT, native))
    if args.rebuild:
        if native != 'linux-x86_64':
            parser.error('rebuild on x86-64 Linux')
        built = rebuild(work, args.rebuild)
        cross = {'linux-arm64': 'aarch64-linux-gnu.2.34', 'macos-arm64': f'aarch64-macos.{MACOS_MIN}'}
        probe(work, built, cross=cross.get(args.rebuild))
        for name in ('libkova_cread.a', 'kova_cread.h'):
            if not filecmp.cmp(built / name, VENDOR / args.rebuild / name, shallow=False):
                raise SystemExit(f'C reader: rebuilt {name} differs from the pin')


if __name__ == '__main__':
    main()
