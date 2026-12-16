#!/usr/bin/env python3
"""Compare a restricted binary-spine walk with the Zig-built compiler."""
import argparse
import os
import re
import resource
import subprocess
from pathlib import Path

OPS = ("+% b", "-% b", "+% c", "-% c")
MODES = ("explicit", "fixed", "joined", "sized")
TINY = 128 * 1024
MASK = (1 << 64) - 1


def tiny_stack():
    _, hard = resource.getrlimit(resource.RLIMIT_STACK)
    resource.setrlimit(resource.RLIMIT_STACK, (TINY, hard))


def run(*argv, cwd, tiny=True, expect=0, env=None):
    p = subprocess.run(argv, cwd=cwd, capture_output=True, timeout=180, env=env,
                       preexec_fn=tiny_stack if tiny else None)
    if p.returncode != expect:
        raise RuntimeError(f"{argv}: exit {p.returncode}, expected {expect}\n"
                           f"{p.stdout[:2000]!r}\n{p.stderr[:2000]!r}")
    return p


def fixture(work, depth, bad):
    # One row per RHS. A fixed nonperiodic choice exercises operand and op order.
    tape = bytearray(ord('a') + ((i ^ (i >> 3) ^ (i >> 7)) & 3) for i in range(depth))
    if bad:
        tape[0], tape[-1] = b'xy'
    (work / 'input.tape').write_bytes(tape)
    digest, value = 14695981039346656037, 37
    rows = []
    for op in tape:
        if op == ord('x') or op == ord('y'):
            rows.append('+% ' + ('missing' if op == ord('x') else 'absent'))
            continue
        ordinal = op - ord('a')
        rows.append(OPS[ordinal])
        digest = ((digest ^ op) * 1099511628211) & MASK
        value = (value + (11, -11, 7, -7)[ordinal]) & MASK
    expr = '        a\n' + ''.join(f'        {row}\n' for row in rows)
    (work / 'spine.kova').write_text(
        'import std\nimport std::stdout\n\n'
        'fn walk(a: u64, b: u64, c: u64) u64 {\n    return (\n' + expr + '    )\n}\n\n'
        'fn main(io: std::Io) !std::IoError {\n'
        '    try stdout::print("${walk(37, 11, 7)}\\n", io)\n}\n'
    )
    return f'{depth} {digest} {value}\n'.encode(), f'{value}\n'.encode()


def checked_names(diag):
    return [
        (int(line) - 7, int(col), code, name, fix)
        for line, col, code, name, fix in re.findall(
            rb'^spine\.kova:(\d+):(\d+): error\[([^\]]+)\]: there is no `([^`]+)` here\n'
            rb'[^\n]*\n[^\n]*\n  fix: ([^\n]+)', diag, re.M
        )
    ]


def verify_lowered_order(seed, work):
    # The development LLVM oracle prints Core's eager operations before Clang.
    ir = work / 'spine.ll'
    ir.unlink(missing_ok=True)
    # Stop after writing the text: the object and link routes aren't under test.
    env = os.environ | {'KOVA_INTERNAL_LLVM_IR': str(ir), 'KOVA_INTERNAL_LLVM_CLANG': '/usr/bin/false'}
    p = run(seed, '--internal-llvm', '--no-cache', 'spine.kova', cwd=work, env=env, expect=1)
    assert b'error[llvm-oracle]: Clang could not compile ' in p.stderr, p.stderr
    body = re.search(rb'^; kova \| .*N4:walk\n(.*?)^}', ir.read_bytes(), re.M | re.S)
    assert body is not None, 'missing walk in the LLVM oracle'
    code = body[1]
    slots = dict(re.findall(rb'(%v\d+) = getelementptr i8, ptr (%s\d+), i64 0$', code, re.M))
    homes = {slots[ptr]: arg for arg, ptr in re.findall(rb'store i64 (%v[012]), ptr (%v\d+),', code)}
    loads = {dst: homes[slots[ptr]] for dst, ptr in re.findall(rb'(%v\d+) = load i64, ptr (%v\d+),', code)}
    chain, = (value for value, param in loads.items() if param == b'%v0')
    tape = bytearray()
    for result, op, lhs, rhs in re.findall(rb'(%v\d+) = (add|sub) i64 (%v\d+), (%v\d+)$', code, re.M):
        assert lhs == chain and loads[rhs] in (b'%v1', b'%v2')
        tape.append(ord('a') + 2 * (loads[rhs] == b'%v2') + (op == b'sub'))
        chain = result
    assert b'ret i64 ' + chain + b'\n' in code
    assert tape == (work / 'input.tape').read_bytes()
    print(f'PASS: {len(tape)} ordered Core arithmetic rows through the Zig LLVM oracle')


def verify(seed, pilot, work, depth, llvm):
    good, value = fixture(work, depth, False)
    run(seed, 'build', '--no-cache', '--out-dir=bin', 'spine.kova', cwd=work)
    assert run('./bin/spine', cwd=work).stdout == value
    if llvm:
        verify_lowered_order(seed, work)
    for mode in MODES:
        p = run(pilot, mode, 'input.tape', 'pages', cwd=work)
        assert p.stdout == good, (mode, p.stdout, good)
        print(f'{mode} {p.stderr.decode().strip()}')

    fixture(work, depth, True)
    normal = run(seed, 'check', '--no-cache', 'spine.kova', cwd=work, tiny=False, expect=1)
    tiny = run(seed, 'check', '--no-cache', 'spine.kova', cwd=work, expect=1)
    assert (tiny.stdout, tiny.stderr) == (normal.stdout, normal.stderr)
    diag = tiny.stdout + tiny.stderr
    names = checked_names(diag)
    expected = [(0, b'missing'), (depth - 1, b'absent')]
    assert names == [
        (i, 12, b'unknown-name', n, b'declare it on an earlier line, as in `let ' + n + b': u32 = 0`')
        for i, n in expected
    ], diag
    assert diag.count(b': error[') == len(expected), diag
    for mode in MODES:
        p = run(pilot, mode, 'input.tape', cwd=work, expect=1)
        assert p.stdout == f'0 {ord("x")}\n{depth - 1} {ord("y")}\n'.encode(), (mode, p.stdout)
        assert not p.stderr, (mode, p.stderr)
    fixture(work, depth, False)
    print(f'PASS: {depth} operators; value, ordered rows, bad names and tiny-entry diagnostics')


def front(seed, formatter, tiny_formatter, work):
    file = work / 'front.kova'
    for n, brackets in ((1022, ('f(', ')')), (1023, ('f(', ')')), (100_000, ('(', ')'))):
        open_, close = brackets
        text = ('fn f(x: u64) u64 {\n    return x\n}\n\n'
                'fn nest(x: u64) u64 {\n    return ' + open_ * n + 'x' + close * n + '\n}\n')
        file.write_text(text)
        code = int(n > 1022)
        zig = run(seed, 'check', '--no-cache', file.name, cwd=work, expect=code)
        formatted = file.read_bytes()
        file.write_text(text)
        port = run(formatter, file.name, cwd=work, tiny=False, expect=code)
        if tiny_formatter:
            tiny_port = run(tiny_formatter, file.name, cwd=work, expect=code)
            assert (tiny_port.stdout, tiny_port.stderr) == (port.stdout, port.stderr)
        if code:
            diag = zig.stdout + zig.stderr
            assert b'error[nesting]' in diag
            assert diag == port.stderr, (n, diag, port.stderr)
        else:
            assert port.stdout == formatted, n
    # The formatter's 100k field chain is syntactically valid, but not well-typed.
    file.write_text('fn nest(x: u64) u64 {\n    return x' + '.y' * 100_000 + '\n}\n')
    original = file.read_bytes()
    zig = run(seed, 'check', '--no-cache', file.name, cwd=work)
    assert b'warning[no-field]' in zig.stdout + zig.stderr
    formatted = file.read_bytes()
    file.write_bytes(original)
    assert run(formatter, file.name, cwd=work, tiny=False).stdout == formatted
    if tiny_formatter:
        assert run(tiny_formatter, file.name, cwd=work).stdout == formatted
    print('PASS: parser limit (1022/1023 calls), 100k-parenthesis recovery and 100k-field formatting')


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('seed', type=Path)
    cli.add_argument('pilot', type=Path)
    cli.add_argument('work', type=Path, help='dedicated scratch directory')
    cli.add_argument('--depth', type=int, default=32_768)
    cli.add_argument('--llvm', action='store_true', help='also compare the ordered Core rows in the LLVM text')
    cli.add_argument('--formatter', type=Path)
    cli.add_argument('--tiny-formatter', type=Path, help='formatter built with the fresh task entry')
    args = cli.parse_args()
    if args.depth < 2:
        cli.error('depth must be at least two')
    args.work.mkdir(exist_ok=True)
    verify(args.seed.resolve(), args.pilot.resolve(), args.work.resolve(), args.depth, args.llvm)
    if args.formatter:
        tiny = args.tiny_formatter.resolve() if args.tiny_formatter else None
        front(args.seed.resolve(), args.formatter.resolve(), tiny, args.work.resolve())


if __name__ == '__main__':
    main()
