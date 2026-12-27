#!/usr/bin/env python3
"""Random C records by value and random variadic calls, between a Kova program and C that the target's C compiler
makes: Kova calls C, C calls a Kova `export c fn`, and C calls a `c fn` by its pointer.

    python3 tools/c_record_fuzz.py KOVA --seeds=1..20 [--target=browser-wasm] [--release] [--packed]

C fills each record with values that differ in every byte, and C checks each that arrives, so a field that is swapped,
cut or left out shows. KOVA_INTERNAL_RUNNER runs a program of another target. A seed that fails keeps its package."""
import argparse
import os
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

# C's spelling, and Kova's of a number that isn't in a record.
SCALARS = [('bool', 'bool'), ('int8_t', 'i8'), ('uint8_t', 'u8'), ('int16_t', 'i16'), ('uint16_t', 'u16'),
           ('int32_t', 'i32'), ('uint32_t', 'u32'), ('int64_t', 'i64'), ('uint64_t', 'u64'), ('float', 'f32'),
           ('double', 'f64')]
# What C gets of each in a variadic call.
EXTRAS = [('int32_t', 'i32'), ('uint32_t', 'u32'), ('int64_t', 'i64'), ('uint64_t', 'u64'), ('double', 'f64')]


class Program:
    def __init__(self, seed, packed=False):
        self.packed = packed
        self.members = {}
        self.r = random.Random(seed)
        self.head = ['#include <stdarg.h>', '#include <stdbool.h>', '#include <stdint.h>', '#include <string.h>']
        self.c = ['#include "c.h"', '''
static int bad;
int failures(void) { return bad; }
static uint64_t bits(uint32_t seed) {
    uint64_t x = seed * 0x9e3779b97f4a7c15u + 0x0123456789abcdefu;
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9u;
    return (x ^ (x >> 27)) * 0x94d049bb133111ebu;
}''']
        for c, _ in SCALARS:
            value = {'bool': '(bits(s) >> 40) & 1', 'float': '(float)(int32_t)(bits(s) >> 41) / 8 - 3',
                     'double': '(double)(int64_t)(bits(s) >> 12) / 1024 - 5'}.get(c, f'({c})(bits(s) >> 3)')
            self.c.append(f'static {c} value_{c}(uint32_t s) {{ return {value}; }}')
            self.head.append(f'{c} make_{c}(uint32_t s);')
            self.c.append(f'{c} make_{c}(uint32_t s) {{ return value_{c}(s); }}')
        self.kova, self.calls = [], []
        self.records, self.leaves = [], []
        self.empty = set()
        self.refused = set()
        for i in range(self.r.randint(6, 10)):
            self.records.append(self.record(i))
        self.shapes = [self.shape(i) for i in range(self.r.randint(4, 7))]
        for i in range(12):
            self.function(i)
        for i in range(6):
            self.variadic(i)

    # The fields of a record as (declaration, [(path, scalar)]), its leaves being those that hold a value.
    def record(self, i):
        r, name = self.r, f'r{i}'
        union, fields, leaves = r.random() < 0.2, [], []
        members = self.members[name] = []
        # Many of one field, which are the ones that travel as a number.
        for f in range(r.choice([1, 1, 1, 2, 2, 3, 4, 6])):
            field = f'f{f}'
            count = r.choice([0, 0, 0, 0, 1, 1, 2, 3])
            if r.random() < (0.35 if self.packed else 0.12) and not union:
                width = r.randint(1, 31)
                fields.append(f'uint32_t {field} : {width};')
                leaves.append((f'.{field}', width))
                continue
            array = f'[{count}]' if count else ''
            if i and r.random() < 0.4:
                nested = r.randrange(i)
                other, kind, _ = self.records[nested]
                fields.append(f'{kind} {field}{array};')
                if other in self.empty:
                    self.empty.add(name)
                inner = self.leaves[nested]
                members.append((field, kind))
                for n in range(count or 1):
                    prefix = f'{field}[{n}]' if count else field
                    members.extend((f'{prefix}.{path}', ty) for path, ty in self.members[other])
            else:
                # `kova` doesn't build a record with an array of `bool` yet, for any target.
                scalar = r.choice(SCALARS[1:] if count else SCALARS)[0]
                aligned = f'_Alignas({r.choice([8, 16])}) ' if r.random() < 0.06 else ''
                fields.append(f'{aligned}{scalar} {field}{array};')
                members.append((field, scalar))
                inner = [('', scalar)]
            these = [(f'.{field}{at}{path}', scalar) for at in ([f'[{n}]' for n in range(count)] or [''])
                     for path, scalar in inner]
            if union:
                # One member holds the value: the last.
                leaves = these or leaves
            else:
                leaves += these
        # A flexible array must end a struct; a zero-length one can go anywhere.
        if r.random() < 0.1:
            item = r.choice(self.records)[1] if i and r.choice([True, False]) else r.choice(SCALARS[1:])[0]
            if not union and r.choice([True, False]):
                fields.append(f'{item} tail[];')
            else:
                fields.insert(r.randrange(len(fields) + 1), f'{item} empty[0];')
            self.empty.add(name)
        kind = 'union' if union else 'struct'
        self.leaves.append(leaves)
        packed = '__attribute__((packed)) ' if r.random() < (0.5 if self.packed else 0.1) else ''
        self.head.append(f'{kind} {packed}{name} {{ {" ".join(fields)} }};')
        self.head.append(f'void fill_{name}({kind} {name} *p, uint32_t s);')
        fill = [f'memset(p, 0, sizeof *p);']
        check = []
        for n, (path, scalar) in enumerate(leaves):
            value = f'((uint32_t)bits(s + {n}) & {(1 << scalar) - 1}u)' if isinstance(scalar, int) else f'value_{scalar}(s + {n})'
            fill.append(f'(*p){path} = {value};')
            check.append(f'if ((*p){path} != {value}) bad++;')
        self.c.append(f'void fill_{name}({kind} {name} *p, uint32_t s) {{ {" ".join(fill)} }}')
        self.head.append(f'void check_{name}(const {kind} {name} *p, uint32_t s);')
        self.c.append(f'void check_{name}(const {kind} {name} *p, uint32_t s) {{ (void)p; {" ".join(check)} }}')
        return name, f'{kind} {name}', f'c::{kind}_{name}'

    # A Kova `export c struct`: its name and leaves, a leaf being (path, scalar, Kova's spelling).
    def shape(self, i):
        r, name = self.r, f'Shape{i}'
        c_fields, k_fields, leaves, literal = [], [], [], []
        for f in range(r.choice([1, 1, 1, 2, 2, 3, 5])):
            if i and r.random() < 0.35:
                nested, inner, of = r.choice(self.shapes_made)
                c_fields.append(f'struct {nested} f{f};')
                k_fields.append(f'f{f}: {nested},')
                literal.append(f'f{f}: ' + of.replace('@', f'@{len(leaves)} + '))
                leaves += [(f'.f{f}{path}', scalar) for path, scalar in inner]
            else:
                c, kova = r.choice(SCALARS)
                c_fields.append(f'{c} f{f};')
                k_fields.append(f'f{f}: {kova},')
                literal.append(f'f{f}: c::make_{c}(@{len(leaves)})')
                leaves.append((f'.f{f}', c))
        made = (name, leaves, f'{name}{{ {", ".join(literal)} }}')
        self.shapes_made = getattr(self, 'shapes_made', []) + [made]
        self.kova.append(f'export c struct {name} {{\n' + ''.join(f'    {x}\n' for x in k_fields) + '}\n')
        self.c.append(f'struct {name} {{ {" ".join(c_fields)} }};')
        return made

    def seed(self):
        return self.r.randrange(1 << 20)

    # A value: (C type, Kova type, how C checks `x`, C's lines and expression to make one, Kova's, how Kova checks).
    def value(self, tag, exported=False):
        r, s = self.r, self.seed()
        if exported and r.random() < 0.6:
            name, leaves, literal = r.choice(self.shapes)
            c = f'struct {name}'
            fill = ' '.join(f'{tag}{path} = value_{of}({s} + {n});' for n, (path, of) in enumerate(leaves))
            return dict(c=c, kova=name,
                        check=lambda x: ' '.join(f'if ({x}{path} != value_{of}({s} + {n})) bad++;'
                                                 for n, (path, of) in enumerate(leaves)),
                        c_make=(f'{c} {tag}; {fill}', tag), k_make=([], literal.replace('@', f'{s} + ')),
                        k_check=lambda x: '\n    '.join(f'c::expect({x}{path} == c::make_{of}({s} + {n}))'
                                                       for n, (path, of) in enumerate(leaves)))
        if not exported and r.random() < 0.6:
            name, c, kova = r.choice(self.records)
            if name in self.empty:
                self.refused.add(kova)
            return dict(c=c, kova=kova, check=lambda x: f'check_{name}(&{x}, {s});',
                        c_make=(f'{c} {tag}; fill_{name}(&{tag}, {s});', tag),
                        k_make=([f'var {tag} = {kova}.zero()', f'c::fill_{name}(mut {tag}, {s})'], tag),
                        k_check=lambda x: f'c::check_{name}({x}, {s})')
        c, kova = r.choice(SCALARS)
        return dict(c=c, kova=kova, check=lambda x: f'if ({x} != value_{c}({s})) bad++;', c_make=('', f'value_{c}({s})'),
                    k_make=([], f'c::make_{c}({s})'), k_check=lambda x: f'c::expect({x} == c::make_{c}({s}))')

    def function(self, i):
        result = self.value('out') if self.r.random() < 0.85 else None
        args = [self.value(f'a{n}') for n in range(self.r.randint(0, 6))]
        c_params = ', '.join(f'{a["c"]} a{n}' for n, a in enumerate(args)) or 'void'
        k_params = ', '.join(f'a{n}: {a["kova"]}' for n, a in enumerate(args))
        c_result = result['c'] if result else 'void'
        checks = ' '.join(a['check'](f'a{n}') for n, a in enumerate(args))
        # C's function, which Kova calls.
        self.head.append(f'{c_result} f{i}({c_params});')
        end = f'{result["c_make"][0]} return {result["c_make"][1]};' if result else ''
        self.c.append(f'{c_result} f{i}({c_params}) {{ {checks} {end} }}')
        body = [line for a in args for line in a['k_make'][0]]
        call = f'c::f{i}({", ".join(a["k_make"][1] for a in args)})'
        if result:
            body += [f'let got: {result["kova"]} = {call}', result['k_check']('got')]
        else:
            body.append(call)
        self.calls.append((f'f{i}', body))
        self.called(f'p{i}', False)
        self.called(f'zz_k{i}', True)

    # Kova's, which C calls by its address, or by its name if exported.
    def called(self, name, exported):
        result = self.value('out', exported) if self.r.random() < 0.85 else None
        args = [self.value(f'a{n}', exported) for n in range(self.r.randint(0, 6))]
        k_params = ', '.join(f'a{n}: {a["kova"]}' for n, a in enumerate(args))
        c_params = ', '.join(f'{a["c"]} a{n}' for n, a in enumerate(args)) or 'void'
        c_result = result['c'] if result else 'void'
        inner = [a['k_check'](f'a{n}') for n, a in enumerate(args)]
        if result:
            inner += [*result['k_make'][0], f'return {result["k_make"][1]}']
        k_result = f' {result["kova"]}' if result else ''
        word = 'export c fn' if exported else 'c fn'
        mark = '#c(never_blocks)\n' if re.search(r'c::\w+\(', ' '.join(inner)) else ''
        self.kova.append(f'{mark}{word} {name}({k_params}){k_result} {{\n'
                         + ''.join(f'    {x}\n' for x in inner) + '}\n')
        makes = ' '.join(a['c_make'][0] for a in args)
        given = ', '.join(a['c_make'][1] for a in args)
        by = '' if exported else 'by'
        call = f'{by or name}({given})'
        uses = f'{c_result} got = {call}; {result["check"]("got")}' if result else f'{call};'
        if exported:
            self.head.append(f'void call_{name}(void);')
            self.c.append(f'extern {c_result} {name}({c_params});')
            self.c.append(f'void call_{name}(void) {{ {makes} {uses} }}')
            self.calls.append((name, [f'c::call_{name}()']))
        else:
            self.head.append(f'typedef {c_result} (*t_{name})({c_params});\nvoid call_{name}(t_{name} by);')
            self.c.append(f'void call_{name}(t_{name} by) {{ {makes} {uses} }}')
            self.calls.append((name, [f'c::call_{name}({name})']))

    def variadic(self, i):
        fixed = [self.value(f'a{n}') for n in range(self.r.randint(0, 2))]
        extras = []
        for _ in range(self.r.randint(0, 7)):
            c, kova = self.r.choice(EXTRAS)
            extras.append((c, kova, self.seed()))
        params = ''.join(f'{a["c"]} a{n}, ' for n, a in enumerate(fixed))
        self.head.append(f'int v{i}({params}int count, ...);')
        checks = ' '.join(a['check'](f'a{n}') for n, a in enumerate(fixed))
        reads = ' '.join(f'if (va_arg(l, {c}) != value_{c}({s})) bad++;' for c, _, s in extras)
        self.c.append(f'int v{i}({params}int count, ...) {{ {checks} va_list l; va_start(l, count); {reads} va_end(l); '
                      f'return count; }}')
        body = [line for a in fixed for line in a['k_make'][0]]
        values = [a['k_make'][1] for a in fixed] + [str(len(extras))] + [f'c::make_{c}({s})' for c, _, s in extras]
        self.calls.append((f'v{i}', [*body, f'c::expect(c::v{i}({", ".join(values)}) == {len(extras)})']))

    def unaligned(self, at, error):
        # Ask C about offsets, including inactive union members. A misaligned scalar
        # outside a repeated element already puts the value in memory for both compilers.
        for name, c, kova in self.records:
            if not any(f'`{kova}` by value' in line and 'a nested record or array element is off alignment' in line
                       for line in error.splitlines()):
                continue
            disputed, scalars = [], []
            for path, ty in self.members[name]:
                repeated = re.search(r'\[[1-9]', path)
                tests = disputed if repeated or ty.startswith(('struct ', 'union ')) else scalars
                tests.append(f'__builtin_offsetof({c}, {path}) % _Alignof({ty})')
            extra = ' | '.join(disputed) or '0'
            scalar = ' | '.join(scalars) or '0'
            check = f'sizeof({c}) <= 16 && ({extra}) != 0 && ({scalar}) == 0'
            source = f'#include "c.h"\n_Static_assert({check}, "unexpected refusal");\n'
            cc = shlex.split(os.environ.get('CC', 'cc'))
            return subprocess.run([*cc, '-xc', '-fsyntax-only', '-'], cwd=at, input=source, text=True).returncode == 0
        return False

    def write(self, at, target):
        (at / 'src').mkdir(parents=True)
        self.head.append('void expect(bool ok);\nint failures(void);')
        self.c.append('void expect(bool ok) { if (!ok) bad++; }')
        targets = ', '.join(f'"{t}"' for t in dict.fromkeys(['linux-x86_64', target]))
        (at / 'kova.toml').write_text(f'name = "records"\nversion = "0.1.0"\ntargets = [{targets}]\n\n'
                                      '[c]\nsources = ["lib.c"]\n')
        # A release takes no type that nothing uses, and one may be used only by another that goes.
        for name, _, _ in reversed(self.shapes_made):
            rest = [text for text in self.kova if f'struct {name} ' not in text]
            if not any(re.search(rf'\b{name}\b', text) for text in rest):
                self.kova = rest
        (at / 'c.h').write_text('\n'.join(self.head) + '\n')
        (at / 'lib.c').write_text('\n'.join(self.c) + '\n')
        main = ['import std\nimport c\nimport std::stdout\n', *self.kova]
        for name, body in self.calls:
            main += ['#c(never_blocks)', f'fn try_{name}() {{', *(f'    {line}' for line in body), '}\n']
        main += ['#c(never_blocks)', 'fn main(io: std::Io) !std::IoError {', '    var before: i32 = 0']
        for name, _ in self.calls:
            main += [f'    try_{name}()', '    if c::failures() != before {', '        before = c::failures()',
                     f'        try stdout::print("{name} fails\\n", io)', '    }']
        main += ['    try stdout::print("${before} wrong\\n", io)', '}']
        (at / 'src/main.kova').write_text('\n'.join(main) + '\n')


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, description=__doc__)
    parser.add_argument('kova')
    parser.add_argument('--seeds', default='1..20')
    parser.add_argument('--target', default='linux-x86_64')
    parser.add_argument('--packed', action='store_true', help='make more packed records and bit-fields')
    parser.add_argument('--release', action='store_true')
    parser.add_argument('--keep', type=Path, help='where a package that fails is kept')
    args = parser.parse_args()
    first, last = map(int, args.seeds.split('..'))
    failed, declined, refused = [], [], 0
    for seed in range(first, last + 1):
        with tempfile.TemporaryDirectory(prefix='kova-records-') as tmp:
            at = Path(tmp) / 'records'
            program = Program(seed, args.packed)
            program.write(at, args.target)
            target = [] if args.target == 'linux-x86_64' else [f'--target={args.target}']
            if args.release:  # Which takes only a formatted file.
                subprocess.run([args.kova, 'check', *target], cwd=at, capture_output=True)
            command = [args.kova, 'run', *(['--release'] if args.release else []), *target]
            ran = subprocess.run(command, cwd=at, text=True, capture_output=True, env=os.environ)
            if ran.returncode == 1 and 'error[c-by-value]' in ran.stderr:
                if (any(f'`{ty}` holds an array with no items' in ran.stderr for ty in program.refused)
                        or (args.target == 'linux-x86_64' and program.unaligned(at, ran.stderr))):
                    refused += 1
                    continue
            elif not program.refused and ("in a form the compiler doesn't build yet" in ran.stderr
                                          or 'error[not-built]' in ran.stderr):
                declined.append(seed)
                continue
            if program.refused or ran.returncode != 0 or not ran.stdout.endswith('0 wrong\n') or ran.stdout.count('\n') != 1:
                failed.append(seed)
                print(f'seed {seed}: exit {ran.returncode}\n{(ran.stdout + ran.stderr)[-3000:]}', flush=True)
                if args.keep:
                    shutil.rmtree(args.keep / str(seed), ignore_errors=True)
                    shutil.copytree(at, args.keep / str(seed))
    print(f'{last - first + 1} seeds, {len(failed)} failed {failed or ""}, {refused} refused, '
          f'{len(declined)} not built {declined or ""}')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
