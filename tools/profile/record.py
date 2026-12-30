#!/usr/bin/env python3
"""Record call sites and final block counts for the compiler on Linux x86-64."""
import argparse
from collections import Counter, defaultdict
from fractions import Fraction
from itertools import groupby
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

import compilers
import workloads

ROOT = workloads.ROOT
HEADER = 'kova count profile 2\n'


def read_map(path):
    rows = {}
    end = 0
    for line in path.read_text().splitlines():
        name, shape, first, blocks = line.split('\t')
        if int(first) != end or name in rows or int(blocks) <= 0:
            raise ValueError(f'inconsistent counter map at {name}')
        rows[name] = shape, end, int(blocks)
        end += int(blocks)
    return rows, end


def train(kova, work, stage):
    rows, end = read_map(work / stage)
    path = work / (stage + '.bin')
    with path.open('wb') as out:
        out.truncate(8 * end)
    first, stage_id = {}, 0
    for program in workloads.RECORD:
        name = program.name
        bench = workloads.Bench(program, kova, work / f'{stage}-{name}', compilers.cache())
        bench.env['KOVA_COUNTERS'] = str(path)
        for command in program.commands.split():
            bench.clear()
            bench.run(command, ['taskset', '-c', str(min(os.sched_getaffinity(0)))])
            hits = memoryview(path.read_bytes()).cast('Q')
            for symbol, (_, at, _) in rows.items():
                if hits[at]:
                    first.setdefault(symbol, stage_id)
            stage_id += 1
        print(f'{stage}: {name}, {len(first)} functions reached', flush=True)
    counts = {name: hits[at:at + n] for name, (_, at, n) in rows.items()}
    return rows, first, counts


# A caller may also have its most frequent other call, whatever the callee's size up to these limits.
OFTEN, MOST_BLOCKS, MOST_WARM = 1_000_000, 256, 80


def choose(path, counts):
    """Spend a bounded extra text budget, most calls per byte first, then one frequent call per caller."""
    costs, debit, sizes, candidates = {}, Counter(), {}, []
    with path.open() as file:
        for line in file:
            fields = line.rstrip('\n').split('\t')
            tag = fields[0]
            if tag == 'v':
                costs[fields[1]] = int(fields[2])
            elif tag == '=':
                debit[fields[1]] += int(fields[2])
            elif tag == 'f':
                _, caller, block, inst, target = fields
                candidates.append((caller, int(block), int(inst), target))
            elif len(fields) == 4:
                sizes[tag] = int(fields[3])
    offers = []
    for caller, block, inst, target in candidates:
        # Only emitted bodies have an out-of-line context to edit. Their
        # direct calls include those inherited from an ordinary splice.
        if caller not in sizes:
            continue
        if caller not in counts or not 0 <= block < len(counts[caller]):
            raise ValueError(f'no counter for {caller} block {block}')
        n = counts[caller][block]
        if n and caller != target and target in costs and sizes.get(target):
            offers.append((-Fraction(n, sizes[target]), caller, inst, target, costs[target]))
    remaining, plan = 150_000, defaultdict(list)
    for _, caller, inst, target, cost in sorted(offers):
        if sizes[target] <= remaining and debit[caller] + cost <= 4096:
            plan[caller].append((inst, target))
            debit[caller] += cost
            remaining -= sizes[target]
    often = {}
    for caller, block, inst, target in candidates:
        if (caller == target or caller not in sizes or target not in sizes or not counts.get(target)
                or (inst, target) in plan.get(caller, ())):
            continue
        body = counts[target]
        warm = sum(n * 128 > body[0] for n in body)
        if (n := counts[caller][block]) >= OFTEN and len(body) <= MOST_BLOCKS and warm <= MOST_WARM:
            often[caller] = max(often.get(caller, (0,)), (n, inst, target))
    for caller, (_, inst, target) in often.items():
        plan[caller].append((inst, target))
    return sizes, plan


def runs(counts):
    """Consecutive blocks with the same count share a field. Zero runs are implicit."""
    at, words = 0, []
    for n, group in groupby(counts):
        end = at + sum(1 for _ in group)
        if n:
            span = str(at) if end == at + 1 else f'{at}-{end - 1}'
            words.append(f'{span}:{n}')
        at = end
    return ','.join(words)


def record(base, work):
    # Only the two meters link the counter mapping and fixed hash seed. The
    # driver also links C inputs in partial groups; an archive lets only the
    # final link, with the program startup, pull in the wrapper.
    support = work / 'counters.a'
    subprocess.run(['cc', '-fPIC', '-c', ROOT / 'tools/profile/counters.c', '-o', work / 'counters.o'], check=True)
    subprocess.run(['ar', 'rcs', support, work / 'counters.o'], check=True)

    def build(stage, **env):
        if stage != 'plan':
            env['CC'] = compilers.environment(work)['CC'] + f' -Wl,--wrap=kova_start_hash,{support}'
        mode = 'plan' if stage == 'plan' else 'after'
        return compilers.build(base, work / ('build-' + stage), KOVA_INTERNAL_COUNT_BLOCKS=mode,
                               KOVA_INTERNAL_BLOCK_MAP=str(work / stage), **env)

    before, _, pre = train(build('before'), work, 'before')
    build('plan')
    sizes, plan = choose(work / 'plan', pre)
    print(f'{sum(map(len, plan.values()))} sites in {len(plan)} callers', flush=True)
    sites = {f: '\t' + before[f][0] + ''.join(f'\t{i}:{t}' for i, t in sorted(v)) for f, v in plan.items()}

    def plan_only(names):
        return ''.join(f'{f}\t-\t-{sites[f]}\n' for f in sorted(names))

    hints = work / 'sites'
    hints.write_text(HEADER + plan_only(plan))
    after, first, final = train(build('after', KOVA_INTERNAL_LAYOUT_PROFILE=str(hints)), work, 'after')
    # Small commands first. Within each group rank by block visits per byte.
    # Specialised copies have build-local ordinals rather than stable names.
    order = sorted((f for f in first if not f.startswith('core_specialisation.')),
                   key=lambda f: (first[f], -Fraction(sum(final[f]), sizes.get(f) or 1), f))
    rows = ''.join(f'{f}\t{after[f][0]}\t{runs(final[f])}{sites.get(f, "")}\n' for f in order)
    # A caller may itself disappear after inlining. Replay the whole plan.
    return HEADER + rows + plan_only(plan.keys() - first.keys())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', nargs='?', type=Path, default=ROOT / 'tools/bootstrap/layout.profile')
    parser.add_argument('--base', type=Path, help='an install of this checkout')
    args = parser.parse_args()
    # Names of files are compiler inputs too: use the same paths on each run.
    work = Path(tempfile.gettempdir()) / f'kova-counts-{os.getuid()}'
    work.mkdir(mode=0o700)
    try:
        text = record(args.base.resolve() if args.base else compilers.installed(), work)
    finally:
        shutil.rmtree(work)
    args.out.write_text(text)
    print(f'{args.out}: {len(text.splitlines()) - 1} functions')


if __name__ == '__main__':
    main()
