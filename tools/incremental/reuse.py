#!/usr/bin/env python3
"""Compare commands that reuse what an earlier build stored with clean ones.

  python3 tools/incremental/reuse.py KOVA MODE[=N]... [--seed=S] [--only=NAME] [--commands=check,build,test]

The first build of a program fills a store; then the program is edited, and each command runs clean and reusing. Both
must end alike: exit code, output, rewritten sources, verdicts, products byte for byte and a test's image function by
function. Reuse must also be real: a command that starts over, or a mode that reuses too little, fails.

modes:
  written       the edits below, most of them made to one program that has every kind of generated code
  programs=N    N generated programs, four random changes each
  random=N      N random edits of this repository's Kova programs
  commits=N     the last N commits that changed the compiler, all from the store of the commit before them
                (or commits=BASE..LAST)
  cases         every test case, twice from one store

A run is decided by its seed, by default taken from the checked-out commit. A failure prints the command that repeats it.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
import difflib
import hashlib
from itertools import islice
import os
from pathlib import Path
import random
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading

sys.path[:0] = [str(Path(__file__).parent), str(Path(__file__).parents[1]), str(Path(__file__).parents[1] / 'gate')]
import cached_builds  # noqa: E402
import mutate  # noqa: E402
import reuse_programs  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]

# ── What the lanes know of the compiler's reuse ──────────────────────────────────────────────
# The commands that reuse. While there are none, `fast` and `build-pairs` run no lane, only the comparer's own test
# (tools/test_reuse_lanes.py). Naming one here turns its lanes on.
USED_BY = ('check',)
FLAGS = {'check': (), 'build': ('--no-cache',), 'test': ('--no-cache',)}  # nothing else is reused


def switches(store):
    """The environment of a command that fills or reuses `store`, whatever the program's size; of a clean one for None."""
    return {'KOVA_INTERNAL_REUSE_REPORT': '1'} | (
        {'KOVA_INTERNAL_REUSE': 'off'} if store is None else {'KOVA_INTERNAL_REUSE_DIR': str(store), 'KOVA_INTERNAL_REUSE_MIN': '0'})


# A clean check also records what its results rest on, and the compiler stops where a unit read a type that no answer it
# recorded told of (src/checker/untold_types.kova).
PROVE_READS = {'KOVA_INTERNAL_RECORD_READS': '1', 'KOVA_INTERNAL_RECORD_TYPES': '1'}
REPORT = re.compile(r'^reuse: .*\n?', re.M)  # the lines the switches add to standard error


def counted(report):
    """What a reusing command says it did."""
    found = Counter(restarts=report.count('reuse: starting again'))
    for checked, kept in re.findall(r'(\d+) bodies checked, (\d+) skipped', report):
        found.update(checked=int(checked), kept=int(kept))
    for linked, every in re.findall(r'linked (\d+) of (\d+) definitions', report):
        found.update(linked=int(linked), compiled=int(every) - int(linked))
    found.update(asked=len(re.findall(r'all \d+ questions asked again', report)))
    return found
# ─────────────────────────────────────────────────────────────────────────────────────────────


COMMANDS = tuple(FLAGS)
MADE = {'check': 'sources', 'build': 'products', 'test': 'functions'}  # what each must show of some program
TIMEOUT = 1200


@dataclass
class Edit:
    name: str
    files: dict  # the whole program after it: text or bytes by path
    cwd: str = '.'  # where the command runs
    what: str = ''  # what a random edit does


@dataclass
class Program:
    """A program, the store its first build fills, and edits of it that reuse that store."""
    name: str
    files: dict
    edits: list
    cwd: str = '.'
    targets: dict = field(default_factory=dict)  # by command; the package itself if not named
    env: dict = field(default_factory=dict)
    run_tests: bool = False  # else a test's image is compared, and nothing runs
    must_build: bool = False
    least: float | None = None  # the share of bodies kept and definitions linked that each edit must pass, if any


@dataclass
class Result:
    parts: dict
    report: str


def tree(root, skip=('kova-out', '.git')):
    return {str(p.relative_to(root)): p.read_bytes() for p in root.rglob('*')
            if p.is_file() and not set(skip) & set(p.relative_to(root).parts)}


def put(root, files):
    """Make `root` hold just `files`, touching only what differs."""
    files = {path: text.encode() if isinstance(text, str) else text for path, text in files.items()}
    there = tree(root, skip=('.git',))
    for path in there.keys() - files.keys():
        (root / path).unlink()
        for folder in (root / path).parents:  # an empty directory is no module
            if folder == root or any(folder.iterdir()):
                break
            folder.rmdir()
    for path, data in files.items():
        if there.get(path) != data:
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_bytes(data)


def image(dump):
    """A test image's functions by name, and the order of its parts."""
    functions, order = {}, {}
    for line in dump.splitlines():
        kind, *row = line.split('\t')
        if kind == 'frag':
            functions.setdefault(' '.join(row[:2]), []).append(row[3:])
        else:
            order[' '.join([kind, *row[:3]])] = row[3:]
    return {'functions': functions, 'order': order}


class Runner:
    """Runs one command on a program. The store is filled in one directory and reused in another, as worktrees do."""

    def __init__(self, kova, folder, program, command):
        self.first, self.other = folder / 'first', folder / 'other'
        self.store, self.dump = folder / 'store', folder / 'image'
        self.program, self.command = program, command
        self.argv = [str(kova), command, *FLAGS[command], program.targets.get(command, '.')]
        kept = {name: value for name, value in os.environ.items() if not name.startswith('KOVA_INTERNAL')}
        self.env = kept | {'XDG_CACHE_HOME': str(folder / 'cache')} | program.env
        self.git = folder / 'git'  # of both directories
        for path in (self.git, self.first, self.other, self.store):
            path.mkdir(parents=True)

    def run(self, edit, *, reuse, fill=False):
        """`fill`: in the directory whose build fills the store."""
        root = self.first if fill else self.other
        put(root, edit.files)  # and no products of an earlier run
        cwd = root / edit.cwd
        (cwd / '.git').write_text(f'gitdir: {self.git}\n')
        env = self.env | switches(self.store if reuse else None)
        if self.command == 'check' and not reuse:
            env |= PROVE_READS
        if self.command == 'test':
            env['KOVA_INTERNAL_RESULT_HASHES'] = str(self.dump)
            if not self.program.run_tests:
                env['KOVA_INTERNAL_RESULT_HASHES_ONLY'] = '1'
        self.dump.unlink(missing_ok=True)
        try:
            ran = subprocess.run(self.argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                 errors='replace', timeout=TIMEOUT)
            code, out, err = ran.returncode, ran.stdout, ran.stderr
        except subprocess.TimeoutExpired:
            code, out, err = f'none after {TIMEOUT} s', '', ''
        products = {str(p.relative_to(cwd)): hashlib.sha256(p.read_bytes()).hexdigest()
                    for p in (cwd / 'kova-out').rglob('*') if p.is_file()}
        dump = self.dump.read_text(errors='replace') if self.dump.exists() else ''
        parts = {'exit': code, 'output': out, 'diagnostics': REPORT.sub('', err), 'sources': tree(root),
                 'products': products, **image(dump)}
        return Result(parts, ''.join(REPORT.findall(err)))


def differences(clean, reused, one='clean', other='reusing'):
    """Each part that differs, with what in it does."""
    found = []
    for part, want in clean.parts.items():
        got = reused.parts[part]
        if want == got:
            continue
        if isinstance(want, dict):
            names = sorted(name for name in want.keys() | got.keys() if want.get(name) != got.get(name))
            found.append(f'{part}: {len(names)} differ: {", ".join(names[:4])}')
        elif isinstance(want, str):
            lines = difflib.unified_diff(want.splitlines(), got.splitlines(), one, other, lineterm='', n=1)
            found.append(f'{part}:\n' + '\n'.join('    ' + line[:300] for line in islice(lines, 40)))
        else:
            found.append(f'{part}: {one} {want}, {other} {got}')
    return found


def shares(counts):
    """Of the bodies, those not checked; of the definitions, those not compiled; each None if none is reported."""
    return {what: counts[a] / (counts[a] + counts[b]) if counts[a] + counts[b] else None
            for what, a, b in (('bodies kept', 'kept', 'checked'), ('definitions linked', 'linked', 'compiled'))}


def unusable(clean):
    """Why a clean run shows nothing, so that a reusing one that ends the same way proves nothing."""
    code, counts = clean.parts['exit'], counted(clean.report)
    if not isinstance(code, int) or code < 0:
        return [f'the clean run crashed or never ended: exit {code}']
    if counts['kept'] or counts['linked']:
        return ['the clean run reused: ' + clean.report.strip()]
    return []


def judge(command, clean, reused, least):
    """What is wrong with a reusing command, and what it did."""
    counts = counted(reused.report)
    wrong = unusable(clean) + differences(clean, reused)
    if counts['restarts']:
        wrong.append('started over: ' + reused.report.strip())
    # Where no declaration changed a check asks no question. Under the report's switch it asks them all at the end.
    wrong += re.findall(r'^reuse: (wrong: .*)', reused.report, re.M)
    if reused.report.count('reuse: no declaration changed') != counts['asked']:
        wrong.append('not all that no question was asked for was looked at again')
    if clean.parts['exit'] == 0:
        wrong += too_little(command, counts, least)
    return wrong, counts


def too_little(command, counts, least):
    found = shares(counts)
    if least is None:
        return []
    if command == 'check':
        del found['definitions linked']
    return [f'{what}: {share or 0:.0%}, more than {least:.0%} expected' for what, share in found.items() if (share or 0) <= least]


class Lanes:
    def __init__(self, kova, commands, work, jobs, *, verbose=False, repeat=lambda name, command: name):
        self.kova, self.commands, self.work, self.jobs = kova, commands, work, jobs
        self.verbose, self.repeat = verbose, repeat
        self.lock = threading.Lock()
        self.failed = 0

    def say(self, *lines):
        with self.lock:
            print(*lines, sep='\n', flush=True)

    def fail(self, program, edit, command, wrong):
        with self.lock:
            self.failed += 1
            name = edit.name or program.name
            print(f'STALE {name}: {command}', *(['  after: ' + edit.what] if edit.what else []), *('  ' + line for line in wrong),
                  '  again: ' + self.repeat(name, command), sep='\n', flush=True)

    def compare(self, program, command):
        """One program under one command: fill, then the edits from that store. What the reusing commands did."""
        totals = Counter()
        with tempfile.TemporaryDirectory(dir=self.work) as folder:
            runner = Runner(self.kova, Path(folder), program, command)
            base = Edit('', program.files, program.cwd)
            clean = runner.run(base, reuse=False, fill=True)
            if clean.parts['exit'] != 0 and program.must_build:
                self.fail(program, base, command, ['the program must build: ' + clean.parts['diagnostics'] + clean.parts['output']])
                return totals
            wrong = unusable(clean) + differences(clean, runner.run(base, reuse=True, fill=True))
            if wrong:
                self.fail(program, base, command, ['while filling', *wrong])
            for edit in program.edits:
                clean = runner.run(edit, reuse=False)
                reused = runner.run(edit, reuse=True)
                wrong, counts = judge(command, clean, reused, program.least)
                built = clean.parts['exit'] == 0
                totals.update(counts, runs=1, built=built, shown=built and bool(clean.parts[MADE[command]]))
                if differences(clean, reused):  # reuse isn't to blame if a clean run doesn't repeat itself
                    again = differences(clean, runner.run(edit, reuse=False))
                    wrong += ['two clean runs differ too:', *again] if again else []
                if wrong:
                    self.fail(program, edit, command, wrong)
                elif self.verbose:
                    self.say(f'ok {edit.name}: {command}: ' + ('' if built else 'refused; ')
                             + ', '.join(f'{n} {what}' for what, n in counts.items()))
        return totals

    def mode(self, name, programs, least):
        """Every program under every command. `least`: the share that all of it together must reuse; None for any."""
        with ThreadPoolExecutor(self.jobs) as pool:
            work = [(command, pool.submit(self.compare, program, command)) for program in programs for command in self.commands]
            totals = {command: Counter() for command in self.commands}
            for command, done in work:
                totals[command].update(done.result())
        for command, n in totals.items():
            self.say(f'{name}: {command}: {n["runs"]} edits, {n["built"]} build; bodies kept {n["kept"]}, checked '
                     f'{n["checked"]}; definitions linked {n["linked"]}, compiled {n["compiled"]}; {n["restarts"]} restarts; '
                     f'questions asked again by {n["asked"]}')
            if not n['runs']:
                wrong = ['nothing was compared']
            elif least is not None and not n['shown']:  # a library has no products, but not every program is one
                wrong = [f'no program builds with {MADE[command]} to compare']
            else:
                wrong = too_little(command, n, least)
            for line in wrong:
                self.failed += 1
                self.say(f'STALE {name}: {command}: {line}')


# ── The modes ────────────────────────────────────────────────────────────────────────────────

def formatted(kova, files):
    """The sources as a development command leaves them: generated ones aren't always formatted."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder) / 'src'
        root.mkdir()
        put(root, files)
        subprocess.run([str(kova), 'check', '.'], cwd=root, stdin=subprocess.DEVNULL, capture_output=True,
                       env=os.environ | switches(None) | {'XDG_CACHE_HOME': folder})
        return tree(root)


def replaced(files, *changes):
    """`files` after (path, old, new) replacements, each of a text that occurs once."""
    files = dict(files)
    for path, old, new in changes:
        if files[path].count(old) != 1:
            raise ValueError(f'{path} must hold this once: {old!r}')
        files[path] = files[path].replace(old, new)
    return files


LOW, MID, TOP, SITES, WAYS = (f'src/{name}/{name}.kova' for name in ('low', 'mid', 'top', 'sites', 'ways'))
WHOLE = 'src/whole/whole.kova'
INNER = '    pub a: i64 = 1,\n    pub b: i64 = 2,\n'
END = '    return out\n'


def described_edits():
    """Changes to the description of the written program: a function from it to the changed one."""
    def with_(name, **new):
        return name, lambda d: d | new

    return [
        with_('an interface method takes one more parameter', work=[('z', 'i64'), ('p', 'i64'), ('q', 'String')]),
        with_('an interface method returns another type',
              methods=[('one', 'i64'), ('two', 'i64'), ('three', 'String'), ('four', 'i64'), ('five', 'u8')]),
        with_('an interface drops its first method', base=['two']),
        with_('an extending interface drops its first method', child=['four']),
        with_('an interface gains a first method', base=['five', 'one', 'two']),
        with_('interface methods trade places', base=['two', 'one'], child=['four', 'three']),
        with_('a method moves to the interface extended', base=['one', 'two', 'three'], child=['four']),
        with_('two interfaces trade methods', base=['three', 'four'], child=['one', 'two']),
        with_('the import names the other module of that name', use=1),
        with_('a field moves in a struct that keys a map', S=[('b', 'String'), ('a', 'i64')]),
        with_('a variant gains a field', E=[[('n', 'i32'), ('more', 'String'), ('text', 'String')], [('on', 'bool')]]),
        with_('a closure, an iterator and a task take one more parameter', closure=[('z', 'S'), ('p', 'i64')],
              iterator=[('z', 'String'), ('p', 'i64')], task=[('z', 'S'), ('p', 'i64')]),
    ]


def text_edits():
    """Edits of the written program's text, as `replaced` takes them; None as a file's text removes it."""
    first = 'src/low/more.kova', None, 'pub fn (g: Guard).count() i64 {\n    return g.n\n}\n'
    operator = ('src/lone/lone.kova', None, 'pub struct Lone {\n    pub x: i64,\n}\n\n'
                'pub fn (a: Lone) + (b: Lone) Lone {\n    return Lone{ x: a.x + b.x }\n}\n')
    return [
        ('nothing', []),
        # What a body reads only through another declaration's value, layout or property.
        ('a constant three away', [(LOW, 'BASE: i64 = 3', 'BASE: i64 = 4')]),
        ('a constant used as an array length', [(LOW, 'SIZE: usize = 4', 'SIZE: usize = 5'),
                                                (TOP, '[2, 2, 2, 2, 2]', '[2, 2, 2, 2, 2, 2]')]),
        ('a field added first, two structs deep', [(LOW, INNER, '    pub c: u8 = 3,\n' + INNER)]),
        ('a String added, two structs deep', [(LOW, INNER, INNER + '    pub c: String = "c",\n')]),
        ('variants trade places', [(LOW, '    Red,\n    Green,\n', '    Green,\n    Red,\n')]),
        # Names that now mean something else.
        ('the import names another module with the same functions', [(TOP, 'import kit::x::pick', 'import kit::y::pick')]),
        ('the first method of a type, in a new file', [first]),
        ('the first operator of a module nobody imports', [operator]),
        ('a function named like a local', [(SITES, 'fn pick(', 'fn sum() i64 {\n    return 1\n}\n\nfn pick(')]),
        ('a function moves to another file, same line', [('src/x/pick/other.kova', None, 'pub fn pick() i64 {\n    return 1\n}\n'),
                                                         ('src/x/pick/pick.kova', 'pub fn pick() i64 {\n    return 1\n}\n',
                                                          '// Moved.\n')]),
        # Places in code: panics and traces name them.
        ('a line added above a closure, an iterator and a task', [(SITES, 'import std\n', 'import std\n\n// Down.\n')]),
        # Generated and shared code.
        ('an operator changes', [('src/types/types.kova', 'if a.x == b.x {', 'if a.x != b.x {')]),
        ('a generic function changes', [(WAYS, 'if a < b {\n        return b\n    }\n    return a',
                                         'if b < a {\n        return a\n    }\n    return b')]),
        ('a generic function is used with another type', [
            (WHOLE, END, '    var names = List<String>.from(["n"])\n    out->append(ways::last(mut names) ?? "")\n' + END)]),
        ('calls trade places', [(WHOLE, 'var out = ""\n    out->append("${both::all()}\\n")\n    out->append("${far::all()}\\n")\n',
                                 'var out = ""\n    out->append("${far::all()}\\n")\n    out->append("${both::all()}\\n")\n')]),
        # Diagnostics, of this body and of others.
        ('an error in one body', [(TOP, 'return h.tail', 'return h.tale')]),
        ('the only call of a function goes', [(TOP, ' ${picked()}', '')]),
        # The command formats the file, and calls what nothing called when the store was filled.
        ('an unformatted call of an uncalled function', [(WHOLE, END, '    out->append("${ways::uncalled(  3)}")\n' + END)]),
    ]


def c_edits():
    return [
        ('nothing, with C', []),
        ('a C macro\'s value', [('c.h', 'LIMIT 7', 'LIMIT 8')]),
        ('a nested C struct gains a field', [('c.h', 'int32_t b; }', 'int32_t b; int32_t c; }')]),
        ('a C function\'s body', [('c.h', 'x * 2', 'x * 4')]),
    ]


def edited(files, changes):
    files = dict(files)
    for path, old, new in changes:
        if old is None:
            files[path] = new
        else:
            files = replaced(files, (path, old, new))
    return files


def elsewhere():
    """One program in two worktrees, whose dependency is at another depth: panics name its files as spelled there."""
    main = 'import std\nimport std::stdout\nimport lib::m\n\nfn same() i64 {\n    return 1\n}\n\n' \
        'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${m::halve(4, 2)} ${same()}\\n", io)\n}\n'
    test = 'import std::testing\nimport lib::m\n\ntest "halve" {\n    testing::expect(m::halve(4, 2) + same() == 3)\n}\n'
    library = {'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\npublic = ["m"]\n',
               'lib/src/m/m.kova': 'pub fn halve(n: i64, by: i64) i64 {\n    return n / by\n}\n'}

    def at(place, path):
        return library | {f'{place}/kova.toml': f'name = "app"\nversion = "0.1.0"\n\n[deps]\nlib = {{ path = "{path}" }}\n',
                          f'{place}/src/main.kova': main, f'{place}/src/main.test.kova': test}

    return Program('worktrees', at('one', '../lib'), [
        Edit('another worktree', at('x/y/two', '../../../lib'), 'x/y/two')], cwd='one', run_tests=True, must_build=True, least=0)


def elsewhere_with_c():
    """One package with C in two worktrees: C spells a type with no name by the path of its header."""
    files = {
        'kova.toml': 'name = "app"\nversion = "0.1.0"\n',
        'c.h': '#include "src/pair.h"\n',
        'src/pair.h': '#include <stdint.h>\ntypedef struct {\n    int32_t left;\n    struct {\n        int32_t inner;\n    } right;\n} pair;\n'
        'static inline int32_t left_of(pair p) { return (int32_t)p.left; }\n',
        'src/main.kova': 'import std\nimport std::stdout\nimport c\n\n#c(never_blocks)\nfn left() i32 {\n    var p = c::pair.zero()\n    p.left = 3\n    let was: i32 = p.left\n    return c::left_of(p) + was\n}\n\n'
        'fn one() i32 {\n    return 1\n}\n\nfn two() i32 {\n    return 2\n}\n\n'
        'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${left()} ${one()} ${two()}\\n", io)\n}\n'}

    def at(place):
        return {f'{place}/{path}': text for path, text in files.items()}

    other = at('x/y/three')
    other['x/y/three/src/pair.h'] = files['src/pair.h'].replace('int32_t left;', 'int64_t left;')
    yield Program('worktrees with C', at('one'), [Edit('another worktree of a package with C', at('x/y/two'), 'x/y/two')],
                  cwd='one', must_build=True, least=3 / 4)
    yield Program('worktrees with other C', at('one'), [
        Edit('another worktree, where a struct with no name has another member', other, 'x/y/three')], cwd='one')


def keyed():
    """A generated function that reads a field's mark. Apart from the kit, since std::json is much code."""
    main = 'import std\nimport std::json\nimport std::serde\nimport std::stdout\n\n' \
        'struct Note implements serde::Serialize {\n    id: i64 #key("id"),\n}\n\n' \
        'pub fn text() String {\n    let made: String!serde::SerializeError = json::serialize(Note{ id: 1 })\n' \
        '    if made.error != null {\n        return "failed"\n    }\n    return made\n}\n\n' \
        'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${text()}\\n", io)\n}\n'
    files = {'kova.toml': 'name = "keyed"\nversion = "0.1.0"\n', 'src/main.kova': main,
             'src/main.test.kova': 'import std::testing\n\ntest "text" {\n    testing::expect(text().len() != 0)\n}\n'}
    changed = replaced(files, ('src/main.kova', '#key("id")', '#key("number")'))
    return Program('keyed', files, [Edit('a key of a serialized field', changed)], run_tests=True, must_build=True)


def passes():
    """Bodies that stay the same, whose calls decide what the passes over the whole package say of others."""
    main = 'src/main.kova'
    files = {path: text.decode() for path, text in tree(Path(__file__).with_name('passes')).items()}
    texts = [
        ('nothing, with a capability only passed on', []),
        ('the only C call behind a mark goes', [(main, 'return c::twice(4)', 'return i32(c::ONE)')]),
        ('a mark is right by another way', [(main, 'return inner()', 'return 1 + inner()')]),
        ('an error in what `main` reaches through others', [(main, 'return 1\n', 'return one\n')]),
        ('an error in what nothing reaches', [(main, 'return 2\n', 'return two\n')]),
        ('a capability lacks two calls away', [(main, 'return 3\n', 'if time::sleep(0s, io).error != null {}\n    return 3\n')]),
        ('no function value fixes a signature any more', [(main, 'call(waits, io)', 'waits(io)')]),
    ]
    return Program('passes', files, [Edit(what, edited(files, change)) for what, change in texts], run_tests=True, must_build=True)


def unread():
    """A file that stays the same, whose bodies an earlier check left unread, has a say in what is said of others."""
    names, uses, main = 'src/names.kova', 'src/uses.kova', 'src/main.kova'
    files = {
        'kova.toml': 'name = "unread"\nversion = "0.1.0"\n',
        names: 'const WIDTH: usize = 4\nconst PLACES: usize = 2\nconst LIMIT: i64 = 3\nconst SPARE: i64 = 5\n\n'
        'struct Held {\n    n: i64,\n}\n\nstruct Other {\n    n: i64,\n}\n\n'
        'fn grow(all: mut List<i64>, n: i64) {\n    all->push(n)\n}\n\nfn spare() i64 {\n    return SPARE + Other{ n: 1 }.n\n}\n',
        uses: 'import unread::far\nimport unread::far::deep\n\n'
        'fn shown(x: f64, n: i64) String {\n    return "${n:>WIDTH$} ${x:.PLACES$} ${LIMIT}"\n}\n\n'
        'fn held() i64 {\n    let h = Held{ n: LIMIT }\n    return h.n + far::one() + deep::two()\n}\n\n'
        'fn grown() usize {\n    var all = List<i64>.new()\n    grow(mut all, 1)\n    grow(mut all, LIMIT)\n    return all.len()\n}\n',
        'src/far/far.kova': 'pub fn one() i64 {\n    return 1\n}\n',
        'src/far/deep/deep.kova': 'pub fn two() i64 {\n    return 2\n}\n',
        main: 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n'
        '    try stdout::print("${shown(1.0, 2)} ${held()} ${grown()} ${spare()}\\n", io)\n}\n'}
    texts = [
        ('nothing, with names in bodies left unread', []),
        ('a constant and a type lose their only use', [(names, 'SPARE + Other{ n: 1 }.n', '5')]),
        ('a constant that only an unread body reads is wrong', [(names, 'LIMIT: i64 = 3', 'LIMIT: i64 = "3"')]),
        ('a width that only an unread body reads is wrong', [(names, 'WIDTH: usize = 4', 'WIDTH: usize = -4')]),
        ('a constant that unread bodies read goes', [(names, 'const LIMIT: i64 = 3\n', '')]),
        ('a type that an unread body makes goes', [(names, 'struct Held {\n    n: i64,\n}\n\n', '')]),
        ('a function whose callers are unread changes its parameters', [
            (names, 'n: i64) {\n    all->push(n)', 'n: i64, m: i64) {\n    all->push(n + m)')]),
        ('a parameter whose callers are unread must be `mut`', [
            (names, 'n: i64) {\n    all->push(n)', 'n: i64) {\n    n += 1\n    all->push(n)')]),
        ('a borrow whose callers are unread is changed', [(names, 'all: mut List<i64>', 'all: List<i64>')]),
        ('a function that is called with no `Io` needs one', [
            (names, 'fn spare() i64 {\n', 'fn spare() i64 {\n    if time::sleep(0s, io).error != null {}\n')]),
        ('a type named as one of the habits', [(names, 'struct Other', 'struct Box {\n    n: i64,\n}\n\nstruct Other')]),
        ('a type with a small first letter', [(names, 'struct Other', 'struct other_one {\n    n: i64,\n}\n\nstruct Other')]),
        ('a module that an unread body names goes', [('src/far/far.kova', 'pub fn one', 'fn one')]),
    ]
    return Program('unread', files, [Edit(what, edited(files, change)) for what, change in texts], must_build=False)


def callers():
    """An error in a body that an earlier check left unread, whose fix is looked for in the calls of every other body."""
    low = 'src/low.kova'
    files = {
        'kova.toml': 'name = "callers"\nversion = "0.1.0"\n',
        low: 'import std\n\nfn helper(n: i64) i64 {\n    return n\n}\n',
        # A message in `first` looks through this file while it is open, one in `zone` once it is closed, for `other`.
        'src/mid.kova': 'import std\n\nfn first(io: std::Io) i64 {\n    if io.timed_out() {\n        return 0\n    }\n    return helper(1)\n}\n\n'
        'fn plain() i64 {\n    return helper(2)\n}\n\nfn other() i64 {\n    return zone() + plain()\n}\n',
        # The text of a string with an escape isn't in the source as it stands.
        'src/zed.kova': 'fn quoted() String {\n    return "a \\"b\\" ${helper(3)}"\n}\n\nfn zone() i64 {\n    return helper(4)\n}\n',
        'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n'
        '    try stdout::print("${first(io)} ${other()} ${quoted()}\\n", io)\n}\n'}
    texts = [(f'a function called from bodies left unread takes `{word}`', [(low, 'n: i64)', f'n: i64, {word}: std::{word.title()})')])
             for word in ('io', 'cpu')]
    return Program('callers', files, [Edit(what, edited(files, change)) for what, change in texts], must_build=True)


def around():
    """What no text of a source says of it: its name, and its module in the manifest."""
    manifest = 'name = "around"\nversion = "0.1.0"\npublic = ["near"]\n'
    files = {
        'kova.toml': manifest,
        'src/near/near.kova': 'pub fn one() i64 {\n    return 1\n}\n',
        'src/near/spare.kova': 'pub fn two() i64 {\n    return one() + 1\n}\n',
        'src/main.kova': 'import std\nimport std::stdout\nimport around::near\n\n'
        'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${near::one()}\\n", io)\n}\n'}
    renamed = {path.replace('spare.kova', 'spare.test.kova'): text for path, text in files.items()}
    return Program('around', files, [
        Edit('a module is public no more', files | {'kova.toml': manifest.replace('public = ["near"]\n', '')}),
        Edit('a file becomes one of tests', renamed)], must_build=True, least=None)


def endless():
    """Instances without end, blamed on the function that a body that stays the same has a say in."""
    def layer(name, other):
        return (f'struct {name}<T> implements Grow if T: std::Clone {{\n    inner: T,\n}}\n\n'
                f'fn (x: {name}<T: std::Clone>).grow(n: u32) u32 {{\n    if n == 0 {{\n        return 0\n    }}\n'
                f'    let more = {other}<{name}<T>>{{ inner: x.clone() }}\n    return go(more, more, n - 1)\n}}\n\n')
    source = ('import std\nimport std::stdout\n\ninterface Grow {\n    fn (x: Self).grow(n: u32) u32\n}\n\n'
              + layer('Left', 'Right') + layer('Right', 'Left')
              + 'fn go<T: Grow>(x: T, y: T, n: u32) u32 {\n    return x.grow(n) + y.grow(n)\n}\n\n'
              'fn names() u8 {\n    let x = Right<Left<u8>>{ inner: Left<u8>{ inner: 1 } }\n    return x.inner.inner\n}\n\n'
              'fn starts() u32 {\n    return 0\n}\n\n'
              'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${names()} ${starts()}\\n", io)\n}\n')
    files = {'kova.toml': 'name = "endless"\nversion = "0.1.0"\n', 'src/main.kova': source}
    grown = source.replace('    return 0\n}\n', '    let x = Left<u8>{ inner: 1 }\n    return go(x, x, 3)\n}\n')
    return Program('endless', files, [Edit('a body starts a cycle of two functions', dict(files, **{'src/main.kova': grown}))])


def refused():
    """Errors found in no body alone, but in an instance of a generic function or in what a function reaches."""
    files = {'kova.toml': 'name = "refused"\nversion = "0.1.0"\n',
             'src/instance.kova': 'import std\n\nfn first<T: std::Clone>(item: T) T {\n'
             '    let many = [140737488355328]T.filled(item)\n    return many[0].clone()\n}\n\n'
             'pub fn large() u64 {\n    return first(u64(1))\n}\n',
             'src/reached.kova': 'import std::ptr\n\n#c(never_blocks)\nexport fn callback(f: ?export fn()) {\n'
             '    if f != null {\n        ptr::call(f)\n    }\n}\n\n'
             '#c(never_blocks)\npub fn address() ?export fn(?export fn()) {\n    return callback\n}\n'}
    return Program('refused', files, [Edit('nothing, where errors were', files)])


def unreached():
    """An error that nothing reaches, which is only a warning, keeps the check from asking for a type left out after it."""
    source = ('fn unused() i32 {\n    return "x"\n}\n\nfn number() i32 {\n    return 3\n}\n\n'
              'pub fn later() i32 {\n    let x = number()\n    return x + 1\n}\n')
    files = {'kova.toml': 'name = "unreached"\nversion = "0.1.0"\n', 'src/main.kova': source}
    return Program('unreached', files, [Edit('the error goes', dict(files, **{'src/main.kova': source.replace('"x"', '1')}))])


def sized():
    """An error about a type that a body made, which no body reports."""
    files = {'kova.toml': 'name = "sized"\nversion = "0.1.0"\n',
             'src/main.kova': 'struct Big<T> {\n    a: [1125899906842624]T,\n}\n\n'
             'fn main() {\n    let x = List<Big<u8>>.new()\n    if x.len() != 0 {\n        panic("full")\n    }\n}\n'}
    return Program('sized', files, [Edit('nothing, where a type is too big', files)])


def typed():
    """The check that fills the store writes a type and checks again: the second time too, no body may be left out."""
    others = ''.join(f'fn part{i}() i32 {{\n    return {i}\n}}\n\n' for i in range(4))
    source = (others + 'fn sum() i32 {\n    let x = part0()\n    return x + part1() + part2() + part3()\n}\n\n'
              'fn main() {\n    if sum() != 6 {\n        panic("sum")\n    }\n}\n')
    files = {'kova.toml': 'name = "typed"\nversion = "0.1.0"\n', 'src/main.kova': source}
    after = source.replace('let x =', 'let x: i32 =')
    return Program('typed', files, [Edit('the type is there', dict(files, **{'src/main.kova': after})),
                                    Edit('another is missing', dict(files, **{'src/main.kova': after.replace(
                                        '    return 2\n', '    let y = part3()\n    return y - 1\n')}))], least=1 / 3)


def written(kova, **_):
    description = reuse_programs.described()
    for name, c, texts, changes in (('kit', False, text_edits(), described_edits()), ('kit with C', True, c_edits(), [])):
        base = {path: text.decode() for path, text in formatted(kova, reuse_programs.sources(description, c=c)).items()}
        edits = [Edit(what, edited(base, change)) for what, change in texts]
        edits += [Edit(what, formatted(kova, reuse_programs.sources(change(description), c=c))) for what, change in changes]
        yield Program(name, base, edits, run_tests=True, must_build=True, least=1 / 3)
    yield elsewhere()
    yield from elsewhere_with_c()
    yield keyed()
    yield passes()
    yield endless()
    yield unread()
    yield callers()
    yield around()
    yield refused()
    yield unreached()
    yield sized()
    yield typed()


def programs(kova, seed, n, only, **_):
    for i in range(n) if only is None else [int(only.split('.')[0])]:
        rng = random.Random(f'{seed} {i}')
        first = d = reuse_programs.random_program(rng)
        edits = []
        for j in range(4):
            # Every other one is a change to the one before: the store grows old.
            what, d = reuse_programs.random_change(rng, d if j % 2 else first)
            if only in (None, f'{i}.{j}', str(i)):
                edits.append(Edit(f'{i}.{j}', formatted(kova, reuse_programs.sources(d)), what=what))
        yield Program(str(i), formatted(kova, reuse_programs.sources(first)), edits, run_tests=True, must_build=True)


# Programs of this repository, with the share of the edits each gets.
PACKAGES = {'bench/ape/kova': 4, 'bench/lox/kova': 2, 'bench/json/kova': 1, 'bench/loc/kova': 1, 'bench/llm_server/kova': 1}
AT_ONCE = 15  # edits from one store, which one worker makes


def package_edits(package, seed, n):
    """`n` random edits: of a declaration, and of a number or operator in a body, in turn."""
    with tempfile.TemporaryDirectory() as folder:
        base = Path(folder)
        shutil.copytree(package, base / 'pkg', ignore=shutil.ignore_patterns('kova-out'))
        files = {str(Path(path).relative_to('pkg')): text for path, text in tree(base).items()}
        rng = random.Random(f'{seed} {package.relative_to(ROOT)}')
        declared = iter(mutate.pick(mutate.Tree(base, 'pkg', tests=False), rng, n - n // 2))
        bodies = cached_builds.body_edits(base, rng, sys.maxsize)
        for i in range(n):
            kind, what, changes = next(bodies if i % 2 else declared)
            changed = {str(Path(path).relative_to('pkg')): text for path, text in changes.items()}
            yield f'{kind} {what}', files, files | changed


def random_edits(kova, seed, n, only, **_):
    share = n / sum(PACKAGES.values())
    for package, weight in PACKAGES.items():
        name = package.split('/')[1]
        count = round(share * weight)
        if only is not None:
            if only.split(':')[0] != name:
                continue
        edits = []
        for i, (what, files, changed) in enumerate(package_edits(ROOT / package, seed, count)):
            if only in (None, name, f'{name}:{i}'):
                edits.append(Edit(f'{name}:{i}', changed, what=what))
        for k in range(0, len(edits), AT_ONCE):
            yield Program(name, files, edits[k:k + AT_ONCE], must_build=True)


def git(*args):
    return subprocess.run(['git', *args], cwd=ROOT, check=True, capture_output=True).stdout


def commit_range(count):
    """BASE..LAST, for the last `count` commits that changed the compiler."""
    if '..' in str(count):
        return count
    import compiler_package
    last = git('log', '--first-parent', '--format=%H', f'-{count}', '--', *compiler_package.PARTS).decode().split()
    return f'{git("rev-parse", last[-1] + "^").decode()[:12]}..{last[0][:12]}'


def commits(kova, n, only, **_):
    import compiler_package
    import cread
    from target_cases import host_target

    def at(commit):
        with tempfile.TemporaryFile() as packed:
            subprocess.run(['git', 'archive', commit, *compiler_package.PARTS], cwd=ROOT, check=True, stdout=packed)
            packed.seek(0)
            with tarfile.open(fileobj=packed) as archive:
                return {member.name: archive.extractfile(member).read() for member in archive if member.isfile()}

    base = n.partition('..')[0]
    chosen = git('log', '--first-parent', '--reverse', '--format=%H', n, '--', *compiler_package.PARTS).decode().split()
    env = cread.tool_env(cread.compiler_env(ROOT, host_target(), env=os.environ))
    yield Program(base, at(base), [Edit(commit[:12], at(commit)) for commit in chosen if only in (None, base, commit[:12])],
                  targets={'build': 'cmd/kova'}, env={name: value for name, value in env.items() if os.environ.get(name) != value})


def cases(kova, only, work, **_):
    import case_files
    from chunks import case_paths
    cc = os.environ.get('CC', '').split() or ['cc']
    for name, case in sorted(case_paths(ROOT).items()):
        if only not in (None, name) or (case / 'internals.txt').is_file():
            continue
        tmp = Path(tempfile.mkdtemp(dir=work))
        if case_files.missing(case, tmp, cc):
            continue
        env = case_files.environment(case, tmp, cc)
        files = tree(case)
        yield Program(name, files, [Edit(name, files)], targets=dict.fromkeys(COMMANDS, case_files.target(case)),
                      env={key: value for key, value in env.items() if os.environ.get(key) != value and key != 'XDG_CACHE_HOME'})


# Each mode, its usual count, and the share its edits together must reuse. One edit may rightly reuse nothing, and most cases are
# small or refused.
MODES = {'written': (written, None, 1 / 2), 'programs': (programs, 4, 1 / 3), 'random': (random_edits, 60, 1 / 5),
         'commits': (commits, 5, 1 / 2), 'cases': (cases, None, 0)}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('modes', nargs='+', metavar='MODE[=N]')
    parser.add_argument('--seed', type=int)
    parser.add_argument('--only', help='one edit, program or case, as a failure names it')
    parser.add_argument('--commands', default=','.join(USED_BY), help='default: those that reuse')
    parser.add_argument('--jobs', type=int, default=4)
    parser.add_argument('-v', '--verbose', action='store_true')
    args = parser.parse_args(argv)
    commands = [command for command in args.commands.split(',') if command]
    if not commands or set(commands) - set(COMMANDS):
        parser.error('no command reuses yet: name some with --commands' if not commands else 'unknown command')
    seed = int(git('rev-parse', 'HEAD')[:8], 16) if args.seed is None else args.seed
    print(f'reuse: seed {seed}, commands {", ".join(commands)}', flush=True)
    failed = 0
    with tempfile.TemporaryDirectory(prefix='kova-reuse.', dir='/var/tmp') as work:
        for text in args.modes:
            name, _, count = text.partition('=')
            if name not in MODES:
                parser.error(f'unknown mode {name}')
            make, usual, least = MODES[name]
            n = commit_range(count or usual) if name == 'commits' else int(count or usual or 0)

            def repeat(what, command, mode=f'{name}={n}' if n else name):
                return shlex.join(['python3', 'tools/incremental/reuse.py', str(args.kova), mode, f'--seed={seed}',
                                   f'--only={what}', f'--commands={command}'])

            lanes = Lanes(args.kova.resolve(), commands, work, args.jobs, verbose=args.verbose, repeat=repeat)
            chosen = make(args.kova.resolve(), seed=seed, n=n, only=args.only, work=work)
            if args.only and name == 'written':
                chosen = [p for p in chosen if picked(p, args.only)]
            lanes.mode(name, chosen, None if args.only else least)
            failed += lanes.failed
    print(f'reuse: {failed} failed' if failed else 'reuse: passed')
    return int(failed != 0)


def picked(program, only):
    """Whether `only` names the program or one of its edits; then just that edit is left."""
    if only != program.name:
        program.edits = [edit for edit in program.edits if edit.name == only]
    return bool(program.edits)


if __name__ == '__main__':
    sys.exit(main())
