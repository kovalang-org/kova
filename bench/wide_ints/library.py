"""Compare integer library functions to Python integers in development and release."""
import argparse
import json
import random
import subprocess as sp
import tempfile
from contextlib import ExitStack
from pathlib import Path

BATCH = 250
WORD = (1 << 64) - 1
EDGES = (0, 1, 2, (1 << 63) - 1, 1 << 63, (1 << 63) + 1, WORD - 1, WORD)


def source(t, bits):
    n = max(8, bits // 8)
    u = f'u{n * 8}'
    load = ' | '.join(f'({u}(u64.from_little_endian(raw[i + {j}..<i + {j+8}])) << {8*j})'
                      for j in range(0, n, 8))
    store = '\n'.join(f'out[i + {j}..<i + {j+8}] = u64.to_little_endian(u64.wrap(x >> {8*j}))'
                      for j in range(0, n, 8))
    ops = ['math::mul_div(a, b, d)', 'math::mul_mod(a, b, m)',
           'sum ?? 0', 'diff ?? 0', 'product ?? 0', 'quotient ?? 0',
           f'{t}(sum != null) | ({t}(diff != null) << 1) | ({t}(product != null) << 2) | ({t}(quotient != null) << 3)',
           'math::rotate_left(a, b)', 'math::rotate_right(a, b)', f'{t}(math::count_ones(a))',
           f'{t}(math::leading_zeros(a))', f'{t}(math::trailing_zeros(a))']
    if bits <= 64:
        ops = ops[:2]
    elif t.startswith('i'):
        # The middle three items sum to zero even at MIN, but a partial sum need not fit.
        ops.append('[a >> 1, b, ~b, 1, m >> 1].sum()')
    else:
        ops.append('[a >> 1, m >> 1].sum()')
    writes = '\n'.join(f'put(mut out[0..], i * {len(ops)*n} + {j*n}, {op})'
                       for j, op in enumerate(ops))
    checked = '' if bits <= 64 else f'''            let sum: ?{t} = math::checked_add(a, b)
            let diff: ?{t} = math::checked_sub(a, b)
            let product: ?{t} = math::checked_mul(a, b)
            let quotient: ?{t} = math::checked_div(a, b)
'''
    return ops, f'''import std
import std::fs
import std::math
fn get(raw: []u8, i: usize) {t} {{return {t}.wrap({load})}}
fn put(out: mut []u8, i: usize, x: {t}) {{{store}}}
fn main(io: std::Io) !std::IoError {{
    var input = fs::FileReader.stdin(io)
    var output = fs::FileWriter.stdout(io)
    var raw = List<u8>.filled({4*n*BATCH}, 0)
    var out = List<u8>.filled({len(ops)*n*BATCH}, 0)
    for {{
        var filled: usize = 0
        for filled < raw.len() {{
            let more: ?[]u8 = try input->read(mut raw[filled..], io)
            if more == null {{return}}
            filled += more.len()
        }}
        for i in 0..<{BATCH} {{
            let a: {t} = get(raw[0..], i * {4*n})
            let b: {t} = get(raw[0..], i * {4*n} + {n})
            let d: {t} = get(raw[0..], i * {4*n} + {2*n})
            let m: {t} = get(raw[0..], i * {4*n} + {3*n})
{checked}            {writes}
        }}
        try output->write(out[0..], io)
    }}
}}
'''


def check(kova, t, count, work):
    bits = 64 if t.endswith('size') else int(t[1:])
    signed = t.startswith('i')
    n = max(8, bits // 8)
    mask = (1 << bits) - 1
    limit = 1 << (bits - signed)
    sign = limit if signed else 0
    rng = random.Random(92871)
    ops, code = source(t, bits)
    path = work / f'library_{t}.kova'
    path.write_text(code)
    children = []
    with ExitStack() as stack:
        for mode in ('dev', 'release'):
            out = work / mode
            flags = ['--release'] if mode == 'release' else []
            sp.run([kova, 'build', *flags, f'--out-dir={out}', path], check=True)
            children.append(stack.enter_context(sp.Popen([out / path.stem], stdin=sp.PIPE, stdout=sp.PIPE)))
        for start in range(0, count, BATCH):
            raw, want = bytearray(), bytearray()
            for i in range(BATCH):
                if i % 2:
                    a, b, m = (rng.getrandbits(bits) - sign for _ in range(3))
                else:
                    a, b, m = (((sum(rng.choice(EDGES) << j for j in range(0, bits, 64)) & mask) ^ sign) - sign
                               for _ in range(3))
                if i % 4 == 1:
                    # Two large factors force the top product bit at either width.
                    high = limit * 3 // 4
                    a = (-1 if a < 0 else 1) * ((abs(a) & (limit - 1)) | high)
                    b = (-1 if b < 0 else 1) * ((abs(b) & (limit - 1)) | high)
                if i % 4 < 2:
                    m >>= rng.randrange(bits)
                m = m or 1
                p = a * b
                # Force the quotient to fit, often just at its boundary. MIN squared only
                # fits when divided by MIN, giving MIN back.
                minimum = abs(p) // limit + 1
                if minimum >= limit:
                    d = -limit
                else:
                    d = max(minimum, abs(m)) if i % 8 < 4 else minimum
                    if signed and (m < 0 or d == limit):
                        d = -d
                q = abs(p) // abs(d)
                if (p < 0) != (d < 0):
                    q = -q
                r = abs(p) % abs(m)
                if p < 0:
                    r = -r
                for x in (a, b, d, m):
                    raw += (x & mask).to_bytes(n, 'little')
                if bits <= 64:
                    for x in (q, r):
                        want += (x & WORD).to_bytes(n, 'little')
                    continue
                div = abs(a) // abs(b) if b else limit
                if b and (a < 0) != (b < 0):
                    div = -div
                checked = [a + b, a - b, p, div]
                present = sum(1 << j for j, x in enumerate(checked) if -sign <= x < limit)
                values = [x if -sign <= x < limit else 0 for x in checked]
                v = a & mask
                k = b % bits
                left = (v << k) | (v >> (bits - k))
                right = (v >> k) | (v << (bits - k))
                trailing = (v & -v).bit_length() - 1 if v else bits
                total = (a >> 1) + (m >> 1)
                for x in (q, r, *values, present, left, right, v.bit_count(), bits - v.bit_length(), trailing, total):
                    want += (x & mask).to_bytes(n, 'little')
            for child in children:
                child.stdin.write(raw)
                child.stdin.flush()
                got = child.stdout.read(len(want))
                if len(got) != len(want):
                    raise ValueError((t, start, child.args, 'short read'))
                if got != want:
                    at = next(i for i, (a, b) in enumerate(zip(got, want)) if a != b)
                    row, op = divmod(at // n, len(ops))
                    inputs = raw[row*4*n:(row+1)*4*n].hex()
                    raise ValueError((t, child.args, start + row, ops[op], inputs))
        for child in children:
            child.stdin.close()
            if child.wait():
                raise RuntimeError(child.args)
    print(t, count, 'inputs in both modes,', len(ops), 'results each', flush=True)


def json_values(kova, work):
    rng = random.Random(374)
    types = ('i128', 'u128', 'i256', 'u256')
    path = work / 'decimal.kova'
    arms = '\n'.join(f'        "{t}" => text = round_trip<{t}>(args[2])' for t in types)
    path.write_text('''import std
import std::json
import std::serde
import std::stdout

fn round_trip<T: serde::Serialize & serde::Deserialize>(text: String) String {
    let values: List<T>!serde::DocumentError = json::deserialize<List<T>>(text.clone())
    if values.error != null {panic("${values.error}")}
    let encoded: String!serde::SerializeError = json::serialize(values)
    if encoded.error != null {panic("${encoded.error}")}
    return encoded
}

fn main(args: []String, io: std::Io) !std::IoError {
    let text: String
    match args[1] {
''' + arms + '''
        _ => panic("unknown type")
    }
    try stdout::print(text, io)
}
''')
    for flags in ([], ['--release']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        for t in types:
            bits = 64 if t.endswith('size') else int(t[1:])
            lo = -(1 << (bits - 1)) if t[0] == 'i' else 0
            hi = lo + (1 << bits) - 1
            for _ in range(10):
                xs = [lo, lo + 1, hi - 1, hi, 0, 1] + [rng.randint(lo, hi) for _ in range(1000)]
                data = json.dumps([str(x) if j % 2 else x for j, x in enumerate(xs)])
                result = sp.check_output([work / path.stem, t, data], text=True)
                if result != json.dumps(list(map(str, xs)), separators=(',', ':')):
                    raise ValueError((flags, t, result[:100]))
            print(t, flags, '10060 JSON values', flush=True)


def faults(kova, work):
    cases = [
        ('math::mul_div(math::mul_mod(i8(1), 2, 0), 2, 0)', 'division by zero'),
        ('math::mul_mod(math::mul_div(i8.MIN, -1, 1), 2, 0)', 'overflow|range'),
    ]
    for t in ('i8', 'u8', 'i16', 'u16', 'i32', 'u32', 'i64', 'u64', 'isize', 'usize',
              'i128', 'u128', 'i256', 'u256'):
        cases += [(f'math::mul_div({t}.MAX, {t}.MAX, 0)', 'division by zero'),
                  (f'math::mul_mod({t}.MAX, {t}.MAX, 0)', 'division by zero'),
                  (f'math::mul_div({t}.MAX, {t}.MAX, {t}.MAX - 1)', 'overflow|range')]
        if t.startswith('i'):
            cases += [(f'math::mul_div({t}.MIN, -1, 1)', 'overflow|range'),
                      (f'math::mul_div({t}.MIN, 1, -1)', 'overflow|range'),
                      (f'math::mul_div({t}.MIN, 2, 1)', 'overflow|range')]
    for t in ('i128', 'u128', 'i256', 'u256'):
        cases += [(f'[{t}.MAX, {t}(1)].sum()', 'overflow'),
                  (f'[{t}(1), {t}.MAX].sum()', 'overflow')]
        if t.startswith('i'):
            cases += [(f'[{t}.MIN, {t}(-1)].sum()', 'overflow'),
                      (f'[{t}(-1), {t}.MIN].sum()', 'overflow')]
    arms = '\n'.join(f'        "{i}" => v = u64.wrap({expr})' for i, (expr, _) in enumerate(cases))
    path = work / 'library_fault.kova'
    path.write_text('''import std::math

fn main(args: []String) {
    var v: u64 = 0
    match args[1] {
''' + arms + '''
        _ => panic("bad index")
    }
    if v == 0 {
        panic("unexpected result")
    }
}
''')
    for flags in ([], ['--release']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', path], check=True)
        lines = path.read_text().splitlines()
        for i, (expr, error) in enumerate(cases):
            line = next(n for n, s in enumerate(lines, 1) if f'"{i}" =>' in s)
            r = sp.run([work / path.stem, str(i)], text=True, capture_output=True)
            if (not r.returncode or not any(e in r.stderr.partition('\n')[0] for e in error.split('|'))
                    or f'{path.name}:{line}:' not in r.stderr.partition('\n')[0]):
                raise ValueError((flags, expr, line, error, r.stdout, r.stderr))
        print(flags, len(cases), 'faults at their call sites', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova')
    parser.add_argument('--count', type=int, default=10_000_000)
    args = parser.parse_args()
    if args.count <= 0 or args.count % BATCH:
        parser.error(f'--count must be a positive multiple of {BATCH}')
    with tempfile.TemporaryDirectory() as tmp:
        json_values(args.kova, Path(tmp))
        faults(args.kova, Path(tmp))
        for suffix in ('8', '16', '32', '64', 'size'):
            for prefix in 'iu':
                check(args.kova, prefix + suffix, 10_000, Path(tmp))
        for name in ('u128', 'i128', 'u256', 'i256'):
            check(args.kova, name, args.count, Path(tmp))
