"""Scoreboard fixtures, lane builds, and semantic checks."""

from decimal import Decimal, DecimalException
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
from statistics import geometric_mean, median
import subprocess as sp

from build_job import logged_failure
from common import ROOT, capture, chosen, values
import frontend_row
from loc.generate import generate
from lox.oracle import lox_signature
from regex_logs.generate import generate as generate_log
from shared_host import TIMING_CPU

BENCH = ROOT / 'bench'
FROZEN = BENCH / 'frozen'
# What the rows read from the archive, copied in-tree so that every lane but Kova via C and matched C runs without
# it: `manifest.json`, the part of the archive's manifest the rows read (ORACLE_FIELDS, each graph's captured Kova
# source as `kova`, and `made`), and their inputs and expected outputs under the archive's `oracle/`, at the same
# paths. `scoreboard_inputs.py --write-oracle` rewrites it from the archive; a unit test compares the two where the
# archive is present.
ORACLE = FROZEN / 'oracle'
ORACLE_FIELDS = ('format', 'canonical', 'source_git', 'hash_entropy', 'actions', 'graphs', 'files', 'links')
# Input trees too large to copy, made where they are read and checked against the archive's digest of the tree
# (`made` in the copy's manifest): the LOC rows' synthetic trees, generated, and Zig 0.17.1's lib/ (`zig_lib`: the
# subdirectory), copied from the Zig that builds Kova.
MADE = {'oracle/loc/synthetic-smoke': dict(generate=5000), 'oracle/loc/synthetic-full': dict(generate=200_000),
        'oracle/loc/zig': dict(zig_lib='.'), 'oracle/loc/zig/std': dict(zig_lib='std')}
# The checks tools/core_lox.py adds to the Lox rows.
LOX_DIAGNOSTICS = ('lox-suite/assignment/grouping.lox', 'lox-suite/call/num.lox', 'lox-cli-numeric')
C_LANES = ('clang', 'matched')
NEEDS_ARCHIVE = ('the Kova via C and matched C lanes need the frozen C reference, a private capture '
                 '(bench/README.md, "Frozen C reference")')
FROZEN_MAINS = ('sort', 'map', 'lru', 'trees', 'json', 'sieve', 'set')
# The Kova mains that check their checksum inside the program and print nothing; the others print it.
QUIET_MAINS = ('json-main', 'set-main')
# Standalone rows check their output without a frozen graph. A `log` input is generated where it is read
# (generated_log) and checked against its digest.
STARTUP_PACKAGES = {'startup/hello': 'startup_hello', 'startup/cli': 'startup_cli'}
PACKAGE_DIRS = {name: key for key, name in STARTUP_PACKAGES.items()}
STANDALONE_OUTPUTS = {
    frontend_row.ROW: dict(kind='frontend', work=1_996_460,
                           expected='files=5116 input_bytes=12205750 tokens=1996460 unchanged=4698 changed=63 '
                                    'parse_rejected=355 format_failed=0 output_bytes=11993982 output_hash=16641863340703089009\n'),
    'raytrace-main': dict(expected='200 112 5089453943324736248\n', work=200 * 112 * 4),
    'nbody-main': dict(expected='-0.169075164\n-0.169083134\n', work=5_000_000),
    'spectralnorm-main': dict(expected='1.274224153\n30417.857888383\n', work=40 * 3200**2),
    'mandelbrot-main': dict(expected_sha256='903950a93b36af655e34a80d30b59177e20d8fd22886db375e87c8f21083d592',
                           work=3001**2),
    # One worker: rows are timed on one CPU.
    'regex_logs-main': dict(expected_sha256='4a24ad39abd7bb93f216f7b1522b60b7aeeb2552b9d75575c0de6cd57e56bb99',
                            work=500_000, env={'REGEX_LOGS_WORKERS': '1'},
                            log=dict(lines=500_000,
                                     sha256='6c4eb2f5a7fde58f2205a29ced2d5e8de304807c6dfdffba2bcbf99f841bd42c')),
    **{f'byte_hash/{mode}': dict(kind='timed-checksum', argv=[mode], checksum=12146181511007890542,
                                work=50 * 5000 * 1024) for mode in ('order', 'shifts')},
    # The checksum is two sums; the program's own write and read times follow it.
    'num_text/prices': dict(kind='timed-checksum', argv=['prices'], checksum='1999477658804 16030704977772229106',
                            times=2, work=4_000_000),
    'num_text/roundtrip': dict(kind='timed-checksum', argv=['roundtrip'],
                               checksum='12106049773124395480 13484062361086785023', times=2, work=300_000),
    # Work is items summed, counted or read: passes times items per pass.
    **{f'int_loops/{kernel}': dict(kind='timed-checksum', argv=[kernel], checksum=checksum, work=work)
       for kernel, checksum, work in (('sum', 1741554132549712474, 20_000 * 32_768),
                                      ('dot', 16995404406283855133, 10_000 * 32_768),
                                      ('histogram', 16742348716246500656, 1_000 * 262_144),
                                      ('prefix', 17522968415890804372, 10_000 * 32_768),
                                      ('adler', 10019365163226436660, 2_000 * 262_144))},
    # Work is table cells filled (edit), cells stepped (life) and edges scanned from all sources (bfs).
    **{f'index_loops/{kernel}': dict(kind='timed-checksum', argv=[kernel], checksum=checksum, work=work)
       for kernel, checksum, work in (('edit', 12874104744250343, 111_073_406),
                                      ('life', 17273188149332551775, 30 * 1_022 * 1_022),
                                      ('bfs', 235740478, 2 * 8_383_393))},
    **{f'shortest_paths/{mode}': dict(argv=[mode], expected='16582095645835774060 1048288\n', work=1_048_288,
                                     excluded=excluded)
       for mode, excluded in [('hand', {}), ('std', {'c-handwritten': 'C has no standard priority queue'})]},
    # Global alignment: work counts interior cells, not the initial row and column.
    'alignment/trace': dict(argv=['trace'], expected='17163275108887095419 159996000\n', work=159_996_000),
    'alignment/score': dict(argv=['score'], expected='22187 288847000\n', work=288_847_000),
    # The input and result digests precede the kernel time. Work is tokens counted or distinct entries sorted.
    'string_keys/count': dict(kind='timed-checksum', argv=['count'], work=20_000_000,
                              checksum='9719311799121192162 17089258235630426689'),
    'string_keys/sort': dict(kind='timed-checksum', argv=['sort'], work=793_180,
                             checksum='6619222625727800190 16471908714236941330'),
    # Payload goes to /dev/null; the byte count, input digest and kernel time come from stderr. Work is bytes.
    **{f'output_volume/{kernel}': dict(kind='timed-checksum', argv=[kernel], discard_stdout=True,
                                      checksum=f'{size} {digest}', work=size)
       for kernel, size, digest in (('lines', 165_000_000, 8894571510148746608),
                                    ('fasta', 255_852_544, 16347611707032679532),
                                    ('print', 12_000_000, 6923735972753133104))},
    # Input and result digests precede the elapsed time; work is entries built or records attempted.
    'ownership_churn/nested': dict(kind='timed-checksum', argv=['nested'], times=4, work=12 * 50_000,
                                   checksum='13416470938677027593 1172364563467615458'),
    'ownership_churn/records': dict(kind='timed-checksum', argv=['records'], work=3 * 32_768 * 100,
                                    checksum='9944445185867953536 18424693843957646268'),
    # Work is round trips, tasks joined, bytes mapped, or mutex acquisitions by the workers.
    'concurrency/pingpong': dict(kind='timed-checksum', argv=['pingpong'], work=1_000_000, checksum=1_000_000),
    'concurrency/spawn': dict(kind='timed-checksum', argv=['spawn'], work=1_000_000, checksum=500_000_500_000,
                              excluded={'rust': 'standard-library spawn starts an OS thread, not a lightweight task'}),
    'concurrency/mapreduce': dict(kind='timed-checksum', argv=['mapreduce'], work=96 * 2**20,
                                  checksum='9860295309544084261 2186457120768'),
    'concurrency/lock': dict(kind='timed-checksum', argv=['lock'], work=1_000_000, checksum=1_000_000),
    'wide_ints/pidigits': dict(kind='timed-checksum', argv=['pidigits'], work=5000, checksum=13124335889109293308),
    'wide_ints/mulhash': dict(kind='timed-checksum', argv=['mulhash'], work=100_000_000,
                              checksum='13637911440367556603 11900787461508787339'),
    # Work is lines. Rust lowercases rather than case-folding, so its output digest differs.
    'unicode_text/fold': dict(kind='timed-checksum', argv=['fold'], work=200_000,
                              checksum='6810792644751005300 6215549572673459997',
                              lane_checksums={'rust': '6810792644751005300 15367788043612215222'}),
    'unicode_text/graphemes': dict(kind='timed-checksum', argv=['graphemes'], work=200_000,
                                   checksum='6810792644751005300 9739093754965371973'),
    'unicode_text/width': dict(kind='timed-checksum', argv=['width'], work=200_000,
                               checksum='6810792644751005300 10659829317909005027'),
    # Input digest and two rounded sums; work is options, exponentials, or trig calls respectively.
    **{f'math_fns/{kernel}': dict(kind='timed-checksum', argv=[kernel], checksum=checksum, work=work)
       for kernel, checksum, work in (
           ('blackscholes', '6039398262292879560 250675476 144353549', 8192 * 1220),
           ('softmax', '8397270718828761063 51200000 518136', 32 * 1000 * 1600),
           ('trig', '2445140225569258427 -147251008 7475909840', 2 * 8192 * 2800))},
    'startup/hello': dict(expected='hello, world\n', work=1),
    'startup/cli': dict(expected='lines=193 words=770\n', argv=['-l', '-w'], work=1),
}
STANDALONE_PACKAGES = {}
for key in STANDALONE_OUTPUTS:
    name = STARTUP_PACKAGES.get(key, key.split('/')[0].removesuffix('-main'))
    STANDALONE_PACKAGES.setdefault(name, []).append(key)
# Workloads that also measure the same Kova package with release checks off.
UNCHECKED = ('int_loops', 'index_loops')
UNCHECKED_LANE = 'kova-unchecked'
# Workloads with a live handwritten C runtime target: aim, maximum (Kova CPU / C CPU).
C_CPU_TARGETS = {'raytrace-main': (1.5, 2.0)}
LOX_INPUTS = ('binary_trees', 'equality', 'fib', 'instantiation', 'invocation', 'method_call',
              'properties', 'string_equality', 'trees', 'zoo', 'zoo_batch')
LOX_ROWS = tuple(f'lox/{name}/{size}' for name in LOX_INPUTS for size in ('smoke', 'full'))

LOC = {'5000': 'synthetic-smoke', '200000': 'synthetic-full', 'zig-std': 'zig-std', 'zig-lib': 'zig'}
REFERENCES = ('clang', 'c-handwritten', 'matched', 'go', 'rust')
MATCHED_RUNTIME = ('crt1.o', 'libkova-heap.a', 'libc.a', 'libzigc.a', 'libcompiler_rt.a')
TEXT_WORK = {'lines': 3_360_000, 'split': 18_462_606, 'words': 21_822_600}
CHECKSUM_WORK = dict(sort=10_000_000, map=9_000_000, lru=10_000_000, trees=68_332_206,
                     json=45_000, sieve=200_000_000, set=9_000_000)
# Single-file ports qualified against the scoreboard's fixed inputs and checksums.
HANDWRITTEN = {
    'sort': '1c3207aebb620baf48c568bd7eb36cf77cd3ecced06edecfc6958859a40d4372',
    'map': '2a9ecfb549cf771e8554f048547ea2d7a54344a69a926d3ee6686b3ce2c51461',
    'lru': 'f780d971ebacb3f6e33802a1a1479f61134c654b2671a8ae1b7b7e8060b30f9f',
    'trees': 'e87fe97b0fbe86789a48233537901a52a4291bc9443418f26e58f5e1007e9326',
    'sieve': 'ec742488ef4a905c5a57a492d8984fe7c1d52080871f8eac1d5f1ae884b467a9',
    'raytrace': '6a0e6d8c9dc5e855065565e5b8d05757b8052159eac41c63a16aca526fcf3961',
    'nbody': '34d90512ef5c10b04892bc2c7b78ebae73165fa0d43650242eec2d75d3377122',
    'spectralnorm': '40d8ed83a631a7e5d90df07a6867bc27fcb1f77165fca2ffbd8f8acad8b948c9',
    'mandelbrot': '6973054d2dd44fdac4eab04dc341e7e19f00210429eb8a85edfd26998a09ce49',
    'byte_hash': '18a967acc97dd7af174004daec606b5267f7b2e927323b09c20090bf344935bf',
    'num_text': 'c72b6701b9571f741296306d34899d7a4c8573eccbe467ce9f77ca692249dfbf',
    'int_loops': '56b3364f8d3d3bbdda9f9984c9a237cefdeb01195702d3ed6d1d1f335b3c9e83',
    'index_loops': 'b29c54164c052079b665bf5a28b6038490d295da2c37fe30eb0a9946ea4549be',
    'shortest_paths': '16b2077efe57162c08bb6603dd72d94f38f5e768db92a9e77b82f3c3a38b97ea',
    'alignment': '6ef49aff2c3eeed99f70f7dd6d21474d9fb17ea0f049392a89c214678fe164c3',
    'string_keys': '55cce710ac033f55822289bdadd543f8e29a1a75db2597ae45fcc1bdb57424c5',
    'output_volume': '3614583c88b47be14e1db4d3bf5f33054903eaa5172fd1a474488b06d4eecdc8',
    'ownership_churn': '38ea2e4c85e49ab6fd746ee16ae3667dc5c109a0b3f2083b3ba55db070da9558',
    'wide_ints': 'f76fe4eb123a48b104498f38f08eeb340b85cc20373c38745f3f1b929c43e7af',
    'math_fns': '73c46f260cdb787cc5a9999b6906d4630108463f65ef3304c59f8222ca225cf2',
    'startup_hello': '460e6af571abf3bc9770b40b62ca44baef05aff20a3b2e396f9127337a330aa3',
    'startup_cli': 'c8e173b6788c921420e7d8384974b449d1b30f8458c9a3c42bf01bc3d8e9f850',
}
# Build for the baseline ISA even if the local toolchain is configured for a newer CPU.
C_FLAGS = ('--no-default-config', '-march=x86-64', '-std=gnu11', '-O2', '-ffp-contract=off')
# Use the baseline ISA even if the local toolchain is configured for a newer CPU.
PORT_ENV = dict.fromkeys(STANDALONE_PACKAGES, {
    'go': {'GOAMD64': 'v1'},
    'rust': {'RUSTFLAGS': '-Ctarget-cpu=x86-64', 'RUSTC_WRAPPER': '', 'RUSTC_WORKSPACE_WRAPPER': ''},
})
# Every C++ port builds with these flags: C_FLAGS for C++20, with libstdc++, Clang's standard library on Linux. No
# `_GLIBCXX_ASSERTIONS`: an ordinary release build leaves libstdc++'s checks off.
CXX_FLAGS = ('--no-default-config', '-march=x86-64', '-std=c++20', '-O2', '-ffp-contract=off')
# Every Zig port builds with this one command. ReleaseSafe keeps Zig's runtime checks on, as Kova's release builds keep
# Kova's.
ZIG_BUILD = ('zig', 'build', '-Doptimize=ReleaseSafe', '-Dcpu=baseline')


class NotComparable(ValueError):
    pass


def package_dir(name):
    return Path(PACKAGE_DIRS.get(name, name))


def packages():
    """Yield (source directory, executable name, action names), once per build."""
    for name in FROZEN_MAINS:
        yield BENCH / name / 'kova', name, [f'{name}-main']
    for name, keys in STANDALONE_PACKAGES.items():
        yield BENCH / package_dir(name) / 'kova', name, keys
    yield BENCH / 'lox/kova', 'lox', LOX_ROWS
    yield BENCH / 'loc/kova', 'loc', [f'loc/{case}' for case in LOC]
    yield BENCH / 'text_walks/kova', 'text_walks', [f'text_walks/{mode}' for mode in TEXT_WORK]


# Compare sources, not times. Each entry describes a port relative to Kova (README: How ports are written).
CGR = 'c-handwritten go rust'
HEADLINE_PORTS = CGR + ' cpp zig-port blood'
PORTS = {}


def mark(keys, lanes, work, why):
    for key in keys.split():
        for lane in lanes.split():
            PORTS.setdefault(key, {})[lane] = dict(work=work, why=why)


mark('sort-main', CGR + ' blood', 'same', 'grow records, library sort by score then id')
mark('sort-main', 'cpp zig-port', 'different', 'allocate for all records up front')
mark('map-main', HEADLINE_PORTS, 'same', 'grow u64 map, probe, delete and revisit')
mark('lru-main', CGR + ' cpp zig-port', 'different', 'indices instead of generational handles')
mark('lru-main', 'blood', 'same', 'reserved cache with slot keys')
mark('trees-main', 'rust blood', 'same', 'box each child')
mark('trees-main', 'c-handwritten cpp go zig-port', 'different', 'allocate the root too, nullable links')
mark('sieve-main', CGR + ' blood', 'same', 'boolean array, start at p squared')
mark('sieve-main', 'cpp zig-port', 'different', 'packed bits instead of bytes')
mark('raytrace-main', HEADLINE_PORTS, 'same', 'linear nearest sphere search and scatter')
mark('nbody-main', HEADLINE_PORTS, 'same', 'five bodies, pair kicks then drift')
mark('spectralnorm-main', 'cpp go rust zig-port blood', 'same', 'power iteration with word-sized indices')
mark('spectralnorm-main', 'c-handwritten', 'different', '32-bit denominator arithmetic')
mark('mandelbrot-main', HEADLINE_PORTS, 'same', 'pack and write one bitmap row at a time')
mark('json-main', 'go rust', 'different', 'object maps instead of member lists')
mark('regex_logs-main', 'go rust', 'different', 'borrow captured paths instead of cloning')
mark(' '.join(LOX_ROWS), 'go', 'different', 'pointer environments and runtime GC')
mark(' '.join(LOX_ROWS), 'rust', 'different', 'reference-counted declarations')
mark(' '.join(f'loc/{case}' for case in LOC), 'go rust', 'same', 'queued walker and whole-file workers')
mark(frontend_row.ROW, 'zig', 'different', 'arena and no token clone')
mark('byte_hash/order byte_hash/shifts', CGR, 'same', 'four u64 accumulators, matching load method')
mark('int_loops/sum int_loops/dot int_loops/prefix', CGR, 'same', 'i64 accumulation over slices')
mark('int_loops/histogram', CGR, 'same', '256 u32 counters')
mark('int_loops/adler', CGR, 'same', 'u32 sums reduced every 5552 bytes')
mark('index_loops/edit', CGR, 'same', 'two word-sized rows')
mark('index_loops/life', CGR, 'same', 'two byte grids')
mark('index_loops/bfs', CGR, 'same', 'u32 adjacency arrays and FIFO')
mark('shortest_paths/hand', CGR, 'same', 'Dijkstra with a one-based binary heap of u64 keys')
mark('shortest_paths/std', 'go rust', 'same', 'Dijkstra with a library priority queue of u64 keys')
mark('shortest_paths/std', 'c-handwritten', 'excluded', 'C has no standard priority queue')
mark('alignment/trace alignment/score', CGR, 'same', 'global alignment over a flat i32 table or two rows')
mark('ownership_churn/nested', CGR, 'same', 'copy key and four strings per entry')
mark('ownership_churn/records', CGR, 'same', 'five layers returning records by value')
mark('math_fns/blackscholes math_fns/softmax math_fns/trig', CGR, 'same', 'matching f64 formulas and math calls')
mark('wide_ints/mulhash', CGR, 'same', 'xor both halves of wide product')
mark('wide_ints/pidigits', CGR, 'same', '64-bit limbs and double-width products')
mark('num_text/prices num_text/roundtrip', 'go rust', 'same', 'short decimal and bit check')
mark('num_text/prices num_text/roundtrip', 'c-handwritten', 'different', 'parallel arrays and 17-digit precision')
mark('string_keys/count', 'c-handwritten rust', 'same', 'copy missed keys into map')
mark('string_keys/count', 'go', 'different', 'index into separate counts')
mark('string_keys/sort', CGR, 'same', 'library sort of word and count entries')
mark('output_volume/fasta output_volume/lines', CGR, 'same', 'buffered line writes')
mark('output_volume/print', 'go rust', 'same', 'print each line directly')
mark('output_volume/print', 'c-handwritten', 'different', 'stdout block buffering')
mark('unicode_text/fold', 'go', 'same', 'case fold each line')
mark('unicode_text/fold', 'rust', 'different', 'lowercase instead of fold, separate checksum')
mark('unicode_text/graphemes', 'go rust', 'same', 'count clusters per line')
mark('unicode_text/width', 'rust', 'same', 'measure then truncate')
mark('unicode_text/width', 'go', 'different', 'combined width and truncation pass')
mark('concurrency/pingpong', 'go rust', 'same', 'two unbuffered channels')
mark('concurrency/mapreduce concurrency/lock', 'go rust', 'same', 'one worker per CPU')
mark('concurrency/spawn', 'go', 'same', 'join groups of lightweight tasks')
mark('concurrency/spawn', 'rust', 'excluded', 'OS threads, no lightweight task port')
mark('startup/hello', CGR, 'same', 'print one greeting')
mark('startup/cli', 'go rust', 'same', 'read whole file and count twice')
mark('startup/cli', 'c-handwritten', 'different', 'stream lines and count once')

KERNELS = {key for name in ('byte_hash', 'int_loops', 'index_loops') for key in STANDALONE_PACKAGES[name]}
KERNELS.update(('wide_ints/mulhash', 'ownership_churn/records'))


def port_summary(data):
    """Use the marks saved with the samples; old receipts still render as published."""
    conf, prep = data['config'], data['prepare']
    if conf.get('smoke') or conf.get('pair'):
        return []
    headline = conf.get('headline')
    metric = 'wall_ns' if headline else 'cpu_us'
    groups = {'Ordinary': {}, 'Same work': {}}
    for key, result in data['results'].items():
        row = prep['rows'][key]
        if not row.get('ports'):
            continue
        program = row['package']
        cached = prep['packages'][program].get('cached', {})
        native = chosen(result, 'native', conf['reps'])
        if not native or (base := median(values(native, metric))) <= 0:
            continue
        for lane, mark in row['ports'].items():
            if mark['work'] == 'excluded':
                continue
            samples = cached[lane][key]['samples'] if lane in cached else chosen(result, lane, conf['reps'])
            if not samples or (other := median(values(samples, metric))) <= 0:
                continue
            if not headline and not row['kernel']:
                groups['Ordinary'].setdefault(lane, {}).setdefault(program, []).append(other / base)
            same = groups['Same work'].setdefault(lane, {})
            if mark['work'] == 'same':
                same.setdefault(program, []).append(other / base)
    lines = []
    for label, lanes in groups.items():
        scores = []
        for lane, programs in lanes.items():
            name = {'c-handwritten': 'C', 'go': 'Go', 'rust': 'Rust'}.get(lane, lane_name(lane))
            if not programs:
                scores.append(f'{name} — (0)')
                continue
            rows = [r for ratios in programs.values() for r in ratios]
            by_program = geometric_mean(geometric_mean(ratios) for ratios in programs.values())
            if headline:  # One row per program. The ordinary figures already lead the headline.
                scores.append(f'{name} {by_program:.2f}× ({len(rows)})')
            else:
                scores.append(f'{name} {by_program:.3f}× ({len(programs)}) / {geometric_mean(rows):.3f}× ({len(rows)})')
        if scores:
            unit = 'wall time, rows' if headline else 'CPU time, per program / per row'
            lines.append(f'{label} relative to Kova ({unit}, counts in parentheses): ' + '; '.join(scores) + '.')
    return lines


def release_cpu_summary(pairs):
    """Paired release CPU, one vote per scoreboard program, not per input or generated build-scale row."""
    programs = []
    for _, _, keys in packages():
        ratios = []
        for key in keys:
            if key not in pairs:
                continue
            if not pairs[key]:
                return []  # Don't report a partial comparison after a failed lane.
            base, new = (values(samples, 'cpu_us') for samples in zip(*pairs[key]))
            if min(base + new) <= 0:
                return []
            ratios.append(median(n / b for b, n in zip(base, new)))
        if ratios:
            programs.append(geometric_mean(ratios))
    if not programs:
        return []
    return [f'Release runtime CPU: **{geometric_mean(programs) - 1:+.2%}** '
            f'(scoreboard programs: {len(programs)}). Geometric mean of the median paired new/base ratios '
            'within each program, then across programs.']


def long_row(key):
    """A long row's name in the reports and its rounds in --full unless --reps sets every row's, or None. At five
    rounds, Lox's full inputs and the 200,000-file tree took 80% of a full run's runtime. Lox's take two, so that
    the repeat over spread can catch a bad reading."""
    if key.startswith('lox/') and key.endswith('/full'):
        return "Lox's full inputs", 2
    return ('`loc/200000`', 1) if key == 'loc/200000' else None


# A full run times a row again when its rounds spread more than this in a lane (bench.py --full, targets.py --full).
REPEAT_OVER = .03


def rounds_note(results, reps):
    """' (2 for Lox's full inputs, 1 for `loc/200000`)': the rows that record other rounds than the run's."""
    other = {}
    for key, result in results.items():
        if (n := result.get('reps', reps)) != reps:
            other.setdefault(n, set()).add(long_row(key)[0] if long_row(key) else f'`{key}`')
    notes = [f'{n} for {" and ".join(sorted(names))}' for n, names in sorted(other.items(), reverse=True)]
    return f' ({", ".join(notes)})' if notes else ''


def select(only, full):
    """Rows by exact name, or a package's rows in the mode's set: the default leaves out Lox full inputs
    and every LOC tree but the 5,000-file one."""
    all_rows = [key for _, _, keys in packages() for key in keys]
    mode_rows = all_rows if full else [k for k in all_rows if not k.endswith('/full') and
                                       (not k.startswith('loc/') or k == 'loc/5000')]
    if not only:
        return mode_rows
    selected = set()
    for name in only:
        matches = [k for k in all_rows if k in (name, f'{name}-main')] or [
            k for k in mode_rows if k.startswith(name + '/')]
        if not matches:
            raise ValueError(f'unknown row or package {name!r}; rows: {", ".join(all_rows)}')
        selected.update(matches)
    return [k for k in all_rows if k in selected]


def action_key(key):
    parts = key.split('/')
    if parts[0] == 'lox':
        return f'lox-{parts[2]}-{parts[1]}'
    if parts[0] == 'loc':
        return f'loc-{LOC[parts[1]]}-w1'
    if parts[0] == 'text_walks':
        return f'text-{parts[1]}'
    return key


def digest(path):
    with open(path, 'rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def file_hashes(path, pattern='*'):
    return {str(p.relative_to(path)): digest(p) for p in sorted(path.rglob(pattern)) if p.is_file()}


def verify(path, expected):
    if digest(path) != expected:
        raise ValueError(f'SHA-256 mismatch: {path}')


def require_static(exe):
    elf = capture('readelf', '-lWd', exe)
    if re.search(r'\b(?:INTERP|NEEDED)\b', elf):
        raise ValueError(f'not statically linked: {exe}')
    return elf


class FrozenMissing(SystemExit):
    """The frozen C reference is absent: the run stops with this message, no traceback."""


def frozen_archive(required=True):
    """The archive's path; without it None, or with `required` a stop that says what needs it."""
    archive = FROZEN / 'final-c.tar.zst'
    if archive.is_file():
        return archive
    shared = Path(capture('git', '-C', ROOT, 'rev-parse', '--path-format=absolute', '--git-common-dir'))
    archive_in_main = shared.parent / archive.relative_to(ROOT)
    if archive_in_main.is_file():
        return archive_in_main
    if not required:
        return None
    raise FrozenMissing(
        f'{archive} missing: the frozen C reference is a private capture, not published (it records the capture '
        'machine\'s paths and toolchain). Only the Kova via C and matched C lanes need it; every '
        'other lane reads its in-tree copy (bench/README.md, "Frozen C reference").')


def oracle_rows():
    """The rows the in-tree copy defines: all but the standalone rows, which read nothing frozen."""
    return [k for k in select(None, True) if k not in STANDALONE_OUTPUTS]


def in_tree(m):
    """Whether a manifest is the in-tree copy, without the C capture."""
    return 'archive_sha256' in m


def captured_kova(m, graph):
    """A graph's captured Kova application: its `.kova` files' SHA-256 by path in the package. The in-tree copy
    holds it as `kova`; the archive's manifest, as files under the captured build's source directory."""
    clang = m['graphs'][graph]['clang']
    if 'kova' in clang:
        return clang['kova']
    # Check the application, not std: the compiler and std are under test.
    captured = clang['capture']['argv'][-1].split('/source/', 1)[1]
    prefix = f'graphs/{graph}/clang/tree/source/{captured}/'
    return {p.removeprefix(prefix): sha for p, sha in m['files'].items() if p.startswith(prefix) and p.endswith('.kova')}


def oracle_paths(actions):
    """The archive paths of the actions' inputs and expected outputs, without one inside another."""
    paths = set()
    for a in actions:
        if 'input' in a:
            paths.add('oracle/' + a['input'])
        if a['kind'] == 'loc':
            paths.add('oracle/fixtures/' + a['expected'])
    return outermost(paths)


def outermost(paths):
    return {p for p in paths if not any(str(parent) in paths for parent in Path(p).parents)}


def tree_digest(hashes, path):
    """The digest of a directory input: of its files' SHA-256 by archive path."""
    files = {name: sha for name, sha in hashes.items() if name.startswith(path + '/')}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def input_digest(m, path):
    """A directory input's digest (tree_digest) from manifest `m`."""
    return m['made'][path] if path in m.get('made', {}) else tree_digest(m['files'], path)


def zig_lib():
    text = sp.run(['zig', 'env'], check=True, capture_output=True, text=True).stdout
    return Path(re.search(r'\.lib_dir = "([^"]+)"', text)[1])


def make(path, dest):
    """Make the MADE input at archive path `path` as `dest`."""
    recipe = MADE[path]
    if 'generate' in recipe:
        generate(dest, recipe['generate'])
    else:
        shutil.copytree(zig_lib() / recipe['zig_lib'], dest, symlinks=True)


def oracle_manifest(m, archive_sha256):
    """The in-tree copy of the archive's manifest `m`: ORACLE_FIELDS for oracle_rows, LOX_DIAGNOSTICS and the
    llm_server build row's source check, with MADE inputs by digest."""
    actions = {key: m['actions'][key] for key in sorted({*map(action_key, oracle_rows()), *LOX_DIAGNOSTICS})}
    graphs = sorted({*(a['graph'] for a in actions.values()), 'llm_server'})
    paths = {p for p in oracle_paths(actions.values()) if p not in MADE}
    within = tuple(p + '/' for p in paths)
    made = {p: tree_digest(m['files'], p) for p in MADE}
    links = (*within, *(p + '/' for p in made))
    copied = {'actions': actions,
              'graphs': {g: {'clang': dict(hash_return_address=m['graphs'][g]['clang']['hash_return_address'],
                                           kova=captured_kova(m, g))} for g in graphs},
              'files': {p: sha for p, sha in m['files'].items() if p in paths or p.startswith(within)},
              'links': {p: target for p, target in m['links'].items() if p.startswith(links)}}
    return dict(archive_sha256=archive_sha256, made=made, **{k: copied.get(k, m[k]) for k in ORACLE_FIELDS})


def write_oracle():
    """Rewrite the in-tree copy (ORACLE) from the archive."""
    archive = frozen_archive()
    sha = (FROZEN / 'final-c.tar.zst.sha256').read_text().split()[0]
    verify(archive, sha)
    m = oracle_manifest(json.loads(sp.check_output(['tar', '-I', 'zstd', '-xOf', archive, 'final/manifest.json'])), sha)
    if ORACLE.exists():
        shutil.rmtree(ORACLE)
    ORACLE.mkdir()
    copied = sorted(p for p in oracle_paths(m['actions'].values()) if p not in MADE)
    sp.run(['tar', '-I', 'zstd', '-xf', archive, '-C', ORACLE, '--strip-components=2',
            *('final/' + p for p in copied)], check=True)
    (ORACLE / 'manifest.json').write_text(json.dumps(m, indent=1, sort_keys=True) + '\n')


def open_frozen(out, keys, references, build_graphs=(), build_keys=()):
    """Put what the rows `keys` read under out/final, checked against the manifest, and return the manifest: the
    archive's where the C lanes need it (`references`: their runtime binaries; the build graphs and build rows'
    graphs: their trees) and it is present, else the in-tree copy's."""
    archive = frozen_archive(required=False) if references or build_graphs or build_keys else None
    final = out / 'final'
    if archive is None:
        raw = (ORACLE / 'manifest.json').read_bytes()
        m = json.loads(raw)
        paths = oracle_paths(m['actions'][action_key(k)] for k in keys)
        for p in sorted(paths):
            source, dest = ORACLE / p.removeprefix('oracle/'), final / p
            dest.parent.mkdir(parents=True, exist_ok=True)
            if p in MADE:
                make(p, dest)
            elif source.is_dir():
                shutil.copytree(source, dest, symlinks=True)
            else:
                shutil.copyfile(source, dest)
    else:
        verify(archive, (FROZEN / 'final-c.tar.zst.sha256').read_text().split()[0])
        tar = ['tar', '-I', 'zstd']
        raw = sp.check_output([*tar, '-xOf', archive, 'final/manifest.json'])
        m = json.loads(raw)
        actions = [m['actions'][action_key(k)] for k in keys]
        paths = oracle_paths(actions)
        if references:
            for graph in {a['graph'] for a in actions}:
                paths.add(f'graphs/{graph}/clang/stored')
                paths.add(c_source(graph, m).as_posix())
            paths.add('oracle/hash-entropy.so')
        for graph in {*build_graphs, *(m['actions'][action_key(k)]['graph'] for k in build_keys)}:
            paths.add(f'graphs/{graph}/clang/tree')
        # Tar consumes descendants when selecting a directory; do not ask for a child twice.
        paths = outermost(paths)
        if paths:
            sp.run([*tar, '-xf', archive, '-C', out, *('final/' + p for p in sorted(paths))], check=True)
    (out / 'frozen-manifest.json').write_bytes(raw)
    if m['format'] != 3 or m['canonical'] != 'clang':
        raise ValueError('unexpected frozen manifest')
    made = [p for p in paths if p in m.get('made', {})]
    within_made = tuple(p + '/' for p in made)
    directories = tuple(p + '/' for p in paths if (final / p).is_dir())
    expected = {name: sha for name, sha in m['files'].items() if name in paths or name.startswith(directories)}
    expected_links = {name: target for name, target in m['links'].items()
                      if name in paths or name.startswith(directories)}
    found = {}
    for p in final.rglob('*'):
        name = str(p.relative_to(final))
        if p.is_symlink():
            if expected_links.pop(name, None) != os.readlink(p):
                raise ValueError(f'unexpected fixture symlink: {p}')
        elif p.is_file():
            if name.startswith(within_made):
                found[name] = digest(p)
            else:
                verify(p, expected.pop(name))
    if expected or expected_links:
        raise ValueError(f'missing frozen files: {list(expected or expected_links)[:3]}')
    for p in made:
        if tree_digest(found, p) != m['made'][p]:
            how = 'bench/loc/generate.py' if 'generate' in MADE[p] else f"Zig 0.17.1's lib/ ({zig_lib()})"
            raise ValueError(f'{p}: the input made from {how} differs from the frozen one')
    return m


def c_source(graph, m):
    steps = [s for s in m['graphs'][graph]['clang']['steps'] if s.get('kind') == 'compile']
    if len(steps) != 1 or 'main.c' not in steps[0]['argv']:
        raise ValueError(f'{graph}: matched C only supports captured single-TU main graphs')
    return Path('graphs', graph, 'clang/tree', steps[0]['cwd'], 'main.c')


# Only these exact source changes may be compared against the captured C build.
# Each affected row still has to pass the captured oracle.
SOURCE_CHANGES = {
    'sort-main': ({'records.kova': '980986b3a0e9f1638f3131718bdb95778b3361be2efa3efbba08f3ca60d040a5',
                   'main.kova': '49fb60b672ba4b7bf87c58a9ce2e1838f1c5d31eed8ce2a966f01688f4bbe4c7'},
                  'the comparator sort is spelled sort_by; same comparator and stable sort; prints the checksum the capture asserted; comments refilled'),
    'map-main': ({'main.kova': '5000923612ab9bd94083eb300041128e38855ad6f0004cb303d024651de240f2'},
                 'key pairs using keys.chunks(2), with unchanged removals; prints the checksum the capture asserted; comments refilled'),
    'trees-main': ({'main.kova': 'a98de918b2735584d8cb5b87d1c0dec6c3f9ff94d8b1a12fd99a4010fd51fb8a',
                    'trees.kova': '946debe457ea5a99f75d11874c07b2703c876fba124e5d08aff0e7d96e0e2a1e'},
                   'loop and match syntax differ from the capture; prints the checksum the capture asserted; comments refilled'),
    'lru-main': ({'main.kova': '12d8c2c55c4347ebea883964e02ed68785cc47fd5eb6340c66594c9a62047dd9'},
                 'prints the checksum the capture asserted; comments refilled'),
    'json-main': ({'json.kova': '3b58646db1cfb5f780e85fa8dc585fb0c6c0fd2381bbfb9e1e7a3ceaf4e68b42',
                   'main.kova': 'c38dd51e976d5e926fbd5c5d2a027440ec82f0ac34e87e167dc0105a6965a8de',
                   'parse.kova': '48e90b9441c32b9e3ada4f7b3b2355f1b59bcb3e51fbf57c6872f8e5f909ce2e',
                   'write.kova': '9e9ded6ed87856d520b5e14893cffae155dd4ff3744b38ab0308babf33604b6a'},
                  'match syntax, range bounds, result spelling, byte indexing, the byte-to-string constructor name and the test comparison testing::expect(a == b) differ from the capture; strings are built in place and unescaped runs copied whole; comments refilled'),
    'sieve-main': ({'main.kova': '42eb7260ed9cdb273740f700b140b135ad658d6fe9cc15be0a918684be71bd38'},
                   'three-part loops as condition loops; prints the checksum the capture asserted; comments refilled'),
    'set-main': ({'main.kova': '907ec1f658ff41be78ffab5bd68a724bf57c1bb58656c06bd579b10116667cbb'},
                 'range bounds parenthesised; the test comparison is spelled testing::expect(a == b)'),
    'loc': ({'src/count.kova': 'ebc8d37066f6fc21f8a9539ca8dc135f701f5b7a9a1f0064f898f5acaead657f',
             'src/main.kova': '975f4a7ca323d3301c5ad65348d96fada7b97a4fffa19c7b75745bc2535b77bf'},
            'worker task group, match syntax, the byte-to-string constructor name and the comparator sort spelled sort_by differ from the capture; text uses growable String builders; comments refilled'),
    'lox': ({'src/classes.kova': '97388c92b42b3ff63f6497722c8f78e7cac294e18a70c166627669d5d3ebf923',
             'src/interpreter.kova': '734ec1a0fb1cbee9b86e9a42953db74dc6e09d44c387473a44a932577d3b056a',
             'src/interpreter.test.kova': 'cd0ae1d2e53b84ef6b0a78f10e14e51eb27a6c64abad914363de569488f68a1f',
             'src/main.kova': '951d6aa396074a660ef094521f2b693165826d28c96354fe65980fa36697fa1d',
             'src/number.kova': '3c6be3d2c9dfe310f49a20522d22a7dd51b9868faec3d4412feb41487d867063',
             'src/parser.kova': 'af8a7d4d985b112a27282e16d78fb7accfc5970a7ca4a1063266f423c509a65f',
             'src/resolver.kova': '30a8c73bf93974fc551ca474c545eaa17097c5e23373d86ac9350356b99f6f4d',
             'src/scanner.kova': 'f3d98815e8536b1c5a4ea6a5af44f38e3b6cb09053405f7b88fed8d498538c8d',
             'src/value.kova': '65cd9441598b0945df23b5cd19ed72a088a7e46675fd62b32812c67843e110b9'},
            'match and result spelling, parenthesized range bounds, direct byte indexing, branch-initialized lets and declared equality; comments refilled'),
    'text-walks': ({'main.kova': '2c0b682e703a67dacb7fbcd4d15faccb4e9a29b9d8ff79e36d1e23e84b735f26'},
                   'fixture comment and growable String text builder'),
    'llm_server': ({'src/main.kova': 'fe03a27d3bc8d026a4a931a8305b209e9534a296f30a5e84542d33001aaa7e9c',
                    'src/proxy.test.kova': 'af118be8b6ff52f78b21b986145c46a260769cb4fa1bbe93e23fb8f64acadbd8',
                    'src/server.kova': '6965e5e4c1a83ce726eeee4fdb02c9d5a26bf4a9ed1e44a5ed9e13d9b03a1fa1',
                    'src/server.test.kova': '57e1eef230524c3f8325536152fadc563352d6e5c429b424ee3fe516e40ff8ae'},
                   'HTTP header accessor, JSON error type, match syntax, test I/O, test result spelling and the test comparison testing::expect(a == b) differ from the capture; text uses growable String builders; '
                   'the proxy keeps compressed bodies as sent; comments refilled'),
}


def require_frozen_source(m, graph, source):
    """Refuse a Kova application that differs from the frozen capture, unless SOURCE_CHANGES allows exactly that
    drift; return the report label for an allowed drift, else None."""
    expected = captured_kova(m, graph)
    # Flat captures name files from the root module; packaged sources put that module in src/.
    if all('/' not in p for p in expected):
        source = {p.removeprefix('src/'): sha for p, sha in source.items()}
    changed = sorted(p for p in source.keys() | expected.keys() if source.get(p) != expected.get(p))
    allowed, reason = SOURCE_CHANGES.get(graph, ({}, None))
    refused = [p for p in changed if p not in allowed or allowed[p] != source.get(p)]
    if not expected or refused:
        raise ValueError(f'{graph}: Kova application differs from frozen capture: {", ".join(refused or changed)}')
    return f'source changed since capture: {", ".join(changed)} ({reason})' if changed else None


def marked(name, changed):
    """A summary-table cell for a row whose ratios rest on an allowed source change (require_frozen_source's label)."""
    return f'{name} (source edited after its Kova via C capture)' if changed else name


def lane_name(lane):
    """A lane as reports name it. The frozen reference's key, `clang`, would read as C: it is Kova's own programs,
    compiled to C by Kova's earlier back end and then by Clang."""
    names = {'clang': 'Kova via C', 'zig': 'Zig ReleaseFast', 'cpp': 'C++', 'zig-port': 'Zig ReleaseSafe', 'blood': 'Blood',
             UNCHECKED_LANE: 'Kova checks off'}
    return names.get(lane, lane)


def runtime(kova):
    return Path(kova).parent / 'kova-runtime/x86_64-linux-musl'


def matched_runtime(kova):
    return {name: digest(runtime(kova) / name) for name in MATCHED_RUNTIME}


def unchecked_package(src, dest):
    """Copy the package afresh, changing only the release check setting and rebasing local dependency paths."""
    home = src.resolve()
    scratch = dest.resolve()
    if scratch.is_relative_to(home):
        raise ValueError('the checks off copy needs a run directory outside the source package')
    prefix = os.path.relpath(home, scratch)
    manifest = src / 'kova.toml'
    lines = manifest.read_bytes().decode().split('\n')
    table = release_at = None
    set_checks = False
    for i, line in enumerate(lines):
        text = line.rstrip('\r')
        if header := re.fullmatch(r'[ \t]*\[([^\]]+)\][ \t]*(?:#.*)?', text):
            table = header[1].strip(' \t')
            if table == 'release':
                release_at = i
        elif table == 'deps':
            # Kova path dependencies have one field on one line. Keep their paths relative to the original package,
            # including dependencies inside it: a dependency's own relative paths then still resolve from its home.
            dep = re.match(r'[ \t]*[\w-]+[ \t]*=[ \t]*\{[ \t]*path[ \t]*=[ \t]*"([^"\r\n]+)"', text)
            if dep and not Path(dep[1]).is_absolute():
                if any(c in prefix for c in '"\r\n'):
                    raise ValueError(f'{manifest}: cannot rebase a dependency path through {prefix!r}')
                lines[i] = line[:dep.start(1)] + prefix + '/' + line[dep.start(1):]
        elif table == 'release':
            checks = re.fullmatch(r'[ \t]*checks[ \t]*=[ \t]*(true|false)[ \t]*(?:#.*)?', text)
            if checks:
                if checks[1] == 'false':
                    raise ValueError(f'{manifest} already disables release checks')
                lines[i] = line[:checks.start(1)] + 'false' + line[checks.end(1):]
                set_checks = True
    if release_at is None:
        if lines[-1]:
            lines.append('')
        lines.extend(('[release]', 'checks = false', ''))
    elif not set_checks:
        lines.insert(release_at + 1, 'checks = false')
    shutil.copytree(src, dest, symlinks=True, ignore=shutil.ignore_patterns('kova-out'))
    copied = dest / manifest.name
    copied.unlink()  # Never write through a copied symlink.
    copied.write_bytes('\n'.join(lines).encode())
    return dest


def reference_source(package, lane):
    """The checkout directory a C or port lane builds from, or None if the package has none."""
    src = BENCH / package_dir(package) / ('c' if lane == 'c-handwritten' else lane)
    return src if src.is_dir() else None


def compiler_info(kova):
    bundle = runtime(kova)
    archives = sorted([*bundle.glob('*.a'), *bundle.glob('crt1.o')])
    return {'path': str(kova), 'sha256': digest(kova), 'runtime': {p.name: digest(p) for p in archives}}


def provenance(out, m):
    return {'git': m['source_git'], 'manifest': digest(out / 'frozen-manifest.json'),
            'archive': m.get('archive_sha256') or (FROZEN / 'final-c.tar.zst.sha256').read_text().split()[0],
            'toolchains': m.get('toolchains'), 'seed': m['hash_entropy']['bytes'], 'in_tree': in_tree(m)}


def cpu_config(text):
    # Exclude live frequency and per-boot calibration, including when comparing older receipts.
    return '\n'.join(line for line in text.splitlines() if not line.startswith(('CPU(s) scaling MHz:', 'BogoMIPS:')))


def tools(timing_cpu=TIMING_CPU):
    result = {'kernel': capture('uname', '-srvmo'), 'cpu': cpu_config(capture('lscpu')),
              'build_affinity': sorted(os.sched_getaffinity(0)), 'measurement_cpu': timing_cpu}
    policy = Path(f'/sys/devices/system/cpu/cpu{timing_cpu}/cpufreq')
    result['cpu_policy'] = {name: p.read_text().strip() for name in
                            ('scaling_governor', 'scaling_min_freq', 'scaling_max_freq', 'energy_performance_preference')
                            if (p := policy / name).is_file()}
    # Counter collection is optional; even a broken perf must not stop preparation.
    if shutil.which('perf'):
        try:
            version = sp.check_output(['perf', '--version'], stderr=sp.DEVNULL, text=True, timeout=5).strip()
            if version:
                result['perf'] = version.splitlines()[0]
        except (OSError, sp.SubprocessError):
            pass
    for tool, flag in [('zig', 'version'), ('go', 'version'), ('rustc', '--version'), ('cargo', '--version'),
                       ('blood', '--version'), ('ldd', '--version'),
                       ('clang', '--version'), ('clang++', '--version'), ('cc', '--version')]:
        if shutil.which(tool):
            result[tool] = capture(tool, flag).splitlines()[0]
    if shutil.which('zig'):
        # The LLVM that compiles Zig's programs: the Clang that `zig cc` bundles has its version.
        result['zig_llvm'] = re.search(r'clang version (\S+)', capture('zig', 'cc', '--version'))[1]
    if shutil.which('clang++') and (library := libstdcxx()):
        result['libstdc++'] = library
    return result


def libstdcxx():
    """The libstdc++ the C++ lane compiles against, as `libstdc++ 15 (20260722)`: its major release and the date of
    its GCC snapshot, which names one release. None if clang++ uses another library or has none."""
    macros = sp.run(['clang++', *CXX_FLAGS, '-x', 'c++', '-E', '-dM', '-'], input='#include <version>\n',
                    capture_output=True, text=True, env=dict(os.environ, LC_ALL='C')).stdout
    release, date = (re.search(fr'^#define {macro} (\d+)$', macros, re.M)
                     for macro in ('_GLIBCXX_RELEASE', '__GLIBCXX__'))
    return f'libstdc++ {release[1]} ({date[1]})' if release and date else None


def session(cmd, *, timeout, **kw):
    """A timeout or interruption must stop the launcher's descendants too."""
    with sp.Popen(cmd, start_new_session=True, **kw) as child:
        try:
            stdout, stderr = child.communicate(timeout=timeout)
        except BaseException:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            raise
        return sp.CompletedProcess(cmd, child.returncode, stdout, stderr)


def logged(cmd, out, **kw):
    with out.open('w') as log:
        code = session(cmd, stdout=log, stderr=sp.STDOUT, timeout=180, **kw).returncode
    if code:
        raise sp.SubprocessError(logged_failure(cmd, code, out))


def binary(exe, **info):
    return {'exe': str(exe), 'sha256': digest(exe), **info}


def matched(out, package, graph, m, kova):
    source = out / 'final' / c_source(graph, m)
    dest = package / 'matched'
    dest.mkdir()
    exe, obj, linkmap = (dest / n for n in ('program', 'main.o', 'link.map'))
    step = next(s for s in m['graphs'][graph]['clang']['steps'] if s.get('kind') == 'compile')
    flags = [a for a in step['argv'][:step['argv'].index('-c')] if not a.startswith('--param=')]
    cc = ['zig', 'cc', '-target', 'x86_64-linux-musl', '-fno-pic', '-fno-pie', *flags, '-c', str(source), '-o', str(obj)]
    bundle = runtime(kova)
    crt, *libs = (bundle / name for name in MATCHED_RUNTIME)
    link = ['zig', 'ld.lld', '-static', '-nostdlib', '--gc-sections', '-Map=' + str(linkmap), '-o', str(exe),
            str(crt), str(obj), *map(str, libs)]
    env = dict(os.environ, LC_ALL='C', ZIG_LOCAL_CACHE_DIR=str(dest / 'zig-local'),
               ZIG_GLOBAL_CACHE_DIR=str(out / 'zig-cache'))
    logged(cc, dest / 'cc.log', env=env)
    logged(link, dest / 'link.log', env=env)
    require_static(exe)
    nm = capture('nm', '--defined-only', exe)
    (dest / 'symbols').write_text(nm + '\n')
    symbols = {p[2]: p[0] for s in nm.splitlines() if len(p := s.split()) == 3}
    bind = linkmap.read_text()
    if ('malloc' not in symbols or not any(symbols.get(alias) == symbols['malloc'] for alias in ('mi_malloc', 'c.malloc'))
            or not re.search(r'libkova-heap\.a\([^\n]+\):\(\.text[^\n]*\)[^\n]*\n(?:[^\n]*\n){0,12}[^\n]*\bmalloc\b', bind)):
        raise ValueError(f'malloc not proven to use the shipped heap: {linkmap}')
    return binary(exe, build=[cc, link], runtime=matched_runtime(kova),
                  io=m['graphs'][graph]['clang']['io_backend'])


def go_offline_env():
    env = dict(GOTOOLCHAIN='local', GOPROXY='off', GOSUMDB='off', GOENV='off', GOWORK='off', CGO_ENABLED='0')
    if 'GOMODCACHE' in os.environ:
        env['GOMODCACHE'] = os.environ['GOMODCACHE']
    return env


def port(package, src, lane):
    dest = package / lane
    dest.mkdir()
    env = dict(PATH=os.environ['PATH'], LC_ALL='C', HOME=str(Path.home()))
    env.update(PORT_ENV.get(package.name, {}).get(lane, {}))
    if lane == 'go':
        env.update(go_offline_env(), GOCACHE=str(package.parent.parent / 'go-cache'))
        exe = dest / 'program'
        cmd = ['go', 'build', '-p', '2', '-trimpath', '-o', str(exe), '.']
    elif lane == 'blood':
        # Blood defaults to x86-64-v3 and may load a different libLLVM. Use the recorded Clang.
        env.update(BLOOD_CPU='generic', BLOOD_CC='clang', HOME=str(dest))
        exe = dest / 'program'
        cmd = ['blood', 'build', '--release', '-o', str(exe)]
    elif lane == 'cpp':
        exe = dest / 'program'
        cmd = ['clang++', '-o', str(exe), str(src / 'main.cpp'), *CXX_FLAGS]
    elif lane == 'zig-port':
        # Each port's build.zig names its executable after the workload.
        exe = dest / 'bin' / package.name
        cmd = [*ZIG_BUILD, '--prefix', str(dest), '--cache-dir', str(dest / 'cache'), '-j2']
    else:
        env.update({k: os.environ[k] for k in ('RUSTUP_HOME', 'CARGO_HOME') if k in os.environ})
        env['CARGO_TARGET_DIR'] = str(dest / 'target')
        exe = dest / 'target/release' / re.search(r'^name = "([^"]+)"', (src / 'Cargo.toml').read_text(), re.M)[1]
        cmd = ['cargo', 'build', '--release', '--locked', '--offline', '-j2']
    logged(cmd, dest / 'build.log', env=env, cwd=src)
    # The C++ programs load libstdc++ and the C library: record which.
    host = dict(host=verify_host(exe, None)) if lane == 'cpp' else {}
    return binary(exe, build=cmd, build_env=env, source=file_hashes(src), **host)


def c_flags(name):
    # An unused dynamic library would change startup cost, even though no code calls it.
    return C_FLAGS if name in PACKAGE_DIRS else (*C_FLAGS, '-lm')


def handwritten(package, src, host_inputs):
    source = file_hashes(src)
    want = HANDWRITTEN.get(package.name)
    if not want or source != {'main.c': want}:
        raise NotComparable('C port source is not qualified for this scoreboard input')
    dest = package / 'c-handwritten'
    dest.mkdir()
    exe = dest / 'program'
    cmd = ['clang', '-o', str(exe), str(src / 'main.c'), *c_flags(package.name)]
    env = dict(PATH=os.environ['PATH'], LC_ALL='C')
    logged(cmd, dest / 'build.log', env=env)
    return binary(exe, build=cmd, build_env=env, source=source, host=verify_host(exe, host_inputs),
                  hash_entropy='none: deterministic unkeyed hash' if package.name in ('map', 'lru') else 'none')


def frontend_fixture(out):
    snapshot, manifest = frontend_row.fixture(out)
    if not manifest.is_file():
        verify(frontend_row.SNAPSHOT, frontend_row.SHA256)
        frontend_row.extract(out)
    return snapshot, manifest


def zig_frontend(out, package, src):
    snapshot, _ = frontend_fixture(out)
    dest = package / 'zig'
    dest.mkdir()
    cmd = ['zig', 'build', '--build-file', str(src / 'build.zig'), f'-Dupstream-src={snapshot / "src"}',
           '-Doptimize=ReleaseFast', '-Dcpu=baseline', '--prefix', str(dest), '--cache-dir', str(dest / 'cache'), '-j2']
    logged(cmd, dest / 'build.log', cwd=dest)
    return binary(dest / 'bin/zig-bench', build=cmd, build_cwd=str(dest), source=file_hashes(src, '*.zig'))


def prepare_lanes(out, package, graph, m, lanes, errors, excluded, kova, wanted):
    seed = m['hash_entropy']['bytes'] if graph else None
    hashed = bool(graph and m['graphs'][graph]['clang']['hash_return_address'] is not None)
    if hashed:
        for lane in ('native', UNCHECKED_LANE, 'base'):
            if lane in lanes:
                lanes[lane].update(seed=seed, entropy='getrandom8')
    for lane in wanted:
        if lane in C_LANES and in_tree(m):
            excluded[lane] = NEEDS_ARCHIVE
            continue
        try:
            src = reference_source(package.name, lane)
            if lane not in ('clang', 'matched') and src is None:
                raise ValueError(f'{package.name}: missing {lane} port')
            if lane == 'clang':
                exe = out / f'final/graphs/{graph}/clang/stored'
                verified = verify_host(exe, m['host_inputs'])
                b = binary(exe, host=verified, io=m['graphs'][graph]['clang']['io_backend'])
                site = m['graphs'][graph]['clang']['hash_return_address']
                if site is not None:
                    b.update(seed=seed, site=site, interposer=str(out / 'final/oracle/hash-entropy.so'))
            elif lane == 'c-handwritten':
                # Pinned to the capture's system libraries, as the Kova via C lane it is compared with.
                b = handwritten(package, src, m['host_inputs'] if graph and not in_tree(m) else None)
            elif lane == 'zig':
                b = zig_frontend(out, package, src)
            elif lane == 'matched':
                b = matched(out, package, graph, m, kova)
                if hashed:
                    b.update(seed=seed, entropy='getrandom8')
            else:
                b = port(package, src, lane)
                # C++, Zig and Blood's hash maps take no random seed.
                if graph and lane == 'go':
                    b.update(seed=seed * 2, entropy='aux')
                elif graph and lane == 'rust':
                    seed_rust(out, b, seed * 2, required=hashed)
            lanes[lane] = b
        except NotComparable as e:
            (excluded if graph else errors)[lane] = str(e)
        except (KeyError, OSError, ValueError, sp.SubprocessError) as e:
            errors[lane] = str(e)


def verify_host(exe, host_inputs):
    elf = capture('readelf', '-lW', exe)
    if not (interp := re.search(r'\[Requesting program interpreter: (/[^\]]+)\]', elf)):
        raise ValueError(f'{exe}: no ELF interpreter')
    loader = interp[1]
    def host_digest(path):
        if host_inputs is None:
            return digest(Path(path))
        if path not in host_inputs:
            raise ValueError(f'{exe}: unpinned dynamic dependency: {path}')
        verify(Path(path), host_inputs[path])
        return host_inputs[path]

    verified = {loader: host_digest(loader)}
    listing = sp.check_output([loader, '--list', str(exe)], text=True, env={'LC_ALL': 'C'})
    for line in listing.splitlines():
        item = line.strip().split(' => ')[-1].split()[0]
        if item == 'linux-vdso.so.1':
            continue
        if not item.startswith('/'):
            raise ValueError(f'{exe}: unresolved dynamic dependency: {line.strip()}')
        verified[item] = host_digest(item)
    return verified


def build_launcher(out):
    exe = out / 'seed-launch'
    logged(['cc', '-O2', '-Wall', '-Wextra', '-Werror', str(Path(__file__).with_name('scoreboard_seed.c')),
            '-o', str(exe)], out / 'seed-launch.log')
    return binary(exe)


def seed_rust(out, binary, seed, *, required):
    symbols = capture('nm', '-S', '--defined-only', '--demangle', binary['exe'])
    if 'std::sys::random::linux::hashmap_random_keys' not in symbols:
        if required:
            raise ValueError('expected Rust hash entropy but its symbol is not identifiable')
        return
    match = re.search(r'^([0-9a-f]+) ([0-9a-f]+) [Tt] std::sys::random::linux::getrandom$', symbols, re.M)
    if not match:
        raise ValueError('Rust hash entropy site is not identifiable for this toolchain')
    start, size = (int(n, 16) for n in match.groups())
    shim = out / 'rust-seed.so'
    if not shim.exists():
        logged(['cc', '-O2', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC',
                str(Path(__file__).with_name('scoreboard_rust_seed.c')), '-o', str(shim), '-ldl'],
               out / 'rust-seed.log')
    binary.update(seed=seed, rust_shim=str(shim), hash_range=[f'{start:x}', f'{start + size:x}'])


def runtime_argv(action, *command):
    argv = [*command, *action['argv']]
    if action.get('discard_stdout'):
        # Capture the checksum on the original stdout, and give the program a redirected fd 1.
        # Any other stderr text still fails the checksum oracle.
        return ['/bin/sh', '-c', 'exec "$@" 2>&1 >/dev/null', 'sh', *argv]
    return argv


def launch(launcher, exe, action, binary, log, env):
    if 'rust_shim' in binary:
        path = log.with_suffix('.seed')
        path.touch(exist_ok=False)
        lo, hi = binary['hash_range']
        env = dict(env, SCORE_PRELOAD=binary['rust_shim'], SCORE_HASH_START=lo, SCORE_HASH_END=hi,
                   SCORE_HASH_EXE=exe, SCORE_HASH_BYTES=binary['seed'], SCORE_HASH_LOG=str(path))
    if 'interposer' in binary:
        just = log.with_suffix('.seed')
        just.touch(exist_ok=False)
        env = dict(env, SCORE_PRELOAD=binary['interposer'], FROZEN_HASH_SITE=binary['site'], FROZEN_HASH_EXE=exe,
                   FROZEN_HASH_BYTES=binary['seed'], FROZEN_HASH_LOG=str(just))
    return runtime_argv(action, launcher, binary.get('entropy', 'none'), binary.get('seed', '0' * 16),
                        str(log.with_suffix('.seed')), exe), env


def verify_seed(binary, log):
    if 'seed' in binary:
        seed = bytes.fromhex(binary['seed'])
        observed = log.with_suffix('.seed').read_bytes()
        count, rem = divmod(len(observed), len(seed))
        if rem or not count or observed != seed * count or (count != 1 and 'rust_shim' not in binary):
            raise ValueError(f'pinned entropy was not observed: {log}.seed')
        return count
    return 0


def generated_log(out, lines, sha256):
    """The regex log row's input under `out`: generated once (bench/regex_logs/generate.py, its default seed),
    then checked against the digest it had when the row's expected output was recorded."""
    path = out / 'inputs' / f'access-{lines}.log'
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        partial = path.with_suffix('.partial')
        generate_log(partial, lines)
        partial.replace(path)
    if digest(path) != sha256:
        raise ValueError(f'{path}: the input made by bench/regex_logs/generate.py differs from the recorded one')
    return path


STARTUP_CLI_SHA256 = '7edba94a8d6d5832491666825001955ef323f80bb0b839e70bfe431edeae0979'


def startup_cli_fixture(out):
    path = out / 'inputs' / 'startup-cli.txt'
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b'  the quick brown fox\tjumps over the lazy dog\n\nwords\tand lines\n' * 64 + b'last line')
    verify(path, STARTUP_CLI_SHA256)
    return path


def action(out, m, key):
    if key in STANDALONE_OUTPUTS:
        a = dict(kind='checksum', graph=key, argv=[]) | STANDALONE_OUTPUTS[key]
        if key == frontend_row.ROW:
            a.update(argv=list(map(str, frontend_fixture(out))), input_sha256=frontend_row.SHA256)
        if key == 'startup/cli':
            a.update(argv=[*a['argv'], str(startup_cli_fixture(out))], input_sha256=STARTUP_CLI_SHA256)
        if log := a.pop('log', None):
            a['argv'] = [str(generated_log(out, **log))]
            a['input_sha256'] = log['sha256']
        return a
    a = m['actions'][action_key(key)].copy()
    a['argv'] = a.get('argv', [])
    if 'input' in a:
        path = out / 'final/oracle' / a['input']
        a['argv'] = [str(path)]
        if path.is_dir():
            a['input_sha256'] = input_digest(m, 'oracle/' + a['input'])
        else:
            a['input_sha256'] = digest(path)
    if a['kind'] == 'loc':
        a['expected'] = (out / 'final/oracle/fixtures' / a['expected']).read_text()
    return a


def warm_fixture(action):
    if action['kind'] == 'loc':
        for root, dirs, files in os.walk(action['argv'][0]):
            dirs[:] = [n for n in dirs if not n.startswith('.') and n not in ('node_modules', 'target', 'zig-out')]
            for name in files:
                if not name.startswith('.') and (path := Path(root) / name).is_file():
                    with path.open('rb') as f:
                        while f.read(1 << 20):
                            pass


def oracle(a, lane, output):
    if a['kind'] == 'frontend':
        header, _, _ = output.partition(b'\n')
        if header + b'\n' != a['expected'].encode():
            raise ValueError(f'{lane}: front-end output differs: {header[:240]!r}')
        frontend_row.phase_ns(output)
        return a['work']
    if a['kind'] == 'checksum':
        if 'expected_sha256' in a:
            actual, expected = hashlib.sha256(output).hexdigest(), a['expected_sha256']
        else:
            actual, expected = output, a['expected'].encode()
        if actual != expected:
            raise ValueError(f'{lane}: output failed checksum oracle: {actual[:240]!r} != {expected!r}')
        return a['work']
    text = output.decode()
    if a['kind'] == 'quiet':
        # Every program prints the checksum except a Kova main that checks it inside the program and prints
        # nothing: the captured build's, a base revision's from before its main printed, and today's json and set.
        want = f"{a['checksum']}\n"
        checks_itself = lane in ('base', *C_LANES) or (
            a['graph'] in QUIET_MAINS and lane in ('native', 'new', UNCHECKED_LANE, 'llvm-o2-release'))
        if text == want or (text == '' and checks_itself):
            return CHECKSUM_WORK[a['graph'].removesuffix('-main')]
        if lane == 'c-handwritten':
            raise NotComparable(f'C port checksum {text[:80]!r} differs from scoreboard {want!r}')
    elif a['kind'] in ('text', 'timed-checksum'):
        # The checksum, then the number of times the program reports (one unless the row says otherwise).
        checksum = a.get('lane_checksums', {}).get(lane, a['checksum'])
        if re.fullmatch(fr"{checksum}( [0-9]+){{{a.get('times', 1)}}}\n", text):
            return TEXT_WORK[a['argv'][0]] if a['kind'] == 'text' else a['work']
    elif a['kind'] == 'loc':
        if text == a['expected']:
            total = next(row.split('\t') for row in text.splitlines() if row.startswith('Total\t'))
            return int(total[1])
    elif a['kind'] == 'lox':
        name, rows = a['benchmark'], text.splitlines()
        want_rows = 6 if name in ('equality', 'string_equality') else 3 if name == 'zoo_batch' else len(a['expected']) + 1
        if len(rows) == want_rows:
            try:
                if (lox_signature(output, name, a['size']) == a['expected'] and
                        (name != 'zoo' or Decimal(rows[0]) == Decimal(a['expected'][0]))):
                    return int(Decimal(rows[0])) if name == 'zoo_batch' else 1
            except (DecimalException, IndexError, ValueError) as e:
                raise ValueError(f'{lane}: malformed Lox output: {text[:240]!r}') from e
    raise ValueError(f'{lane}: output failed {a["kind"]} oracle: {text[:240]!r}')


if __name__ == '__main__':
    import sys
    if sys.argv[1:] != ['--write-oracle']:
        sys.exit(f'usage: {sys.argv[0]} --write-oracle  (rewrite {ORACLE.relative_to(ROOT)} from the frozen C reference)')
    write_oracle()
