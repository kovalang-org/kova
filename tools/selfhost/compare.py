"""Compare ordered observations at a compiler boundary, without equating absent evidence."""

from dataclasses import dataclass
from itertools import zip_longest
from pathlib import Path
import stat


@dataclass(frozen=True)
class Skip:
    reason: str


def difference(a, b):
    """First changed row (or byte window for a file), bounded even for a large artifact."""
    if isinstance(a, Path) and isinstance(b, Path):
        mode_a, mode_b = (stat.S_IMODE(p.stat().st_mode) for p in (a, b))
        if mode_a != mode_b:
            return f'mode\n- {mode_a:04o}\n+ {mode_b:04o}'
        with a.open('rb') as left, b.open('rb') as right:
            offset = 0
            while True:
                x, y = left.read(65536), right.read(65536)
                if x != y:
                    return byte_difference(x, y, offset)
                if not x:
                    return None
                offset += len(x)
    if a == b:
        return None
    if isinstance(a, bytes) and isinstance(b, bytes):
        for i, (x, y) in enumerate(zip_longest(a.splitlines(keepends=True), b.splitlines(keepends=True)), 1):
            if x != y:
                return f'row {i}\n- {repr(x)[:480]}\n+ {repr(y)[:480]}'
    return f'- {a!r}\n+ {b!r}'


def byte_difference(a, b, offset):
    i = next(i for i, (u, v) in enumerate(zip_longest(a, b)) if u != v)
    return f'byte {offset + i}\n- {a[i:i+40]!r}\n+ {b[i:i+40]!r}'


MISSING = object()


def first_difference(left, right):
    for key in dict.fromkeys((*left, *right)):
        a, b = left.get(key, MISSING), right.get(key, MISSING)
        if a is MISSING or b is MISSING:
            delta = 'row missing on left' if a is MISSING else 'row missing on right'
        else:
            delta = difference(a, b)
        if delta:
            return key, delta
    return '', ''


class Report:
    def __init__(self, boundary):
        self.boundary = boundary
        self.compared = self.changed = self.unmatched = self.skipped = 0

    def compare(self, name, left, right):
        if not left or not right or isinstance(left, Skip) != isinstance(right, Skip):
            self.unmatched += 1
            print(f'UNMATCHED {self.boundary}: {name}: '
                  f'{"present" if left and isinstance(left, dict) else left} / '
                  f'{"present" if right and isinstance(right, dict) else right}')
        elif isinstance(left, Skip) and left == right:
            self.skipped += 1
            print(f'SKIP {self.boundary}: {name}: {left.reason}')
        else:
            self.compared += 1
            if isinstance(left, Skip):
                left, right = {'skip reason': left.reason}, {'skip reason': right.reason}
            key, delta = first_difference(left, right)
            if delta:
                print(f'DIFF {self.boundary}: {name}: {key}: {delta}')
                self.changed += 1

    def finish(self):
        print(f'{self.boundary}: {self.compared} compared, {self.changed} different, '
              f'{self.unmatched} unmatched, {self.skipped} skipped')
        return self.changed == self.unmatched == 0 and self.compared > 0
