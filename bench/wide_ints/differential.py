"""Compare each result, not a digest. Run with a Kova compiler and optional --pairs (per width)."""
import argparse
from contextlib import ExitStack
from pathlib import Path
import operator
import random
import subprocess as sp
import tempfile

BATCH = 250
WORD = 2**64 - 1
EDGE = (0, 1, 2**63, WORD)


def expression(rng, bits, signed, depth=3):
    """A Kova expression and its Python evaluator. Reduce at each node, before any right shift."""
    t = f'{"i" if signed else "u"}{bits}'

    def wrap(x, width=bits, negative=signed):
        top = (1 << (width - 1)) if negative else 0
        return (x + top) % (1 << width) - top

    if not depth:
        i = rng.randrange(3)
        return ('a', 'b', 'denom')[i], lambda args: wrap(args[i])
    x, left = expression(rng, bits, signed, depth - 1)
    op = rng.choice(('extend', 'mask', '<<', '>>', '+%', '-%', '*%', '|', '^'))
    if op == 'extend':
        n = rng.choice((32, 64, bits // 2))
        neg = rng.choice((True, False))
        small = f'{"i" if neg else "u"}{n}'
        return f'{t}.wrap({small}.wrap({x}))', lambda args: wrap(wrap(left(args), n, neg))
    if op in ('mask', '<<', '>>'):
        n = rng.choice([k for k in (0, 1, 31, 32, 33, 63, 64, 65, 127, 128, 129, 255) if k < bits])
        if op == 'mask':
            return f'({x} & (({t}(1) << {n}) -% 1))', lambda args: left(args) & ((1 << n) - 1)
        y, right = (str(n), lambda args: n) if rng.randrange(3) else ('k', lambda args: args[1] % bits)
    else:
        y, right = expression(rng, bits, signed, depth - 1)
    apply = {'<<': operator.lshift, '>>': operator.rshift, '+%': operator.add, '-%': operator.sub,
             '*%': operator.mul, '|': operator.or_, '^': operator.xor}[op]
    return f'({x} {op} {y})', lambda args: wrap(apply(left(args), right(args)))


def source(bits, signed=False, extra=()):
    t = f'{"i" if signed else "u"}{bits}'
    n = bits // 8
    load = ' | '.join(f'({t}(u64.from_little_endian(raw[i + {j}..<i + {j+8}])) << {8*j})'
                      for j in range(0, n, 8))
    store = '\n'.join(f'out[i + {j}..<i + {j+8}] = u64.to_little_endian(u64.wrap(x >> {8*j}))'
                      for j in range(0, n, 8))
    results = [
        'a', 'b', 'a +% b', 'a -% b', 'a & b', 'a | b', 'a ^ b', '~a', 'a << k', 'a >> k',
        '(a >> 1) + (b >> 1)', '(a | b) - (a & b)', f'{t}.wrap(signed)',
        f'{t}(u64.checked(a) ?? 33)', f'{t}.checked(signed) ?? 44',
        f'{t}(u64(a < b) + 2 * u64(a <= b) + 4 * u64(a > b) + 8 * u64(a >= b) + '
        '16 * u64(a == b) + 32 * u64(a != b))',
        'a *% b', f'(a >> {bits//2}) * (b >> {bits//2})', 'a / d', 'a % d',
        'math::mul_div(a, b, denom)', f'{t}.parse(text) ?? {t}.MAX',
        f'{t}(i64.checked(a) ?? 55)', f'{t}(i64(a & 9223372036854775807))',
        f'{t}(u64.wrap(i64.wrap(a)))', f'{t}(u64(a & 18446744073709551615))',
    ]
    imports = 'import std::math'
    helpers = ''
    text = 'let text: String = "${a}"'
    if signed:
        imports = ''
        helpers = f'''fn quotient<T: std::Integer>(x: T, y: T) T {{var z: T = x; z /= y; return z}}
fn remainder<T: std::Integer>(x: T, y: T) T {{var z: T = x; z %= y; return z}}'''.replace('; ', '\n')
        text = f'''if a == ({t}(1) << {bits-1}) && d == {t}(i64(-1)) {{d = 1}}
            let text = ""'''
        results[11] = '(a >> 1) - (b >> 1)'
        results[20:22] = ['quotient(a, d)', 'remainder(a, d)']
        half = f'i{bits // 2}'
        results.extend(['-(a >> 1)', f'{t}.wrap(u{bits}.wrap(a))',
                        f'{t}.wrap(u{bits}.checked(a) ?? 77)', 'a % (d | 1)', 'denom',
                        f'{t}({half}.wrap(a)) * {t}({half}.wrap(b))',
                        f'73 * {t}({half}.wrap(b))', 'a * (b & 1)', 'a * 1',
                        # Opposite signs for addition, equal signs for subtraction: keep all
                        # other bits, including carries and borrows into the sign word.
                        f'a + ((b & {t}.MAX) | (~a & {t}.MIN))',
                        f'a - ((b & {t}.MAX) | (a & {t}.MIN))'])
        if bits == 128:
            # A signed or unsigned word times a pair. Keep the dynamic factor below
            # 2**64 or 2**63 respectively so even the largest product fits.
            for small, width in [('i64', 64), ('u64', 63)]:
                word = f'i128({small}.wrap(a))'
                pair = f'(b % (i128(1) << {width}))'
                results.extend([f'{word} * {pair}', f'{pair} * {word}'])
            # Two signed 96-bit bounds, neither a word.
            results.append("(a >> 32) * ((b % (i128(1) << 63)) >> 32)")
    results.extend(extra)
    size = len(results) * n + 80
    writes = '\n'.join(f'put(mut out[0..], i * {size} + {j*n}, {op})' for j, op in enumerate(results))
    return results, f'''import std
import std::fs
{imports}
{helpers}
fn get(raw: []u8, i: usize) {t} {{return {load}}}
fn put(out: mut []u8, i: usize, x: {t}) {{{store}}}
fn main(io: std::Io) !std::IoError {{
    var input = fs::FileReader.stdin(io)
    var output = fs::FileWriter.stdout(io)
    var raw = List<u8>.filled({3*n*BATCH}, 0)
    var out = List<u8>.filled({size*BATCH}, 0)
    for {{
        var filled: usize = 0
        for filled < raw.len() {{
            let more: ?[]u8 = try input->read(mut raw[filled..], io)
            if more == null {{return}}
            filled += more.len()
        }}
        for i in 0..<{BATCH} {{
            let a: {t} = get(raw[0..], i * {3*n})
            let b: {t} = get(raw[0..], i * {3*n} + {n})
            let denom: {t} = get(raw[0..], i * {3*n} + {2*n})
            var d: {t} = b
            if d == 0 {{d = 1}}
            let k: {t} = b & {bits-1}
            let signed: i64 = i64.wrap(a)
            {text}
            {writes}
            let offset: usize = i * {size} + {size-80}
            out[offset] = u8(text.len())
            out[(offset + 1)..<(offset + 1 + text.len())] = text.bytes()
        }}
        try output->write(out[0..], io)
    }}
}}
'''


def operands(rng, bits, i):
    if i % 2:
        a, b, c = (rng.getrandbits(bits) for _ in range(3))
        if i % 6 == 1:
            b &= WORD
        elif i % 6 == 3:
            b &= 2**128 - 1
    else:
        a, b, c = (sum(rng.choice(EDGE) << j for j in range(0, bits, 64)) for _ in range(3))
        if i % 8 == 0:
            b = (b & WORD) | (a & ~WORD)
        elif i % 8 == 2:
            b = (b >> (bits // 2)) or 1
            a = b * rng.randint(1, (2**bits - 1) // b) - 1
    # Make the quotient fit without restricting the length of the product.
    return a, b, max(c, (a * b >> bits) + 1)


def answers(bits, a, b, denom):
    k = b & (bits - 1)
    signed = (a & WORD) - (2**64 if a & 2**63 else 0)
    return (a, b, a+b, a-b, a&b, a|b, a^b, ~a, a<<k, a>>k, (a>>1)+(b>>1), (a|b)-(a&b),
            signed, a if a <= WORD else 33, signed if signed >= 0 else 44,
            35 if a < b else 26 if a == b else 44, a*b, (a >> (bits//2)) * (b >> (bits//2)),
            *divmod(a, b or 1), a*b//denom, a, a if a < 2**63 else 55, a & (2**63-1), a & WORD, a & WORD)


def signed_answers(bits, a, b, denom):
    sign = 1 << (bits - 1)
    a, b = (a ^ sign) - sign, (b ^ sign) - sign
    d = b if b and (a, b) != (-sign, -1) else 1
    q = abs(a) // abs(d) * (-1 if (a < 0) != (d < 0) else 1)
    r = abs(a) % abs(d | 1) * (-1 if a < 0 else 1)
    k = b & (bits - 1)
    low = ((a & WORD) ^ (1 << 63)) - (1 << 63)
    return (a, b, a+b, a-b, a&b, a|b, a^b, ~a, a<<k, a>>k, (a>>1)+(b>>1), (a>>1)-(b>>1),
            low, a if 0 <= a <= WORD else 33, low, 35 if a < b else 26 if a == b else 44,
            a*b, (a >> (bits//2)) * (b >> (bits//2)), q, a-q*d, q, a-q*d,
            a if -(2**63) <= a < 2**63 else 55, a & (2**63-1), a & WORD, a & WORD,
            -(a >> 1), a, a if a >= 0 else 77, r, denom)


def signed_stream(bits, a, b, denom):
    # The portable fixtures hash only the common operations.
    common = signed_answers(bits, a, b, denom)
    top = 1 << (bits // 2 - 1)
    x, y = ((v + top) % (2 * top) - top for v in (a, b))
    left, right = common[:2]
    sign = 1 << (bits - 1)
    magnitude = right % sign
    values = (*common, x*y, 73*y, a*(b & 1), a,
              left + (magnitude - sign if left >= 0 else magnitude),
              left - (magnitude - sign if left < 0 else magnitude))
    if bits == 128:
        for word, width in [(x, 64), (a & WORD, 63)]:
            product = word * (abs(right) % (1 << width)) * (-1 if right < 0 else 1)
            values += (product, product)
        reduced = (abs(right) % (1 << 63)) * (-1 if right < 0 else 1)
        values += ((left >> 32) * (reduced >> 32),)
    return values


def check(kova, bits, count, work, signed=False, trees=0):
    rng = random.Random(964)
    shape = random.Random(965)
    # A final product makes an incorrect half-width bound observable even on a wrapping tree.
    probes = [expression(shape, bits, signed) for _ in range(trees)]
    ops, code = source(bits, signed, (f'{expr} *% 73' for expr, _ in probes))
    oracle = signed_stream if signed else answers
    path = work / f'wide{bits}.kova'
    path.write_text(code)
    n = bits // 8
    size = len(ops) * n + 80
    mask = 2**bits - 1
    with ExitStack() as stack:
        children = []
        for mode in ('dev', 'release'):
            out = work / mode
            flags = ['--release'] if mode == 'release' else []
            sp.run([kova, 'build', *flags, f'--out-dir={out}', path], check=True)
            child = sp.Popen([out / path.stem], stdin=sp.PIPE, stdout=sp.PIPE)
            children.append(stack.enter_context(child))
        for start in range(0, count, BATCH):
            raw, want = bytearray(), bytearray()
            for i in range(BATCH):
                triple = operands(rng, bits, start + i)
                if signed and start + i < 16:
                    sign = 1 << (bits - 1)
                    edge = (sign, sign - 1, 0, mask)
                    triple = edge[i // 4], edge[i % 4], 1
                for x in triple:
                    raw += x.to_bytes(n, 'little')
                for x in oracle(bits, *triple):
                    want += (x & mask).to_bytes(n, 'little')
                for _, evaluate in probes:
                    want += (evaluate(triple) * 73 & mask).to_bytes(n, 'little')
                text = b'' if signed else str(triple[0]).encode()
                want += bytes([len(text)]) + text + bytes(79 - len(text))
            for child in children:
                child.stdin.write(raw)
                child.stdin.flush()
                got = bytearray(child.stdout.read(len(want)))
                if len(got) != len(want):
                    raise RuntimeError(f'{child.args} stopped in batch {start}')
                # The fixed record reserves 79 bytes for text. Ignore unused trailing bytes.
                for end in range(size, len(want) + 1, size):
                    used = got[end-80]
                    if used > 79:
                        raise ValueError(f'invalid decimal length {used}')
                    got[end-79+used:end] = bytes(79-used)
                if got != want:
                    at = next(i for i, (x, y) in enumerate(zip(got, want)) if x != y)
                    row, offset = divmod(at, size)
                    op = ops[offset//n] if offset < size-80 else 'decimal'
                    inputs = raw[row*3*n:(row+1)*3*n].hex()
                    raise ValueError(f'{child.args}: {start+row} {op} on {inputs}')
        for child in children:
            child.stdin.close()
            if child.wait():
                raise RuntimeError(child.args)
    kind = 'i' if signed else 'u'
    print(f'{kind}{bits}: {count} triples in both modes, {len(ops)} results', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova')
    parser.add_argument('--pairs', type=int, default=10_000_000)
    parser.add_argument('--trees', type=int, default=0, help='extra random expression trees per type')
    args = parser.parse_args()
    if args.pairs <= 0 or args.pairs % BATCH:
        parser.error(f"--pairs must be a positive multiple of {BATCH}")
    with tempfile.TemporaryDirectory() as directory:
        for width in (128, 256):
            for signed in (True, False):
                check(args.kova, width, args.pairs, Path(directory), signed, args.trees)
