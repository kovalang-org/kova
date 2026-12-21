#!/usr/bin/env python3
"""Compare native products of two finished compilers using the caller's runtime and C tools."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
from bootstrap import seed  # noqa: E402
import seed_build  # noqa: E402


def inputs(work):
    compiler = work / 'compiler'
    shutil.copytree(ROOT / 'compiler', compiler, ignore=shutil.ignore_patterns('kova-out'))
    return seed_build.sources(compiler)


def cold(work):
    env = os.environ.copy()
    for key in ('HOME', 'TMPDIR', 'XDG_CACHE_HOME'):
        path = work / key.lower()
        path.mkdir(parents=True)
        env[key] = str(path)
    seed.compiler_deps(ROOT, env)
    return env


def qualify(work, native, candidate):
    source = inputs(work)
    for mode, flags in [('dev', []), ('release', ['--release'])]:
        hashes = []
        for name, producer in [('native', native), ('candidate', candidate)]:
            out = work / mode / name
            subprocess.run([producer, 'build', *flags, f'--out-dir={out}', 'compiler/cmd/kova'],
                           cwd=work, env=cold(out), check=True)
            seed.require(seed_build.sources(work / 'compiler') == source, 'changed compiler sources')
            hashes.append(seed.digest(out / 'kova'))
            print(f'{mode} {name}: {hashes[-1]}', flush=True)
        seed.require(hashes[0] == hashes[1], f'{mode} compiler product mismatch')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('native', type=Path)
    parser.add_argument('candidate', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        qualify(Path(tmp), args.native.absolute(), args.candidate.absolute())
