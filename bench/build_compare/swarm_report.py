#!/usr/bin/env python3
"""Render a lifecycle receipt (swarm.py) as Markdown tables, or with `--headline SIZE K` one cell's small table."""

import argparse
import json
import math
from pathlib import Path
from statistics import median
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from common import cell, ratio, table  # noqa: E402
from swarm import SAMPLE_PERIOD  # noqa: E402

NAMES = {'kova': 'Kova', 'go': 'Go', 'rust': 'Rust', 'go-trimpath': 'Go `-trimpath`',
         'rust-shared': 'Rust shared build dir'}
TUNED = {'go-trimpath': ' (tuned)', 'rust-shared': ' (tuned)'}
S, MIB = 10**9, 1024**2


def cpu(ops):
    return sum(o['user_us'] + o['sys_us'] for o in ops) * 1000  # ns, so `cell` divides by S


def p95(values):
    values = sorted(values)
    return values[math.ceil(.95 * len(values)) - 1]


def group(cells):
    """lane, size, k -> the cell's rounds."""
    out = {}
    for c in cells:
        out.setdefault((c['lane'], c['size'], c['k']), []).append(c)
    return out


def ops(c, phase, op, edits=None, kind=None):
    return [o for t in c[phase]['tasks'] for o in t['ops'] if o['op'] == op
            and (edits is None or (o['edit'] > 0) == edits) and (kind is None or o['kind'] == kind)]


def stats(rounds):
    """Pooled task samples and per-round group values over the rounds whose phase finished; empty lists for a
    phase killed for memory in every round. `killed` counts the killed rounds per phase."""
    k = rounds[0]['k']
    dev = [c for c in rounds if 'failed' not in c['dev']]
    done = [c for c in rounds if 'failed' not in c['release']]
    measured = [c for c in done if 'disk' in c]
    return dict(
        killed=(len(rounds) - len(dev), len(rounds) - len(done)),
        task=[t['end_ns'] for c in dev for t in c['dev']['tasks']], wall=[c['dev']['wall_ns'] for c in dev],
        cpu=[cpu([o for t in c['dev']['tasks'] for o in t['ops']]) for c in dev],
        peak=[c['dev']['peak_bytes'] for c in dev],
        # Receipts from before process memory was sampled have none.
        proc=[c['dev']['process_peak_bytes'] for c in dev if 'process_peak_bytes' in c['dev']],
        rate=[k * 3600 * S / c['dev']['wall_ns'] for c in dev],
        first=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', False)],
        edit=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', True)],
        test=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'test')],
        rwall=[c['release']['wall_ns'] for c in done],
        rcpu=[cpu([o for t in c['release']['tasks'] for o in t['ops'] if o['op'] == 'release']) for c in done],
        rpeak=[c['release']['peak_bytes'] for c in done],
        rproc=[c['release']['process_peak_bytes'] for c in done if 'process_peak_bytes' in c['release']],
        rbuild=[o['wall_ns'] for c in done for o in ops(c, 'release', 'release')],
        # Disk, allocated bytes: each worktree at the task's end (after its release build), split into sources and
        # what the tool wrote; the machine-level state's growth over the K tasks; the built main checkout's output.
        # Receipts from before disk was measured have none.
        sources=[w['release']['sources']['blocks'] for c in measured for w in c['disk']['worktrees']],
        output=[w['release']['tool']['blocks'] for c in measured for w in c['disk']['worktrees']],
        worktree=[w['release']['sources']['blocks'] + w['release']['tool']['blocks']
                  for c in measured for w in c['disk']['worktrees']],
        machine=[c['disk']['machine']['release']['blocks'] - c['disk']['machine']['setup']['blocks']
                 for c in measured if c['disk']['machine']['setup']],
        repo=[c['disk']['repo']['tool']['blocks'] for c in measured],
        # Retries per worktree add; receipts from before adds were retried have none.
        adds=[o.get('retries', 0) for c in dev for o in ops(c, 'dev', 'worktree')])


def retried(name, s, k=None):
    """A line naming the cell's worktree adds that took more than one try, or '' when none did."""
    n, tries = sum(1 for r in s['adds'] if r), sum(s['adds'])
    at = f' at K={k}' if k is not None else ''
    return (f'\n\n{name}{at}: {n} of {len(s["adds"])} worktree adds retried ({tries} retr{"y" if tries == 1 else "ies"}), '
            f'on the task\'s clock.' if n else '')


def num(values, unit, f=median):
    return f'{f(values) / unit:,.3f}' if values else '—'


def killed(n, rounds):
    return f' (killed, out of memory, in {n} of {rounds} rounds)' if n else ''


def lifecycle(data, size):
    cells = group(data['cells'])
    test = data['loop'] == 'test'
    rows, release, notes = [], [], ''
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in data['lanes']:
            if (lane, size, k) not in cells:
                continue
            s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])
            notes += retried(NAMES[lane], s, k)

            def vs(key):
                return versus(lane, s, base, key)

            rows.append([NAMES[lane] + killed(s['killed'][0], n), k, num(s['task'], S) + vs('task'),
                         num(s['task'], S, p95), cell(s['wall'], S), cell(s['cpu'], S) + vs('cpu'),
                         cell(s['peak'], MIB) + vs('peak'), cell(s['proc'], MIB) + vs('proc'),
                         f'{median(s["rate"]):,.0f}' if s['rate'] else '—', num(s['first'], S),
                         num(s['edit'], S), *([num(s['test'], S)] if test else [])])
            release.append([NAMES[lane] + killed(s['killed'][1], n), k, cell(s['rwall'], S),
                            cell(s['rcpu'], S) + vs('rcpu'), cell(s['rpeak'], MIB) + vs('rpeak'),
                            cell(s['rproc'], MIB) + vs('rproc'), num(s['rbuild'], S)])
    head = ('Lane,K,Task wall s (median),Task wall s (p95),Wall to last s,Total CPU s,Group peak MiB,'
            'Group peak process memory MiB,Tasks/hour,First build s (median),Edit build s (median)'
            + (',Test s (median)' if test else ''))
    return (table(head, rows) + notes,
            table('Lane,K,Wall to last s,Total CPU s,Group peak MiB,Group peak process memory MiB,'
                  'Build wall s (median)', release))


def disk(data, size):
    cells = group(data['cells'])
    rows = []
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in data['lanes']:
            if (lane, size, k) not in cells:
                continue
            s = stats(cells[(lane, size, k)])
            rows.append([NAMES[lane], k, num(s['sources'], MIB), num(s['output'], MIB), num(s['worktree'], MIB)
                         + versus(lane, s, base, 'worktree'), num(s['machine'], MIB) + versus(lane, s, base, 'machine'),
                         num(s['repo'], MIB)])
    return table('Lane,K,Sources per worktree MiB,Tool output per worktree MiB,Worktree MiB,'
                 'Machine-level growth MiB,Main checkout output MiB', rows)


def versus(lane, s, base, key, f=median):
    if lane == 'kova' or base is None or not s[key] or not base[key]:
        return ''
    return ' · ' + ratio(f(s[key]), f(base[key]))


def headline(data, size, k):
    """One cell, a row per lane: the numbers a one-line summary quotes, with ratios against Kova."""
    cells = group(data['cells'])
    if ('kova', size, k) not in cells:
        raise SystemExit(f'no Kova cell at {size}, K={k}')
    base = stats(cells[('kova', size, k)])
    rows, absent, notes = [], [], ''
    for lane in data['lanes']:
        if (lane, size, k) not in cells:
            if size != 'hello':
                absent.append(NAMES[lane] + (': worktrees sharing one Cargo build directory get each other\'s '
                                             'binaries, so it runs at K=1 only' if lane == 'rust-shared' else ''))
            continue
        s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])
        # Default Cargo keeps a project's compiled code in its worktree only: no machine-level state to grow.
        none = lane == 'rust' and s['worktree']
        notes += retried(NAMES[lane] + TUNED.get(lane, ''), s)
        rows.append([NAMES[lane] + TUNED.get(lane, '') + killed(max(s['killed']), n),
                     num(s['wall'], S) + versus(lane, s, base, 'wall'),
                     (f'{median(s["rate"]):,.0f}' if s['rate'] else '—') + versus(lane, s, base, 'rate'),
                     num(s['cpu'], S) + versus(lane, s, base, 'cpu'), num(s['peak'], MIB) + versus(lane, s, base, 'peak'),
                     num(s['proc'], MIB) + versus(lane, s, base, 'proc'),
                     num(s['worktree'], MIB) + versus(lane, s, base, 'worktree'),
                     num(s['machine'], MIB) + versus(lane, s, base, 'machine') if not none else 'none'])
    lines = data['lines'][size]
    rounds = len(cells[('kova', size, k)])
    test = data['loop'] == 'test'
    tests = f' and {data["tests"][size]:,} tests' if test and 'tests' in data else ''
    machine, tools = data['machine'], data['tools']
    caption = (
        f'{k} tasks at once on one repository of {lines["kova"]:,} lines of Kova ({lines["go"]:,} of Go, '
        f'{lines["rust"]:,} of Rust){tests}, standard library only. A task adds a git worktree, builds, then makes '
        f'20 edits, each followed by {"a build and the tests" if test else "a build"}, and ends with a release '
        f'build. Go and Rust run with their defaults; rows marked tuned change one setting a Go or Rust user might. '
        f'Wall, tasks per hour (K × 3,600 / wall), CPU and the two group peaks of memory (all K together) cover the '
        f'development loop, not the release builds. Group peak is the most memory charged to the tasks at once: '
        f'their processes\' memory, the kernel\'s on their behalf and the page cache of the files they read and '
        f'write, which the kernel could drop under pressure. Group peak process memory is the part the processes '
        f'hold themselves: their heaps and stacks, their in-memory files and shared memory (Kova sends each program '
        f'or test it runs to a helper in an in-memory file) and the kernel\'s stacks and page tables for them, '
        f'without the page cache of files on disk or the kernel\'s other memory; it is read every '
        f'{SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound: a spike between two reads is missed. Disk is '
        f'allocated bytes when the tasks end: one worktree with its sources and every build\'s output (both profiles for Rust, both '
        f'tiers for Kova; Go\'s release build replaces its binary), and what the K tasks added to the cache each tool '
        f'keeps outside the worktree (Go keeps its compiled packages there; default Cargo keeps none). Median of '
        f'{rounds} round{"s" if rounds > 1 else ""}. Ratios are lane / Kova: above 1× costs more than Kova, except '
        f'tasks per hour, where below 1× finishes fewer. '
        f'{machine["cpu"]}, {len(machine["cpus"])} logical CPUs; {tools["go"]}; '
        f'{tools["rustc"].splitlines()[0]}; Kova repository at {tools["repo_head"][:12]}. Full tables and fairness notes: '
        f'[build comparison](bench/build_compare/REPORT.md).')
    note = ''.join(f'\n\nNot run in this cell: {a}.' for a in absent)
    return caption + '\n\n' + table('Lane,Wall to last task s,Tasks/hour,Total CPU s,Group peak MiB,'
                                     'Group peak process memory MiB,Disk per worktree MiB,Machine-level disk MiB', rows) + notes + note


def edits(data, k=1):
    """First build and edit medians by kind, wall and CPU, at width k."""
    cells = group(data['cells'])
    rows = []
    for size in data['sizes']:
        for lane in data['lanes']:
            rounds = [c for c in cells.get((lane, size, k), []) if 'failed' not in c['dev']]
            if not rounds:
                continue
            row = [NAMES[lane], size]
            for edited, kind in ((False, None), (True, 'leaf'), (True, 'core'), (True, 'signature')):
                found = [o for c in rounds for o in ops(c, 'dev', 'build', edited, kind)]
                row.append(f'{median(o["wall_ns"] for o in found) / S:.3f} / '
                           f'{median((o["user_us"] + o["sys_us"]) for o in found) / 1e6:.3f}')
            rows.append(row)
    return table('Lane,Size,First build,Leaf body edit,Core body edit,Core signature edit', rows)


def floor(data):
    """Kova: a hello task's CPU (the fixed floor of the same builds) against each size's task CPU, per K."""
    cells = group(data['cells'])
    rows = []
    for k in data['widths']:
        hello = cells.get(('kova', 'hello', k))
        if not hello:
            continue
        h = median(stats(hello)['cpu']) / k
        for size in data['sizes']:
            if size == 'hello' or ('kova', size, k) not in cells or not (cpus := stats(cells[('kova', size, k)])['cpu']):
                continue
            t = median(cpus) / k
            rows.append([size, k, f'{h / S:.3f}', f'{t / S:.3f}', f'{100 * h / t:.0f}%', f'{(t - h) / S:.3f}'])
    return table('Size,K,Hello task CPU s,Task CPU s,Floor share,Grows with the program s', rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('receipt', type=Path)
    parser.add_argument('--headline', nargs=2, metavar=('SIZE', 'K'))
    args = parser.parse_args()
    data = json.loads(args.receipt.read_text())
    if args.headline:
        print(headline(data, args.headline[0], int(args.headline[1])))
        return
    print(f'Loop: {data["loop"]}; rounds per cell: {len(data["cells"]) and max(c["round"] for c in data["cells"]) + 1}. '
          f'Group peak process memory is read every {SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound; what each '
          f'memory column counts: the fairness notes.\n')
    for size in data['sizes']:
        if size == 'hello':
            continue
        dev, release = lifecycle(data, size)
        print(f'### {size}: development loop\n\n{dev}\n\n### {size}: release build at the end\n\n{release}\n\n'
              f'### {size}: disk at the end of the tasks (allocated MiB)\n\n{disk(data, size)}\n')
    print(f'### Builds by edit kind at K=1 (median wall s / CPU s)\n\n{edits(data)}\n')
    print(f'### Kova floor per task\n\n{floor(data)}')


if __name__ == '__main__':
    main()
