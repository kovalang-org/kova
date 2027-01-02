#!/usr/bin/env python3
"""A pass that `kova test` keeps must never stand for a test that would fail now.

  python3 tools/incremental/test_passes.py KOVA [--only=TEXT]

`roads` is a program whose tests each rest on something else: a constant, a default, a body two calls away, an operator,
an instance, an interface, a cleanup, a dependency, C, a macro of its header, a file, the environment. Each edit below
changes one of those, and at least one test's outcome with it. The tests run with the passes of the program before the
edit and with none, and once more after the edit is taken back: every test must have the same verdict, and the command
the same exit status. An edit that fails no test in the clean run is an error too, as it would show nothing.

`std` and the runtime change only with the install, which the key names (src/test_cache.test.kova).

All of it runs four times: as it is, with each run but the clean one linking the code that the run before it left, like
that for the program without its C, as only such a program takes code from the installed pack, and like that in a second
worktree, while the first, whose store and passes it shares, has no edit and must say the same as ever.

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
# Tests independent of the host, including calls into pinned standard libraries.
KEPT = {'constant', 'version', 'default', 'callee', 'closure', 'operator', 'format', 'generic', 'interface', 'cleanup', 'import',
        'dependency', 'expected panic', 'own body', 'macro', 'a struct of C', 'a list of a C struct', 'values freed', 'simulated', 'layout',
        'checksum', 'sine', 'digest'}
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
OWN = 'test "own body" {\n    testing::expect(i32(1 + 1) == 2)\n}\n\n'
# What changes, the tests it must fail (None if it is an error to build), and by file what is written for what.
LIBRARY = 'src/library.test.kova'
EDITS = [
    ('a checksum input', {'checksum'}, {LIBRARY: ('123456789', '123456780')}),
    ('a sine input', {'sine'}, {LIBRARY: ('sin(0.0)', 'sin(1.0)')}),
    ('a digest input', {'digest'}, {LIBRARY: ('"abc"', '"abd"')}),
    ('a constant that another is made of', {'constant'}, {LOW: ('BASE: i32 = 3', 'BASE: i32 = 4')}),
    ('the version of the package', {'version'}, {'kova.toml': ('"0.1.0"', '"0.2.0"')}),
    ('a default', {'default'}, {LOW: ('size: i32 = 3', 'size: i32 = 5')}),
    ('a body two calls away', {'callee', 'back from C', 'raw pointer', 'raw pointer in a closure', 'raw pointer below', 'simulated', 'layout'}, {LOW: ('return n * n', 'return n * n + 1')}),
    ('the body of an anonymous function', {'closure'}, {LOW: ('return k + 1', 'return k + 2')}),
    ('an operator', {'operator'}, {LOW: ('a.cents + b.cents', 'a.cents - b.cents')}),
    ('how a type is shown', {'format'}, {LOW: ('} cents', '} pence')}),
    ('a generic body', {'generic'}, {LOW: ('return items.len()', 'return items.len() + 1')}),
    ('a method that an interface calls', {'interface'}, {LOW: ('return 4', 'return 5')}),
    ('a cleanup', {'cleanup'}, {LOW: ('g.n == 1', 'g.n == 2')}),
    ('a private field that no text names', {'layout'}, {LOW: ('    n: i32 = 0,\n}', '    n: i32 = 0,\n    g: Guard = Guard{ n: 1 },\n}')}),
    ('the module that a name means', {'import'}, {TESTS: ('import roads::left\n', 'import roads::right\n'), TESTS + ' ': ('left::side', 'right::side')}),
    ('a dependency', {'dependency'}, {'local/dep/src/dep.kova': ('42', '43')}),
    ('the message of an expected panic', {'expected panic'}, {LOW: ('the handle is', 'a handle is')}),
    ('the message that is expected', {'expected panic'}, {TESTS: ('panics "the handle"', 'panics "a handle"')}),
    ("a test's own body", {'own body'}, {TESTS: ('i32(1 + 1) == 2', 'i32(1 + 1) == 3')}),
    ('a macro in the C header', {'macro'}, {'c.h': ('C_LIMIT 3', 'C_LIMIT 4')}),
    ('an array of a C struct', {'a struct of C'}, {'c.h': ('name[4]', 'name[8]')}),
    ('a wider field of a C struct that is in a list', set(), {'c.h': ('short right', 'long long right')}),
    ('a C function in the header', {'C inline in the header'}, {'c.h': ('errno + 1', 'errno + 2')}),
    ('a C function', {'C', 'C by a function value', 'C by a closure', 'C by an interface', 'C by a cleanup'}, {C: ('n * 2', 'n * 3')}),
    ('C of a dependency', {'C of a dependency'}, {'local/dep/native/dep.c': ('42', '43')}),
    ('what C sets before main', {'constructor'}, {C: ('made = 5', 'made = 6')}),
    ('a file that a test reads', {'file'}, {'src/fact.txt': ('one', 'two')}),
    ('a fixture where there was none', {'simulated'}, {'src/world/testdata/new.txt': (None, 'new\n')}),
    ('the environment', {'environment'}, {'': ('ROADS', 'set')}),
    ('another kind of value that is freed', {'another kind'}, {TESTS: ('test "environment"', NEW_KIND)}),
    ('no edit', set(), {}),
    ('a test gets another name', set(), {TESTS: ('test "own body"', 'test "body of its own"')}),
    ('a test is gone', set(), {TESTS: (OWN, '')}),
    ('a test is written lower down', set(), {TESTS: (OWN, ''), TESTS + ' ': ('test "raw pointer"', OWN + 'test "raw pointer"')}),
    ('a test is new, in a file of its own', {'new'}, {'src/more.test.kova': (None, 'import std::testing\n\ntest "new" {\n    testing::expect(i32(1) == 2)\n}\n')}),
    ('a test moves to another file', set(), {TESTS: (OWN, ''), 'src/more.test.kova': (None, 'import std::testing\n\n' + OWN[:-1])}),
    ('a test has the name of another', None, {TESTS: ('test "own body"', 'test "import"')}),
    ('a test expects a panic now', {'own body'}, {TESTS: ('test "own body"', 'test "own body" panics "x"')}),
    ('a test takes the world', set(), {TESTS: ('test "own body"', 'test "own body" (io: std::Io)')}),
    ('a test is in a file that is gone', set(), {'src/world/world.test.kova': (None, None)}),
    ('a line above everything', set(), {LOW: ('import std::ptr\n', 'import std::ptr\n\n// A line more.\n')}),
]
# An edit that isn't listed reaches at most the tests of KEPT that it fails. These reach more: a test's own place and that of
# all it runs are in its code, and an edit moves what is written below it.
KEEPS = {'no edit': 0, 'the version of the package': len(KEPT), 'a wider field of a C struct that is in a list': 1, 'a test gets another name': 1, 'a test is written lower down': 1, 'a test moves to another file': 1,
         'a test is gone': 6, 'a test takes the world': 1, 'a test is in a file that is gone': 1,
         'a private field that no text names': 7, 'a line above everything': len(KEPT)}
ROW = re.compile(r'^(pass|FAIL|cached)  (\S+) "(.*)"$', re.M)


NEW = {'new', 'body of its own', 'another kind'}  # tests that only an edit has
WITH_C = re.compile(r'\bc::|\bpairs\b|\btwice\b|\bTwin\b|\bClosing\b|native_answer|"(C |executable)')
SELECTIONS = [('--name=own body',), ('--name=import',)]
REPORT = re.compile(r'^reuse: .*\n', re.M)
WRONG = []  # what the compiler says is wrong with the code that it kept
LINKED = []  # how much each run linked of kept code
SMALL = []  # the runs that left their worktree a small file
KEPT_CODE = {}  # the variables that have code kept


def tests(kova, root, cache, extra, *flags, paths=('.',)):
    env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')} | {'XDG_CACHE_HOME': str(cache)} | KEPT_CODE | extra
    ran = subprocess.run([str(kova), 'test', *flags, *paths], cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True)
    said = REPORT.sub('', ran.stdout)
    WRONG.extend(re.findall(r'^reuse: (?:fault|wrong): .*', ran.stdout, re.M))
    if ' as a small file' in ran.stdout:
        SMALL.append(root)
    if KEPT_CODE and not flags and ROW.search(said):
        LINKED.append(int((re.findall(r'^reuse: linked (\d+) of', ran.stdout, re.M) or [0])[0]))
    return ran.returncode, {name: verdict for verdict, _, name in ROW.findall(said)}, said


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
        if new is None:
            at.unlink()
        else:
            at.write_text(new if old is None else text.replace(old, new))
    return extra, before


def listed(ran):
    """All that a run says, whichever tests kept their passes: the names, their order and the counts too."""
    text = re.sub(r', \d+ cached\b', '', re.sub(r'^cached  ', 'pass  ', ran[2], flags=re.M))
    return re.sub(r'(seed[:=] ?)\d+', r'\1N', text)


def judge(what, clean, warm):
    if listed(clean) != listed(warm):
        return [f'{what}: says something else\n{warm[2]}{clean[2]}']
    said = {name: 'pass' if v == 'cached' else v for name, v in warm[1].items()}
    if (clean[0], clean[1]) != (warm[0], said) or not clean[1] and clean[0] != 1:
        return [f'{what}: with kept passes {warm[0]} {said}, without {clean[0]} {clean[1]}\n{warm[2]}{clean[2]}']
    return []


def without_c(root):
    """Takes the C out of the program, and what leads to it."""
    for path in ('c.h', 'native', 'local/dep/c.h', 'local/dep/native'):
        shutil.rmtree(root / path) if (root / path).is_dir() else (root / path).unlink()
    for path in ('kova.toml', 'local/dep/kova.toml'):
        (root / path).write_text((root / path).read_text().partition('\n[c]')[0])
    for path in (TESTS, 'local/dep/src/dep.kova'):
        kept = [block for block in (root / path).read_text().replace('import c\n', '').split('\n\n') if not WITH_C.search(block)]
        (root / path).write_text('\n\n'.join(kept).strip() + '\n')


def selections(kova):
    """Discovery must still run, even when two projections read exactly the same bytes."""
    faults = []
    with tempfile.TemporaryDirectory(prefix='test-selections.') as work:
        root, cache = Path(work) / 'roads', Path(work) / 'cache'
        shutil.copytree(Path(__file__).with_name('roads'), root, ignore=shutil.ignore_patterns('kova-out'))
        KEPT_CODE['KOVA_INTERNAL_INDEX_DIR'] = str(Path(work) / 'code')

        def compare(*paths, reuse=False, status=0):
            clean = tests(kova, root, cache, {}, '--no-cache', paths=paths)
            first = len(LINKED)
            warm = tests(kova, root, cache, {}, paths=paths)
            faults.extend(judge(str(paths), clean, warm))
            if clean[0] != status or reuse and not any(LINKED[first:]):
                faults.append(f'{paths}: expected exit {status} and reuse={reuse}\n{warm[2]}')

        folder = 'src/low'
        a, b = (f'{folder}/{name}.test.kova' for name in ('one', 'two'))
        (root / a).write_text('import std::testing\n\ntest "first" {\n    testing::expect(answer() == 3)\n}\n')
        (root / b).write_text('fn answer() i32 {\n    return BASE\n}\n\nconst EXPECTED: i32 = 3\n\ntest "second" {}\n')
        compare('.')
        compare(folder)
        compare(a)
        compare(b)
        compare(a, reuse=True)
        # Pull a sibling's constant into the slice, not the test that follows it.
        (root / a).write_text((root / a).read_text().replace('== 3', '== EXPECTED'))
        compare(a, reuse=True)
        compare(folder, reuse=True)
        compare('--name=first', folder)
        helper = (root / b).read_text()
        (root / b).write_text(helper.replace('return BASE', 'return missing'))
        compare(a, status=1)
        (root / b).write_text(helper)
        compare('.', reuse=True)
        other = root / 'src/left/new.test.kova'
        other.write_text('test "new" {}\n')
        compare(folder, 'src/left')
        compare('src')
        other.rename(root / folder / 'renamed.test.kova')
        compare('src')
        compare(folder)
        (root / folder / 'renamed.test.kova').unlink()
        compare(folder)
        compare('.', reuse=True)
        (root / 'single.test.kova').write_text('test "outside" {}\n')
        compare('single.test.kova')
        compare('single.test.kova')
    return faults


def lane(kova, only, has_c, beside=False):
    """The faults of all edits of one program, and how many edits there were."""
    faults, done = [], 0
    with tempfile.TemporaryDirectory(prefix='test-passes.') as work:
        root, cache = Path(work) / 'roads', Path(work) / 'cache'
        shutil.copytree(Path(__file__).with_name('roads'), root, ignore=shutil.ignore_patterns('kova-out'))
        if not has_c:
            without_c(root)
        if KEPT_CODE:
            KEPT_CODE['KOVA_INTERNAL_INDEX_DIR'] = str(Path(work) / 'code')
        if beside:
            (Path(work) / 'git').mkdir()
            (root / '.git').write_text(f'gitdir: {Path(work) / "git"}\n')
        first = tests(kova, root, cache, {})
        if first[0]:
            raise SystemExit(f'test-passes: the program as it is fails\n{first[2]}')
        still = None
        if beside:
            still, root = root, Path(work) / 'deeper/down/roads'
            shutil.copytree(still, root, ignore=shutil.ignore_patterns('kova-out'))
        there = set(first[1]) | NEW
        for what, fails, edit in EDITS:
            if only not in what or not has_c and (C in edit or 'c.h' in edit or 'local/dep/native/dep.c' in edit):
                continue
            fails, kept = None if fails is None else fails & there, KEPT & there
            extra, before, at_first = *change(root, edit), len(LINKED)
            clean = tests(kova, root, cache, extra, '--no-cache')
            warm = tests(kova, root, cache, extra)
            faults += judge(what, clean, warm)
            if still:
                faults += judge(f'{what}, in the other worktree', first, tests(kova, still, cache, {}))
            for part in SELECTIONS if what.startswith('a test ') else ():
                faults += judge(f'{what}, {part}', tests(kova, root, cache, extra, '--no-cache', *part), tests(kova, root, cache, extra, *part))
            if ({name for name, v in clean[1].items() if v == 'FAIL'} if clean[1] else None) != fails:
                faults.append(f'{what}: should fail {fails and sorted(fails)}\n{clean[2]}')
            again = {name for name in kept if warm[1].get(name) != 'cached'}
            if len(again) > KEEPS.get(what, len(kept if fails is None else fails & kept)):
                faults.append(f'{what}: ran {sorted(again)} again')
            if never := {name for name, v in warm[1].items() if v == 'cached'} - KEPT - NEW:
                faults.append(f'{what}: kept a pass of {sorted(never)}')
            for at, text in before.items():
                at.unlink() if text is None else at.write_text(text)
            for at in before:
                if at.parent.name == 'testdata':
                    at.parent.rmdir()
            faults += judge(f'{what}, taken back', first, tests(kova, root, cache, {}))
            # An edit of these, or of a file that imports C, builds the whole program: nothing is linked.
            if edit.keys() & {'c.h', 'kova.toml'} or any('import c\n' in text for text in before.values() if text):
                LINKED[at_first:] = [n for n in LINKED[at_first:] if n]
            done += 1
    return faults, done


def moved_lines(kova):
    """Run each edit from scratch too, including the tests that kept a pass."""
    faults = []
    with tempfile.TemporaryDirectory(prefix='test-lines.') as work:
        root, cache = Path(work), Path(work) / 'cache'
        (root / 'src').mkdir()
        (root / 'kova.toml').write_text('name = "lines"\nversion = "0.1.0"\n')
        site = root / 'src/site.kova'
        suite = root / 'src/site.test.kova'
        tests_text = '''import std::testing

test "square" {
    testing::expect(marked("site.kova:92:123") && square(4) == 16)
}

test "expected" panics "bad" {
    bad()
}

test "line" {
    show()
}

test "failure" {
    bad()
}
'''
        # Vector cleanup copies a graph without its single source origin.
        square = '''fn marked(bytes: []u8) bool {
    return (u8x16.load(bytes[..<16]) == u8x16.filled('a')).any() && bytes[11] == '2'
}

fn square(x: i32) i32 {
    return x * x
}
'''
        rest = 'fn bad() {\n    panic("bad")\n}\n\nfn show() {\n    debug_print("here")\n}\n'
        comment = '// ' + 'x' * 88 + '\n'  # One line even after comment wrapping.
        extra = {'KOVA_INTERNAL_INDEX_DIR': str(root / 'index')}

        def check(label, text, verdict, body=tests_text, panic='pass'):
            suite.write_text(body)
            site.write_text(text)
            warm = tests(kova, root, cache, extra)
            clean = tests(kova, root, cache, extra, '--no-cache')
            faults.extend(judge(label, clean, warm))
            expected = {'square': verdict, 'expected': panic, 'line': 'pass', 'failure': 'FAIL'}
            if warm[1] != expected:
                faults.append(f'{label}: expected {expected}\n{warm[2]}')

        check('initial', comment * 89 + square + '\n' + rest, 'pass')
        check('comment', comment * 90 + square + '\n' + rest, 'cached')
        # The same two digits as the vector check's line, but in a string the test reads.
        check('literal', comment * 90 + square + '\n' + rest, 'FAIL', tests_text.replace('92', '93'), 'cached')
        check('blank', comment * 90 + '\n' + square + '\n' + rest, 'cached')
        check('move', comment * 80 + rest + '\n' + square, 'cached')
        check('line 99', comment * 93 + square + '\n' + rest, 'cached')
        check('line 100', comment * 94 + square + '\n' + rest, 'pass')
        check('edit and move', comment * 15 + square.replace('x * x', 'x + x') + '\n' + rest, 'FAIL')

        # A written test can read its own panic site by catching a child's stderr.
        site.unlink()
        child = '''import std
import std::env
import std::process
import std::testing

test "capture" (io: std::Io) {
    if env::get("CHILD_TRACE", io) == "yes" {
        panic("trace")
    }
    var child = process::Command.new(try process::executable(io), ["0"])
    child.env->put("CHILD_TRACE", "yes")
    let out: process::Output = try child.run(process::Stdin.Empty, io)
    testing::expect(out.stderr.contains("site.test.kova:8:"))
}
'''
        for label, text, verdict in [('child', child, 'pass'), ('moved child', comment + child, 'FAIL')]:
            suite.write_text(text)
            warm = tests(kova, root, cache, extra)
            faults += judge(label, tests(kova, root, cache, extra, '--no-cache'), warm)
            if warm[1] != {'capture': verdict}:
                faults.append(f'{label}: expected {verdict}\n{warm[2]}')
    return faults


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--only', default='')
    args = parser.parse_args(argv)
    faults, done = [], 0
    for name, has_c, keeps, beside in (('', True, False, False), ('with kept code: ', True, True, False),
                                       ('with kept code, without C: ', False, True, False), ('with kept code, in two worktrees: ', True, True, True)):
        LINKED.clear()
        SMALL.clear()
        if keeps:
            KEPT_CODE.update(KOVA_INTERNAL_REUSE_MIN='0', KOVA_INTERNAL_REUSE_REPORT='1')
        found, edits = lane(args.kova.resolve(), args.only, has_c, beside)
        faults += [name + fault for fault in [*found, *WRONG]]
        WRONG.clear()
        done += edits
        if keeps:
            # The first run has none.
            without = LINKED[1:].count(0)
            print(f'test-passes: {name}{len(LINKED)} runs, {sum(LINKED)} definitions')
            if beside:
                print(f'test-passes: {name}{len(SMALL)} small files')
                if edits and not SMALL:
                    faults.append(f'{name}no worktree left a small file')
            if without or edits and len(LINKED) < 2:
                faults.append(f'{name}{without} of {len(LINKED)} runs linked none')
    if not args.only:
        faults += selections(args.kova.resolve()) + moved_lines(args.kova.resolve()) + WRONG
    for fault in faults:
        print(f'test-passes: {fault}')
    print(f'test-passes: {done} edits')
    print(f'test-passes: {len(faults)} failed' if faults else 'test-passes: passed')
    return bool(faults) or not done


if __name__ == '__main__':
    sys.exit(main())
