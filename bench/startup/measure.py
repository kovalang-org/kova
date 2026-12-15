#!/usr/bin/env python3
"""Read per-process startup distributions from the executables of a scoreboard smoke run."""

import argparse
import json
import os
from pathlib import Path
from statistics import median
import subprocess as sp
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
if __name__ == '__main__':
    sys.path.insert(0, str(HERE.parent))
from common import memory, pair, table, uptime
import scoreboard_inputs as inputs

LANES = {'native': 'Kova', 'c-handwritten': 'C (system libc)', 'go': 'Go', 'rust': 'Rust'}
# Let each runtime see the CPU affinity rather than overriding its defaults.
ENV = dict(PATH=os.environ['PATH'], LC_ALL='C', TZ='UTC')


def measure(work, launcher, exe, action, runs):
    stats = work / 'stats'
    output = work / 'stdout'
    with output.open('wb') as stdout:
        p = sp.run([launcher, str(runs), stats, exe, *action['argv']], cwd=work, env=ENV,
                   stdin=sp.DEVNULL, stdout=stdout, stderr=sp.PIPE, timeout=120)
    if p.returncode or p.stderr:
        raise ValueError(f'{exe}: exit {p.returncode}: {p.stderr.decode(errors="replace")}')
    samples = [tuple(map(int, s.split())) for s in stats.read_text().splitlines()]
    if len(samples) != runs:
        raise ValueError(f'{exe}: expected {runs} samples, got {len(samples)}')
    data = output.read_bytes()
    start = 0
    readings = []
    for wall, user, system, rss, minor, major, end in samples:
        inputs.oracle(action, str(exe), data[start:end])
        start = end
        readings.append((wall / 1000, user + system, rss, minor, major))
    if start != len(data):
        raise ValueError(f'{exe}: output after last sample')
    return readings


def summary(samples):
    # Nearest-rank p90, even when the batch is too small to reach the 90th percentile exactly.
    return [(median(column), sorted(column)[(9 * len(column) + 9) // 10 - 1]) for column in zip(*samples)]


def report(key, readings):
    def fmt_pair(values, zero='0'):
        return ' / '.join(f'{v:.1f}'.removesuffix('.0') if v else zero for v in values)

    base = summary(readings['native'][1])
    rows = []
    for lane, (size, samples) in readings.items():
        stats = summary(samples)
        ratios = [f'{a[0] / b[0]:.2f}×' if b[0] else '—' for a, b in zip(base[:2], stats[:2])]
        wall, cpu, rss, minor, major = stats
        rows.append((LANES.get(lane, 'C (static musl)'), fmt_pair(wall), fmt_pair(cpu), fmt_pair(rss, zero='—'),
                     fmt_pair(minor), fmt_pair(major), size, ' / '.join(ratios)))
    return f'### {key}\n\n' + table('Lane,Wall µs,CPU µs,Peak RSS KiB,Minor faults,Major faults,Bytes,'
                                       'Kova/lane wall / CPU (medians)', rows) + (
        '\n\nPeak RSS: — means Linux reported zero (below the resolution of `wait4` accounting).')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('check', type=Path, help='directory from bench.py --smoke --only startup')
    parser.add_argument('--runs', type=int, default=1000, help='launches per kernel and lane (default 1000)')
    parser.add_argument('--batches', type=int, choices=(1, 2, 3), default=1)
    parser.add_argument('--musl', type=Path, help='also read static C binaries startup_hello and startup_cli here')
    args = parser.parse_args()
    if not 1 <= args.runs <= 100_000:
        parser.error('--runs must be between 1 and 100000')
    cpus = os.sched_getaffinity(0)
    if len(cpus) != 1:
        parser.error('pin the batch to one CPU: use tools/heavy.sh measure or taskset')
    check = args.check.resolve()
    try:
        receipt = json.loads((check / 'receipt.json').read_text())
        if not receipt['config']['smoke']:
            raise ValueError('expected a smoke receipt')
        kernels = {}
        for key, name in inputs.STARTUP_PACKAGES.items():
            built = receipt['prepare']['packages'][name]['lanes']
            lanes = {}
            for lane in LANES:
                if lane not in receipt['results'][key]['checks']:
                    raise ValueError(f'{key}: {lane} did not pass smoke')
                exe = Path(built[lane]['exe'])
                inputs.verify(exe, built[lane]['sha256'])
                lanes[lane] = exe
            if args.musl:
                exe = args.musl.resolve() / name
                inputs.require_static(exe)
                lanes['musl'] = exe
            kernels[key] = inputs.action(check, None, key), lanes
        with TemporaryDirectory(prefix='startup-', dir=check) as scratch:
            work = Path(scratch)
            launcher = work / 'launch'
            # Exec inherits the launcher's RSS high-water floor. No dynamic loader or shared libc here.
            sp.run(['zig', 'cc', '-target', 'x86_64-linux-musl', '-static', '-O2', '-Wall', '-Wextra', '-Werror',
                    HERE / 'launch.c', '-o', launcher], check=True)
            for batch in range(args.batches):
                print(f'Batch {batch + 1}: {args.runs} launches per kernel and lane on CPU {min(cpus)}.\n\n'
                      f'Before: `{uptime()}`; memory `{memory()}`.\n', flush=True)
                for key, (action, lanes) in kernels.items():
                    readings = {}
                    for lane in pair(list(lanes), batch):
                        exe = lanes[lane]
                        readings[lane] = exe.stat().st_size, measure(work, launcher, exe, action, args.runs)
                    print(report(key, {lane: readings[lane] for lane in lanes}), '\n', flush=True)
                print(f'After: `{uptime()}`; memory `{memory()}`.\n', flush=True)
    except (KeyError, OSError, ValueError, sp.SubprocessError) as e:
        parser.exit(1, f'startup: {e}\n')


if __name__ == '__main__':
    main()
