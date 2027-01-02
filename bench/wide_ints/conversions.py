"""Compare wide casts against Python integers, including single-rounding float conversions."""
import math
from pathlib import Path
import random
import struct
import subprocess as sp
import sys
import tempfile


WIDE = ('i128', 'i256', 'u128', 'u256')
TYPES = WIDE + tuple(s + b for b in ('8', '16', '32', '64', 'size') for s in 'iu')


def width(t):
    return 64 if t.endswith('size') else int(t[1:])


def bounds(t, size=64):
    n = 1 << (size if t.endswith('size') else width(t))
    return (-n // 2, n // 2) if t.startswith('i') else (0, n)


def source():
    code = ['import std', 'import std::stdout']
    for t in TYPES:
        code.append(f'''fn cast_{t}<T: std::Integer>(x: T) String {{
            let bits = u256.wrap({t}.wrap(x))
            let result = {t}.checked(x)
            if result == null {{return " ${{bits}} -"}}
            if result != {t}(x) {{panic("plain cast differs")}}
            return " ${{bits}} ${{u256.wrap(result)}}"
        }}''')
    code.append('''fn main(args: []String, io: std::Io) !std::IoError {
        for j in 2..<args.len() {
            let raw = u256.parse(args[j]) ?? 0
            match args[1] {''')
    for t in TYPES:
        code.append(f'"{t}" => {{\nlet x = {t}.wrap(raw)')
        out = ''.join('${cast_' + d + '(x)}' for d in (TYPES if t in WIDE else WIDE))
        if t in WIDE:
            code.append('''let single = f32.checked(x)
                if single != null && single != f32(x) {panic("plain f32 differs")}''')
            out += ' ${f32.to_bits(single ?? f32.INF)} ${f64.to_bits(f64(x))}'
        code.append('try stdout::print("' + out + '\\n", io)\n}')
    for f in (32, 64):
        code.append(f'"f{f}" => {{\nlet x = f{f}.from_bits(u{f}(raw))')
        for t in WIDE:
            code.append(f'''let v_{t} = {t}.checked(x)
                if v_{t} == null {{try stdout::print(" -", io)}} else {{
                    if v_{t} != {t}(x) {{panic("plain float cast differs")}}
                    try stdout::print(" ${{u256.wrap(v_{t})}}", io)
                }}''')
        code.append('try stdout::print("\\n", io)\n}')
    code.append('_ => panic("bad type")\n}\n}\n}')
    return '\n'.join(code) + '\n'


def unpack(bits, size):
    return struct.unpack('>f' if size == 32 else '>d', bits.to_bytes(size // 8, 'big'))[0]


def rounded(x, size):
    # Python int -> double is correctly rounded. Its conversion to single may round twice;
    # compare the two neighbours as integers too, breaking ties with the low bit.
    if size == 64:
        return int.from_bytes(struct.pack('>d', float(x)), 'big')
    if abs(x) >= 2**128 - 2**103:
        return 0x7f800000  # checked returns null, represented by positive infinity
    if not x:
        return 0
    try:
        guess = int.from_bytes(struct.pack('>f', float(abs(x))), 'big')
    except OverflowError:
        guess = 0x7f7fffff
    choices = range(guess - 1, min(guess + 2, 0x7f800000))
    best = min(choices, key=lambda b: (abs(int(unpack(b, 32)) - abs(x)), b & 1))
    return best | (int(x < 0) << 31)


def cases(t, rng):
    n = width(t)
    if t.startswith('f'):
        fraction = 23 if n == 32 else 52
        bias = 127 if n == 32 else 1023
        for sign in (0, 1 << (n-1)):
            for power in (-bias, -1, 0, 1, 127, 128, 255, 256, bias+1):
                for offset in (-1, 0, 1):
                    raw = ((bias + power) << fraction) + offset
                    if 0 <= raw < 1 << (n-1):
                        yield raw | sign
        for _ in range(2000):
            yield rng.getrandbits(n)
        return
    lo, hi = bounds(t)
    for bit in range(n + 1):
        for shift in (0, 24, 53):
            if bit < shift:
                continue
            for step in (0, 1, 3):
                for offset in (-1, 0, 1):
                    x = (1 << bit) + (step << (bit-shift)) + offset
                    for value in (x, -x):
                        if lo <= value < hi:
                            yield value
    for _ in range(1000):
        yield rng.randrange(lo, hi)


def expected(t, x, size=64):
    if t.startswith('f'):
        value = unpack(x, width(t))
        x = int(value) if math.isfinite(value) else 2**256
        for d in WIDE:
            lo, hi = bounds(d, size)
            yield x % 2**256 if lo <= x < hi else '-'
    else:
        for d in TYPES if t in WIDE else WIDE:
            lo, hi = bounds(d, size)
            yield ((x - lo) % (hi - lo) + lo) % 2**256
            yield x % 2**256 if lo <= x < hi else '-'
        if t in WIDE:
            yield rounded(x, 32)
            yield rounded(x, 64)


def check(kova, work):
    path = work / 'casts.kova'
    path.write_text(source())
    for flags in ([], ['--release']):
        rng = random.Random(2027)
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        for t in (*TYPES, 'f32', 'f64'):
            rows = sorted(set(cases(t, rng)))
            for start in range(0, len(rows), 200):
                block = rows[start:start+200]
                args = [str(x % 2**256) for x in block]
                lines = sp.check_output([work / path.stem, t, *args], text=True).splitlines()
                for x, line in zip(block, lines, strict=True):
                    want = list(map(str, expected(t, x)))
                    for i, (a, b) in enumerate(zip(line.split(), want, strict=True)):
                        if a != b:
                            raise ValueError((flags, t, x, i, a, b))
            print(t, flags, len(rows), 'conversions passed', flush=True)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as work:
        check(sys.argv[1], Path(work))
