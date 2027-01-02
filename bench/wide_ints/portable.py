"""Reference digests for native/wide_words_* on machines without pipes to Python."""
import argparse
from pathlib import Path
import re

import conversions
import differential

WORD = (1 << 64) - 1
PRIME = 1099511628211


def words():
    x = 964
    while True:
        x ^= (x << 13) & WORD
        x ^= x >> 7
        x ^= (x << 17) & WORD
        yield x


def pairs(bits, count):
    mask = (1 << bits) - 1
    for i in range(bits):
        for a in (0, 1, mask, 1 << i, (1 << i) - 1, (1 << i) + 1):
            yield a, i
            yield mask ^ a, a
    rng = words()
    for i in range(count):
        a = b = 0
        for _ in range(bits // 64):
            a = (a << 64) | next(rng)
            b = (b << 64) | next(rng)
        if i % 4 == 0:
            b &= WORD
        yield a, b


def results(bits, a, b, signed):
    if signed:
        return differential.signed_answers(bits, a, b, a ^ b)
    k = b % bits
    return (a + b, a - b, a * b, a << k, a >> k, *divmod(a, b or 1),
            (a < b) + 2 * (a <= b) + 4 * (a > b) + 8 * (a >= b) + 16 * (a == b) + 32 * (a != b))


def digest(bits, count, signed):
    h = 0
    for a, b in pairs(bits, count):
        for value in results(bits, a, b, signed):
            for j in range(0, bits, 64):
                h = ((h ^ ((value >> j) & WORD)) * PRIME) & WORD
    return h


def casts(size):
    h = 0
    for raw, _ in pairs(256, 1000):
        for t in (*conversions.TYPES, 'f32', 'f64'):
            lo, hi = conversions.bounds(t, size)
            x = (raw - lo) % (hi - lo) + lo
            for v in conversions.expected(t, x, size):
                if v == '-':
                    h = (h * PRIME) & WORD
                else:
                    for j in range(0, 256, 64):
                        h = ((h ^ ((v >> j) & WORD)) * PRIME) & WORD
    return h


def set_count(count):
    root = Path(__file__).resolve().parents[2] / 'tests/cases/native'
    for case in ('128', 'i128', '256', 'i256'):
        file = root / f'wide_words_{case}/words.test.kova'
        text, changes = re.subn(r'let count: usize = \d+', f'let count: usize = {count}', file.read_text())
        if changes != 1:
            raise ValueError(f'expected one iteration count in {file}')
        file.write_text(text)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('count', type=int, nargs='?', default=100_000)
    parser.add_argument('--set-count', type=int, choices=(100_000, 10_000_000),
                        help='switch the four Kova fixtures instead of computing reference answers')
    args = parser.parse_args()
    if args.set_count:
        set_count(args.set_count)
        raise SystemExit
    for size in (32, 64):
        print('casts', size, casts(size), flush=True)
    for bits in (128, 256):
        for signed in (False, True):
            print('i' if signed else 'u', bits, digest(bits, args.count, signed), flush=True)
