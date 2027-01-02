"""Compare every result to Python integers. Run with a Kova compiler path."""
import itertools
import math
import random
import subprocess
import sys
import tempfile
from pathlib import Path


def inputs(rng, bits, low, high):
    edges = sorted({low, low + 1, high - 1, high, 0, 1, 2, 3, max(low, -1), max(low, -2)})
    for a, b, m in itertools.product(edges, repeat=3):
        if m:
            yield a, b, m, min(abs(b), high), min(abs(a), high), a, b
    if bits < 64:
        return
    for i in range(145_000):
        a, b, m = (rng.randint(low, high) for _ in range(3))
        m = m or 1
        exponent = rng.randint(0, high) if i % 4 == 0 else rng.getrandbits(8)
        # Give ipow a power that fits, then also try unbounded inputs on the checked form.
        n = rng.randint(1, 12)
        bound = (1 << (high.bit_length() // n)) - 1
        base = rng.randint(max(low, -bound), bound)
        yield a, b, m, exponent, rng.randint(0, high), base, n
        if i % 10 == 0:
            yield a, b, m, exponent, 0, a, b


def answers(bits, low, high, a, b, m, exponent, x, base, n):
    d = abs(m)

    def remainder(z):
        return -(-z % d) if low < 0 and z < 0 else z % d

    power = pow(abs(a), exponent, d) * (-1 if a < 0 and exponent % 2 else 1)
    inverse = pow(a, -1, d) if math.gcd(a, d) == 1 else None
    quotient = abs(a * b) // d * (-1 if a * b * m < 0 else 1)
    ceiling = -((-a * b) // m)
    # Avoid constructing an exponentially large integer just to reject it.
    exact = None if n < 0 or (n > bits and abs(base) > 1) else pow(base, n)
    optional = (inverse, quotient, ceiling, exact)
    missing = sum(1 << i for i, v in enumerate(optional) if v is None or not low <= v <= high)
    inverse, quotient, ceiling, exact = (v if v is not None and low <= v <= high else 0 for v in optional)
    return (a, b, m, missing, remainder(a + b), remainder(a - b), exponent, power,
            inverse, quotient, ceiling, x, math.isqrt(x), base, n, exact, remainder(a * b))


def check(kova, path, rng, bits, signed):
    name = ('i' if signed else 'u') + str(bits)
    low = -(1 << (bits - 1)) if signed else 0
    high = (1 << (bits - signed)) - 1
    ceilings = powers = 0
    with path.open('wb') as out:
        for row in inputs(rng, bits, low, high):
            values = answers(bits, low, high, *row)
            ceilings += not values[3] & 4
            powers += not values[3] & 8
            # The reader takes the low bits, including for negative inputs and absent results.
            out.write(b''.join((v % (1 << 256)).to_bytes(32, 'little') for v in values))
    if bits >= 64 and min(ceilings, powers) < 101_000:
        raise ValueError((name, ceilings, powers))
    print(name, ceilings, "ceilings,", powers, "powers", flush=True)
    for flags in ([], ['--release']):
        subprocess.run([kova, 'run', *flags, Path(__file__).with_suffix('.kova'), '--', path, name], check=True)


if __name__ == '__main__':
    rng = random.Random(92871)
    with tempfile.TemporaryDirectory() as tmp:
        for bits in (8, 16, 32, 64, 128, 256):
            for signed in (False, True):
                check(sys.argv[1], Path(tmp) / 'rows', rng, bits, signed)
