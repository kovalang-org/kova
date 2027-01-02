"""Exercise wide arithmetic through calls, optionals and indexed fields. Run with a kova path."""
from pathlib import Path
import random
import subprocess as sp
import sys
import tempfile

BASE = 1 << 64
EDGE = (0, 1, 2, BASE // 2 - 1, BASE // 2, BASE - 2, BASE - 1)
SOURCE = r'''import std
import std::math
import std::stdout

struct Pair {
    x: U,
    y: ?U,
}

fn pair(a: U, b: U) Pair {
    return Pair{ x: a, y: b }
}

fn main(args: []String, io: std::Io) !std::IoError {
    var i: usize = 1
    for i < args.len() {
        let a = U.parse(args[i]) ?? 0
        let b = U.parse(args[i + 1]) ?? 0
        let c = U.parse(args[i + 2]) ?? 0
        var xs = List<Pair>.new()
        xs->push(pair(a, b))
        var z: U = xs[0].x
        z = z *% z
        var y: U = xs[0].y ?? 1
        y = a / y
        let r: U = a % b
        let t: U = math::mul_div(a, b, c)
        let s: U = b & MASK
        let l: U = a << s
        let h: U = a >> s
        try stdout::print("${z} ${y} ${r} ${t} ${l} ${h}\n", io)
        i += 3
    }
}
'''


def triples(rng, bits):
    limit = 1 << bits
    for i in range(10_000):
        def word():
            return rng.choice(EDGE) if i % 2 else rng.randrange(BASE)
        a, b = (sum(word() << j for j in range(0, bits, 64)) for _ in range(2))
        b = b or 1
        if i % 7 == 0:
            b = BASE * rng.randrange(1, limit // BASE)
        if i % 7 == 1:
            a = max(0, min(limit - 1, b * rng.randrange(limit // b + 1) + rng.choice((-1, 0, 1))))
        # Smallest divisor whose quotient fits, or a random larger one.
        c = a * b // limit + 1
        yield a, b, rng.randrange(c, limit) if i % 3 else c

    # Both ends of every reciprocal seed interval, with the upper half already reduced.
    if bits == 256:
        for top in range(256, 512):
            for d in (top << 55, ((top + 1) << 55) - 1):
                yield d * BASE**2 - 1, d, d
                yield (d * BASE**2 - 1) * BASE, d * BASE, d * BASE

    # For (hi * B) * B, the leading-word estimate is 2*hi, capped at B-1.
    # Include the saturated estimate (the hardware divide would overflow).
    divisor = BASE**2 // 2 + BASE - 1
    for hi, corrections in [(BASE // 4, 1), (BASE // 2 - 1, 2), (BASE // 2, 1)]:
        x = hi * BASE**2
        assert min(BASE - 1, 2 * hi) - x // divisor == corrections
        yield hi * BASE, BASE, divisor
        if bits == 256:
            yield x, divisor, divisor
    if bits == 256:
        # Place hi at word n+j of the product. All earlier quotient words are zero.
        # The leading divide gives 2*hi, but the next divisor word forces one or two
        # decrements. Exercise each position, including a borrow from the bottom word.
        for n in (3, 4):
            for j in range(4):
                for hi, corrections in ((BASE // 4, 1), (BASE // 2 - 1, 2)):
                    a = BASE**n // 2
                    b = 2 * hi * BASE**j
                    d = a + (BASE - 1) * BASE**(n - 2) + 1
                    assert 2 * hi - a * b // d // BASE**j == corrections
                    yield a, b, d
                yield a, BASE**j, a + 1
                # Saturation with and without a carry from adding the leading word.
                for saturated in (a + 2, d):
                    yield saturated - 1, BASE**(j + 1) - 1, saturated
        # Five- and six-word products with a quotient just inside the result width.
        for d in (BASE - 1, BASE, divisor, BASE**2 - 1):
            yield limit - 1, d, d
            yield limit - 1, d - 1, d

    # Algorithm D, trial quotient: the normalized divisor has two words. Keep the cases where using
    # its leading word alone would overestimate the quotient digit by two.
    for _ in range(20_000):
        c = rng.randrange(BASE**2 // 2, BASE**2)
        a, b = rng.randrange(c), rng.randrange(BASE)
        trial = min(BASE - 1, (a * b // BASE) // (c // BASE))
        if trial - a * b // c == 2:
            yield a, b, c
    for j in range(1, bits):
        yield limit - 1, 1 << j, 1 << j
        yield limit - 1, limit - (1 << j), limit - (1 << j)


def check(kova, work, bits, rows):
    path = work / f'p{bits}.kova'
    path.write_text(SOURCE.replace('U', f'u{bits}').replace('MASK', str(bits - 1)))
    for flags in ([], ['--release'], ['--sanitize']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        for start in range(0, len(rows), 200):
            block = rows[start:start + 200]
            args = [str(x) for triple in block for x in triple]
            lines = sp.check_output([work / path.stem, *args], text=True).splitlines()
            for (a, b, c), line in zip(block, lines, strict=True):
                count = b % bits
                expected = [a * a % (1 << bits), a // b, a % b, a * b // c,
                            (a << count) % (1 << bits), a >> count]
                if list(map(int, line.split())) != expected:
                    raise ValueError((bits, flags, a, b, c, line, expected))
        print(bits, flags, len(rows), 'triples passed')


def faults(kova, work, bits):
    limit = 1 << bits
    top = limit - 1
    mul_div = 'math::mul_div(a, a, b)'
    cases = [
        ('a + b', top, 1, 'overflow'),
        ('a - b', 0, 1, 'overflow'),
        ('a * b', limit // 2, 2, 'overflow'),
        ('a * b', 1 << (bits // 2), 1 << (bits // 2), 'overflow'),
        ('a / b', top, 0, 'division by zero'),
        ('a % b', top, 0, 'division by zero'),
        (mul_div, top, top - 1, 'integer overflow'),
        (mul_div, top, 0, 'division by zero'),
        ('(a + a) / (b / b)', top, 0, 'overflow'),
        ('(b / b) + (a + a)', top, 0, 'division by zero'),
        ('a / (b / b)', 0, 0, 'division by zero'),
        ('a / b', top, 1, top),
        ('a * b', top, 1, top),
        (mul_div, top, top, top),
        ('a << b', top, bits, 'shift amount'),
        ('a >> b', top, bits - 1, 1),
    ]
    # Literal divisors: shifts, both reciprocal roundings (including MAX+1),
    # a bounded product, and the first divisors too large for a word.
    for d in (1, 7, 10, 31, 2**63, 10**18, BASE - 1, BASE, BASE + 1, top):
        cases.append((f'a / {d}', top, 0, top // d))
        cases.append((f'a % {d}', top, 0, top % d))
    for c in (1, 123, BASE // 10000, BASE // 10000 + 1):
        cases.append((f'(u{bits}(u64.wrap(a)) * {c}) / 10000', top, 0, (BASE - 1) * c // 10000))
    for high in range(64, bits, 64):
        for op in ('<<', '>>'):
            cases.append((f'a {op} b', top, (1 << high) + 2, 'shift amount'))
    arms = '\n'.join(f'        "{i}" => v = {expr}' for i, (expr, *_) in enumerate(cases))
    path = work / 'fault.kova'
    path.write_text(r'''import std
import std::math
import std::stdout

fn main(args: []String, io: std::Io) !std::IoError {
    let a = U.parse(args[2]) ?? 1
    let b = U.parse(args[3]) ?? 1
    var v: U = 0
    match args[1] {
ARMS
        _ => panic("bad index")
    }
    try stdout::print("${v}\n", io)
}
'''.replace('U', f'u{bits}').replace('ARMS', arms))
    for flags in ([], ['--release'], ['--sanitize']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        lines = path.read_text().splitlines()
        for i, (expr, a, b, expected) in enumerate(cases):
            r = sp.run([work / path.stem, str(i), str(a), str(b)], text=True, capture_output=True)
            if isinstance(expected, int):
                ok = r.returncode == 0 and r.stdout.strip() == str(expected)
            else:
                line = next(j for j, s in enumerate(lines, 1) if f'"{i}" =>' in s)
                ok = r.returncode != 0 and expected in r.stderr.partition('\n')[0] and f'fault.kova:{line}:' in r.stderr
            if not ok:
                raise ValueError((bits, flags, expr, a, b, expected, r.stdout, r.stderr))
        print(bits, flags, len(cases), 'boundaries passed')


def signed_faults(kova, work, bits):
    low = -(1 << (bits - 1))
    top = -low - 1
    t, u = f'i{bits}', f'u{bits}'
    overflow = 'integer overflow'
    convert = 'conversion out of range'
    cases = [
        ('a / b', low, -1, overflow),
        ('a % b', low, -1, 0),
        ('a / (-1)', low, 0, overflow),
        ('a % (-1)', low, 0, 0),
        ('a / (-7)', low, 0, -low // 7),
        ('a % 7', low, 0, -(-low % 7)),
        ('-a', low, 0, overflow),
        ('math::abs(a)', low, 0, overflow),
        ('a * b', low, -1, overflow),
        ('a * b', -1, low, overflow),
        ('a * b', low // 2, 2, low),
        ('a * b', -low // 2, 2, overflow),
        ('a * b', low // 2 - 1, 2, overflow),
        ('a * b', top, 1, top),
        ('a + b', top, 1, overflow),
        ('a + b', low, -1, overflow),
        ('a - b', low, 1, overflow),
        ('a - b', top, -1, overflow),
        ('a / b', low, 0, 'division by zero'),
        ('a % b', low, 0, 'division by zero'),
        ('(-a) / (b / b)', low, 0, overflow),
        ('(b / b) + (-a)', low, 0, 'division by zero'),
        ('a << b', -1, bits - 1, low),
        ('a >> b', low, bits - 1, -1),
        ('a >> b', low, -1, 'shift amount'),
        (f'{t}.wrap({u}(a))', -1, 0, convert),
        (f'{t}.wrap({u}(i8(a)))', -1, 0, convert),
        (f'{t}(i8(a))', 128, 0, convert),
        (f'{t}(f64(a))', top, 0, convert),
        (f'{t}(f32(a))', top, 0, convert),
        (f'{t}(f32({u}.wrap(a)))', -1, 0, convert),
    ]
    arms = '\n'.join(f'        "{i}" => v = {expr}' for i, (expr, *_) in enumerate(cases))
    path = work / 'signed.kova'
    path.write_text(f'''import std
import std::math
import std::stdout

fn main(args: []String, io: std::Io) !std::IoError {{
    let a = {t}.wrap({u}.parse(args[2]) ?? 1)
    let b = {t}.wrap({u}.parse(args[3]) ?? 1)
    var v: {t} = 0
    match args[1] {{
{arms}
        _ => panic("bad index")
    }}
    try stdout::print("${{{u}.wrap(v)}}\\n", io)
}}
''')
    for flags in ([], ['--release'], ['--sanitize']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        lines = path.read_text().splitlines()
        for i, (expr, a, b, expected) in enumerate(cases):
            args = [str(i), str(a % 2**bits), str(b % 2**bits)]
            r = sp.run([work / path.stem, *args], text=True, capture_output=True)
            if isinstance(expected, int):
                ok = r.returncode == 0 and r.stdout.strip() == str(expected % 2**bits)
            else:
                line = next(j for j, s in enumerate(lines, 1) if f'"{i}" =>' in s)
                ok = r.returncode != 0 and expected in r.stderr.partition('\n')[0] and f'signed.kova:{line}:' in r.stderr
            if not ok:
                raise ValueError((bits, flags, expr, a, b, expected, r.stdout, r.stderr))
        print(t, flags, len(cases), 'boundaries passed')


if __name__ == '__main__':
    rng = random.Random(17623)
    with tempfile.TemporaryDirectory() as work:
        for bits in (128, 256):
            check(sys.argv[1], Path(work), bits, list(triples(rng, bits)))
            faults(sys.argv[1], Path(work), bits)
            signed_faults(sys.argv[1], Path(work), bits)
