#!/usr/bin/env python3
"""Compare seeded Kova programs in both native tiers, or a target's: some against recorded results, and random ones that
work on memory (difftest_memory.py) against each other.

    difftest.py KOVA --seeds=none --memory=N..N     replay one of the latter
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
import json
from itertools import product
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import struct
import subprocess
import tempfile
import time

import difftest_memory
import target_cases
from kova_output import PANIC, blockers, test_report
from no_core_dumps import no_core_dumps
from process_group import signal_group


LANDING_SEEDS = range(128)
FRESH_MINUTES = 5
REDUCE_SECONDS = 120
DEFAULT_SEEDS = f'{LANDING_SEEDS.start}..{LANDING_SEEDS.stop - 1}'
MASK = (1 << 64) - 1
FILE = 'digest.test.kova'
LABEL = f'{FILE} "differential"'
HEADER = f'FAIL  {LABEL}'
SUMMARY = '1 test: 0 passed, 1 failed'
LANES = {'fast': (), 'optimised': ('--release',)}
TIMEOUT = 20
# The oracle is keyed by each seed's exact source.
RECORDED = Path(__file__).with_name('difftest-expected.jsonl')


class Random:
    """SplitMix64, so the seed-to-source mapping needs no Python RNG version."""

    def __init__(self, seed):
        self.state = seed

    def word(self):
        self.state = (self.state + 0x9e3779b97f4a7c15) & MASK
        x = self.state
        x = ((x ^ (x >> 30)) * 0xbf58476d1ce4e5b9) & MASK
        x = ((x ^ (x >> 27)) * 0x94d049bb133111eb) & MASK
        return x ^ (x >> 31)

    def below(self, end):
        return self.word() % end

    def pick(self, items):
        return items[self.below(len(items))]

    def shuffle(self, items):
        for i in range(len(items) - 1, 0, -1):
            j = self.below(i + 1)
            items[i], items[j] = items[j], items[i]


WIDGETS = ('arithmetic', 'floating', 'loop', 'aggregate', 'text')
# The recorded results are x86-64's, where size types are 64-bit.
INT_RANGES = {f'{sign}{width}': (-(1 << (bits - 1)), (1 << (bits - 1)) - 1)
              if sign == 'i' else (0, (1 << bits) - 1)
              for sign in ('i', 'u') for width, bits in ((8, 8), (16, 16), (32, 32), (64, 64), ('size', 64))}
INT_PAIRS = tuple(product(INT_RANGES, repeat=2))
FLOAT_INT_PAIRS = tuple(product(('f32', 'f64'), INT_RANGES))
CONVERSION_PANIC = 'conversion out of range'


def fixed(name, narrow):
    """The integer type to convert in place of `name` where size types are 32-bit, `narrow`: the one of 64 bits
    whose results the recorded ones are."""
    return {'usize': 'u64', 'isize': 'i64'}.get(name, name) if narrow else name


def integer_conversions(seed, r, narrow):
    # Index the product, not a random sample: the default run covers all 100 pairs.
    src, dst = (fixed(name, narrow) for name in INT_PAIRS[seed % len(INT_PAIRS)])
    src_min, src_max = INT_RANGES[src]
    dst_min, dst_max = INT_RANGES[dst]
    lo, hi = max(src_min, dst_min), min(src_max, dst_max)
    outside = [n for n in (lo - 1, hi + 1) if src_min <= n <= src_max]
    edge = r.pick(outside) if outside else r.pick((src_min, src_max, r.below(src_max - src_min + 1) + src_min))
    # Fold the presence bit as well as the payload: some(0) is not null.
    body = f'''fn optional_conversion(d: u64, x: {src}) u64 {{
    let converted: ?{dst} = {dst}.checked(x)
    return ((d *% 1099511628211) ^ u64.wrap(converted ?? 0)) +% u64(converted != null)
}}

fn integer_conversions(d: u64, lo: {src}, hi: {src}, edge: {src}, bit: bool) u64 {{
    let low = {dst}(lo)
    let high = {dst}(hi)
    let wrapped = {dst}.wrap(edge)
    let flag = {dst}(bit)
    let ends: u64 = (d *% 1099511628211) ^ u64.wrap(low)
    let bounds: u64 = (ends *% 1099511628211) ^ u64.wrap(high)
    let plain: u64 = ((bounds *% 1099511628211) ^ u64.wrap(wrapped)) +% u64.wrap(flag)
    return optional_conversion(optional_conversion(optional_conversion(plain, lo), hi), edge)
}}

'''
    call = f'''let lo: {src} = {lo}
    let hi: {src} = {hi}
    let edge: {src} = {edge}
    d = integer_conversions(d, lo, hi, edge, d % 2 == 0)'''
    # One terminal check per run; keep the other panic cases on the rest.
    failure = (src, dst, edge) if outside and seed % 128 < len(INT_PAIRS) else None
    return body, call, failure


def floating_conversions(seed, r):
    # Include fractional truncation, signed and unsigned rounding at 64 bits,
    # and narrowing/widening. Observe float results as bits, not by formatting.
    src, dst, operand = (
        ('f32', 'i8', '-128.75'), ('f64', 'u64', '9223372036854777856.0'),
        ('f64', 'u8', '-0.75'), ('f64', 'i64', '-9223372036854775808.0'),
        ('u64', 'f32', str(MASK - r.below(1024))), ('i64', 'f64', str(-(1 << 63) + r.below(1024))),
        ('f64', 'f32', '1.0000000596046448'), ('f32', 'f64', '-0.0'),
    )[seed % 8]
    result = f'{dst}.to_bits(converted)' if dst.startswith('f') else 'converted'
    float_type = 'f32' if seed % 2 == 0 else 'f64'
    bits_type = 'u32' if float_type == 'f32' else 'u64'
    sign = 1 << (31 if float_type == 'f32' else 63)
    extreme = ('3.5e38', '-3.5e38', 'f64.INF', '-0.0',
               '3.4028234663852886e38', '-f64.INF', '1.0000000596046448', '5.0')[seed // 8 % 8]
    body = f'''fn floating_conversions(d: u64, x: {src}, bits: {bits_type}, extreme: f64) u64 {{
    let converted = {dst}(x)
    let round_trip: {bits_type} = {float_type}.to_bits({float_type}.from_bits(bits))
    let narrow: ?f32 = f32.checked(extreme)
    let plain: u64 = ((d *% 1099511628211) ^ u64.wrap({result})) +% u64(round_trip)
    return ((plain *% 1099511628211) ^ u64(f32.to_bits(narrow ?? 0))) +% u64(narrow != null)
}}

'''
    call = f'd = floating_conversions(d, {operand}, {sign + r.below(128)}, {extreme})'
    return body, call


def aggregate_equality(seed):
    # Include equal floats with different encodings and unequal floats with
    # identical encodings. Exercise both matching and mismatched enum tags.
    left, right = (('0.0', '-0.0'), ('f64.NAN', 'f64.NAN'), ('1.25', '1.25'),
                   ('1.25', '2.5'))[seed % 4]
    # Keep this template's line count stable: the oracle pins later panic sites.
    body = '''struct Sample implements std::Equality {
    key: u8,
    reading: f64,
    note: ?String,
}

enum Choice implements std::Equality {
    Empty,
    Item {
        sample: Sample,
    },
}

fn aggregate_equality(d: u64, a: f64, b: f64, note: bool) u64 {
    let left_note: ?String
    let right_note: ?String
    if note {
        left_note = "same".clone()
        right_note = "same".clone()
    } else {
        left_note = null
        right_note = null
    }
    let left = Choice.Item{ sample: Sample{ key: 7, reading: a, note: own left_note } }
    let right = Choice.Item{ sample: Sample{ key: 7, reading: b, note: own right_note } }
    return (d *% 1099511628211) +% u64(left == right) +% (2 * u64(Choice.Empty != right))
}

'''
    note = 'true' if seed & 4 else 'false'
    return body, f'd = aggregate_equality(d, {left}, {right}, {note})'


def own_slice_snapshot():
    return """fn take_items<T>(items: own []T, evaluated: bool) List<T> {
    if !evaluated {
        panic("later operand did not run")
    }
    return List<T>.from(own items)
}

fn change_items(xs: mut [2]u64, bits: u64) bool {
    xs[0] = bits ^ 37
    return true
}

fn item_digest(bits: u64) u64 {
    var xs: [2]u64 = [bits, bits ^ 259]
    let snapshot: List<u64> = take_items(xs, change_items(mut xs, bits))
    return (snapshot[0] *% 1099511628211) ^ snapshot[1] ^ xs[0]
}

"""


def checked_float_to_integer(seed, r, narrow):
    # Every pair gets its own exact source-width neighbours, not just decimal
    # approximations to an edge that can round to the same input.
    src, dst = (fixed(name, narrow) for name in FLOAT_INT_PAIRS[seed % len(FLOAT_INT_PAIRS)])
    lo, hi = INT_RANGES[dst]
    width, fmt, word = (32, '>f', '>I') if src == 'f32' else (64, '>d', '>Q')
    sign = 1 << (width - 1)

    def bits(value):
        return struct.unpack(word, struct.pack(fmt, value))[0]

    inf = bits(float('inf'))
    inputs = [0, sign, 1, sign | 1, inf, sign | inf, bits(float('nan')), sign | inf | 1,
              bits(lo - 0.75), bits(hi + 0.75), r.below(1 << width)]
    # MIN - 1 and MAX + 1 are excluded after truncation. At a signed
    # minimum also test the adjacent floats (which can still truncate to MIN).
    bounds = [lo - 1, hi + 1]
    if lo < 0:
        bounds.append(lo)
    elif hi == MASK:
        bounds.append(1 << 63)  # upper half of the unsigned 64-bit range
    for bound in bounds:
        b = bits(bound)
        inputs.extend((b - 1, b, b + 1))
    inputs = sorted(set(inputs))
    r.shuffle(inputs)

    body = f'''fn checked_float_to_integer(d: u64, x: {src}) u64 {{
    let converted: ?{dst} = {dst}.checked(x)
    return ((d *% 1099511628211) ^ u64.wrap(converted ?? 0)) +% u64(converted != null)
}}

'''
    calls = '\n    '.join(f'd = checked_float_to_integer(d, {src}.from_bits(0x{b:x}))' for b in inputs)
    return body, calls


def program(seed, narrow=False):
    """The program of `seed`, and why it panics; with `narrow`, for a target whose size types are 32-bit, one that gives
    what the program gives where they are 64-bit."""
    r = Random(seed)
    start = r.word()
    wrap = ('+%', '-%', '*%', '^')
    # x lies in [-198, 254], so the checked conversion back to u64 is safe.
    arithmetic = f'''let x: i16 = {r.below(255)} -% i16(d % 199)
    let y: u64 = (d % 251) {r.pick(('+', '*'))} {r.below(13) + 1}
    return (u64(x + 200) {r.pick(wrap)} d) {r.pick(wrap)} (y / {r.below(11) + 1})'''
    # The f32 product is exact; the quotient is finite and far from any integer
    # that is not its exact mathematical value, so truncation is stable.
    floating = f'''let x: f32 = f32(d % 251) * {r.below(5) + 1}.25
    let y: f64 = f64(x) / {r.below(7) + 1}.5
    return d {r.pick(wrap)} u64(y)'''
    loop = f'''var digest: u64 = d
    var a: u64 = d
    var b: u64 = {r.word()}
    var c: u64 = a ^ b
    var e: u64 = {r.word()}
    for i in 0..<{r.below(12) + 2} {{
        let next: u64 = mix(a, b, c, e, digest, u64(i), {r.word()}, {r.word()})
        if i16(a % 101) - 50 {r.pick(('<', '>', '<=', '>='))} i16(b % 101) - 50 {{
            a = b
            b = c
            c = next
        }} else {{
            b = a
            a = next
            e = c
        }}
        digest = digest {r.pick(wrap)} (next ^ a ^ b ^ c ^ e)
    }}
    return digest'''
    aggregate = f'''let pair = Pair{{ left: d, right: d {r.pick(wrap)} {r.word()} }}
    var xs = List<u64>.new()
    xs->push(pair.left)
    xs->push(pair.right)
    xs->push({r.word()})
    let i = usize(d % 3)
    xs[i] = xs[i] ^ {r.word()}
    return read_at(xs, i) +% xs[{r.below(3)}]'''
    text = f'''let s: String = "{r.pick(('alfa', 'beta', 'java', 'lima', 'éab'))}".clone()
    let moved: String = own s
    return d {r.pick(wrap)} (u64(moved.len()) + u64(moved[usize(d % 4)]))'''
    blocks = list(zip(WIDGETS, (arithmetic, floating, loop, aggregate, text)))
    r.shuffle(blocks)
    work = '\n'.join(f'    d = {name}(d)' for name, _ in blocks)
    widgets = ''.join(f'fn {name}(d: u64) u64 {{\n    {body}\n}}\n\n'
                      for name, body in blocks)
    tail, reason = r.pick((
        ('panic("digest complete")', 'digest complete'),
        ('if checked(u8(d % 16)) != 0 {\n        panic("check lost")\n    }\n    panic("check lost")',
         'integer overflow'),
        ('let xs: [2]u64 = [d, 11]\n    panic("bad value ${read_at(xs, usize(d % 2) + 2)}")',
         'index '),
        ('panic("selected explicit panic")', 'selected explicit panic'),
    ))
    conversion_rng = Random(start)
    integers, integer_call, failure = integer_conversions(seed, conversion_rng, narrow)
    floats, float_call = floating_conversions(seed, conversion_rng)
    checked_floats, checked_float_calls = checked_float_to_integer(seed, conversion_rng, narrow)
    equality, equality_call = aggregate_equality(seed)
    if seed % 128 == 126:
        failure = ('f64', 'f32', '3.5e38')
    elif seed % 128 == 127:
        failure = ('f32', 'u8', '256.0')
    conversion_panic = ''
    if failure:
        src, dst, bad = failure
        conversion_panic = f'''fn conversion_panic(x: {src}) {dst} {{
    return {dst}(x)
}}

'''
        tail = f'panic("conversion check lost: ${{conversion_panic({bad})}}")'
        reason = CONVERSION_PANIC
    checked = '''fn checked(n: u8) u8 {
    return n + 255 + 1
}

''' if reason == 'integer overflow' else ''
    pair = '''struct Pair {
    left: u64,
    right: u64,
}

'''
    read = '''fn read_at(xs: []u64, i: usize) u64 {
    return xs[i]
}

'''
    mix = f'''fn mix(a: u64, b: u64, c: u64, e: u64, d: u64, i: u64, x: u64, y: u64) u64 {{
    return ((a {r.pick(wrap)} b) {r.pick(wrap)} (c {r.pick(wrap)} e)) +% ((d ^ i) -% (x ^ y))
}}

'''
    return f'''import std
import std::stdout

{pair}{read}{mix}{checked}{widgets}{integers}{floats}{checked_floats}{equality}{own_slice_snapshot()}{conversion_panic}test "differential" (io: std::Io) {{
    var d: u64 = {start}
{work}
    {integer_call}
    {float_call}
    {equality_call}
    d = item_digest(d)
    {checked_float_calls}
    try stdout::print("digest ${{d}}\\n", io)
    {tail}
}}
''', reason


@dataclass
class Run:
    status: int | None
    stdout: str
    stderr: str
    rewritten: bool

    def transcript(self):
        """Parse the driver report independently of its exit status."""
        report = test_report(self.stdout)
        if report is None or len(report[1]) != 1:
            return None
        row, = report[1]
        if (row.status, row.label) != ('FAIL', LABEL) or len(row.details) < 2:
            return None
        digests = [line for line in row.details if re.fullmatch(r'      digest [0-9]+', line)]
        panics = PANIC.findall('\n'.join(row.details))
        if len(digests) != 1 or len(panics) != 1 or panics[0][1] != FILE:
            return None
        reason, _, line, column = panics[0]
        return digests[0], reason, (int(line), int(column))


def run(kova, pkg, flags, env, source):
    path = pkg / FILE
    expected = source.encode('utf-8')
    path.write_bytes(expected)
    argv = [kova, 'test', *flags, FILE]
    child = subprocess.Popen(argv, cwd=pkg, env=dict(env, KOVA_TEST_FRESH='1'),
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, start_new_session=True)
    try:
        out, err = child.communicate(timeout=TIMEOUT)
        status = child.returncode
    except BaseException as exc:
        # Kill the compiler and its children on timeout or Ctrl-C.
        signal_group(child.pid, signal.SIGKILL)
        out, err = child.communicate()
        if not isinstance(exc, subprocess.TimeoutExpired):
            raise
        status = None
    return Run(status, out.decode('utf-8', 'surrogateescape'), err.decode('utf-8', 'surrogateescape'),
               not path.is_file() or path.read_bytes() != expected)


def difference(oracle, candidate):
    if candidate.status is None:
        return 'timeout'
    if candidate.rewritten:
        return 'source rewritten'
    if candidate.status == 125 and blockers(candidate.stderr, 'test'):
        return 'native unsupported (see lane log)'
    if candidate.status != oracle.status:
        return f'status {candidate.status}'
    if candidate.stderr:
        return 'unexpected stderr (see lane log)'
    if not (actual := candidate.transcript()):
        return 'stdout shape'
    expected = oracle.transcript()
    return ', '.join(name for name, a, b in zip(('digest', 'panic reason', 'panic site'), expected, actual)
                     if a != b)


def oracle_ok(result, reason):
    if result.status != 1 or result.rewritten or result.stderr or not (outcome := result.transcript()):
        return False
    if reason == 'index ':
        return re.fullmatch(r'index [23] is out of range for a length of 2', outcome[1]) is not None
    return outcome[1] == reason


def save(output, seed, kind, source, results):
    output.mkdir(parents=True, exist_ok=True)
    dest = Path(tempfile.mkdtemp(prefix=f'seed-{seed}-', dir=output))
    write_repro(dest, source, results)
    (dest / 'failure.txt').write_text(f'seed {seed}: {kind}\n', encoding='utf-8')
    return dest


def write_repro(dest, source, results):
    (dest / FILE).write_text(source, encoding='utf-8')
    for lane, result in results.items():
        (dest / f'{lane}.txt').write_text(
            f'status: {result.status}\nsource rewritten: {result.rewritten}\n'
            f'--- stdout ---\n{result.stdout}--- stderr ---\n{result.stderr}',
            encoding='utf-8', errors='surrogateescape')


def tiers(kova, pkg, flags, env, source):
    """What is wrong when the development build of `source` is the oracle for its release build, or ''; and both runs."""
    fast = run(kova, pkg, flags, env, source)
    if fast.rewritten and fast.status == 1 and (pkg / FILE).is_file():  # the formatter's layout is the source from here on
        source = (pkg / FILE).read_text(encoding='utf-8')
        fast = run(kova, pkg, flags, env, source)
    results = {'fast': fast}
    if not oracle_ok(fast, 'digest complete'):
        return 'fast: not a program that runs (see lane log)', source, results
    results['optimised'] = optimised = run(kova, pkg, (*flags, '--release'), env, source)
    if re.search(r': (?:error|warning)\[', optimised.stdout + optimised.stderr):
        return 'optimised: refused (see lane log)', source, results
    mismatch = difference(fast, optimised)
    return mismatch and f'optimised: {mismatch}', source, results


def memory_programs(kova, root, flags, env, seeds, minutes, jobs, replay, output):
    """Run the programs of `seeds`, for at most `minutes`: how many ran, or None after a mismatch, reduced and saved."""
    end = time.monotonic() + minutes * 60 if minutes is not None else None

    def one(seed):
        if end is not None and time.monotonic() >= end:
            return None
        pkg = root / f'memory-{seed}'
        pkg.mkdir()
        found = tiers(kova, pkg, flags, env, difftest_memory.program(Random, seed))
        shutil.rmtree(pkg)
        return found

    count = 0
    with ThreadPoolExecutor(jobs) as pool:
        for first in range(seeds.start, seeds.stop, 64):  # in parts, as a time budget's range has no useful end
            part = range(first, min(first + 64, seeds.stop))
            ran = [(seed, found) for seed, found in zip(part, pool.map(one, part)) if found]
            count += len(ran)
            if bad := next(((seed, found) for seed, found in ran if found[0]), None):
                break
            if len(ran) < len(part):
                return count
        else:
            return count
    seed, (mismatch, source, results) = bad
    pkg = root / 'reduce'
    pkg.mkdir()
    stop = time.monotonic() + REDUCE_SECONDS

    def keep(text):
        """`text`, without what became unused, if it goes wrong in the same way."""
        nonlocal source, results
        while text and time.monotonic() < stop:
            found, text, ran = tiers(kova, pkg, flags, env, text)
            if found == mismatch:
                source, results = text, ran
                return text
            text = difftest_memory.tidy(text, ran['optimised'].stdout) if found.startswith('optimised: refused') else None
        return None

    # A status or malformed transcript alone cannot identify the same failure after a cut.
    if mismatch == 'optimised: digest':
        groups = [*range(difftest_memory.GROUPS)]
        for n in range(difftest_memory.GROUPS):
            rest = [m for m in groups if m != n]
            if rest and keep(difftest_memory.program(Random, seed, rest)):
                groups = rest
        difftest_memory.reduce(source, keep)
        print(source, flush=True)
    else:
        failed = results[mismatch.split(':')[0]]
        print(f'status: {failed.status}\n{failed.stdout[:4000]}{failed.stderr[:4000]}', flush=True)
    dest = save(output, seed, mismatch, source, results)
    print(f'difftest: memory program {seed} mismatch ({mismatch}); saved {dest}\n'
          f'replay: {replay} --seeds=none --memory={seed}..{seed}', flush=True)
    return None


def seed_range(value):
    if value == 'none':
        return range(0)
    match = re.fullmatch(r'([0-9]+)\.\.([0-9]+)', value)
    if match:
        start, end = map(int, match.groups())
        if start <= end <= MASK:
            return range(start, end + 1)
    raise argparse.ArgumentTypeError('expected inclusive, ascending u64 range A..B')


def source_sha256(source):
    return hashlib.sha256(source.encode('utf-8')).hexdigest()


def recorded_run(record):
    """Give the recorded result the same shape as a native run."""
    line, col = record['site']
    return Run(1, f"{HEADER}\n      {record['digest']}\n      panic: {record['panic']} at {FILE}:{line}:{col}\n"
               f'{SUMMARY}\n', '', False)


def load_expected(path):
    records = {}
    for n, text in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
        record = json.loads(text)
        if type(record['seed']) is not int or not 0 <= record['seed'] <= MASK:
            raise ValueError(f'{path}:{n}: invalid seed')
        if record['seed'] in records:
            raise ValueError(f'{path}:{n}: seed {record["seed"]} recorded twice')
        records[record['seed']] = record
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--seeds', type=seed_range, default=DEFAULT_SEEDS)
    parser.add_argument('--memory', type=seed_range, default='none', metavar='SEEDS',
                        help='programs that work on memory, compared between the tiers')
    parser.add_argument('--fresh', type=int, metavar='SEED', help='instead of --memory, programs from SEED on for --minutes')
    parser.add_argument('--minutes', type=float, default=FRESH_MINUTES, help='(default %(default)s)')
    parser.add_argument('-j', '--jobs', type=int, default=4, help='memory programs at once')
    parser.add_argument('--verify-lowered', action='store_true')
    parser.add_argument('--target', choices=target_cases.TARGETS,
                        help=f'build for this target and run through ${target_cases.RUNNER}, by default the command that '
                             'tools/target_cases.py names')
    parser.add_argument('--output', type=Path, default=Path('difftest-failures'))
    parser.add_argument('--expected', type=Path, default=RECORDED,
                        help=f'recorded results (JSONL; default {RECORDED.name})')
    args = parser.parse_args()
    fresh = args.fresh is not None
    if fresh and not 0 <= args.fresh <= MASK:
        parser.error('--fresh must be a u64 seed')
    if not math.isfinite(args.minutes * 60) or args.minutes <= 0:
        parser.error('--minutes must be finite and positive')
    memory = range(args.fresh, MASK + 1) if fresh else args.memory
    if args.jobs < 1:
        parser.error('--jobs must be positive')
    if not args.seeds and not memory:
        parser.error('no programs selected')
    kova = args.kova.resolve(strict=True)
    try:
        expected = load_expected(args.expected)
    except (OSError, ValueError, KeyError) as exc:
        parser.error(f'--expected: {exc}')
    no_core_dumps()
    verify = ('--internal-verify-lowered',) if args.verify_lowered else ()
    build = (f'--target={args.target}',) if args.target else ()
    narrow = args.target == 'browser-wasm'
    seeds = args.seeds
    with tempfile.TemporaryDirectory(prefix='kova-difftest-', dir='/var/tmp') as tmp:
        root = Path(tmp)
        pkg = root / 'program'
        pkg.mkdir()
        env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))
        if args.target:
            env = {**(target_cases.run_env(args.target) or {}), **env}
        for seed in seeds:
            source, reason = program(seed)
            record = expected.get(seed)
            if record is None or record.get('source_sha256') != source_sha256(source):
                dest = save(args.output, seed, 'no recorded result for this source', source, {})
                print(f'difftest: seed {seed} has no recorded result for its source; saved {dest}', flush=True)
                return 1
            try:
                oracle = recorded_run(record)
            except (KeyError, TypeError, ValueError) as exc:
                parser.error(f'invalid recorded result for seed {seed}: {exc}')
            results = {'recorded': oracle}
            if not oracle_ok(oracle, reason):
                dest = save(args.output, seed, 'invalid recorded result', source, results)
                print(f'difftest: seed {seed} invalid recorded result; saved {dest}', flush=True)
                return 1
            if narrow:
                source, _ = program(seed, narrow)
            native = {lane: run(kova, pkg, verify + build + flags, env, source) for lane, flags in LANES.items()}
            for lane, candidate in native.items():
                if not (mismatch := difference(oracle, candidate)):
                    continue
                dest = save(args.output, seed, f'{lane}: {mismatch}', source, results | native)
                print(f'difftest: seed {seed} {lane} mismatch ({mismatch}); saved {dest}', flush=True)
                return 1
        if fresh:
            print(f'memory programs: starting at seed {memory.start}', flush=True)
        replay = shlex.join(['python3', 'tools/difftest.py', str(kova), *build] + (['--verify-lowered'] if verify else []))
        count = memory_programs(kova, root, verify + build, env, memory, args.minutes if fresh else None, args.jobs, replay,
                                args.output)
        if count == 0 and memory:
            print('difftest: no memory programs ran', flush=True)
            return 1
        if count is None:
            return 1
    ran = [f'{len(seeds)} seeds ({seeds.start}..{seeds.stop - 1}), fast native = optimised native = recorded results'] if seeds else []
    ran += [f'{count} memory programs from seed {memory.start}, fast native = optimised native'] if memory else []
    print(f'difftest: {"; ".join(ran)}; 0 mismatches' + (f'; for {args.target}' if build else '')
          + ('; lowered verification' if verify else ''), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
