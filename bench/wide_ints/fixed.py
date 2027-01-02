"""Build one release executable per unsigned row. No operation dispatch in the timed loop.

Run: python3 fixed.py KOVA PATH_TO_PEERS_CASES_PY OUT
Each executable takes PASSES and the binary fixture on stdin. Check three passes here;
compare the output against a peer again when timing with the full pass count.
"""
import argparse
from pathlib import Path
import runpy
import subprocess as sp


def operation(op, bits, j):
    t = f'u{bits}'
    x, b, d = f'x{j}', f'item{j}.b', f'item{j}.d'
    if op.startswith('div'):
        return f'{x} / {b}'
    return {
        'swap': 'left ^ right',
        'decimal': f'({t}.parse(text{j}) ?? 0) +% {t}(text{j}.len())',
        'add': f'{x} +% {b}',
        'sub': f'{x} -% {b}',
        'mul': f'{x} *% {b}',
        'shift': f'{x} << ({b} & {bits-1})',
        'less': f'0 -% {t}(u64({x} < {b}))',
        'muldiv': f'math::mul_div({x}, {b}, {d})',
        'checked_add': f'({x} >> 1) + {b}',
        'checked_sub': f'({x} | (1 << {bits-1})) - {b}',
        'checked_mul': f'({x} >> {bits//2}) * {b}',
    }[op]


def program(op, bits, chains):
    t = f'u{bits}'
    n = bits // 8
    load = ' | '.join(f'({t}(u64.from_little_endian(raw[i + {j}..<i + {j+8}])) << {8*j})'
                      for j in range(0, n, 8))
    imports = 'import std::math' if op == 'muldiv' else ''
    yield f'''import std
import std::fs
import std::stdout
{imports}
struct Entry {{a: {t}, b: {t}, d: {t},}}
fn get(raw: []u8, i: usize) {t} {{return {load}}}
fn main(args: []String, io: std::Io) !std::IoError {{
    var input = fs::FileReader.stdin(io)
    var raw = List<u8>.filled({768*n+21}, 0)
    var filled: usize = 0
    for filled < raw.len() {{
        let more: ?[]u8 = try input->read(mut raw[filled..], io)
        if more == null {{panic("short input")}}
        filled += more.len()
    }}
    var bank = List<Entry>.new()
    for i in 0..<256 {{
        let at: usize = i * {3*n}
        bank->push(Entry{{a: get(raw[0..], at), b: get(raw[0..], at + {n}), d: get(raw[0..], at + {2*n})}})
    }}
    let passes: usize = usize.parse(args[1]) ?? 0'''
    if op == 'swap':
        yield f'var left: u256 = {10**27}\nvar right: u256 = {2*10**27}'
    for j in range(chains):
        yield f'var state{j}: {t} = 0\nvar trace{j}: u64 = 0'
    yield f'for _ in 0..<passes {{\nfor i in 0..<{256//chains} {{'
    for j in range(chains):
        yield f'let item{j}: Entry = bank[i * {chains} + {j}]'
        if op == 'swap':
            yield '''let paid: u256 = item0.a * 997
let received: u256 = (paid * right) / (1000 * left + paid)
let prev: u256 = left
left = right - received
right = prev + item0.a'''
        else:
            yield f'let x{j}: {t} = state{j} ^ item{j}.a'
        if op == 'decimal':
            yield f'let text{j}: String = "${{x{j}}}"'
        yield f'state{j} = {operation(op, bits, j)}'
        words = ''.join(f' +% u64.wrap(state{j} >> {h})' for h in range(0, bits, 64))
        yield f'trace{j} = trace{j} *% 33{words}'
    yield '}\n}\nvar digest: u64 = 14695981039346656037'
    for j in range(chains):
        yield f'state{j} ^= {t}(trace{j})'
        for h in range(0, bits, 64):
            yield f'digest = (digest ^ u64.wrap(state{j} >> {h})) *% 1099511628211'
    yield 'try stdout::print("${digest}\\n", io)\n}\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova')
    parser.add_argument('cases', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    cases = runpy.run_path(str(args.cases))
    args.out.mkdir(parents=True, exist_ok=True)
    for op, bits, chains, _ in cases['rows']():
        if op in ('ledger', 'evm', 'mulmod', 'hex'):
            continue
        name = f'{op}{bits}x{chains}'
        path = args.out / f'{name}.kova'
        path.write_text('\n'.join(program(op, bits, chains)))
        sp.run([args.kova, 'check', path], check=True)
        sp.run([args.kova, 'build', '--release', f'--out-dir={args.out}', path], check=True)
        got = sp.check_output([args.out / name, '3'], input=cases['fixture'](op, bits)).decode().strip()
        want = cases['oracle'](op, bits, chains, 3)
        if got != want:
            raise SystemExit(f'{name}: expected {want}, got {got}')


if __name__ == '__main__':
    main()
