#!/usr/bin/env python3
"""Compare std::zstd with libzstd 1.5.7: its reading on made and damaged inputs, and with --write what it writes, which
libzstd has to read.

    KOVA=/path/to/kova python3 tools/zstd_fuzz/fuzz.py [--count N] [--first SEED] [--jobs N] [--sanitize] [--write]

libzstd is downloaded once, checked against its digest and built in a cache outside the repository
($XDG_CACHE_HOME/kova/zstd-fuzz). An input is its seed, so a difference is run again by
`--first SEED --count 1`.
"""
import argparse
import hashlib
import os
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
VERSION = '1.5.7'
URL = f'https://github.com/facebook/zstd/releases/download/v{VERSION}/zstd-{VERSION}.tar.gz'
# Not `zstd`: a linker that finds the system's shared one would take that.
NAME = 'zstd_fuzzed'
SHA256 = 'eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3'


# Lines added to the decoder, each after every place of another one, of which there are as many as the number says.
# The first two tell `reference.c` what libzstd lets through and the format forbids. The others are for a code's odds
# cut short: libzstd counts the bits taken from the last four bytes modulo 32, so it reads some of them again.
CUT_SHORT = 'if (bitCount > 31) return ERROR(corruption_detected);\n'
ADDED = [
    ('decompress/zstd_decompress_block.c', 1, 'seq.offset = offset;\n',
     '{ extern void fuzz_offset(size_t); fuzz_offset(offset); }\n'),
    ('common/entropy_common.c', 1, '*tableLogPtr = tableLog;\n',
     '{ extern void fuzz_code_bits(unsigned); fuzz_code_bits(tableLog); }\n'),
    ('common/entropy_common.c', 1, 'bitCount -= (int)(8 * (iend - 7 - ip));\n', CUT_SHORT),
    ('common/entropy_common.c', 2, 'bitCount -= (int)(8 * (iend - 4 - ip));\n', CUT_SHORT),
]
# Of libzstd's Huffman decoders only the plain one with a symbol an entry checks that every stream ends with its last
# code: the fast loop doesn't look, and the one with two symbols an entry lets a last code be followed by one more.
FLAGS = ['-O3', '-fPIC', '-DZSTD_LEGACY_SUPPORT=0', '-DZSTD_DISABLE_ASM=1', '-DHUF_DISABLE_FAST_DECODE=1',
         '-DHUF_FORCE_DECOMPRESS_X1=1']


def libzstd(cache):
    """The directory with libzstd's headers, private ones too, and it as NAME, built without the legacy formats."""
    recipe = hashlib.sha256(repr((SHA256, ADDED, FLAGS, NAME)).encode()).hexdigest()[:12]
    kit = cache / f'zstd-{VERSION}-{recipe}'
    if kit.is_dir():
        return kit
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as work:
        work = Path(work)
        with urllib.request.urlopen(URL) as answer:
            archive = answer.read()
        if hashlib.sha256(archive).hexdigest() != SHA256:
            sys.exit(f'{URL} has another digest than the pinned one')
        (work / 'zstd.tar.gz').write_bytes(archive)
        with tarfile.open(work / 'zstd.tar.gz') as tar:
            tar.extractall(work, filter='data')
        lib = work / f'zstd-{VERSION}/lib'
        for name, places, after, line in ADDED:
            text = (lib / name).read_text()
            if text.count(after) != places:
                sys.exit(f'{name} has not {places} of {after.strip()!r}')
            (lib / name).write_text(text.replace(after, after + line))
        sources = [path for part in ('common', 'compress', 'decompress') for path in sorted((lib / part).glob('*.c'))]
        with ThreadPoolExecutor(4) as pool:
            list(pool.map(lambda path: subprocess.run(['cc', *FLAGS, f'-I{lib}', '-c', path, '-o', path.with_suffix('.o')], check=True), sources))
        subprocess.run(['ar', 'rcs', lib / f'lib{NAME}.a', *(path.with_suffix('.o') for path in sources)], check=True)
        try:
            lib.rename(kit)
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
    cache = Path(os.environ.get('XDG_CACHE_HOME', Path.home() / '.cache')) / 'kova/zstd-fuzz'
    kit = libzstd(cache)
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
            ran = subprocess.run([f'{out}/zstd_fuzz', str(first), str(count), *(['write'] if args.write else [])],
                                 capture_output=True, text=True)
            return ran.returncode, ran.stdout + ran.stderr
        failed = False
        with ThreadPoolExecutor(jobs) as pool:
            for code, text in pool.map(run, range(jobs)):
                print(text, end='', flush=True)
                if code < 0:
                    print(f'ended by signal {-code}', flush=True)
                failed |= code != 0
    sys.exit(failed)


if __name__ == '__main__':
    main()
