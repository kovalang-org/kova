#!/usr/bin/env python3
"""Rebuild the native kstash archive and header. See vendor/kstash/VENDOR.md."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

import kova_at
from target_cases import host_target

KOVA = 'ce9c5c617971f6a72c80fd142c332c80df244f37'
VENDOR = Path(__file__).resolve().parents[1] / 'vendor/kstash'


def main():
    target = host_target()
    if target not in ('linux-x86_64', 'linux-arm64', 'macos-arm64'):
        raise SystemExit(f'no kstash archive for {target}')
    prefix = kova_at.install(KOVA, 'ReleaseFast')
    with tempfile.TemporaryDirectory() as tmp:
        root = shutil.copytree(VENDOR / 'source', Path(tmp) / 'kstash')
        (root / '.kova').symlink_to(prefix)
        env = dict(os.environ, XDG_CACHE_HOME=tmp)
        env.pop('KOVA', None)  # tools/kova must use the pinned installation
        subprocess.run(['tools/kova', 'build', '--release'], cwd=root, env=env, check=True)
        release = root / 'kova-out/release'
        # Kova packs one joined object with the system ar, which can record the
        # current uid, gid and time. Repack that object with Zig's deterministic ar.
        archive = 'libkstash.a'
        subprocess.run(['zig', 'ar', 'x', release / archive], cwd=tmp, check=True)
        subprocess.run(['zig', 'ar', 'rcsD', archive, 'kstash-all.o'], cwd=tmp, check=True)
        dest = VENDOR / target
        dest.mkdir(exist_ok=True)
        for src in (Path(tmp) / archive, release / 'kstash.h'):
            shutil.copyfile(src, dest / src.name)
            print(f'{hashlib.sha256(src.read_bytes()).hexdigest()}  {target}/{src.name}')


if __name__ == '__main__':
    main()
