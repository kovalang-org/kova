#!/usr/bin/env python3
"""Check that only src/host/ asks which machine the compiler runs on.

The compiler takes the target it builds for as a value (src/target.zig) and reaches the
machine it runs on through src/host/. Outside src/host/, a Zig file may not read Zig's
`builtin` target, OS, CPU or ABI, nor use `std.os`, `std.posix`, `std.c`, `extern "c"` or
`std.zig.system`, which detects the host's CPU. A top-level test may, where it says why: a `// host: <why>` comment on the line or the one
before it.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r'src/.*\.zig$'
HOST = 'src/host/'
STD = r'(?:\bstd|@import\("std"\))'
BANNED = re.compile(STD + r'\.(?:os|posix|c|zig\.system)\b|\bextern "c"|'
                    r'@import\("builtin"\)\.(?:target|os|cpu|abi)\b')
ALIAS = re.compile(r'\bconst (\w+) = @import\("builtin"\);')
COMMENT = re.compile(r'//.*$')
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
WHY = re.compile(r'//\s*host:\s*\S')


KEPT = ('"c"', '"builtin"', '"std"')  # The strings the patterns name.


def code(line):
    """The line without its comment, its strings' text blanked but for `KEPT`."""
    blank = STRING.sub(lambda m: m.group() if m.group() in KEPT else '""', line)
    return COMMENT.sub('', blank)


def findings(path, text):
    lines = text.splitlines()
    aliases = [m.group(1) for line in lines for m in ALIAS.finditer(code(line))]
    alias_use = re.compile(r'\b(?:' + '|'.join(map(re.escape, aliases)) + r')\.(?:target|os|cpu|abi)\b') if aliases else None
    in_test = False
    for number, line in enumerate(lines, 1):
        if line.startswith('test ') or line.startswith('test{'):
            in_test = True
        elif line == '}':
            in_test = False
        body = code(line)
        if not (BANNED.search(body) or (alias_use and alias_use.search(body))):
            continue
        before = lines[number - 2] if number > 1 else ''
        if in_test and (WHY.search(line) or WHY.search(before)):
            continue
        yield number, line.strip()


def tracked():
    out = subprocess.run(['git', 'ls-files', '-co', '--exclude-standard', 'src'], cwd=ROOT, check=True,
                         text=True, stdout=subprocess.PIPE).stdout
    return [p for p in out.split() if p.endswith('.zig') and not p.startswith(HOST) and (ROOT / p).is_file()]


def main():
    argparse.ArgumentParser(description=__doc__.splitlines()[0]).parse_args()
    count = 0
    for path in tracked():
        for number, line in findings(path, (ROOT / path).read_text()):
            print(f'{path}:{number}: host code outside {HOST}: {line}')
            count += 1
    if count:
        print(f'host-lint: {count} finding(s): move the code under {HOST}, or reach it through a function there;'
              ' a test that must ask says why with `// host: <why>`')
        return 1
    print('host-lint: no host code outside src/host/')
    return 0


if __name__ == '__main__':
    sys.exit(main())
