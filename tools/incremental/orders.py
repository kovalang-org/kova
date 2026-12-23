#!/usr/bin/env python3
"""Compare what each unit of generated code read when the units are made in another order.

  python3 tools/incremental/orders.py KOVA MODE[=N]... [--seed=S] [--only=NAME] [--commands=build,test] [--jobs=J]

A unit is a function with its closures, loop passes and tasks, or a generated definition by itself (`cells::Unit`). A stored
unit is linked when all it read is the same, so each must note all it reads, whatever was made before it. Each program is
built again with its functions planned last to first and its units made last to first (KOVA_INTERNAL_UNITS_BACKWARDS). Both must

  - end alike: exit code, output, products byte for byte, a test's image function by function;
  - make the same units, each of which asked the same questions and made the same definitions, all of them named for it.

A read that is noted only by the unit that asked first, or for a unit that happened to be made before, differs. One that is
noted by no unit in either order doesn't show here: `src/cells` leaves no way to read without noting.

A third build checks the function bodies last to first (KOVA_INTERNAL_CHECK_BACKWARDS) and must end like the first. Types and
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
import subprocess
import sys
import tempfile

sys.path[:0] = [str(Path(__file__).parent)]
import reuse  # noqa: E402
import reuse_programs  # noqa: E402

ROOT = reuse.ROOT
COMMANDS = ('build', 'test')
ORDERS = {'forwards': {}, 'backwards': {'KOVA_INTERNAL_UNITS_BACKWARDS': '1'},
          'checked backwards': {'KOVA_INTERNAL_CHECK_BACKWARDS': '1'}}
SHOWN = 6  # of each kind of difference


def questions():
    """Each question's name by its number in a dump."""
    source = (ROOT / 'src/cells/cells.kova').read_text()
    return {number: name for name, number in re.findall(r'Question\.(\w+) => return (\d+)', source)}


def units(dump):
    """The units of the images in a dump, each with how often its reads weren't all known, what it asked and what it made."""
    images = []
    for line in dump.splitlines():
        kind, *row = line.split('\t')
        if kind == 'image':
            images.append({})
        elif kind == 'unit':
            unit = images[-1].setdefault(row[1], {'unknown': 0, 'asked': set(), 'made': []})
            unit['unknown'] += row[0] == 'unknown'
        elif kind == 'asked':
            unit['asked'].add(tuple(row))
        elif kind == 'made':
            unit['made'].append(row[0])
        else:
            raise ValueError(f'a line of the units: {line!r}')
    for image in images:
        for unit in image.values():
            unit['made'].sort()
    # The images of a command may be made side by side.
    return sorted(images, key=lambda image: sorted(image))


# What a unit of each kind makes, by how the names of its definitions begin before the unit's own name. A closure is named
# for all it is in: `c1.c0.f` is the second in the first of f.
OWN = {'function': r'kova |core closure (c\d+\.)+|(core blocking [br]|core continuation \d+_|core task \d+\.\w+\.)(c\d+\.)*',
       'cleanup': 'core cleanup ', 'table': 'core witness ', 'method': 'core witness method ',
       'adapter': '', 'recipe': '', 'inbound': ''}
CLOSURE = re.compile(r'core closure c\d+\.')  # a function's own: it may not be a unit by itself


def foreign(name, made):
    """Whether a definition isn't the unit's own by its name."""
    kind, _, of = name.partition(' ')
    if kind == 'startup':
        return False
    return not (made.endswith(of) and re.fullmatch(OWN[kind], made[:-len(of)])) or kind == 'adapter' and bool(CLOSURE.match(made))


def some(rows):
    return [*rows[:SHOWN], *([f'and {len(rows) - SHOWN} more'] if len(rows) > SHOWN else [])]


def differences(one, other, names):
    """What differs between the images of two orders, and which units made what isn't theirs."""
    if len(one) != len(other):
        return [f'{len(one)} images forwards, {len(other)} backwards']
    found = []
    for a, b in zip(one, other):
        for where, here, there in (('forwards', a, b), ('backwards', b, a)):
            if missing := sorted(here.keys() - there.keys()):
                found.append(f'units made only {where}: ' + '; '.join(some(missing)))
        differ = [name for name in a if name in b and a[name] != b[name]]
        for name in differ[:SHOWN]:
            found.append(f'unit {name}')
            for where, here, there in (('forwards', a[name], b[name]), ('backwards', b[name], a[name])):
                asked = [f'{names.get(tag, tag)} {of}' for tag, of in sorted(here['asked'] - there['asked'])]
                found += [f'  asked only {where}: {line}' for line in some(asked)]
                found += [f'  made only {where}: {line}' for line in some(sorted((Counter(here['made']) - Counter(there['made'])).elements()))]
                if here['unknown'] > there['unknown']:
                    found.append(f'  reads that nobody knows only {where}')
        if len(differ) > SHOWN:
            found.append(f'and {len(differ) - SHOWN} more units')
        strangers = [f'unit {name} made {made}' for name, unit in a.items() for made in unit['made'] if foreign(name, made)]
        found += [f'not its own: {line}' for line in some(strangers)]
    return found


class Orders:
    def __init__(self, kova, commands, work, jobs, repeat=lambda name, command: name):
        self.kova, self.commands, self.work, self.jobs, self.repeat = kova, commands, work, jobs, repeat
        self.names = questions()

    def run(self, program, command, folder, order):
        root, dump, functions = folder / 'src', folder / f'units.{order}', folder / 'image'
        reuse.put(root, program.files)  # and no products of an earlier run
        functions.unlink(missing_ok=True)
        kept = {name: value for name, value in os.environ.items() if not name.startswith(('KOVA_REUSE', 'KOVA_INTERNAL'))}
        env = kept | program.env | ORDERS[order] | {
            'XDG_CACHE_HOME': str(folder / 'cache'), 'KOVA_REUSE': 'off',
            'KOVA_INTERNAL_UNIT_READS': str(dump), 'KOVA_INTERNAL_RESULT_HASHES': str(functions)}
        if command == 'test':
            env['KOVA_INTERNAL_RESULT_HASHES_ONLY'] = '1'
        cwd = root / program.cwd
        argv = [str(self.kova), command, '--no-cache', program.targets.get(command, '.')]
        ran = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                             errors='replace', timeout=reuse.TIMEOUT)
        products = {name: data for name, data in reuse.tree(root, skip=()).items() if 'kova-out/' in name}
        image = reuse.image(functions.read_text(errors='replace')) if functions.exists() else {}
        parts = {'exit': ran.returncode, 'output': ran.stdout, 'diagnostics': ran.stderr, 'products': products, **image}
        return reuse.Result(parts, ''), units(dump.read_text(errors='replace')) if dump.exists() else []

    def compare(self, program, command):
        """What is wrong with one program under one command, and how many units and questions were compared."""
        with tempfile.TemporaryDirectory(dir=self.work) as folder:
            (forwards, one), (backwards, other), (checked, _) = (self.run(program, command, Path(folder), order) for order in ORDERS)
        checked.parts['diagnostics'] = forwards.parts['diagnostics']
        if sorted(checked.parts['output'].splitlines()) == sorted(forwards.parts['output'].splitlines()):
            checked.parts['output'] = forwards.parts['output']  # which files got types is told in the order of checking
        wrong = [text.replace('clean', 'forwards').replace('reusing', order) for order, result in
                 (('backwards', backwards), ('checked backwards', checked)) for text in reuse.differences(forwards, result)]
        code = forwards.parts['exit']
        if code < 0 or program.must_build and code != 0:
            wrong.append(f'exit {code}: ' + forwards.parts['diagnostics'][-2000:] + forwards.parts['output'][-2000:])
        wrong += differences(one, other, self.names)
        counts = Counter(programs=1, images=len(one), units=sum(map(len, one)),
                         questions=sum(len(unit['asked']) for image in one for unit in image.values()),
                         unknown=sum(bool(unit['unknown']) for image in one for unit in image.values()))
        if wrong:
            print(f'DIFFERS {program.name}: {command}', *('  ' + line for line in wrong),
                  '  again: ' + self.repeat(program.name, command), sep='\n', flush=True)
        return counts, bool(wrong)

    def mode(self, name, programs):
        """Every program under every command: how many failed."""
        failed = 0
        with ThreadPoolExecutor(self.jobs) as pool:
            work = [(command, pool.submit(self.compare, program, command)) for program in programs for command in self.commands]
            totals = defaultdict(Counter)
            for command, done in work:
                counts, wrong = done.result()
                totals[command] += counts
                failed += wrong
        for command in self.commands:
            n = totals[command]
            print(f'{name}: {command}: {n["programs"]} programs, {n["images"]} images, {n["units"]} units ({n["unknown"]} not '
                  f'known), {n["questions"]} questions', flush=True)
            if not n['questions']:
                print(f'DIFFERS {name}: {command}: nothing was compared')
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
