#!/usr/bin/env python3
"""Compare std::gzip, std::zlib and std::raw_deflate with madler/zlib 1.3.1: their reading on made and damaged inputs, and
with --write what they write, which zlib has to read.

    KOVA=/path/to/kova python3 tools/gzip_fuzz/fuzz.py [--count N] [--first SEED] [--jobs N] [--sanitize] [--write]

zlib is downloaded once, checked against its digest and built in a cache outside the repository
($XDG_CACHE_HOME/kova/gzip-fuzz). An input is its seed, whose remainder by 3
picks the format, so a difference is run again by `--first SEED --count 1`.
"""
import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
VERSION = '1.3.1'
URL = f'https://github.com/madler/zlib/releases/download/v{VERSION}/zlib-{VERSION}.tar.gz'
SHA256 = '9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23'


def zlib(cache):
    """The directory with zlib.h, zconf.h and libz.a alone, so nothing else can be linked."""
    kit = cache / f'zlib-{VERSION}-kit'
    if kit.is_dir():
        return kit
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as work:
        work = Path(work)
        with urllib.request.urlopen(URL) as answer:
            archive = answer.read()
        if hashlib.sha256(archive).hexdigest() != SHA256:
            sys.exit(f'{URL} has another digest than the pinned one')
        (work / 'zlib.tar.gz').write_bytes(archive)
        with tarfile.open(work / 'zlib.tar.gz') as tar:
            tar.extractall(work, filter='data')
        source = work / f'zlib-{VERSION}'
        env = os.environ | {'CFLAGS': '-O3 -fPIC'}
        subprocess.run(['./configure', '--static'], cwd=source, env=env, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(['make', '-j4', 'libz.a'], cwd=source, check=True, stdout=subprocess.DEVNULL)
        made = work / 'kit'
        made.mkdir()
        for name in ('zlib.h', 'zconf.h', 'libz.a'):
            shutil.copy(source / name, made)
        try:
            made.rename(kit)
        except OSError:
            if not kit.is_dir():
                raise
    return kit


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--count', type=int, default=200_000)
    parser.add_argument('--first', type=int, default=1)
    parser.add_argument('--jobs', type=int, default=max(1, (os.cpu_count() or 2) // 2))
    parser.add_argument('--sanitize', action='store_true')
    parser.add_argument('--write', action='store_true')
    args = parser.parse_args()
    cache = Path(os.environ.get('XDG_CACHE_HOME', Path.home() / '.cache')) / 'kova/gzip-fuzz'
    kit = zlib(cache)
    env = dict(os.environ)
    for name in ('CPATH', 'LIBRARY_PATH'):
        env[name] = ':'.join(filter(None, (str(kit), env.get(name))))
    with tempfile.TemporaryDirectory(dir=cache) as out:
        mode = ['--sanitize'] if args.sanitize else ['--release']
        subprocess.run([env.get('KOVA', 'kova'), 'build', *mode, f'--out-dir={out}', str(HERE)], env=env, check=True)
        jobs = min(args.jobs, args.count)
        share = -(-args.count // jobs)
        def run(job):
            first = args.first + job * share
            count = min(share, args.first + args.count - first)
            if count <= 0:
                return 0, ''
            ran = subprocess.run([f'{out}/gzip_fuzz', str(first), str(count), *(['write'] if args.write else [])], capture_output=True, text=True)
            return ran.returncode, ran.stdout + ran.stderr
        failed = False
        with ThreadPoolExecutor(jobs) as pool:
            for code, text in pool.map(run, range(jobs)):
                print(text, end='', flush=True)
                failed |= code != 0
    sys.exit(failed)


if __name__ == '__main__':
    main()
