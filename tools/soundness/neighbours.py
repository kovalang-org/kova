#!/usr/bin/env python3
"""What a checker says of a function may not depend on the functions around it.

    neighbours.py --kova KOVA --out DIR [--count N] [--seed N] [--single]

Each function is checked alone, and six times as one of 36, in several files: in both orders, the long ones or the short ones first,
those that aren't accepted first, methods right before tests with a parameter. Verdict, stop and
reports must be the same. A difference is something the checker kept from one body for the next, whatever the verdict is. Half of the
functions are random, half are those of `known_answers.py`. With two engines the new one is judged. With one (`--single`) a body that
it can't check may go without a word beside an error of another function: these are counted.

Exit status 1: a difference, or a crash. `DIR/neighbours.txt` has each with the fewest functions beside it that still show it.
"""
import argparse
import collections
import concurrent.futures as cf
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

import known_answers as ka  # noqa: E402
import state_fuzz as sf  # noqa: E402
import state_gen  # noqa: E402

GROUP = 36
HEAD = re.compile(r'^src/m(\d+)\.test\.kova:(\d+):\d+: (error|warning)\[([a-z-]+)\]')
TOP = re.compile(r'^(?:pub )?(?:fn|iterator|test)\b.*?\bwalk(\d+)', re.M)
CANT = 'cannot-check'
OLD = 'the older engine crashed'


def kits():
    """The kit of the random functions, and one that has the functions of `same-names` too."""
    return sf.KIT, {**sf.KIT, 'kit.kova': sf.KIT['kit.kova'].replace('pub fn first(', 'pub fn first_one('), 'names.kova': ka.same_names_kit('text view')}


def written(i, f, texts):
    return texts.get(i) or sf.text_of(f, f'walk{i + 100}')  # names of one length: the formatter breaks lines by it


def run(kova, package, kit, files, mode, texts, keep=False):
    """What is said of each function of `files`, lists of (number, function): (verdict and stop, reports). After a crash, what it said. `texts` has the
    functions as the formatter wrote them, which it leaves alone if another one of the file has a syntax error; `keep` puts them there."""
    if package.exists():
        shutil.rmtree(package)
    (package / 'src/guard').mkdir(parents=True)
    (package / 'kova.toml').write_text('name = "state"\nversion = "0.1.0"\n')
    for name, text in kit.items():
        (package / 'src' / name).write_text(text)
    for m, some in enumerate(files):
        body = '\n'.join(written(i, f, texts) for i, f in some)
        # The same in every file, needed or not: a fix speaks of an import that is missing.
        heads = ['import std\n', 'import std::mem\n', 'import std::testing\n', 'import state::guard\n']
        (package / f'src/m{m}.test.kova').write_text(''.join(heads) + '\n' + body)
    log = package / 'd.tsv'
    env = dict(os.environ, KOVA_CACHE='0', LC_ALL='C', **({'KOVA_CHECKER': mode, 'KOVA_CHECKER_DIFF': str(log)} if mode else {}))
    try:
        ran = subprocess.run([kova, 'check', '.'], cwd=package, env=env, stdout=-1, stderr=-1, timeout=sf.TIMEOUT, text=True, errors='replace')
    except subprocess.TimeoutExpired:
        return 'hang'
    if sf.crashed(ran.returncode, ran.stdout, ran.stderr):
        said = sf.crash_line(ran.returncode, ran.stderr)
        return OLD if 'Engine.engine_' in said else said
    whole = [(package / f'src/m{m}.test.kova').read_text() for m in range(len(files))]
    starts = [[(text.count('\n', 0, t.start()) + 1, t.start(), int(t[1]) - 100) for t in TOP.finditer(text)] for text in whole]
    for m, tops in enumerate(starts):  # a function and its test are one, and some are a test alone
        starts[m] = [top for n, top in enumerate(tops) if not n or tops[n - 1][2] != top[2]]
    if keep:
        for text, tops in zip(whole, starts):
            for (_, at, i), end in zip(tops, [at for _, at, _ in tops[1:]] + [len(text)]):
                texts[i] = text[at:end].rstrip('\n') + '\n'
    found = {i: [[], []] for some in files for i, _ in some}
    for block in ran.stdout.split('\n\n'):
        lines = block.strip('\n').split('\n')
        lines = lines[next((n for n, line in enumerate(lines) if HEAD.match(line)), len(lines)):]
        if not lines:
            continue
        head = HEAD.match(lines[0])
        m, at = int(head[1]), int(head[2])
        mine = [(line, i) for line, _, i in starts[m] if line <= at]
        if mine:
            first, i = mine[-1]
            near = lambda n: re.sub(r'\d+', lambda d: f'+{int(d[0]) - first}', n)
            said = re.sub(r'\bm\d+\.test\.kova:(\d+)', lambda n: f'm:{near(n[1])}', '\n'.join(lines))
            said = re.sub(r'\blines? \d+(?:, \d+)*(?:,? and \d+)?', lambda n: near(n[0]), said)
            found[i][1].append((at - first, re.sub(r'\bwalk\d+', 'walk', said)))
    if mode == 'compare':
        for line in log.read_text(errors='replace').splitlines():
            key, kind, detail, _, _, _, reason, _ = line.split('\t')
            name, start, _ = key.rsplit(':', 2)
            if kind == 'body' and (file := re.fullmatch(r'src/m(\d+)\.test\.kova', name)):
                text, m = whole[int(file[1])], int(file[1])
                at = len(text.encode()[:int(start)].decode(errors='replace'))
                mine = [(begin, i) for _, begin, i in starts[m] if begin <= at]
                if mine:  # the function, then its test
                    found[mine[-1][1]][0].append((at, detail, reason))
    return {i: (tuple(v[1:] for v in sorted(verdict)), tuple(text for _, text in sorted(said))) for i, (verdict, said) in found.items()}


def said(args, package, kit, files, texts, keep=False):
    if args.single:
        return run(args.kova, package, kit, files, None, texts, keep)
    judged = run(args.kova, package, kit, files, 'compare', texts)
    if isinstance(judged, str) and judged != OLD:
        return judged
    told = run(args.kova, package, kit, files, 'new', texts, keep)
    if isinstance(told, str) or isinstance(judged, str):
        return told if isinstance(told, str) else judged
    # Behind a stop the older engine speaks, which is not judged here.
    return {i: (verdict, () if any(v == 'decline' for v, _ in verdict) else told[i][1]) for i, (verdict, _) in judged.items()}


def same(alone, beside, single):
    """Whether they agree; None if one keeps silent about a body it can't check."""
    if alone == beside:
        return True
    if single and not beside[1] and alone[1] and all(f'[{CANT}]' in text.split('\n')[0] for text in alone[1]):
        return None
    return False


def layouts(some, alone):
    """The same functions in several files. What one body leaves behind meets a longer or a shorter one, and an index or an offset of one
    file meets the same in the next."""
    def cut(some, n):
        size = -(-len(some) // n)
        return [some[i:i + size] for i in range(0, len(some), size)]
    long_first = sorted(some, key=lambda f: -len(sf.text_of(f[1], 'walk')))
    bad = lambda f: any(v != 'accept' for v, _ in alone[f[0]][0]) or any(' error[' in text.split('\n')[0] for text in alone[f[0]][1])
    order = lambda f: 2 if isinstance(f, Misused) and f.on_test else f.kind == 'method'
    return {'three files': cut(some, 3), 'two files, in the opposite order': cut(some[::-1], 2), 'the long ones first': cut(long_first, 4), 'the short ones first': cut(long_first[::-1], 4),
            'what is not accepted first': [half for half in ([f for f in some if bad(f)], [f for f in some if not bad(f)]) if half],
            'methods, then tests with a parameter': [part for part in ([f for f in some if order(f[1]) == n] for n in range(3)) if part]}


def shown(files, texts):
    return '\n'.join(f'// file {m}\n' + '\n'.join(written(i, f, texts) for i, f in some) for m, some in enumerate(files))


def fewest(args, package, kit, files, i, alone, texts):
    """The files with as few other functions as still show the difference of `i`, or the crash `alone` if it is None."""
    def differs(files):
        got = said(args, package, kit, files, texts)
        return isinstance(got, str) and got.split(' in ')[-1] == alone.split(' in ')[-1] if i is None else not isinstance(got, str) and same(alone, got[i], args.single) is False
    size = max(1, sum(map(len, files)) // 2)
    while True:
        rest, cut = [f for some in files for f in some if f[0] != i], False
        for at in range(0, len(rest), size):
            gone = {n for n, _ in rest[at:at + size]}
            less = [some for some in ([f for f in some if f[0] not in gone] for some in files) if some]
            if differs(less):
                files, cut = less, True
                break
        if not cut:
            if size == 1:
                return files
            size = max(1, size // 2)


def judge(args, scratch, kit, number, funcs):
    package, some = scratch / f'p{number}', list(enumerate(funcs))
    count, finds, alone, bad, texts = collections.Counter(), [], {}, set(), {}
    for i, f in some:
        got = said(args, package, kit, [[(i, f)]], texts, True)
        if isinstance(got, str):
            count[OLD if got == OLD else 'CRASH ALONE'] += 1
            if got != OLD:
                finds.append((1, f'a crash alone: {got}\n' + written(i, f, {})))
            continue
        alone[i] = got[i]
        count['functions'] += 1
        count[f'alone: {got[i][0][0][0] if got[i][0] else "refused" if got[i][1] else "accepted"}'] += 1
    some = [(i, f) for i, f in some if i in alone]
    for how, files in layouts(some, alone).items():
        beside = said(args, package, kit, files, texts)
        if beside == OLD:
            count[OLD + ', among others'] += 1
            continue
        if isinstance(beside, str):
            count['CRASH AMONG OTHERS'] += 1
            least = fewest(args, package, kit, files, None, beside, texts) if count['CRASH AMONG OTHERS'] == 1 else files
            finds.append((sum(map(len, least)), f'a crash among others ({how}), and none alone: {beside}\n--- the files:\n' + shown(least, texts)))
            continue
        for i, _ in some:
            agree = same(alone[i], beside[i], args.single)
            if agree is None:
                count['silent beside an error'] += 1
            if agree is False and i not in bad:
                bad.add(i)
                count['DIFFERENT'] += 1
                least = fewest(args, package, kit, files, i, alone[i], texts) if len(bad) < 3 else files
                now = said(args, package, kit, least, texts)
                now = beside if isinstance(now, str) else now
                finds.append((sum(map(len, least)), f'walk{i + 100}, alone {alone[i][0]}, among others ({how}) {beside[i][0]}\n--- alone:\n' + '\n'.join(alone[i][1]) +
                              '\n--- among others:\n' + '\n'.join(now[i][1]) + '\n--- the files:\n' + shown(least, texts)))
    return count, finds


class Misused:
    """A test or a function that does something wrong with a parameter: the report looks at the header. A test has no function of its
    own, so that it meets what the body before it left."""
    kind = 'fn'

    def __init__(self, test, body, args=''):
        self.on_test, self.body, self.args, self.cpu = test, body, args, test

    def lines(self, name):
        lines = [] if self.on_test else [f'pub fn {name}({self.args}) u64 {{', *('    ' + line for line in self.body), '    return 1', '}']
        return [(line, None) for line in lines]

    def test(self, name):
        if not self.on_test:
            return []
        return [f'test "{name}" (sim: testing::World) {{', *('    ' + line for line in self.body), '}']


def misused():
    for body in (['var xs = List<testing::World>.new()', 'xs->push(sim)'], ['var xs = List<testing::World>.new()', 'xs->push(own sim)'], ['testing::expect(take(own sim) == 1)'],
                 ['let other: testing::World = sim', 'testing::expect(take(own other) == 1)'], ['sim = sim'], ['let xs: [1]testing::World = [sim]'], ['let io: std::Io = sim.io()', 'testing::expect(take(own io) == 1)']):
        yield Misused(True, body)
    for mode in ('', 'mut ', 'own '):
        for body in (['let n: u64 = take(own s)'], ['var xs = List<String>.new()', 'xs->push(s)'], ['var xs = List<String>.new()', 'xs->push(own s)'], ['s = "k"'], ['redo(mut s)'], ['let r: Named = Named{ id: 1, name: s }', 'watch(r.name)'],
                     ['let n: u64 = take(own s)', 'watch(s)'], ['s->append("k")'], ['let r: mut String = mut s', 'r->append("k")']):
            yield Misused(False, body, f's: {mode}String')
    for body in (['let n: u64 = take(own d.a)'], ['redo(mut d.a)'], ['d.a = "k"'], ['let n: u64 = take(own d.a) + take(own d.b)', 'watch(d.a)']):
        for mode in ('', 'mut ', 'own '):
            yield Misused(False, body, f'd: {mode}Duo')


def populations(count, seed):
    """Groups of (kit, functions)."""
    r = sf.Random(seed * 0x9e3779b1 + 11)
    plain, named = kits()
    pools = [[f for _, _, f in shapes] for shapes in (ka.same_name_shapes('text view'), ka.loop_shapes(), ka.path_shapes(), ka.edge_shapes(), ka.drain_shapes(), ka.task_shapes(), ka.proof_shapes(500, seed))]
    wrong = [*misused()]
    for g in range(-(-count // GROUP)):
        funcs = []
        while len(funcs) < GROUP:
            if g % 2:
                f = r.pick(r.pick(pools))
            else:
                f = state_gen.tidy(state_gen.Gen(r).function())
                f = state_gen.used(f, r) if r.below(20) else f
            funcs.append(f)
        # Methods and wrong parameters in every group.
        funcs[:8] = [r.pick(wrong) for _ in range(8)]
        for at in range(8, 11):
            f = state_gen.Gen(r).function()
            while f.kind != 'method' or 'first(' in sf.text_of(f, 'walk'):
                f = state_gen.Gen(r).function()
            funcs[at] = f
        yield (named if g % 2 else plain), funcs


def main(argv=None):
    sf.no_core_dumps()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--kova', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--count', type=int, default=3000)
    p.add_argument('--seed', type=int, default=0)
    p.add_argument('--single', action='store_true', help='KOVA has one engine')
    p.add_argument('-j', '--jobs', type=int, default=3)
    args = p.parse_args(argv)
    args.kova = str(Path(args.kova).resolve(strict=True))
    return neighbours(args)


def neighbours(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    total, finds = collections.Counter(), []
    try:
        with cf.ThreadPoolExecutor(args.jobs) as pool:
            for count, some in pool.map(lambda job: judge(args, scratch, job[1][0], job[0], job[1][1]), enumerate(populations(args.count, args.seed))):
                total += count
                finds += some
    finally:
        shutil.rmtree(scratch)
    finds.sort(key=lambda f: f[0])
    (out / 'neighbours.txt').write_text('\n\n##### '.join(['', *(text for _, text in finds)]))
    print(f'neighbours: {total["functions"]} functions, alone and in six packages of {GROUP}, {dict(total)}, generator {sf.STAMP}')
    for _, text in finds[:2]:
        print(f'##### WHAT IS SAID DEPENDS ON THE NEIGHBOURS: {text}', flush=True)
    return bool(finds)


if __name__ == '__main__':
    sys.exit(main())
