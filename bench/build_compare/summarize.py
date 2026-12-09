#!/usr/bin/env python3
"""Render a complete build-comparison receipt as a Markdown table."""

import json
from pathlib import Path
from statistics import median
import sys

from run import LANES, ROUNDS, TIERS, WIDTHS
from common import cell, ratio, table

METRICS = (('wall_ns', 10**9), ('cpu_us', 10**6), ('peak_bytes', 1024**2), ('max_rss_kib', 1024))


def results(data):
    if data['smoke'] or len(data['rounds']) != ROUNDS:
        raise ValueError(f'expected {ROUNDS} timed rounds')
    rows = []
    for tier in TIERS:
        for k in WIDTHS:
            sets = [next(s['lanes'] for s in r['samples'] if s['tier'] == tier and s['k'] == k)
                    for r in data['rounds']]
            for lane in LANES:
                row = [lane.capitalize(), k, tier]
                for state in ('cold', 'edit'):
                    for index, (metric, unit) in enumerate(METRICS):
                        values = [s[lane][state][metric] for s in sets]
                        baseline = [s['kova'][state][metric] for s in sets]
                        entry = cell(values, unit)
                        if lane != 'kova' and index < 3:
                            entry += ' · ' + ratio(median(values), median(baseline))
                        row.append(entry)
                rows.append(row)
    names = ('wall s', 'CPU s', 'group peak MiB', 'max RSS MiB')
    return table(','.join(('Lane', 'K', 'Tier', *(f'{phase} {metric}' for phase in ('Cold', 'Edit') for metric in names))), rows)


if __name__ == '__main__':
    print(results(json.loads(Path(sys.argv[1]).read_text())))
