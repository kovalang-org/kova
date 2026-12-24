#!/usr/bin/env python3
"""Fail when a change makes the type checker longer than 5% over its size after the last clean-up.

  python3 tools/checker_size.py

It counts the lines of the `.kova` files under COUNTED but the tests', whose names end in `.test.kova`, here and where
the branch left main. Without a `main`, as on a hosted runner, it only prints them: what has landed never fails here.
Code of the checker that moves elsewhere is still the checker's: the same change names its new directory in READS and
COUNTED.
"""
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/(?:(?:checker|tables|diag)/.*|fixes)(?<!\.test)\.kova$'
COUNTED = ('src/checker', 'src/tables', 'src/diag', 'src/fixes.kova')
# The size after the last clean-up. It only goes down.
LINES = 233_559


def git(*args):
    # With `submodule.recurse` set, as some users have it, `git grep --untracked` refuses to run.
    return subprocess.run(['git', '-c', 'submodule.recurse=false', *args], cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout


def lines(place, reads, commit=None):
    """The lines under `place` in `commit`, or in the files as they are."""
    rows = git('grep', '-c', '-e', '', *([commit] if commit else ['--untracked']), '--', place).splitlines()
    return sum(int(row.split(':')[-1]) for row in rows if re.match(reads, row.split(':')[-2]))


def main():
    sizes = {place: lines(place, READS) for place in COUNTED}
    for place, size in sizes.items():
        if not size:
            print(f'checker-size: FAILED: no code in {place}: name its new place in READS and '
                  'COUNTED, or take it out if its code is deleted')
            return 1
    now, most = sum(sizes.values()), LINES * 105 // 100
    base = git('merge-base', 'main', 'HEAD').strip()
    script = base and git('show', f'{base}:tools/checker_size.py')
    if not script:
        print(f'checker-size: {now:,} lines; at most {most:,}, not judged without a main that has this check')
        return 0
    was = {'__name__': 'was', '__file__': __file__}
    exec(script, was)
    grown = now - sum(lines(place, was['READS'], base) for place in was['COUNTED'])
    print(f'checker-size: {now:,} lines, {grown:+,} against main; {now / LINES - 1:+.1%} since the last clean-up, '
          f'at most {most:,}')
    if LINES > was['LINES']:
        print(f'checker-size: FAILED: LINES went up from {was["LINES"]:,}. It only goes down: set it back')
        return 1
    if now > most and grown > 0 and not git('log', '--format=%h', '--grep=^Correctness: .', f'{base}..HEAD'):
        print('checker-size: FAILED: the checker needs a clean-up before its next feature: delete or merge code in a '
              "change of its own that sets LINES to the new size. Don't raise LINES or ask for that. A correctness fix "
              'has no limit: commit it with a line `Correctness: ` that names the crash, the wrong result, or the '
              'program wrongly accepted or refused')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
