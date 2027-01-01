#!/usr/bin/env python3
"""Fail when a check of a correct program, or what a first check records for the next one, costs more than it did.

  python3 tools/incremental/record_cost.py KOVA

A check that finds nothing stored notes what each unit read, and writes that out: work that only a later check gains
from. So does one that makes an index, which notes far less. Each program is checked with both off, with recording into
an empty store and with an index into one, each time with empty caches, and the instructions more than with both off are
the cost. LIMITS has what it was last. They are instructions, not a share, so that a
faster checker doesn't fail here. The aim is 3% of a released compiler's check; whoever makes recording cheaper lowers
the limits, and a line says to.

The check with both off is what every other check costs, and CHECK is its limit. It is a number in this file, not what
main costs today, so that small losses add up until they fail. Only a change that says why raises it.
Also bound the cost of eight times as many loops, channel drains, tasks in one group, mutable arguments in one
call, String locals, enum arms, fields, chained operators, captures, wire keys or results across loops.
Build programs too where the cost is in lowering or release optimisation.

The limits are for the compiler that `fast` builds, which has the seed's runtime. While that hashes without the
processor's SHA-256 instructions, recording costs it more than twice what it costs a released compiler.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'bench')]
from build_scale.gen import write_package  # noqa: E402
from common import counts, perf  # noqa: E402

EVENT = 'instructions:u'
# Millions of instructions.
LIMITS = {
    'record': {'bench/ape': 34, '100k': 270},
    'index': {'bench/ape': 8, '100k': 55},
}
# The pinned seed compiles `== Stop.None` as a call. Lower CHECK when the
# seed compares the tag directly (82b2ede8d5).
CHECK = {'bench/ape': 319, '100k': 3433}
STORES = {'record': 'KOVA_INTERNAL_REUSE_DIR', 'index': 'KOVA_INTERNAL_INDEX_DIR'}
# Another build of the same compiler, or another processor, is within this.
MARGIN = 0.03
# And a check of the same program with the same compiler, by this share of it.
VARIES = 0.001


def program(name, where):
    if name == '100k':
        write_package(where, 100_000, 964)
    else:
        shutil.copytree(ROOT / name / 'kova', where)


def loop_program(n):
    """One file, so searching all its expressions for each loop would cost quadratic work."""
    functions = ''.join(f'''fn step_{i}(n: u8) u8 {{
    var j: u8 = 0
    for j < n {{
        j += 1
    }}
    return j
}}

''' for i in range(n))
    calls = ''.join(f'    x = step_{i}(x)\n' for i in range(n))
    return functions + 'fn main() u8 {\n    var x: u8 = 1\n' + calls + '    return x\n}\n'


def task_program(n):
    """The group keeps each borrow while the next result is added to x."""
    values = ''.join(f'    let v{i} = "number {i}"\n' for i in range(n))
    tasks = ''.join(f'        x += spawn size(v{i})\n' for i in range(n))
    return ('import std\n\nfn size(s: String) u64 {\n    return u64(s.len())\n}\n\n'
            'fn main(io: std::Io) {\n    let cpu = io.cpu()\n    var x: u64 = 0\n' + values +
            '    taskgroup (cpu) {\n' + tasks + '    }\n    if x == 0 {\n        panic("empty")\n    }\n}\n')


def argument_program(n):
    """Every argument writes to a different local, with all earlier arguments still borrowed."""
    params = ''.join(f'    v{i}: mut u64,\n' for i in range(n))
    writes = ''.join(f'    v{i}.* += 1\n' for i in range(n))
    values = ''.join(f'    var v{i}: u64 = {i}\n' for i in range(n))
    args = ''.join(f'        mut v{i},\n' for i in range(n))
    reads = ''.join(f'    x = x ^ v{i}\n' for i in range(n))
    return ('fn bump(\n' + params + ') {\n' + writes + '}\n\nfn main() {\n' + values +
            '    bump(\n' + args + '    )\n    var x: u64 = 0\n' + reads +
            '    if x == 1 {\n        panic("one")\n    }\n}\n')


def drain_program(n):
    """A receive loop per function, with no senders left to keep it open."""
    functions = ''.join(f'''fn drain_{i}(cpu: std::Cpu) u64 {{
    let ch = std::Channel<u64>.new(1)
    (own ch.sender).close()
    var x: u64 = 0
    for let v = ch.receiver.receive(cpu) {{
        x += v
    }}
    return x
}}

''' for i in range(n))
    calls = ''.join(f'    x += drain_{i}(cpu)\n' for i in range(n))
    main = 'fn main(io: std::Io) {\n    let cpu = io.cpu()\n    var x: u64 = 0\n'
    end = '    if x != 0 {\n        panic("bad")\n    }\n}\n'
    return 'import std\n\n' + functions + main + calls + end


def scaling_program(shape, n):
    """Grow one dimension of a function or type. Keep the function reachable in both test builds."""
    call, result = '    let r: u64 = f(3)', 'r'
    if shape == 'enum arms':
        variants = ''.join(f'    V{i},\n' for i in range(n))
        arms = ''.join(f'        E.V{i} => return {i * 3}\n' for i in range(n))
        code = f'enum E {{\n{variants}}}\n\nfn (e: E).f() u64 {{\n    match e {{\n{arms}    }}\n}}'
        call = '    let r: u64 = E.V1.f()'
    elif shape == 'fields':
        fields = ''.join(f'    a{i}: u64,\n' for i in range(n))
        uses = ''.join(f'    x = x ^ s.a{i}\n' for i in range(n))
        values = ''.join(f'        a{i}: {i},\n' for i in range(n))
        code = f'struct S {{\n{fields}}}\n\nfn (s: S).f() u64 {{\n    var x: u64 = 0\n{uses}    return x\n}}'
        call, result = f'    let s = S{{\n{values}    }}', 's.f()'
    elif shape == 'results across loops':
        loops = '        for i in 0..<2 { x += spawn g(u64(i)) }\n' * n
        return ('import std\n\nfn g(v: u64) u64 { return v ^ 17 }\n\n'
                'test "t" (io: std::Io) {\n    var x: u64 = 0\n    taskgroup (io) {\n'
                + loops + '    }\n    if x == 0 { panic("x") }\n}\n')
    elif shape == 'wire keys':
        fields = ''.join(f'    a{i}: u64 #key("key{i}"),\n' for i in range(n))
        values = ''.join(f'        a{i}: {i},\n' for i in range(n))
        code = f'import std::serde\n\nstruct S implements serde::Serialize {{\n{fields}}}'
        call, result = f'    let s = S{{\n{values}    }}', 's.a0'
    elif shape == 'captured locals':
        locals_ = ''.join(f'    let v{i} = a ^ {i}\n' for i in range(n))
        calls = ''.join(f'    x = apply(x, fn(b: u64) u64 {{ return b ^ v{i} }})\n' for i in range(n))
        code = ('fn apply(a: u64, op: fn(u64) u64) u64 { return op(a) }\n\n'
                f'fn f(a: u64) u64 {{\n{locals_}    var x = a\n{calls}    return x\n}}')
    elif shape == 'logical tests':
        chain = ' || '.join(f'a == {i}' for i in range(n))
        code = f'fn f(a: u64) u64 {{\n    if {chain} {{ return 1 }}\n    return 0\n}}'
    elif shape == 'xor':
        chain = '\n        ^ '.join(f'(a % {i + 2})' for i in range(n))
        code = f'fn f(a: u64) u64 {{\n    return (\n        {chain}\n    )\n}}'
    else:
        if shape == 'strings':
            body = ''.join(f'    let s{i}: String = "text number {i}"\n    x = x ^ u64(s{i}.len())\n' for i in range(n))
        elif shape == 'loops over locals':
            body = (''.join(f'    let v{i} = a ^ {i}\n' for i in range(n))
                    + '    for i in 0..<3 { x = x ^ u64(i) }\n' * n
                    + ''.join(f'    x = x ^ v{i}\n' for i in range(n)))
        elif shape == 'loops in one function':
            body = '    for i in 0..<3 {\n        x = x ^ u64(i)\n    }\n' * n
        else:
            raise ValueError(shape)
        code = f'fn f(a: u64) u64 {{\n    var x: u64 = a\n{body}    return x\n}}'
    return f'{code}\n\ntest "t" {{\n{call}\n    if {result} == 5 {{\n        panic("x")\n    }}\n}}\n'


def judge_growth(name, small, large, *, limit=9.5):
    over = large > limit * small
    return (f'record-cost: 8x {name}: {small:.1f} -> {large:.1f} million instructions, {large / small:.2f}x; '
            f'limit {limit}x' + (': FAILED' if over else ''), over)


def scaling(kova, work):
    source = work / 'scale.test.kova'
    for shape, n in (('logical tests', 256), ('captured locals', 64), ('loops over locals', 512),
                     ('wire keys', 256), ('results across loops', 1024)):
        costs = []
        for size in (n, 2 * n, 4 * n, 8 * n):
            source.write_text(scaling_program(shape, size))
            # Prepare as the scaling survey does: don't charge the checker for rewriting the input.
            subprocess.run([kova, 'check', '--no-cache', source.name], cwd=work, check=True,
                           stdout=subprocess.DEVNULL)
            costs.append(check(kova, source))
        a, b, c, d = costs
        line, over = judge_growth(f'{shape}, check', a, d)
        if b - a >= 5 and d - c > 8 * (b - a):
            line += f'; inspect the last increment: {(d - c) / (b - a):.1f}x the first'
        yield line, over
    for shape in ('strings', 'enum arms', 'xor', 'fields', 'loops in one function'):
        for mode in (('check',), ('test',), ('test', '--release')):
            # Stay below the promotion work limit: crossing it leaves a different graph to optimise and emit.
            n = 250 if shape == 'strings' and '--release' in mode else 1000
            costs = []
            for size in (n, 8 * n):
                source.write_text(scaling_program(shape, size))
                costs.append(check(kova, source, mode=mode))
            yield judge_growth(f'{shape}, {" ".join(mode)}', *costs)


def build_program(shape, n):
    pre = ''
    body = 'var x: u64 = a\n'
    if shape == 'live strings':
        body += ''.join(f'let s{i} = "x ${{a}}"\n' for i in range(n))
        body += ''.join(f'x += u64(s{i}.len())\n' for i in range(n))
    elif shape == 'two-arm matches':
        variants = ''.join(f'V{i},\n' for i in range(n))
        matches = ''.join(f'match e {{\nE.V{i} => y += {i + 1}\n_ => {{}}\n}}\n' for i in range(n))
        pre = f'enum E {{\n{variants}}}\nfn (e: E).pick() u64 {{\nvar y: u64 = 0\n{matches}return y\n}}\n'
        body += 'x += E.V0.pick()\n'
    elif shape == 'closures':
        pre = 'fn apply(v: u64, op: fn(u64) u64) u64 { return op(v) }\n'
        body += 'x = apply(x, fn(v: u64) u64 { return v ^ a })\n' * n
    elif shape == 'call operands':
        params = ', '.join(f'v{i}: u64' for i in range(n))
        uses = ''.join(f'y = y ^ v{i}\n' for i in range(n))
        pre = f'fn g({params}) u64 {{\nvar y: u64 = 0\n{uses}return y\n}}\n'
        body += 'x = g(' + ', '.join(['a'] * n) + ')\n'
    elif shape == 'fixed trips':
        body += 'let t: [4]u64 = [a,2,3,4]\n' + 'for i in 0..<4 { x = x ^ t[i] }\n' * n
    elif shape == 'loop padding':
        body += ''.join(f'for x == {i} {{ x += 1 }}\n' for i in range(n))
    elif shape == 'else if':
        body += ' else '.join(f'if a == {i} {{ x = {i + 1} }}' for i in range(n)) + '\n'
    else:
        raise ValueError(shape)
    return pre + 'fn f(a: u64) u64 {\n' + body + 'return x\n}\nfn main() {\nif f(1) == 999999999 { panic("bad") }\n}\n'


def build_scaling(kova, work):
    source = work / 'build.kova'
    for mode, shapes in [
        (('build', '--no-cache'), [('live strings', 352), ('two-arm matches', 104), ('closures', 736),
                                   ('call operands', 472)]),
        (('build', '--no-cache', '--release'), [('fixed trips', 208), ('loop padding', 280), ('else if', 464)]),
    ]:
        for shape, n in shapes:
            costs = []
            for size in (n, 8 * n):
                source.write_text(build_program(shape, size))
                # Prepare outside the count, as for checking. Release requires formatted source.
                subprocess.run([kova, 'check', '--no-cache', source.name], cwd=work, check=True,
                               stdout=subprocess.DEVNULL)
                costs.append(check(kova, source, mode=mode))
            yield judge_growth(f'{shape}, {" ".join(mode)}', *costs)


def countable():
    ran = subprocess.run(['perf', 'stat', '-e', EVENT, 'true'], capture_output=True, text=True) if shutil.which('perf') else None
    return bool(ran) and ran.returncode == 0 and 'not supported' not in ran.stderr and 'not counted' not in ran.stderr


def check(kova, package, what=None, *, mode=('check',)):
    """Millions of instructions."""
    with tempfile.TemporaryDirectory(dir=package.parent) as work:
        env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')} | {'XDG_CACHE_HOME': work}
        if what:
            store = Path(work) / 'store'
            store.mkdir()
            env |= {STORES[what]: str(store), 'KOVA_INTERNAL_REUSE_MIN': '0'}
        else:
            env['KOVA_INTERNAL_REUSE'] = 'off'
        found = Path(work) / 'counts'
        cwd, target = (package, '.') if package.is_dir() else (package.parent, package.name)
        ran = subprocess.run(perf(found, (EVENT,), [str(kova), *mode, target]), cwd=cwd, env=env,
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if ran.returncode != 0:
            raise SystemExit(f'record-cost: {package}: {" ".join(mode)} failed\n{ran.stdout}')
        if what and not any(p.is_file() for p in store.rglob('*')):
            raise SystemExit(f'record-cost: {package}: the check stored nothing with {STORES[what]}')
        return counts(found, (EVENT,))[EVENT] / 1e6


def judge(name, off, on, limit):
    """What to say of a program, and whether it costs too much."""
    cost = on - off
    line = f'record-cost: {name}: {cost:.1f} million instructions, {cost / off:.1%} of the check; limit {limit}'
    margin = limit * MARGIN + off * VARIES
    if cost > limit + margin:
        return f'{line}: FAILED, a first check records more, or at a higher cost, than it did', True
    # Recommend a cut only if the measurement clears the next lower whole million by the margin.
    if cost + margin < limit - 1:
        return f'{line}: lower the limit to {cost:.0f}', False
    return line, False


def judge_check(name, cost, limit):
    """The same of the whole check."""
    line = f'record-cost: {name}, check: {cost:.1f} million instructions, {cost / limit - 1:+.1%} of the limit {limit}'
    if cost > limit * (1 + MARGIN):
        return (f'{line}: FAILED, a check of a correct program got slower, by this change and those since CHECK was set. '
                'Make it cheaper (`perf record` on both compilers shows where); if a correctness fix has to cost that, or '
                'the program itself changed, set CHECK to the new cost and say why in the commit'), True
    if cost < limit * (1 - MARGIN):
        return f'{line}: lower the limit to {cost:.0f}', False
    return line, False


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    args = parser.parse_args(argv)
    if not countable():
        print('record-cost: passed: nothing measured, as this machine counts no instructions')
        return 0
    failed = 0
    with tempfile.TemporaryDirectory() as work:
        for name in LIMITS['record']:
            package = Path(work) / Path(name).name / 'program'
            package.parent.mkdir()
            program(name, package)
            off = check(args.kova.resolve(), package)
            line, over = judge_check(name, off, CHECK[name])
            print(line)
            failed += over
            for what, limits in LIMITS.items():
                on = check(args.kova.resolve(), package, what)
                line, over = judge(f'{name}, {what}', off, on, limits[name])
                if over:
                    # Now and then a check takes more than it varies by: the least of three says what it costs.
                    off = min(off, *(check(args.kova.resolve(), package) for _ in range(2)))
                    on = min(on, *(check(args.kova.resolve(), package, what) for _ in range(2)))
                    line, over = judge(f'{name}, {what}', off, on, limits[name])
                print(line)
                failed += over
        for name, source, base, limit in [('loops', loop_program, 200, 9.5), ('tasks', task_program, 128, 24),
                                          ('mutable arguments', argument_program, 64, 12),
                                          ('drains', drain_program, 128, 9.5)]:
            costs = []
            for n in (base, 8 * base):
                package = Path(work) / f'{name}-{n}'
                (package / 'src').mkdir(parents=True)
                (package / 'kova.toml').write_text('name = "scale"\nversion = "0.1.0"\n')
                (package / 'src/main.kova').write_text(source(n))
                costs.append(check(args.kova.resolve(), package))
            line, over = judge_growth(name, *costs, limit=limit)
            print(line)
            failed += over
        for measure in (scaling, build_scaling):
            for line, over in measure(args.kova.resolve(), Path(work)):
                print(line)
                failed += over
    print(f'record-cost: {failed} failed' if failed else 'record-cost: passed')
    return failed != 0


if __name__ == '__main__':
    sys.exit(main())
