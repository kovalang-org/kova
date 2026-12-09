#!/usr/bin/env python3
"""Render a lifecycle receipt (swarm.py) as Markdown tables."""

import json
import math
from pathlib import Path
from statistics import median
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from common import cell, ratio, table  # noqa: E402

NAMES = {'kova': 'Kova', 'go': 'Go', 'rust': 'Rust', 'go-trimpath': 'Go `-trimpath`',
         'rust-shared': 'Rust shared build dir'}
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
    return dict(
        killed=(len(rounds) - len(dev), len(rounds) - len(done)),
        task=[t['end_ns'] for c in dev for t in c['dev']['tasks']], wall=[c['dev']['wall_ns'] for c in dev],
        cpu=[cpu([o for t in c['dev']['tasks'] for o in t['ops']]) for c in dev],
        peak=[c['dev']['peak_bytes'] for c in dev],
        rate=[k * 3600 * S / c['dev']['wall_ns'] for c in dev],
        first=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', False)],
        edit=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', True)],
        test=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'test')],
        rwall=[c['release']['wall_ns'] for c in done],
        rcpu=[cpu([o for t in c['release']['tasks'] for o in t['ops'] if o['op'] == 'release']) for c in done],
        rpeak=[c['release']['peak_bytes'] for c in done],
        rbuild=[o['wall_ns'] for c in done for o in ops(c, 'release', 'release')])


def num(values, unit, f=median):
    return f'{f(values) / unit:,.3f}' if values else '—'


def killed(n, rounds):
    return f' (killed, out of memory, in {n} of {rounds} rounds)' if n else ''


def lifecycle(data, size):
    cells = group(data['cells'])
    test = data['loop'] == 'test'
    rows, release = [], []
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in data['lanes']:
            if (lane, size, k) not in cells:
                continue
            s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])

            def vs(key, f=median):
                if lane == 'kova' or base is None or not s[key] or not base[key]:
                    return ''
                return ' · ' + ratio(f(s[key]), f(base[key]))

            rows.append([NAMES[lane] + killed(s['killed'][0], n), k, num(s['task'], S) + vs('task'),
                         num(s['task'], S, p95), cell(s['wall'], S), cell(s['cpu'], S) + vs('cpu'),
                         cell(s['peak'], MIB) + vs('peak'), f'{median(s["rate"]):,.0f}' if s['rate'] else '—', num(s['first'], S),
                         num(s['edit'], S), *([num(s['test'], S)] if test else [])])
            release.append([NAMES[lane] + killed(s['killed'][1], n), k, cell(s['rwall'], S),
                            cell(s['rcpu'], S) + vs('rcpu'), cell(s['rpeak'], MIB) + vs('rpeak'), num(s['rbuild'], S)])
    head = ('Lane,K,Task wall s (median),Task wall s (p95),Wall to last s,Total CPU s,Group peak MiB,Tasks/hour,'
            'First build s (median),Edit build s (median)' + (',Test s (median)' if test else ''))
    return (table(head, rows),
            table('Lane,K,Wall to last s,Total CPU s,Group peak MiB,Build wall s (median)', release))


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
    data = json.loads(Path(sys.argv[1]).read_text())
    print(f'Loop: {data["loop"]}; rounds per cell: {len(data["cells"]) and max(c["round"] for c in data["cells"]) + 1}\n')
    for size in data['sizes']:
        if size == 'hello':
            continue
        dev, release = lifecycle(data, size)
        print(f'### {size}: development loop\n\n{dev}\n\n### {size}: release build at the end\n\n{release}\n')
    print(f'### Builds by edit kind at K=1 (median wall s / CPU s)\n\n{edits(data)}\n')
    print(f'### Kova floor per task\n\n{floor(data)}')


if __name__ == '__main__':
    main()
