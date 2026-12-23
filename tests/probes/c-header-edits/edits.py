#!/usr/bin/env python3
"""Check a case once for each small edit of its `c.h`: `kova check` accepts it or gives an error, and ends."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

kova, scratch, cases = sys.argv[1], Path(sys.argv[2]), map(Path, sys.argv[3:])
WORD = re.compile(r'\b[A-Za-z_]\w*\b')


def edits(line):
    """Without the line, with it twice, without each mark, and with each word gone, unknown or another type."""
    yield ''
    yield line + '\n' + line
    for mark in re.finditer(r'[;,*(){}]', line):
        yield line[:mark.start()] + line[mark.end():]
    for word in WORD.finditer(line):
        for other in ('', word[0] + 'x', 'void', 'long double'):
            yield line[:word.start()] + other + line[word.end():]


failed = checked = 0
for case in cases:
    package = scratch / case.name
    shutil.copytree(case, package)
    header = package / 'c.h'
    lines = header.read_text().split('\n')
    for i, line in enumerate(lines):
        if not line.strip() or line.startswith('//'):
            continue
        for edit in dict.fromkeys(edits(line)):
            header.write_text('\n'.join([*lines[:i], edit, *lines[i + 1:]]))
            checked += 1
            try:
                run = subprocess.run([kova, 'check', package], env=dict(os.environ, KOVA_CACHE_MIB='0'), text=True,
                                     stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
                bad = run.returncode not in (0, 1) and f'exit {run.returncode}\n{run.stderr}'
            except subprocess.TimeoutExpired:
                bad = 'no end after 60 s'
            if bad:
                failed += 1
                print(f'{case.name}/c.h:{i + 1}: {edit!r}: {bad}', file=sys.stderr)
print(f'{checked} edits checked')
sys.exit(failed != 0)
