#!/usr/bin/env python3
"""Compares this checkout's release compiler with and without the count profile.

    tools/profile/judge.py DIR [--profile FILE] [--rounds N] [--all] [--only REGEX]

DIR keeps the compilers and every measurement: another call adds rounds, and `--rounds 0` only reports. Each compiler
is built in several layouts (KOVA_INTERNAL_LAYOUT_SEED), in each without the profile, `plain`, and with it. README.md
says how to read the tables.
"""
import argparse
import collections
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile

import compilers
import workloads
from bootstrap import function_order

WAYS = ('plain', 'profile')
EVENTS = ('cycles:u', 'stalled-cycles-frontend:u', 'instructions:u')
MEASURES = ('cycles', 'stalls', 'instructions')
REPEATS = 3


def prepare(folder, profile, layouts, base):
    """The compilers of DIR, built if they aren't there."""
    folder.mkdir(parents=True, exist_ok=True)
    ours = folder / 'layout.profile'
    if not ours.exists():
        shutil.copyfile(profile, ours)
    elif ours.read_bytes() != profile.read_bytes():
        raise SystemExit(f'{folder} judges another profile; give a new directory')
    order = folder / 'order.txt'
    wanted = [(way, seed) for seed in range(layouts) for way in WAYS if not (folder / f'{way}-{seed}/bin/kova').exists()]
    if wanted:
        base = base or compilers.installed()
    if not order.exists():
        # The order that a release build lays functions out in without a profile, and those that a profile doesn't list.
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            work = Path(tmp)
            (work / 'home').mkdir()
            order.write_text(function_order.record(base / 'bin/kova', workloads.ROOT, work, compilers.environment(work)))
    for way, seed in wanted:
        settings = dict(KOVA_INTERNAL_FUNCTION_ORDER=str(order), KOVA_INTERNAL_LAYOUT_SEED=str(seed))
        if way == 'profile':
            settings['KOVA_INTERNAL_LAYOUT_PROFILE'] = str(ours)
        part = folder / f'{way}-{seed}.part'
        compilers.build(base, part, **settings)
        part.rename(folder / f'{way}-{seed}')
        print(f'built {way}-{seed}', flush=True)


def products(bench, command=None):
    """Digest the programs and libraries the command wrote, not the output directory's .gitignore."""
    root = bench.output / command if command in ('dev', 'release') else bench.output
    digest = hashlib.sha256()
    found = False
    for path in sorted(root.rglob('*')):
        if path.is_file() and not path.is_symlink() and path.name != '.gitignore':
            found |= os.access(path, os.X_OK) or path.suffix == '.a'
            digest.update(str(path.relative_to(root)).encode() + b'\0' + hashlib.sha256(path.read_bytes()).digest())
    if command in ('dev', 'release') and not found:
        raise SystemExit(f'{bench.program.name}: no build product in {root}')
    return digest.hexdigest()


def measure(folder, programs, layouts, rounds, only):
    """Adds rounds to DIR/runs.jsonl: every cell with every compiler, both ways of a layout one after the other."""
    with tempfile.TemporaryDirectory(prefix='kova-judge-', dir='/var/tmp') as tmp, open(folder / 'runs.jsonl', 'a') as log:
        work, benches = Path(tmp), {}
        for turn in range(rounds):
            for program, command, state in workloads.cells(programs, only):
                bench = benches.get(program.name) or benches.setdefault(
                    program.name, workloads.Bench(program, None, work / program.name, compilers.cache()))
                made = set()
                for seed in range(layouts):
                    for way in WAYS if (turn + seed) % 2 == 0 else WAYS[::-1]:
                        bench.kova = folder / f'{way}-{seed}/bin/kova'
                        bench.ready(command, state)
                        total = collections.Counter()
                        for _ in range(1 if state == 'first' else REPEATS):
                            bench.step(state)
                            stat = work / 'stat'
                            bench.run(command, ['perf', 'stat', '-i', '-x,', '-o', str(stat), '-e', ','.join(EVENTS), '--'])
                            total.update(read(stat))
                        made.add(products(bench, command))
                        log.write(json.dumps(dict(program=program.name, command=command, state=state, way=way, seed=seed,
                                                  load=os.getloadavg()[0], **total)) + '\n')
                log.flush()
                if len(made) != 1:
                    raise SystemExit(f'{program.name}/{command}/{state}: the compilers write different programs')
            print(f'round {turn + 1} of {rounds}; load {os.getloadavg()[0]:.0f}', flush=True)


def weigh(folder, programs, only):
    """Peak memory of every cell in layout 0, in KiB, to DIR/memory.json. By `time`: a child of this
    process or of `perf` starts with their peak, which is over hello's."""
    path = folder / 'memory.json'
    found = json.loads(path.read_text()) if path.exists() else {}
    with tempfile.TemporaryDirectory(prefix='kova-judge-', dir='/var/tmp') as tmp:
        benches, stat = {}, Path(tmp) / 'stat'
        for program, command, state in workloads.cells(programs, only):
            name = f'{program.name}/{command}/{state}'
            if name in found:
                continue
            bench = benches.get(program.name) or benches.setdefault(
                program.name, workloads.Bench(program, None, Path(tmp) / program.name, compilers.cache()))
            found[name] = []
            for way in WAYS:
                bench.kova = folder / f'{way}-0/bin/kova'
                bench.ready(command, state)
                peaks = []
                for _ in range(REPEATS):
                    bench.step(state)
                    bench.run(command, ['/usr/bin/time', '-f', '%M', '-o', str(stat), '--'])
                    peaks.append(int(stat.read_text().split()[-1]))
                found[name].append(statistics.median(peaks))
            path.write_text(json.dumps(found, indent=1))


def read(stat):
    rows = [line.split(',') for line in stat.read_text().splitlines() if line.count(',') > 3]
    return {name: int(next(row[0] for row in rows if row[2] == event)) for name, event in zip(MEASURES, EVENTS)}


def change(runs, cells, measure):
    """How much more the cells take with the profile than plain, in percent: mean over the layouts, and its standard error.
    In a layout each cell counts the same, by the least of its rounds."""
    by_layout = []
    for seed in sorted({key[2] for key in runs}):
        logs = [math.log(least(runs[cell, 'profile', seed], measure) / least(runs[cell, 'plain', seed], measure))
                for cell in cells if (cell, 'profile', seed) in runs and (cell, 'plain', seed) in runs]
        if logs:
            by_layout.append(100 * (math.exp(statistics.mean(logs)) - 1))
    error = statistics.stdev(by_layout) / math.sqrt(len(by_layout)) if len(by_layout) > 1 else math.inf
    return statistics.mean(by_layout), error


def least(rows, measure):
    return max(1, min(row[measure] for row in rows))


def verdict(mean, error):
    """Slower only if the layouts agree on it, and it is more than a layout alone does."""
    return 'SLOWER' if mean > max(0.5, 2 * error) else 'faster' if mean < -max(0.5, 2 * error) else 'same'


def report(folder):
    runs = collections.defaultdict(list)
    for line in (folder / 'runs.jsonl').read_text().splitlines():
        row = json.loads(line)
        runs[(row['program'], row['command'], row['state']), row['way'], row['seed']].append(row)
    unseen = {program.name for program in workloads.JUDGE}
    loads = [row['load'] for rows in runs.values() for row in rows]
    seeds = {key[2] for key in runs}
    print(f'{len(seeds)} layouts, up to {max(map(len, runs.values()))} rounds, load {min(loads):.0f}-{max(loads):.0f}. '
          'Change against plain, %.\n')
    slower = 0
    for title, chosen in (('Not recorded', lambda p: p in unseen), ('Recorded', lambda p: p not in unseen)):
        cells = sorted({key[0] for key in runs if chosen(key[0][0])})
        if not cells:
            continue
        print(f'| {title} | cycles | front-end stalls | |\n|---|---:|---:|---|')
        groups = [('/'.join(kind), [c for c in cells if c[1:] == kind]) for kind in workloads.CELLS]
        groups += [(name, [c for c in cells if c[0] == name]) for name in sorted({c[0] for c in cells})]
        for name, group in groups + [('all', cells)]:
            if group:
                cycles = change(runs, group, 'cycles')
                said = verdict(*cycles)
                slower += said == 'SLOWER'
                shown = [cycles, change(runs, group, 'stalls')]
                print(f'| {name} | ' + ' | '.join(f'{m:+.1f} ± {e:.1f}' for m, e in shown) + f' | {said} |')
        print()
    print('| Executable | file, KiB | code, KiB |\n|---|---:|---:|')
    for way in WAYS:
        kova = folder / f'{way}-0/bin/kova'
        code = int(subprocess.check_output(['size', kova], text=True).splitlines()[1].split()[0])
        print(f'| {way} | {kova.stat().st_size >> 10} | {code >> 10} |')
    print('\n| Peak memory, MiB | plain | profile | |\n|---|---:|---:|---:|')
    for name, (plain, with_it) in json.loads((folder / 'memory.json').read_text()).items():
        print(f'| {name} | {plain / 1024:.1f} | {with_it / 1024:.1f} | {100 * (with_it / plain - 1):+.1f}% |')
    return slower


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('dir', type=Path)
    parser.add_argument('--profile', type=Path, default=workloads.ROOT / 'tools/bootstrap/layout.profile')
    parser.add_argument('--rounds', type=int, default=1)
    parser.add_argument('--layouts', type=int, default=4)
    parser.add_argument('--all', action='store_true', help='the recorded programs too')
    parser.add_argument('--only', metavar='REGEX', help='cells, as `kstash/test/edit`')
    parser.add_argument('--base', type=Path, help="an install of this checkout's sources (default: tools/kova_at.py HEAD)")
    args = parser.parse_args()
    folder = args.dir.resolve()
    if args.rounds or not (folder / 'runs.jsonl').exists():
        prepare(folder, args.profile, args.layouts, args.base)
    # `hello` is recorded and judged: its peak memory is what the order of functions was first made for.
    programs = workloads.JUDGE + (workloads.RECORD if args.all else workloads.RECORD[:1])
    measure(folder, programs, args.layouts, args.rounds, args.only)
    if args.rounds:
        weigh(folder, programs, args.only)
    if not (folder / 'runs.jsonl').read_text():
        return 0  # `--rounds 0` on a new directory only builds
    return 1 if report(folder) else 0


if __name__ == '__main__':
    sys.exit(main())
