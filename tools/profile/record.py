#!/usr/bin/env python3
"""Records the profile that the compiler's release build lays its code out by.

    tools/profile/record.py [OUT]      default: tools/bootstrap/layout.profile

It builds this commit's release compiler with a map of its blocks, runs RECORD's work (workloads.py) under
`perf record` and some of it under breakpoints, and writes what ran. README.md says what each step is for.
"""
import argparse
import collections
from concurrent.futures import ThreadPoolExecutor
import math
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time

import compilers
import layout
import samples
import workloads
from bootstrap import function_order

OUT = workloads.ROOT / 'tools/bootstrap/layout.profile'
# A cell's samples: enough that what one in ten thousand cycles goes to is seen in most recordings.
ENOUGH = 3000
MOST_RUNS = 40
# Programs whose every block is noted, the smallest first.
EXACT = ('hello', 'llm_server', 'board')


def sample(kova, end, work, cache, only):
    """Every cell's samples: {(program, command, state): Samples}."""
    todo, reads = list(workloads.cells(workloads.RECORD, only)), {}
    benches = {p.name: workloads.Bench(p, kova, work / p.name, cache) for p in dict((p.name, p) for p, _, _ in todo).values()}
    with ThreadPoolExecutor(3) as pool:
        for program, command, state in todo:
            bench, start = benches[program.name], time.monotonic()
            bench.ready(command, state)
            # The first run says how many it takes.
            stat = work / 'stat'
            bench.step(state)
            bench.run(command, ['perf', 'stat', '-x,', '-o', str(stat), '-e', 'cycles:u', '--'])
            cycles = int(next(line for line in stat.read_text().splitlines() if 'cycles' in line).split(',')[0])
            period = max(samples.PERIOD, cycles // ENOUGH | 1)
            runs = min(MOST_RUNS, math.ceil(ENOUGH * period / cycles))
            files = []
            for i in range(runs):
                bench.step(state)
                files.append(work / f'{program.name}-{command}-{state}-{i}.data')
                bench.run(command, samples.record(files[-1], period))
            reads[program.name, command, state] = pool.submit(read, files, end)
            print(f'{program.name}/{command}/{state}: {runs} runs, {time.monotonic() - start:.0f} s', flush=True)
        return {cell: found.result() for cell, found in reads.items()}


def read(files, end):
    found = samples.Samples()
    for path in files:
        found.read(path, end)
        path.unlink()
    return found


def trace(kova, code, work, cache):
    """Every block that the commands of the programs in EXACT run, by breakpoints: [{symbol: blocks}]. A block that runs
    once gets no sample, yet each one left in the cold part costs a small command the pages around it."""
    rows, (_, hashes) = {span.start: span for span in code.spans}, function_order.functions(kova)
    out = []
    for program in (p for name in EXACT for p in workloads.RECORD if p.name == name):
        bench = workloads.Bench(program, kova, work / f'exact-{program.name}', cache)
        for command in program.commands.split():
            bench.clear()
            found = collections.defaultdict(set)
            for address in function_order.run(kova, [*workloads.COMMANDS[command], str(bench.at)], rows, hashes, bench.work, bench.env):
                found[rows[address].symbol].add(rows[address].block)
            out.append(found)
    return out


def stages(code, traced, cells):
    """What layout.profile() lays out one after another: what each command of the traced programs runs, then what is
    sampled in all programs' checks, development builds, tests and release builds."""
    each = [{cell: found for cell, found in cells.items() if cell[1] == command} for command in workloads.COMMANDS]
    return traced + [code.weigh(*merge(some))[0] for some in each if some]


def merge(cells):
    """Address pairs with weights: each command weighs the same, in it each state, in that each program."""
    states, programs = collections.defaultdict(set), collections.Counter()
    for (_, command, state), found in cells.items():
        if found.count:
            states[command].add(state)
            programs[command, state] += 1
    lines, branches = collections.Counter(), collections.Counter()
    for (_, command, state), found in cells.items():
        if found.count:
            a, b = found.scaled(1e6 / len(states) / len(states[command]) / programs[command, state])
            lines.update(a)
            branches.update(b)
    return lines, branches


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('out', nargs='?', type=Path, default=OUT)
    parser.add_argument('--base', type=Path, help="an install of this checkout's sources (default: tools/kova_at.py HEAD)")
    parser.add_argument('--only', metavar='REGEX', help='cells, as `lox/check/first`; for trying things out')
    parser.add_argument('--keep', type=Path, help='a directory for the compiler and its map, reused if it has them')
    args = parser.parse_args()
    if why := samples.why_not():
        raise SystemExit(why)
    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='kova-profile-', dir='/var/tmp') as tmp:
        work = Path(tmp)
        kept = args.keep or work / 'compiler'
        if not (kept / 'blocks').exists():
            compilers.build(args.base or compilers.installed(), kept, KOVA_INTERNAL_BLOCK_MAP=str(work / 'blocks'))
            shutil.move(work / 'blocks', kept / 'blocks')
        kova = kept / 'bin/kova'
        code = layout.Code(kova, layout.read_map(kept / 'blocks'))
        print(f'built: {time.monotonic() - start:.0f} s; load {os.getloadavg()[0]:.0f}', flush=True)
        traced = trace(kova, code, work, compilers.cache())
        cells = sample(kova, code.end, work, compilers.cache(), args.only)
    for cell, found in cells.items():
        if found.count < ENOUGH / 10:
            print(f'{"/".join(cell)}: only {found.count} samples')
    ran, calls = code.weigh(*merge(cells))
    text = layout.profile(code, ran, calls, stages(code, traced, cells))
    args.out.write_text(text)
    hot = {f: blocks for f, (_, blocks) in layout.read_profile(text).items()}
    print(f'{args.out}: {len(hot)} of {len(code.starts)} functions, {sum(code.size(f, hot[f]) for f in hot) >> 10} of '
          f'{sum(s.end - s.start for s in code.spans) >> 10} KiB hot; {time.monotonic() - start:.0f} s')


if __name__ == '__main__':
    sys.exit(main())
