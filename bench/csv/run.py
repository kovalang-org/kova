#!/usr/bin/env python3
"""Build and compare the streaming CSV ports on one Linux CPU."""
import csv
import hashlib
import io
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

import inputs

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
from shared_host import SHARED_HOST

RUST = 'rust/target/release/csv-bench'
READ = ('count', 'lengths', 'filter')
ALL = (*READ, 'struct', 'write', 'write-struct')
# Command, supported operations, reader and writer checks (see README).
LANES = {
    'csv-zero': (['out/zigSafe'], (*READ, 'write'), 'L-Q-', 'U---'),
    'Fast': (['out/zigFast'], ('count',), 'L-Q-', None),
    'zsv': (['out/zsv-bench', 'compat'], (*READ, 'write'), 'U---', 'U---'),
    'zsv-fast': (['out/zsv-bench', 'fast'], READ, '--P-', None),
    'simd': ([RUST, 'simd'], (*READ, 'write'), 'UW--', 'UW--'),
    'zero': ([RUST, 'zero'], READ, 'LW--', None),
    'csv': ([RUST, 'csv'], ALL, 'UW--', 'UW--'),
    'bytes': ([RUST, 'bytes'], ('struct',), 'UW-S', None),
    'bytes-owned': ([RUST, 'bytes-owned'], ('struct',), 'UW-S', None),
    'owned': ([RUST, 'owned'], ('struct',), 'UW--', None),
    'Sep': (['dotnet', 'out/dotnet/bin/Bench/release/Bench.dll'], (*READ, 'write'), 'LW-D', 'UW-D'),
    'Kova': (['out/csv_kova'], ALL, 'UWQ-', 'UW--'),
    'Go': (['out/go'], (*READ, 'write'), 'UWQ-', 'U---'),
}


def cases(name):
    path, digest, rows, fields, lengths, matches, total = inputs.prepare(name)
    size = path.stat().st_size
    yield 'count', [path], fields, rows, size, None
    yield 'lengths', [path], lengths, rows, size, None
    yield 'filter', [path, *inputs.FILTER[name]], matches, rows, size, None
    yield 'struct', [path, name], total, rows, size, None
    if name in inputs.PAIRS:
        pairs, a, b = inputs.PAIRS[name]
        args = [inputs.OUT / 'written.csv', str(pairs), *inputs.HEADER, *a, *b]
        yield 'write', args, fields, rows, size, digest
        yield 'write-struct', args, total, rows, size, digest


def measure(lane, cmd, op, args, expected, digest):
    prefix = ['./sep.sh'] if lane == 'Sep' else []
    if digest:
        args[0].unlink(missing_ok=True)
    command = [*prefix, 'out/measure', *cmd, op, *args]
    result = subprocess.check_output(command, text=True)
    output, stats = result.splitlines()
    if output != expected:
        raise ValueError(f'{command}: expected {expected}, got {output}')
    if digest:
        with args[0].open('rb') as file:
            if hashlib.file_digest(file, 'sha256').hexdigest() != digest:
                raise ValueError(f'{command}: wrong output file')
    cpu, wall, rss, instructions = stats.split()
    return float(cpu), float(wall), int(rss), int(instructions)


def sep_start(name, cmd, op, args):
    header, data, _ = inputs.sample(name)
    names = next(csv.reader([header.decode()]))
    row = next(csv.reader(io.StringIO(data.decode())))
    path = inputs.OUT / 'one.csv'
    with path.open('w', newline='') as f:
        csv.writer(f, lineterminator='\n').writerows([names, row])
    if op == 'write':
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        return measure('Sep', cmd, op, [path, '1', *args[2:14]], '1 6', digest)
    result = len(row)
    if op == 'filter':
        result = int(row[names.index(args[1])] == args[2])
    elif op == 'lengths':
        result = sum(len(c.encode('utf-16-le')) // 2 for c in row)
    return measure('Sep', cmd, op, [path, *args[1:]], f'1 {result}', None)


def run(raw):
    raw.writerow(('input', 'operation', 'lane', 'pass', 'bytes', 'cpu_s', 'wall_s', 'rss_kib', 'instructions'))
    os.environ['GOMAXPROCS'] = '1'
    os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
    print('Load:', os.getloadavg())
    print('| Input | Operation | Lane | Checks | CPU ms | Range | RSS MiB | Wall ms | GB/s | Ins/B | Sep net GB/s |')
    print('|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|')
    for name in inputs.FILTER:
        for op, args, total, rows, size, digest in cases(name):
            readings = {}
            starts = []
            for trial in range(1, 4):
                for lane, (cmd, operations, _, _) in LANES.items():
                    if op not in operations:
                        continue
                    if lane.endswith('owned') and name not in inputs.PAIRS:
                        continue
                    if (lane, op, name) == ('zsv-fast', 'filter', 'quoted'):
                        continue
                    value = total.get(lane, total['bytes']) if op == 'lengths' else total
                    result = measure(lane, cmd, op, args, f'{rows} {value}', digest)
                    raw.writerow((name, op, lane, trial, size, *result))
                    readings.setdefault(lane, []).append(result)
                    if lane == 'Sep':
                        start = sep_start(name, cmd, op, args)
                        raw.writerow((name, op, 'Sep-start', trial, (inputs.OUT / 'one.csv').stat().st_size, *start))
                        starts.append(start[1])
            for lane, samples in readings.items():
                _, _, read, write = LANES[lane]
                checks = write if digest else read
                label = lane
                if op == 'struct':
                    if lane == 'Kova':
                        checks = 'UWQT' if name in inputs.PAIRS else 'UWQ-'
                        label = 'Kova owned' if name in inputs.PAIRS else 'Kova numeric'
                    else:
                        if lane.startswith('bytes'):
                            label = 'csv bytes'
                        else:
                            label, checks = 'csv', 'UW-V'
                        if name in inputs.PAIRS:
                            label += ' owned' if lane.endswith('owned') else ' borrowed'
                elif lane == 'Kova' and op == 'write-struct':
                    checks = 'UW-T'
                if op == 'lengths':
                    checks = checks.replace('L', 'U')
                cpu, wall, rss, ins = map(median, zip(*samples))
                times = [s[0] * 1000 for s in samples]
                net = f'{size/(wall-median(starts))/1e9:.3f}' if lane == 'Sep' else ''
                print(f'| {name} | {op} | {label} | {checks} | {cpu*1000:.1f} | '
                      f'{min(times):.1f}–{max(times):.1f} | {rss/1024:.1f} | '
                      f'{wall*1000:.1f} | {size/wall/1e9:.3f} | {ins/size:.2f} | {net} |', flush=True)
    print('Load:', os.getloadavg())


if __name__ == '__main__':
    os.chdir(Path(__file__).resolve().parent)
    if sys.argv[1:] == ['--run']:
        with (inputs.OUT / 'readings.csv').open('w', newline='', buffering=1) as file:
            run(csv.writer(file))
    elif not sys.argv[1:]:
        inputs.OUT.mkdir(exist_ok=True)
        inputs.sources()
        for kind, command in [('build', ['./build.sh']), ('measure-quiet', [sys.executable, 'run.py', '--run'])]:
            prefix = ['../../tools/heavy.sh', kind, '--'] if SHARED_HOST else []
            subprocess.run(prefix + command, check=True)
    else:
        sys.exit('usage: python3 bench/csv/run.py')
