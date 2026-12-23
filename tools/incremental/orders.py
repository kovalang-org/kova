#!/usr/bin/env python3
"""Compare what each unit of generated code read when the units are made in another order.

  python3 tools/incremental/orders.py KOVA MODE[=N]... [--seed=S] [--only=NAME] [--commands=build,test] [--jobs=J]

A unit is a function with its closures, loop passes and tasks, or a generated definition by itself (`cells::Unit`). A stored
unit is linked when all it read is the same, so each must note all it reads, whatever was made before it. Each program is
built three times: as usual, with its functions planned last to first (KOVA_INTERNAL_PLAN_BACKWARDS), and with its units made
last to first (KOVA_INTERNAL_UNITS_BACKWARDS). All must

  - end alike: exit code, output, products byte for byte, a test's image function by function;
  - make the same units, each of which asked the same questions and made the same definitions, all of them named for it.

A read that is noted only by the unit that asked first, or for a unit that happened to be made before, differs. A program
fails too if it was built and no image was compared, or if a name stands for two things, which would hide a difference between
them; and a mode fails if the units of some scope were made in one order every time.

Not seen here:
  - a read that no unit notes in any order: the types of `src/cells` have to note it;
  - one that only start-up notes, or an operator that others inline, and others share: start-up is made first in every
    order, then those operators, and cleanups last.

A last build checks the function bodies last to first (KOVA_INTERNAL_CHECK_BACKWARDS) and must end like the first. Types and
bodies are numbered in the order of checking, so its units aren't compared, nor its messages: `check_cases.py` does that.

modes:
  written       the program of reuse.py that has every kind of generated code, and it with C
  programs=N    N generated programs
  packages      this repository's Kova programs
  cases         every test case
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile

sys.path[:0] = [str(Path(__file__).parent)]
import reuse  # noqa: E402
import reuse_programs  # noqa: E402

ROOT = reuse.ROOT
COMMANDS = ('build', 'test')
# The plan numbers the units, so both switches at once would make many of them in the usual order again.
ORDERS = {'planned backwards': {'KOVA_INTERNAL_PLAN_BACKWARDS': '1'}, 'made backwards': {'KOVA_INTERNAL_UNITS_BACKWARDS': '1'}}
CHECKED = 'checked backwards'
SHOWN = 6  # of each kind of difference


def questions():
    """Each question's name by its number in a dump."""
    source = (ROOT / 'src/cells/cells.kova').read_text()
    return {number: name for name, number in re.findall(r'Question\.(\w+) => return (\d+)', source)}


class Image:
    """One image of a dump: its units by name, each with how often its reads weren't all known, what it asked and what it made."""

    def __init__(self):
        self.units = {}
        self.turns = defaultdict(dict)  # by the scope of what they made, the units in the order they were made; as `plan`, planned
        self.numbers = defaultdict(set)  # what each name stands for in this one build

    def clashes(self):
        """Names that stand for more than one thing: a difference between those would look like none."""
        return sorted(' '.join(name) for name, numbers in self.numbers.items() if len(numbers) > 1)


SCOPE = re.compile(r'core \w+(?: method)?|\w+')


def images(dump):
    found = []
    for line in dump.splitlines():
        kind, *row = line.split('\t')
        if kind == 'image':
            found.append(Image())
        elif kind == 'unit':
            known, number, name = row
            unit = found[-1].units.setdefault(name, {'unknown': 0, 'asked': set(), 'made': []})
            unit['unknown'] += known == 'unknown'
            found[-1].numbers['unit', name].add(number)
            if name.startswith('function '):
                found[-1].turns['plan'][name] = None
        elif kind == 'asked':
            tag, number, name = row
            unit['asked'].add((tag, name))
            found[-1].numbers[tag, name].add(number)
        elif kind == 'made':
            unit['made'].append(row[0])
            if name != 'startup':
                found[-1].turns[SCOPE.match(row[0])[0]][name] = None
        else:
            raise ValueError(f'a line of the units: {line!r}')
    for image in found:
        for unit in image.units.values():
            unit['made'].sort()
    # The images of a command may be made side by side.
    return sorted(found, key=lambda image: sorted(image.units))


# What a unit of each kind makes, by how the names of its definitions begin before the unit's own name. A closure is named
# for all it is in: `c1.c0.f` is the second in the first of f.
OWN = {'function': r'kova |core closure (c\d+\.)+|(core blocking [br]|core continuation \d+_|core task \d+\.\w+\.)(c\d+\.)*',
       'cleanup': 'core cleanup ', 'table': 'core witness ', 'method': 'core witness method ',
       'adapter': '', 'recipe': '', 'inbound': ''}
STARTUP = re.compile(r'C main|runtime kova_native_test_\d+|core test .*')
CLOSURE = re.compile(r'core closure c\d+\.')  # a function's own: it may not be a unit by itself


def foreign(name, made):
    """Whether a definition isn't the unit's own by its name."""
    kind, _, of = name.partition(' ')
    if kind == 'startup':
        return not STARTUP.fullmatch(made)
    return not (made.endswith(of) and re.fullmatch(OWN[kind], made[:-len(of)])) or kind == 'adapter' and bool(CLOSURE.match(made))


def some(rows):
    return [*rows[:SHOWN], *([f'and {len(rows) - SHOWN} more'] if len(rows) > SHOWN else [])]


def differences(usual, other, order, names):
    """What differs between the images of two orders."""
    if len(usual) != len(other):
        return [f'{len(usual)} images as usual, {len(other)} {order}']
    found = []
    for image, reordered in zip(usual, other):
        a, b = image.units, reordered.units
        sides = (('as usual', a, b), (order, b, a))
        for where, here, there in sides:
            if missing := sorted(here.keys() - there.keys()):
                found.append(f'units present only {where}: ' + '; '.join(some(missing)))
        differ = [name for name in a if name in b and a[name] != b[name]]
        for name in differ[:SHOWN]:
            found.append(f'unit {name}')
            for where, here, there in ((where, here[name], there[name]) for where, here, there in sides):
                asked = [f'{names.get(tag, tag)} {of}' for tag, of in sorted(here['asked'] - there['asked'])]
                found += [f'  asked only {where}: {line}' for line in some(asked)]
                found += [f'  present only {where}: {line}' for line in some(sorted((Counter(here['made']) - Counter(there['made'])).elements()))]
                if here['unknown'] > there['unknown']:
                    found.append(f'  reads that nobody knows only {where}')
        if len(differ) > SHOWN:
            found.append(f'and {len(differ) - SHOWN} more units')
    return found


def untrue(images_by_order):
    """What makes the comparison itself worth nothing, or is wrong in every order."""
    found = []
    for images in images_by_order.values():
        for image in images:
            found += [f'one name for two things: {clash}' for clash in some(image.clashes())]
            found += [f'not its own: {line}' for line in some([
                f'unit {name} made {made}' for name, unit in image.units.items() for made in unit['made'] if foreign(name, made)])]
    return [*dict.fromkeys(found)]


def turned(images_by_order):
    """For each scope with several units in one image, whether some order made them in another."""
    usual, *others = images_by_order.values()
    found = defaultdict(bool)
    for image, *reordered in zip(usual, *others):
        for scope, turn in image.turns.items():
            if len(turn) > 1:
                found[scope] |= any([*turn] != [*other.turns[scope]] for other in reordered)
    return found


class Orders:
    def __init__(self, kova, commands, work, jobs, repeat=lambda name, command: name):
        self.kova, self.commands, self.work, self.jobs, self.repeat = kova, commands, work, jobs, repeat
        self.names = questions()

    def run(self, program, command, folder, switches):
        root, dump, functions = folder / 'src', folder / 'units', folder / 'image'
        reuse.put(root, program.files)  # and no products of an earlier run
        dump.unlink(missing_ok=True)
        functions.unlink(missing_ok=True)
        kept = {name: value for name, value in os.environ.items() if not name.startswith(('KOVA_REUSE', 'KOVA_INTERNAL'))}
        env = kept | program.env | switches | {
            'XDG_CACHE_HOME': str(folder / 'cache'), 'KOVA_REUSE': 'off',
            'KOVA_INTERNAL_UNIT_READS': str(dump), 'KOVA_INTERNAL_RESULT_HASHES': str(functions)}
        if command == 'test':
            env['KOVA_INTERNAL_RESULT_HASHES_ONLY'] = '1'
        cwd = root / program.cwd
        argv = [str(self.kova), command, '--no-cache', program.targets.get(command, '.')]
        try:
            ran = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                 errors='replace', timeout=reuse.TIMEOUT)
        except subprocess.TimeoutExpired:
            ran = subprocess.CompletedProcess(argv, -signal.SIGKILL, '', f'no end after {reuse.TIMEOUT} s')
        products = {name: data for name, data in reuse.tree(root, skip=()).items() if 'kova-out/' in name}
        image = reuse.image(functions.read_text(errors='replace')) if functions.exists() else {}
        parts = {'exit': ran.returncode, 'output': ran.stdout, 'diagnostics': ran.stderr, 'products': products, **image}
        return reuse.Result(parts, ''), images(dump.read_text(errors='replace')) if dump.exists() else []

    def compare(self, program, command):
        """Prints what is wrong with one program under one command. How much was compared, whether it failed, and `turned`."""
        with tempfile.TemporaryDirectory(dir=self.work) as folder:
            ran = {order: self.run(program, command, Path(folder), switches) for order, switches in {'as usual': {}, **ORDERS}.items()}
            checked, _ = self.run(program, command, Path(folder), {'KOVA_INTERNAL_CHECK_BACKWARDS': '1'})
        usual, one = ran['as usual']
        wrong = []
        for order in ORDERS:
            result, other = ran[order]
            wrong += [f'{order}: {text}' for text in reuse.differences(usual, result, 'as usual', order)]
            wrong += differences(one, other, order, self.names)
        checked.parts['diagnostics'] = usual.parts['diagnostics']
        if sorted(checked.parts['output'].splitlines()) == sorted(usual.parts['output'].splitlines()):
            checked.parts['output'] = usual.parts['output']  # which files got types is told in the order of checking
        wrong += [f'{CHECKED}: {text}' for text in reuse.differences(usual, checked, 'as usual', CHECKED)]
        images_by_order = {order: found for order, (_, found) in ran.items()}
        wrong += untrue(images_by_order)
        code = usual.parts['exit']
        if code < 0 or program.must_build and code != 0:
            wrong.append(f'exit {code}: ' + usual.parts['diagnostics'][-2000:] + usual.parts['output'][-2000:])
        elif code == 0 and (program.must_build or usual.parts['products'] or usual.parts.get('functions')) and not one:
            wrong.append('no image was compared')
        counts = Counter(programs=1, images=len(one), units=sum(len(image.units) for image in one),
                         questions=sum(len(unit['asked']) for image in one for unit in image.units.values()),
                         unknown=sum(bool(unit['unknown']) for image in one for unit in image.units.values()))
        if wrong:
            print(f'DIFFERS {program.name}: {command}', *('  ' + line for line in wrong),
                  '  again: ' + self.repeat(program.name, command), sep='\n', flush=True)
        return counts, bool(wrong), turned(images_by_order)

    def mode(self, name, programs):
        """Every program under every command: how many failed."""
        failed, scopes = 0, defaultdict(bool)
        with ThreadPoolExecutor(self.jobs) as pool:
            work = [(command, pool.submit(self.compare, program, command)) for program in programs for command in self.commands]
            totals = defaultdict(Counter)
            for command, done in work:
                counts, wrong, differs = done.result()
                for scope, other in differs.items():
                    scopes[scope] |= other
                totals[command] += counts
                failed += wrong
        for command in self.commands:
            n = totals[command]
            print(f'{name}: {command}: {n["programs"]} programs, {n["images"]} images, {n["units"]} units ({n["unknown"]} not '
                  f'known), {n["questions"]} questions', flush=True)
            if not n['questions']:
                print(f'DIFFERS {name}: {command}: nothing was compared')
                failed += 1
        # One image may leave no choice, as where each function is found in the one before. A whole mode doesn't.
        if stuck := sorted(scope for scope, other in scopes.items() if not other) if len(programs) > 1 else []:
            print(f'DIFFERS {name}: in the same order every time: {", ".join(stuck)}')
            failed += 1
        return failed


def written(kova, **_):
    description = reuse_programs.described()
    for name, c in (('kit', False), ('kit-c', True)):
        yield reuse.Program(name, reuse.formatted(kova, reuse_programs.sources(description, c=c)), [], must_build=True)


def programs(kova, seed, n, only, **_):
    for program in reuse.programs(kova, seed, n, only):
        yield program


def packages(kova, **_):
    for manifest in sorted((ROOT / 'bench').glob('*/kova/kova.toml')):
        files = {path: data for path, data in reuse.tree(manifest.parent).items() if not Path(path).is_symlink()}
        yield reuse.Program(manifest.parent.parent.name, files, [])


MODES = {'written': (written, None), 'programs': (programs, 4), 'packages': (packages, None), 'cases': (reuse.cases, None)}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('modes', nargs='+', metavar='MODE[=N]')
    parser.add_argument('--seed', type=int)
    parser.add_argument('--only', help='one program, by its name')
    parser.add_argument('--commands', default=','.join(COMMANDS))
    parser.add_argument('--jobs', type=int, default=os.cpu_count())
    args = parser.parse_args(argv)
    seed = int(reuse.git('rev-parse', 'HEAD')[:8], 16) if args.seed is None else args.seed
    print(f'orders: seed {seed}, commands {args.commands}', flush=True)
    failed = 0
    with tempfile.TemporaryDirectory(prefix='kova-orders.', dir='/var/tmp') as work:
        for text in args.modes:
            name, _, count = text.partition('=')
            if name not in MODES:
                parser.error(f'unknown mode {name}')
            make, usual = MODES[name]
            n = int(count or usual or 0)

            def repeat(what, command, mode=f'{name}={n}' if n else name):
                return shlex.join(['python3', 'tools/incremental/orders.py', str(args.kova), mode, f'--seed={seed}',
                                   f'--only={what}', f'--commands={command}'])

            orders = Orders(args.kova.resolve(), args.commands.split(','), work, args.jobs, repeat)
            chosen = make(args.kova.resolve(), seed=seed, n=n, only=args.only, work=work)
            failed += orders.mode(name, [p for p in chosen if args.only in (None, p.name)])
    print(f'orders: {failed} failed' if failed else 'orders: passed')
    return int(failed != 0)


if __name__ == '__main__':
    sys.exit(main())
