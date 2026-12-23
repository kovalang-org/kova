#!/usr/bin/env python3
"""A pass that `kova test` keeps must never stand for a test that would fail now.

  python3 tools/incremental/test_passes.py KOVA [--only=TEXT]

`roads` is a program whose tests each rest on something else: a constant, a default, a body two calls away, an operator,
an instance, an interface, a cleanup, a dependency, C, a macro of its header, a file, the environment. Each edit below
changes one of those, and at least one test's outcome with it. The tests run with the passes of the program before the
edit and with none, and once more after the edit is taken back: every test must have the same verdict, and the command
the same exit status. An edit that fails no test in the clean run is an error too, as it would show nothing.

`std` and the runtime change only with the install, which the key names (src/test_cache.test.kova).

The tests that an edit doesn't reach must keep their passes (`KEEPS`), or a cache that never helps would look right.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

LOW, TESTS, C = 'src/low/low.kova', 'src/roads.test.kova', 'native/roads.c'
# The tests that lead to nothing but Kova code without a raw pointer: those whose passes are kept.
KEPT = {'constant', 'default', 'callee', 'closure', 'operator', 'format', 'generic', 'interface', 'cleanup', 'import',
        'dependency', 'expected panic', 'own body', 'macro', 'a struct of C', 'values freed', 'simulated'}
# Below the other tests, whose lines are in their code.
NEW_KIND = '''struct Pile {
    names: List<String>,
}

test "another kind" {
    var piles = List<Pile>.new()
    piles->push(Pile{ names: List<String>.from(["a".clone()]) })
    testing::expect(piles.len() == 2)
}

test "environment"'''
# What changes, the tests it must fail, and by file what is written for what.
EDITS = [
    ('a constant that another is made of', {'constant'}, {LOW: ('BASE: i32 = 3', 'BASE: i32 = 4')}),
    ('a default', {'default'}, {LOW: ('size: i32 = 3', 'size: i32 = 5')}),
    ('a body two calls away', {'callee', 'back from C', 'raw pointer', 'raw pointer in a closure', 'simulated'}, {LOW: ('return n * n', 'return n * n + 1')}),
    ('the body of an anonymous function', {'closure'}, {LOW: ('return k + 1', 'return k + 2')}),
    ('an operator', {'operator'}, {LOW: ('a.cents + b.cents', 'a.cents - b.cents')}),
    ('how a type is shown', {'format'}, {LOW: ('} cents', '} pence')}),
    ('a generic body', {'generic'}, {LOW: ('return items.len()', 'return items.len() + 1')}),
    ('a method that an interface calls', {'interface'}, {LOW: ('return 4', 'return 5')}),
    ('a cleanup', {'cleanup'}, {LOW: ('g.n == 1', 'g.n == 2')}),
    ('the module that a name means', {'import'}, {TESTS: ('import roads::left\n', 'import roads::right\n'), TESTS + ' ': ('left::side', 'right::side')}),
    ('a dependency', {'dependency'}, {'local/dep/src/dep.kova': ('42', '43')}),
    ('the message of an expected panic', {'expected panic'}, {LOW: ('the handle is', 'a handle is')}),
    ('the message that is expected', {'expected panic'}, {TESTS: ('panics "the handle"', 'panics "a handle"')}),
    ("a test's own body", {'own body'}, {TESTS: ('i32(1 + 1) == 2', 'i32(1 + 1) == 3')}),
    ('a macro in the C header', {'macro'}, {'c.h': ('C_LIMIT 3', 'C_LIMIT 4')}),
    ('an array of a C struct', {'a struct of C'}, {'c.h': ('name[4]', 'name[8]')}),
    ('a C function in the header', {'C inline in the header'}, {'c.h': ('errno + 1', 'errno + 2')}),
    ('a C function', {'C', 'C by a function value', 'C by a closure', 'C by an interface', 'C by a cleanup'}, {C: ('n * 2', 'n * 3')}),
    ('C of a dependency', {'C of a dependency'}, {'local/dep/native/dep.c': ('42', '43')}),
    ('what C sets before main', {'constructor'}, {C: ('made = 5', 'made = 6')}),
    ('a file that a test reads', {'file'}, {'src/fact.txt': ('one', 'two')}),
    ('a fixture where there was none', {'simulated'}, {'src/world/testdata/new.txt': (None, 'new\n')}),
    ('the environment', {'environment'}, {'': ('ROADS', 'set')}),
    ('another kind of value that is freed', {'another kind'}, {TESTS: ('test "environment"', NEW_KIND)}),
    ('no edit', set(), {}),
    ('a line above everything', set(), {LOW: ('import std\n', 'import std\n\n// A line more.\n')}),
]
# How many of KEPT an edit may run again, where that isn't those it must fail.
KEEPS = {'no edit': 0, 'a line above everything': len(KEPT)}
ROW = re.compile(r'^(pass|FAIL|cached)  (\S+) "(.*)"$', re.M)


def tests(kova, root, cache, extra, *flags):
    env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')} | {'XDG_CACHE_HOME': str(cache)} | extra
    ran = subprocess.run([str(kova), 'test', *flags, '.'], cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True)
    return ran.returncode, {name: verdict for verdict, _, name in ROW.findall(ran.stdout)}, ran.stdout


def change(root, edit):
    """Writes the edit; returns the variables it sets and what takes it back."""
    before, extra = {}, {}
    for path, (old, new) in edit.items():
        if not path:
            extra[old] = new
            continue
        at = root / path.strip()
        text = at.read_text() if at.exists() else None
        before.setdefault(at, text)
        at.parent.mkdir(parents=True, exist_ok=True)
        if old is not None and old not in text:
            raise SystemExit(f'test-passes: {path} has no {old!r}')
        at.write_text(new if old is None else text.replace(old, new))
    return extra, before


def judge(what, clean, warm):
    said = {name: 'pass' if v == 'cached' else v for name, v in warm[1].items()}
    if (clean[0], clean[1]) != (warm[0], said) or not clean[1]:
        return [f'{what}: with kept passes {warm[0]} {said}, without {clean[0]} {clean[1]}\n{warm[2]}{clean[2]}']
    return []


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--only', default='')
    args = parser.parse_args(argv)
    kova, faults, done = args.kova.resolve(), [], 0
    with tempfile.TemporaryDirectory(prefix='test-passes.') as work:
        root, cache = Path(work) / 'roads', Path(work) / 'cache'
        shutil.copytree(Path(__file__).with_name('roads'), root, ignore=shutil.ignore_patterns('kova-out'))
        first = tests(kova, root, cache, {})
        if first[0]:
            raise SystemExit(f'test-passes: the program as it is fails\n{first[2]}')
        for what, fails, edit in EDITS:
            if args.only not in what:
                continue
            extra, before = change(root, edit)
            clean = tests(kova, root, cache, extra, '--no-cache')
            warm = tests(kova, root, cache, extra)
            faults += judge(what, clean, warm)
            if {name for name, v in clean[1].items() if v == 'FAIL'} != fails:
                faults.append(f'{what}: should fail {sorted(fails)}\n{clean[2]}')
            again = {name for name in KEPT if warm[1].get(name) != 'cached'}
            if len(again) > KEEPS.get(what, len(fails & KEPT)):
                faults.append(f'{what}: ran {sorted(again)} again')
            for at, text in before.items():
                at.unlink() if text is None else at.write_text(text)
            for at in before:
                if at.parent.name == 'testdata':
                    at.parent.rmdir()
            faults += judge(f'{what}, taken back', first, tests(kova, root, cache, {}))
            done += 1
    for fault in faults:
        print(f'test-passes: {fault}')
    print(f'test-passes: {done} edits')
    print(f'test-passes: {len(faults)} failed' if faults else 'test-passes: passed')
    return bool(faults) or not done


if __name__ == '__main__':
    sys.exit(main())
