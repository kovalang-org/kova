#!/usr/bin/env python3
"""Compare candidate receipt drivers with unpacked development system-link captures."""

import argparse
from collections import Counter
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]


def fragments(path):
    with path.open('rb') as f:
        header = f.read(8)
    if len(header) != 8 or header[:4] != b'KFR\x01':
        raise ValueError(f'{path}: invalid fragment header')
    return int.from_bytes(header[4:], 'little')


def census(lines, expected):
    counts, reasons = Counter(), Counter()
    for line in lines:
        tag, *fields = line.rstrip('\n').split('\t')
        if tag == 'image-refused':
            n, reason = fields
            counts[tag] += int(n)
            reasons[reason] += int(n)
        elif tag in ('match', 'differs', 'blocked', 'unattributed'):
            if int(fields[0]) != sum(counts.values()):
                raise ValueError(f'out-of-order fragment: {line}')
            counts[tag] += 1
            if tag == 'blocked':
                reasons[fields[3]] += 1
    if sum(counts.values()) != expected or not expected:
        raise ValueError(f'expected {expected} fragments, got {counts}')
    return counts, reasons


def receipt(reference, drivers, capture, out):
    one = capture / 'one'
    with (one / 'graphs.tsv').open() as rows:
        next(rows, None)
        lane = next(rows, '').split('\t')
        if lane[:6] != ['lane', '0', 'linux-x86_64', 'build', 'system', 'dev'] or any(
                row.startswith('packed\t') for row in rows):
            raise ValueError(f'{one}: expected an unpacked x86-64 Linux system development build')
    n = fragments(one / 'fragments-0.kfr')
    out.mkdir(parents=True, exist_ok=True)
    # Independent inputs: a failed graph comparison must not hide a fragment or object result.
    passed = True
    for driver, args in (
        ('lower_slice', [reference / 'kova-runtime/std-prefix.image', ROOT / 'lib/std', one]),
        ('native_pipeline', [f'blockers:{one}']),
        ('link_write', ['--bin', reference, one / 'system-0.ksx']),
    ):
        log = out / f'{driver}.log'
        with log.open('w') as stdout, log.with_suffix('.err').open('w') as stderr:
            result = subprocess.run([drivers / driver, 'receipt', *args], stdout=stdout, stderr=stderr)
        if result.returncode:
            print(f'{capture.name}: {driver} exited {result.returncode}; see {log} and {log.with_suffix(".err")}',
                  file=sys.stderr)
            passed = False
    with (out / 'native_pipeline.log').open() as rows:
        counts, reasons = census(rows, n)
    print(f'{capture.name}: {n} fragments, {counts["match"]} equal, {counts["differs"]} different, '
          f'{counts["blocked"]} individually refused, {counts["image-refused"]} behind an image refusal, '
          f'{counts["unattributed"]} unattributed')
    for reason, count in reasons.most_common(15):
        print(f'{count}\t{reason}')
    return passed and not counts['differs'] and not counts['unattributed']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path, help='reference install bin directory')
    parser.add_argument('drivers', type=Path, help='candidate lower_slice, native_pipeline and link_write directory')
    parser.add_argument('output', type=Path, help='receipt logs by capture name')
    parser.add_argument('captures', nargs='+', type=Path, help='capture directories containing one/')
    args = parser.parse_args()
    passed = True
    for capture in args.captures:
        try:
            passed &= receipt(args.reference, args.drivers, capture, args.output / capture.name)
        except (ValueError, OSError) as error:
            print(f'{capture}: {error}', file=sys.stderr)
            passed = False
    return 0 if passed else 1


if __name__ == '__main__':
    sys.exit(main())
