#!/usr/bin/env python3
"""Compare the Zig and Kova graph verifiers on graph-row fixtures.

usage: graph_controls.py KOVA REPLAY FIXTURE...

KOVA is a Zig-built compiler (`--internal-verify-graph-rows`); REPLAY is the
`core_graph_rows` pilot built from compiler/. Each FIXTURE should hold one
frame, as the pilot's `controls` mode writes them. The Zig verifier stops at
the first refusal with its report, so a fixture of several frames compares
only the first refusal. Prints one line per fixture and exits 1 on a
difference.
"""
import re
import subprocess
import sys

REPORT = re.compile(r'core verifier: (.*?) in rows:frame(.*)')


def zig_verdict(kova, path):
    run = subprocess.run([kova, '--internal-verify-graph-rows', path], capture_output=True, text=True, timeout=120)
    if run.returncode == 0:
        return 'accepted' if ' 0 skipped' in run.stdout else f'skipped: {run.stdout.strip()}'
    for line in run.stderr.splitlines():
        found = REPORT.search(line)
        if found:
            return found.group(1) + found.group(2)
    return f'failed: {run.stderr.strip().splitlines()[:1]}'


def kova_verdict(replay, path):
    run = subprocess.run([replay, 'verdicts', path], capture_output=True, text=True, timeout=120)
    if run.returncode != 0:
        return f'failed: {run.stderr.strip()}'
    lines = run.stdout.splitlines()
    for line in lines[:-1]:
        verdict = line.split(': ', 1)[1]
        if verdict != 'accepted':
            return verdict
    return 'accepted'


def main(argv):
    if len(argv) < 4:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    kova, replay, paths = argv[1], argv[2], argv[3:]
    differ = 0
    for path in paths:
        zig, ours = zig_verdict(kova, path), kova_verdict(replay, path)
        same = zig == ours
        differ += not same
        print(f'{"same" if same else "DIFFERENT"}\t{path}\tzig: {zig}' + ('' if same else f'\tkova: {ours}'))
    print(f'{len(paths) - differ} of {len(paths)} verdicts agree')
    return 1 if differ else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
