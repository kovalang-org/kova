#!/usr/bin/env python3
"""Write far_branch/far_branch.kova into the directory given: a body whose conditional branch
skips more than the 1 MiB an arm64 `b.cond` or `cbz` reaches, so arm64 encodes it again with
each conditional branch as the inverted one over a `b`. `main` has no branch and calls `far`,
which has a branch and a call, so a development build's fixture records `far`."""

import sys
from pathlib import Path

LINES, TERMS = 30_000, 12


def source():
    lines = []
    for k in range(LINES):
        terms = ' +% '.join('n' if t % 2 else str((k * TERMS + t) % 251 + 1) for t in range(TERMS))
        lines.append(f'        x = x +% {terms}\n')
    return ('fn far(n: u64) u64 {\n    if n == 0 {\n        var x: u64 = n\n' + ''.join(lines)
            + '        return x\n    }\n    return far(n - 1) +% 1\n}\n\n'
            'fn main() u8 {\n    return u8.wrap(far(3))\n}\n')


if __name__ == '__main__':
    out = Path(sys.argv[1]) / 'far_branch'
    out.mkdir(parents=True)
    (out / 'far_branch.kova').write_text(source())
    print(out / 'far_branch.kova')
