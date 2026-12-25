#!/usr/bin/env python3
"""Time compression codecs on one set of inputs. README.md says how to run it and what it measures.

  bench.py setup                fetch and build the codecs, fetch the inputs, make the compressed streams
  bench.py run [choices]        measure what has no saved row yet, then print the tables of the chosen rows
  bench.py table [choices]      print the tables from the saved rows
"""

import argparse
from collections import defaultdict
import fcntl
import hashlib
import inspect
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from typing import NamedTuple
import urllib.request
import zipfile
import zlib

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from common import counts, perf, table  # noqa: E402

CACHE = Path(os.environ.get('KOVA_COMPRESSION_CACHE') or Path.home() / '.cache/kova-compression')
ROWS = CACHE / 'rows.jsonl'
EVENTS = ('cycles:u', 'instructions:u', 'branch-misses:u')
MIB = 1 << 20
MAC = sys.platform == 'darwin'
X86 = platform.machine() == 'x86_64'


# What is fetched: name, URL, SHA-256.

GITHUB = 'https://github.com/{}/archive/{}.tar.gz'
SOURCES = {
    'libdeflate': (GITHUB.format('ebiggers/libdeflate', 'd168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3'),  # v1.27
                   '5d52e373bf241e36d3bdbd729ac449d0d8a594d52237ad5247462a895780cc29'),
    'isa-l': (GITHUB.format('intel/isa-l', '7c3479e0a9dac17f448603ec1ad64c7c625f530c'),  # v2.32.1
              '591b0d3e6a679286493fd01eaae7d6de922cbdcf6c02d4ebe6f1a8ef53600f6f'),
    'zlib-ng': (GITHUB.format('zlib-ng/zlib-ng', '12731092979c6d07f42da27da673a9f6c7b13586'),  # 2.3.3
                'a0d2a5d122c84b56a793a1553a9c3327fb2eb7469bf7a86b79e3c7be5d92e8d6'),
    'zlib-rs': (GITHUB.format('trifectatechfoundation/zlib-rs', 'ead6f425b038de4a274cc51efafa9a968c5cc6cd'),  # v0.6.10
                '768f66ec291fae0e8a06474f83acb02c772e54927d73da15e22deb8637bc074d'),
    'zlib': (GITHUB.format('madler/zlib', '51b7f2abdade71cd9bb0e7a373ef2610ec6f9daf'),  # v1.3.1
             'd9e270d46252734aa49770fbc544125391617956266f220bd63216c834f3a522'),
    'zstd': (GITHUB.format('facebook/zstd', 'f8745da6ff1ad1e7bab384bd1f9d742439278e99'),  # v1.5.7
             '4b0bd1f0cfb25e61b9103c35f27395530ff5b4c0d2513a00fd745849e85ea52c'),
    # ISA-L's assembler.
    'nasm': ('https://www.nasm.us/pub/nasm/releasebuilds/3.02/nasm-3.02.tar.xz',
             '87336eba53b4acfe917424ab5d500d2b0054d9f5148d35c2273ccf2cfb712f0d'),
}
SILESIA = ('https://raw.githubusercontent.com/MiloszKrajewski/SilesiaCorpus/'
           '3f3fa2cdbbb3795c903b74e774acb309e1360337/{}.zip')
CORPUS = {
    'dickens': 'b0fcae3adb0334b5b3b73b1d1d06edfc5839c0bb7561255e0c490ab4682b46cc',
    'mozilla': '3abdbd504073eda475f5d3d3ee7a69460db465065c329c73dd37ba3a082b8088',
    'mr': 'bfb3e0735c7d275d22b3bc5d142e3f5431aacb7d3f7d329c6c9fe51dc1dfea2e',
    'nci': '2982cb2a3fd9360735c74997b2e60f63b2f0a6a3941167cb0021f45dc0225a02',
    'ooffice': '909880ebf9fc5702036b921935345450c43f9e352a6acb32100babafcf8f1d30',
    'osdb': 'a1955a73be3ef1b1b14ab73c75e45e2c5c013c9bbbcaec277e58a94f732eeb1b',
    'reymont': '691069ebbcf881d2e5177c0ff81711008209e6bd824e07a90e703451fb96d9c2',
    'samba': '285c06096c0e24b71e28705f489932482b23d823b306dddc1cd8d0a8145121a1',
    'sao': 'eeb657d7511dbdff833853157249506b61cde55a3223f2013e88cbbdb934c36f',
    'webster': '6495af470253ced7d60e616a2b2f2f2841a88ea55bfd23cf0f1d46daa808f937',
    'x-ray': 'f3d111158444a6cb42e7e60a46582755083c58f1657a55613f0edd64c5626ec6',
    'xml': 'feeac237babe74e77ca1b7cd72d651ab0a722218ee3d2c07d519625b1a60fe50',
}
FILES = {
    'access.gz': ('https://ita.ee.lbl.gov/traces/NASA_access_log_Jul95.gz',
                  '199109ed0f273e095da6ccd5fc9dc4cd8bb58daa06d62135e62090fea9d27488'),
    'sshd.tar.gz': ('https://zenodo.org/records/8196385/files/SSH.tar.gz',
                    '296610a35773f58b7c295e5407fc5ccdf48beb3c544fc14a6309addf904a2712'),
    'events.gz': ('https://data.gharchive.org/2015-01-01-15.json.gz',
                  'dc50a9e7cf6fd56cfbb7fa11381a6bcf3657a1e279131b66888ebbfb58652e76'),
    'html.tar.bz2': ('https://www.python.org/ftp/python/doc/3.13.0/python-3.13.0-docs-html.tar.bz2',
                     '057b7a993102fccca3481be413d69d3a4812c35d6daf3381146dc6119007abac'),
} | {f'{name}.zip': (SILESIA.format(name), digest) for name, digest in CORPUS.items()}


# The codecs. One that picks its code by the processor has two builds: as shipped, and `-base`, held to
# baseline x86-64. On arm64 the `-base` builds serve only to make the streams.

class Codec(NamedTuple):
    formats: tuple  # what it decodes, `raw` being deflate without gzip's header and checksum; it encodes the first
    driver: str
    levels: tuple
    streams: bool = True


GZIP, ZSTD = ('gzip', 'raw'), ('zstd',)


CODECS = {
    'libdeflate': Codec(GZIP, 'libdeflate', (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12), streams=False),
    'isa-l': Codec(GZIP, 'isa-l', (0, 1, 2, 3)),
    'zlib-ng': Codec(GZIP, 'zlib', (1, 2, 3, 4, 6, 9)),
    'zlib-rs': Codec(GZIP, 'zlib', (1, 2, 3, 4, 6, 9)),
    'zlib': Codec(GZIP, 'zlib', (1, 3, 6, 9)),
    'zstd': Codec(ZSTD, 'zstd', (1, 3, 9, 19)),
}
CODECS |= {f'{name}-base': codec for name, codec in CODECS.items() if name != 'zlib'}
MEASURED = [name for name in CODECS if X86 or not name.endswith('-base')]
# Every decoder gets these streams. They come from `-base` builds, so they are the same on every machine,
# but for the byte of zlib's header that names the system.
DEFLATERS = (('zlib', 1), ('zlib', 6), ('isa-l-base', 1), ('libdeflate-base', 12))
ENCODERS = {'raw': DEFLATERS,  # gzip's, less the header and checksum
            'gzip': DEFLATERS,
            'zstd': (('zstd-base', 1), ('zstd-base', 3), ('zstd-base', 9), ('zstd-base', 19))}


def sh(*command, cwd=None, **env):
    done = subprocess.run([str(x) for x in command], cwd=cwd, env=os.environ | env, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True)
    if done.returncode:
        sys.exit(f'{" ".join(map(str, command))}\nfailed in {cwd or "."}:\n{done.stdout[-4000:]}')
    return done.stdout


def fetch(name, url, digest):
    path = CACHE / 'downloads' / name
    if not path.exists():
        print('fetch', url, file=sys.stderr)
        path.parent.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(url, timeout=60) as response:
            data = response.read()
        got = hashlib.sha256(data).hexdigest()
        if got != digest:
            sys.exit(f'{url}: SHA-256 is {got}, not {digest}')
        part = path.with_name(f'{name}.part')
        part.write_bytes(data)
        part.rename(path)
    return path


# Building. Each library is compiled in its own directory by its own rules, or by one `gcc -O3` where those say no more.

def source(name, build):
    """A fresh tree of the source, for a build that writes into it."""
    url, digest = SOURCES[name]
    archive = fetch(name + url[url.rindex('.tar'):], url, digest)
    shutil.rmtree(build, ignore_errors=True)
    build.mkdir(parents=True)
    sh('tar', 'xf', archive, '-C', build, '--strip-components=1')
    return build


def nasm():
    tool = CACHE / 'build/nasm/nasm'
    if not tool.exists():
        tree = source('nasm', tool.parent)
        sh('./configure', cwd=tree)
        sh('make', '-j4', 'nasm', cwd=tree)
    return tool


def objects(tree, *patterns, skip=(), flags=()):
    files = [str(f.relative_to(tree)) for p in patterns for f in sorted(tree.glob(p))
             if str(f.relative_to(tree)) not in skip]
    sh('gcc', '-O3', '-c', *flags, *files, cwd=tree)
    sh('ar', 'rcs', 'codec.a', *(Path(f).stem + '.o' for f in files), cwd=tree)
    return tree / 'codec.a'


def build_library(name, base, tree):
    """The library, and the directory of its header."""
    if name == 'libdeflate':
        skip = ['lib/x86/cpu_features.c'] if base else []
        return objects(tree, 'lib/*.c', 'lib/x86/*.c' if X86 else 'lib/arm/*.c', skip=skip), tree
    if name == 'isa-l':
        # On a Mac the processor is `arm64`, which its makefile doesn't know and would give the portable C.
        kind = ['arch=noarch'] if base else [f'AS={nasm()}'] if X86 else ['host_cpu=aarch64', 'arch=aarch64']
        sh('make', '-j4', '-f', 'Makefile.unx', 'units=crc igzip', 'DEFINES=-O3', *kind, 'lib', cwd=tree)
        return tree / 'bin/isa-l.a', tree / 'include'
    if name == 'zlib-ng':
        sh('cmake', '-S', '.', '-B', 'out', '-DCMAKE_BUILD_TYPE=Release', '-DCMAKE_C_COMPILER=gcc',
           '-DCMAKE_C_FLAGS_RELEASE=-O3 -DNDEBUG', '-DBUILD_SHARED_LIBS=OFF', '-DBUILD_TESTING=OFF', '-DZLIB_COMPAT=ON',
           f'-DWITH_RUNTIME_CPU_DETECTION={"OFF" if base else "ON"}', cwd=tree)
        sh('cmake', '--build', 'out', '-j4', cwd=tree)
        return tree / 'out/libz.a', tree / 'out'
    if name == 'zlib-rs':
        # Without `std` it can't ask the processor, and uses none but the baseline's instructions.
        kind = ['--no-default-features', '--features=c-allocator'] if base else []
        crate = tree / 'libz-rs-sys-cdylib'
        sh('cargo', 'build', '--release', '--locked', *kind, '--target-dir=out', cwd=crate,
           CARGO_PROFILE_RELEASE_LTO='fat', CARGO_PROFILE_RELEASE_CODEGEN_UNITS='1', RUSTFLAGS='')
        return crate / 'out/release/libz_rs.a', crate / 'include'
    if name == 'zlib':
        return objects(tree, '*.c', skip=['gzclose.c', 'gzlib.c', 'gzread.c', 'gzwrite.c']), tree
    # Its BMI2 code is chosen at run time, its assembly included.
    return objects(tree, 'lib/common/*.c', 'lib/compress/*.c', 'lib/decompress/*.c', 'lib/decompress/*.S',
                   flags=[f'-DDYNAMIC_BMI2={0 if base else 1}']), tree / 'lib'


def driver(codec):
    """The codec's driver program, built again when a driver, a version or the way to build changes."""
    name = codec.removesuffix('-base')
    base = codec != name
    library = CODECS[codec].driver
    parts = [HERE / 'drivers' / f for f in ('driver.c', f'{library}.c', 'driver.h')]
    recipe = SOURCES[name][1] + inspect.getsource(objects) + inspect.getsource(build_library)
    key = hashlib.sha256(b''.join([recipe.encode(), *(p.read_bytes() for p in parts)])).hexdigest()[:12]
    program = CACHE / 'drivers' / f'{codec}-{key}'
    if program.exists():
        return program
    program.parent.mkdir(parents=True, exist_ok=True)
    with (CACHE / 'building').open('w') as lock:  # another run may want the same
        fcntl.flock(lock, fcntl.LOCK_EX)
        built = CACHE / 'build' / codec / f'{hashlib.sha256(recipe.encode()).hexdigest()[:12]}.json'
        if not built.exists():
            print('build', codec, file=sys.stderr)
            made = build_library(name, base, source(name, built.parent))
            built.write_text(json.dumps([str(p) for p in made]))
        archive, include = json.loads(built.read_text())
        part = program.with_name(f'{program.name}.part')
        # The paths in its messages are left out: the same program from any checkout keeps the rows measured.
        sh('gcc', '-O3', '-std=gnu23', '-Wall', '-Werror', f'-fmacro-prefix-map={HERE}/=',
           *(['-DBASELINE'] if base else []), '-I', include, *parts[:2], archive, '-lm', '-o', part)
        part.rename(program)
        link = program.with_name(codec)  # the current one, to run by hand
        link.unlink(missing_ok=True)
        link.symlink_to(program.name)
    return program


def kova_driver(kova):
    """Kova's driver, built by the compiler given. The program is its own key: a compiler is rebuilt in place."""
    with tempfile.TemporaryDirectory(dir='/var/tmp', prefix='kova-compression-') as scratch:
        package = Path(scratch) / 'compression'
        shutil.copytree(HERE / 'kova', package)
        sh(Path(kova).resolve(), 'build', '--release', f'--out-dir={scratch}/out', package)
        made = Path(scratch) / 'out/compression'
        program = CACHE / 'drivers' / f'kova-{digest(made)}'
        program.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(made, program)
    return program


def digest(program):
    return hashlib.sha256(program.read_bytes()).hexdigest()[:12]


# The inputs. One is a directory of files `0`, `1`, …: one file, or many bodies of a size.

BODIES = {'1k': (1 << 10, 256), '10k': (10 << 10, 64), '100k': (100 << 10, 16)}
KINDS = {name: 'silesia' for name in CORPUS} | {name: 'logs' for name in ('access', 'sshd', 'events')} | \
    {name: 'incompressible' for name in ('noise', 'zipped')} | \
    {f'{kind}-{size}': f'bodies {size}' for size in BODIES for kind in ('json', 'html')} | {'empty': 'empty'}


def lines_up_to(data, size):
    return data[:data.rindex(b'\n', 0, size) + 1]


def bodies(data, size, count):
    """`count` pieces of the data, spread evenly over it."""
    step = (len(data) - size) // count
    return [data[i * step:i * step + size] for i in range(count)]


def make_input(name):
    kind = KINDS[name]
    if kind == 'silesia':
        with zipfile.ZipFile(fetch(f'{name}.zip', *FILES[f'{name}.zip'])) as archive:
            return [archive.read(name)]
    if name == 'empty':
        return [b'']
    if name == 'noise':
        return [hashlib.shake_128(b'kova').digest(16 * MIB)]
    if name == 'zipped':
        return [fetch('mozilla.zip', *FILES['mozilla.zip']).read_bytes()[:16 * MIB]]
    if name == 'sshd':
        with tarfile.open(fetch('sshd.tar.gz', *FILES['sshd.tar.gz'])) as archive:
            data = archive.extractfile('SSH.log').read()
        return [lines_up_to(data.replace(b'\r\n', b'\n'), 32 * MIB)]
    if name in ('access', 'events'):
        data = zlib.decompress(fetch(f'{name}.gz', *FILES[f'{name}.gz']).read_bytes(), 31)
        return [lines_up_to(data, 32 * MIB)]
    body, size = name.split('-')
    if body == 'json':
        data = zlib.decompress(fetch('events.gz', *FILES['events.gz']).read_bytes(), 31)
    else:
        with tarfile.open(fetch('html.tar.bz2', *FILES['html.tar.bz2'])) as archive:
            # In the archive's order: going back in it means unpacking it from the start.
            data = b''.join(archive.extractfile(m).read() for m in archive if m.name.endswith('.html'))
    return bodies(data, *BODIES[size])


def files_in(directory):
    return sorted(directory.iterdir(), key=lambda p: int(p.name))


def save(directory, blobs):
    """All of the files, or no directory."""
    part = directory.with_name(directory.name + '.part')
    shutil.rmtree(part, ignore_errors=True)
    part.mkdir(parents=True)
    for i, blob in enumerate(blobs):
        (part / str(i)).write_bytes(blob)
    part.rename(directory)


def input_files(name):
    directory = CACHE / 'inputs' / name
    if not directory.exists():
        save(directory, make_input(name))
    return files_in(directory)


def decoder_files(name, format, encoder, level):
    if format != 'raw':
        return stream_files(name, encoder, level)
    # The gzip streams without the header, which has no optional field in any, and without the checksum and size.
    directory = CACHE / 'streams' / f'raw-{encoder}-{level}' / name
    if not directory.exists():
        whole = [p.read_bytes() for p in stream_files(name, encoder, level)]
        assert all(data[3] == 0 for data in whole)
        save(directory, [data[10:-8] for data in whole])
    return files_in(directory)


def stream_files(name, encoder, level):
    directory = CACHE / 'streams' / f'{encoder}-{level}' / name
    if not directory.exists():
        plain = input_files(name)
        with tempfile.TemporaryDirectory(dir='/var/tmp', prefix='kova-compression-') as scratch:
            made = code(driver(encoder), 'encode', 'fresh', level, 0, scratch, plain)
            check(CODECS[encoder].formats[0], made, plain)
            save(directory, [p.read_bytes() for p in made])
    return files_in(directory)


# Running

def code(program, task, mode, level, rounds, out, files, run=sh):
    """Runs a driver, and gives the files it wrote."""
    run(program, task, mode, level, rounds, out, *files)
    return [Path(out) / str(i) for i in range(len(files))]


def same(got, want, what):
    for a, b in zip(got, want, strict=True):
        if a.read_bytes() != b.read_bytes():
            sys.exit(f'{what}: wrong output for {b}')


def check(format, encoded, plain):
    """Whether the format's reference decoder gives the plain bytes back."""
    with tempfile.TemporaryDirectory(dir='/var/tmp', prefix='kova-compression-') as scratch:
        reference = driver('zlib' if format == 'gzip' else 'zstd-base')
        # A zstd stream needn't say how much it decodes to, which that driver's `fresh` has to know.
        mode = 'stream' if format == 'zstd' else 'fresh'
        same(code(reference, 'decode', mode, 0, 0, scratch, encoded), plain, f'{format} encoder')


def measure(program, row, files, plain, reps):
    """Counts and CPU time of one round, the best of a few runs less a run of no rounds, and the process's peak RSS."""
    with tempfile.TemporaryDirectory(dir='/var/tmp', prefix='kova-compression-') as scratch:
        out, stat, usage = Path(scratch) / 'out', Path(scratch) / 'perf', Path(scratch) / 'usage'
        out.mkdir()
        checked = set()

        def once(rounds):
            result = {}
            task = 'decode-raw' if row['format'] == 'raw' else row['task']
            if row['codec'].endswith('-zstd'):
                task += '-zstd'
            made = code(program, task, row['mode'], row['level'], rounds, out, files,
                        run=lambda *command: result.update(counted(stat, usage, *command)))
            if row['task'] == 'encode':
                # Not always the same bytes: ISA-L finds other matches when the memory it is given holds other things.
                written = hashlib.sha256(b''.join(p.read_bytes() for p in made)).digest()
                if written not in checked:
                    check(row['format'], made, plain)
                    checked.add(written)
                row['size'] = sum(p.stat().st_size for p in made)
            else:
                same(made, plain, f'{program} {row}')
            return result

        def less(run, rounds):
            return {k: max(run[k] - idle[k], 0) / rounds for k in ('cycles', 'instructions', 'misses', 'seconds')}

        idle = once(0)
        # Enough rounds for a tenth of a second, so that a small input is timed many times over.
        rounds, first, began = 1, once(1), time.monotonic()
        while (spent := less(first, rounds)['seconds']) * rounds < 0.1:
            rounds = min(rounds * 100, math.ceil(0.12 / max(spent, 1e-9)))
            first, began = once(rounds), time.monotonic()
        runs = [first]
        while len(runs) < reps and time.monotonic() - began < 5 and first['seconds'] < 5:
            runs.append(once(rounds))
        again = once(0) if idle['seconds'] < 1 else idle
        idle = {k: min(idle[k], again[k]) for k in idle}
        best = {k: min(less(run, rounds)[k] for run in runs) for k in ('cycles', 'instructions', 'misses', 'seconds')}
        return best | {'rss': max(run['rss'] for run in runs), 'rounds': rounds, 'runs': len(runs)}


def counted(stat, usage, *command):
    """Runs a command and gives its counts, CPU time and peak RSS."""
    sh(*([] if MAC else perf(stat, EVENTS, [])), launcher(), usage, *command)
    _, user, system, rss, *mac = map(int, usage.read_text().split())
    # A Mac counts a whole process, the kernel's work for it included, and not its branch misses.
    found = {'instructions:u': mac[0], 'cycles:u': mac[1], 'branch-misses:u': 0} if MAC else counts(stat, EVENTS)
    return {'cycles': found['cycles:u'], 'instructions': found['instructions:u'], 'misses': found['branch-misses:u'],
            'seconds': (user + system) / 1e6, 'rss': rss}


def launcher():
    source = HERE.parent / 'rusage_launch.c'
    program = CACHE / 'drivers' / f'launch-{hashlib.sha256(source.read_bytes()).hexdigest()[:12]}'
    if not program.exists():
        program.parent.mkdir(parents=True, exist_ok=True)
        sh('gcc', '-O2', source, '-o', program)
    return program


def wanted(args):
    """Every row there is to measure, less those the choices leave out."""
    codecs = {name: CODECS[name] for name in MEASURED}
    if args.kova:
        codecs |= {args.name + suffix: Codec(formats, 'kova', ('fast', 'balanced', 'small'))
                   for suffix, formats in (('', GZIP), ('-zstd', ZSTD))}
    for name, codec in codecs.items():
        kova = codec.driver == 'kova'
        for data, kind in KINDS.items():
            small = kind.startswith('bodies') or kind == 'empty'
            modes = ['fresh', *(['reused'] if small and not kova else []), *(['stream'] if codec.streams else []),
                     *(['lines'] if kova and kind == 'logs' else [])]
            rows = [(format, 'decode', mode, 0, f'{e}-{level}')
                    for format in codec.formats for mode in modes for e, level in ENCODERS[format]
                    if (format, mode) != ('raw', 'lines')]
            if data != 'empty':
                rows += [(codec.formats[0], 'encode', mode, level, '')
                         for level in codec.levels for mode in modes if mode != 'lines' and (kova or mode != 'stream')]
            for format, task, mode, level, made_by in rows:
                row = {'codec': name, 'format': format, 'task': task, 'mode': mode, 'level': level, 'input': data,
                       'stream': made_by}
                if chosen(row, args):
                    yield row


def chosen(row, args):
    def fits(pattern, value):
        return pattern is None or re.fullmatch(pattern, str(value)) is not None
    return (fits(args.codec, row['codec']) and fits(args.input, row['input']) and fits(args.kind, KINDS[row['input']])
            and fits(args.task, row['task']) and fits(args.mode, row['mode']) and fits(args.format, row['format'])
            and (row['task'] == 'decode' or fits(args.level, row['level']))
            and (row['task'] == 'encode' or fits(args.stream, row['stream'])))


def key(row):
    return tuple(row[k] for k in ('codec', 'format', 'task', 'mode', 'level', 'input', 'stream'))


def saved():
    """The last row of each kind."""
    lines = ROWS.read_text().splitlines() if ROWS.exists() else []
    return {key(row): row for row in map(json.loads, lines)}


def run(args):
    have = saved()
    rows = list(wanted(args))
    programs = {codec: driver(codec) if codec in CODECS else kova_driver(args.kova)
                for codec in {row['codec'] for row in rows}}
    digests = {codec: digest(program) for codec, program in programs.items()}
    todo = []
    for row in rows:
        old, row['driver'] = have.get(key(row)), digests[row['codec']]
        if args.again or old is None or old['driver'] != row['driver']:
            todo.append((programs[row['codec']], row))
    began = time.monotonic()
    for i, (program, row) in enumerate(todo):
        if args.minutes and time.monotonic() - began > args.minutes * 60:
            print(f'{len(todo) - i} rows left: run the same command again', file=sys.stderr)
            return False
        plain = input_files(row['input'])
        files = plain
        if row['task'] == 'decode':
            files = decoder_files(row['input'], row['format'], *row['stream'].rsplit('-', 1))
        if row['format'] == 'raw':
            files = [f'{path}:{of.stat().st_size}' for path, of in zip(files, plain, strict=True)]
        row['bytes'] = sum(p.stat().st_size for p in plain)
        row['calls'] = len(plain)
        row |= measure(program, row, files, plain, args.reps)
        row['load'] = round(os.getloadavg()[0], 1)
        with ROWS.open('a') as out:
            out.write(json.dumps(row) + '\n')
    return True


# The tables

def mean(values):
    """The geometric mean: a ratio of means is then the mean of ratios. 0 if a value is."""
    values = list(values)
    return math.exp(sum(map(math.log, values)) / len(values)) if all(v > 0 for v in values) else 0


def cost(row, metric='cycles'):
    """Per byte, or per call on an input of no bytes."""
    return row[metric] / (row['bytes'] or row['calls'])


def number(value):
    return f'{value:,.0f}' if value >= 100 else f'{value:.3g}'


def label(row):
    return KINDS[row['input']] + {'reused': ', reused', 'stream': ', stream' * (row['task'] == 'encode')}.get(row['mode'], '')


def decoding(title, rows):
    """A row for each kind, then for each input, and a column for each codec: its cycles as a ratio to the fewest."""
    kinds, inputs = (defaultdict(lambda: defaultdict(list)) for _ in range(2))
    for row in rows:
        codec = row['codec'] + (' lines' if row['mode'] == 'lines' else '')
        kinds[f'**{label(row)}**'][codec].append(row)
        if KINDS[row['input']] != row['input']:
            inputs[row['input'] + (', reused' if row['mode'] == 'reused' else '')][codec].append(row)
    codecs = list(dict.fromkeys(codec for by_codec in kinds.values() for codec in by_codec))
    lines = []
    for name, by_codec in (kinds | inputs).items():
        # Only like is compared: every codec's mean is over the same inputs and streams.
        full = max(map(len, by_codec.values()))
        costs = {c: mean(map(cost, v)) for c, v in by_codec.items() if len(v) == full}
        best = min(costs.values())
        lines.append([name, number(best), *(f'{costs[c] / best:.2f}' if c in costs else '—' for c in codecs)])
    return [f'### {title}', table(','.join(['Input', 'Fewest', *codecs]), lines)] if lines else []


def encoding(title, rows):
    """A row for each codec and level, and a column for each kind: cycles per byte and size, bold on the curve."""
    kinds = defaultdict(lambda: defaultdict(list))
    for row in rows:
        kinds[label(row)][row['codec'], row['level']].append(row)
    cells = defaultdict(dict)
    for kind, by_level in kinds.items():
        full = max(map(len, by_level.values()))
        points = sorted((mean(map(cost, g)), sum(r['size'] for r in g) / sum(r['bytes'] for r in g), which)
                        for which, g in by_level.items() if len(g) == full)
        smallest = math.inf
        for cycles, size, which in points:
            text = f'{number(cycles)}: {100 * size:.1f}%'
            cells[which][kind] = f'**{text}**' if size < smallest else text
            smallest = min(size, smallest)
    lines = [[f'{codec} {level}', *(cells[codec, level].get(kind, '—') for kind in kinds)]
             for codec, level in sorted(cells, key=lambda w: (w[0].removesuffix('-base'), w[1]))]
    return [f'### {title}', table(','.join(['Level', *(k.replace(',', '') for k in kinds)]), lines)] if lines else []


def details(rows):
    groups = defaultdict(list)
    for row in rows:
        groups[row['format'], row['mode'], row['codec']].append(row)
    lines = []
    for which, group in groups.items():
        speed = misses = '—'
        if group[0]['bytes']:
            speed = f"{1 / mean(cost(r, 'seconds') for r in group) / 1e6:,.0f}"
            if not MAC:
                misses = f"{sum(r['misses'] for r in group) / sum(r['bytes'] for r in group) * 1024:.2f}"
        lines.append([*which, number(mean(map(cost, group))), number(mean(cost(r, 'instructions') for r in group)),
                      misses, speed, f"{max(r['rss'] for r in group) / 1024:,.0f}"])
    return table('Format,Mode,Codec,Cycles/byte,Instructions/byte,Branch misses/KiB,MB/s,Peak RSS MiB', lines)


def show(args):
    rows = sorted((row for row in saved().values() if chosen(row, args)),
                  key=lambda r: (list(ENCODERS).index(r['format']), list(KINDS).index(r['input']), r['mode'],
                                 [*CODECS, r['codec']].index(r['codec'])))
    if not rows:
        return print('no rows')
    loads = [r['load'] for r in rows]
    print(f'{len(rows)} rows, measured under a load average of {min(loads):.1f} to {max(loads):.1f}.\n\n'
          'Decoding: `Fewest` is the fewest cycles per byte (per call for the empty input), and under each codec are '
          'its cycles as a ratio to it. Encoding: cycles per byte and the size left, bold where no other level is both '
          'smaller and faster.')
    parts = []
    # zlib and Kova have one build, which is in both.
    builds = {'at the baseline CPU': lambda r: X86 and f'{r["codec"]}-base' not in CODECS,
              'as shipped': lambda r: not r['codec'].endswith('-base')}
    for format, called in (('raw', 'raw deflate'), ('gzip', 'gzip'), ('zstd', 'zstd')):
        for build, of_build in builds.items():
            some = [r for r in rows if r['format'] == format and of_build(r)]
            if X86 and build == 'as shipped' and not any(f'{r["codec"]}-base' in CODECS for r in some):
                continue  # those with one build alone, in the tables above already
            # Its CRC-32 is not of the baseline, which flatters it beside the others.
            but = " but for Kova's CRC-32" if format == 'gzip' and build == 'at the baseline CPU' and \
                any(r['codec'] not in CODECS for r in some) else ''
            for modes, how in ((('fresh', 'reused'), 'whole'), (('stream', 'lines'), 'as a stream')):
                parts += decoding(f'Decoding {called} {how}, {build}{but}',
                                  [r for r in some if r['task'] == 'decode' and r['mode'] in modes])
            parts += encoding(f'Encoding {called}, {build}', [r for r in some if r['task'] == 'encode'])
    decoded = [r for r in rows if r['task'] == 'decode']
    if decoded:
        kind = KINDS[decoded[0]['input']]  # the first of those chosen: `--kind` gives another's
        parts += [f'### Decoding {kind}, in full', details([r for r in decoded if KINDS[r['input']] == kind])]
    print('\n' + '\n\n'.join(parts))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('setup', 'run', 'table'))
    for name, what in (('codec', "as 'libdeflate(-base)?'"), ('input', "as 'dickens|xml'"),
                       ('kind', "as 'silesia|logs'"), ('task', 'encode or decode'),
                       ('mode', 'fresh, reused, stream or lines'), ('format', 'gzip, raw or zstd'),
                       ('level', "of an encoder, as '1|6'"),
                       ('stream', "the encoder of a decoder's input, as 'zlib-6'")):
        parser.add_argument(f'--{name}', metavar='REGEX', help=what)
    parser.add_argument('--kova', metavar='PATH', help='measure Kova too, its driver built by this compiler')
    parser.add_argument('--name', default='kova', help='what the tables call it, to keep the rows of two compilers')
    parser.add_argument('--again', action='store_true', help='measure rows that are saved already')
    parser.add_argument('--reps', type=int, default=3, help='runs to take the best of')
    parser.add_argument('--minutes', type=float, help='stop after this long; the same command goes on from there')
    args = parser.parse_args()
    if args.name in CODECS:
        parser.error(f'--name {args.name} is a codec of the table')
    if args.command == 'setup':
        for codec in MEASURED:
            driver(codec)
        launcher()
        for name in KINDS:
            for format, encoders in ENCODERS.items():
                for encoder, level in encoders:
                    decoder_files(name, format, encoder, level)
        print(CACHE)
    elif args.command == 'table' or run(args):
        show(args)
    else:
        sys.exit(75)


if __name__ == '__main__':
    main()
