#!/usr/bin/env python3
"""Compare commands that reuse what an earlier build stored with clean ones.

  python3 tools/incremental/reuse.py KOVA MODE[=N]... [--seed=S] [--only=NAME] [--commands=check,build,run,test]

The first build of a program fills a store; then the program is edited, and each command runs clean and reusing. Both
must end alike: exit code, output, rewritten sources, verdicts, products byte for byte and a test's image function by
function. Reuse must also be real: a command that starts over, or a mode that reuses too little, fails.

modes:
  receipts      executable reuse on Linux and macOS, including edited C inputs
  packages      small roots sharing large path and Git dependencies and a cache, at the usual reuse threshold
  directed      fixed build regressions for edits to dependencies and generated code
  written       the edits below, most of them made to one program that has every kind of generated code, and the small
                programs of index_programs.py and far_programs.py, each with an edit whose effect elsewhere is hard to see
  methods=N     N families of types with common method names, with edits to their declarations and uses
  programs=N    N generated programs, four random changes each
  wire=N        N chains of edits to serialized types, their imports, aliases and written methods
  moved=N       N chains of edits that move declarations between files, with errors that come and go and a build or a test
                now and then (moved_programs.py)
  deep=N        N generated programs of types that hold each other two to four levels deep, eight changes each
  random=N      N random edits of this repository's Kova programs
  planted=N     N edits of them that mostly make an error or a warning, in the edited body or in one that uses it
  aimed=N       N edits of them that each make an error in a file that wasn't edited, by a clean check of every try: only
                such an edit asks whether the right bodies are checked again. The edited files say nothing
  commits=N     the last N commits that changed the compiler, all from the store of the commit before them
                (or commits=BASE..LAST)
  cases         every test case, twice from one store
  arriving-tests  two test files arriving with uses of functions as values
  arriving      every test case, after the same case with one of its files empty: a message in a new file, a head's too, is no
                reason to check everything
  varied=N      N of the test cases, as they are and with each declaration in a file of its own: twelve small edits of
                each, one after the other, one or two at a time and each to a property of one declaration
  pairs=N       N generated programs that each put every way to use a value beside one way to come by it, of a type of one
                kind; the type is edited, in 27 to 139 ways, and no use names it (feature_pairs.py)
  named=N       a few more that ask the same of modules, imports, names, constants, interfaces, C headers and of what keeps
                a warning away, each edit alone and N in turn (named_pairs.py)
  names         edits of one program after which a name in a file that isn't edited means another thing: for `--names=9`, with
                which any mode compares what a slice and a clean check say that each name means (names_programs.py)
  built=N       N times a few edits of the programs of `pairs`, each with the uses that still build after it, so that what a
                type is held by has code that is kept
  code=N        N generated programs that run and print what they work out: six edits of each, aimed at what only its code
                sees, then two chains of fourteen, one of them by another command and target each time (code_programs.py)
  shared=N      N generated programs of which a type's holders are a fifth to two thirds of the text, under the limits that
                users have: the type is edited, with an error or a wrong C mark at times, then something small (shared_types.py)
  alone         every body of the test cases, and of the edited programs of `written`'s last kind, in a slice of its own:
                where a clean check has a message in a body, the body alone must have one too (only by the index)
  questions     questions, facts and passes that no rule knows, planted in a copy of the compiler: each must be stopped
                (planted_questions.py)
  orders=N      the edits of `written`'s small programs and of N of `deep`, each also with the files and their declarations
                in another order: the index must have the same bodies checked again

`--ways` names what a later check may rest on: `record`, what each body read, or `index`, an index of the program and a
check of the part that an edit can touch. Each edit is checked clean once, and once in each way.

A run is decided by its seed, by default taken from the checked-out commit. A failure prints the command that repeats it.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
import difflib
import hashlib
from itertools import islice, zip_longest
import os
from pathlib import Path
import random
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading

sys.path[:0] = [str(Path(__file__).parent), str(Path(__file__).parents[1]), str(Path(__file__).parents[1] / 'gate')]
import cached_builds  # noqa: E402
import case_edits  # noqa: E402
import code_programs  # noqa: E402
import deep_programs  # noqa: E402
import far_programs  # noqa: E402
import feature_pairs  # noqa: E402
import holes  # noqa: E402
import index_dump  # noqa: E402
import index_programs  # noqa: E402
import led_to  # noqa: E402
import link_edits  # noqa: E402
import moved_programs  # noqa: E402
import mutate  # noqa: E402
import names_programs  # noqa: E402
import named_pairs  # noqa: E402
import planted  # noqa: E402
import planted_questions  # noqa: E402
import shared_types  # noqa: E402
import reuse_programs  # noqa: E402
import wire_programs  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]

# ── What the lanes know of the compiler's reuse ──────────────────────────────────────────────
# The commands that reuse. While there are none, `fast` and `build-pairs` run no lane, only the comparer's own test
# (tools/test_reuse_lanes.py). Naming one here turns its lanes on.
USED_BY = ('check', 'build', 'test')
CLEAN = {'check': (), 'build': ('--no-cache',), 'run': ('--no-cache',), 'test': ('--no-cache',)}  # the flags of a clean one
FILLED_BY = {'run': 'build'}  # whose store a command reuses, if not its own
# What a later command may rest on, by the variable that names its directory, and those that the lanes run by default.
RESTS_ON = {'record': 'KOVA_INTERNAL_REUSE_DIR', 'index': 'KOVA_INTERNAL_INDEX_DIR'}
USED_WAYS = ('index',)


def switches(store, way='record', on=True):
    """The environment of a command that fills or reuses `store`, whatever the program's size, or, not `on`, of a clean one.
    All are of one size: they lie on the stack of a program that `run` starts, so they decide how deep it can recurse."""
    asks = {'KOVA_INTERNAL_REUSE_REPORT': '1', 'KOVA_INTERNAL_REUSE': 'yes' if on else 'off', RESTS_ON[way]: str(store),
            'KOVA_INTERNAL_REUSE_MIN': '1' if os.environ.get('KOVA_LANE_BOUND') else '0'}
    if on and os.environ.get('KOVA_LANE_DROP'):
        asks['KOVA_INTERNAL_SLICE_DROP'] = os.environ['KOVA_LANE_DROP']
    return asks | {'FILL': ' ' * (400 - sum(len(name + text) for name, text in asks.items()))}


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
    found.update(small=report.count(' as a small file'), beside_c=len(BESIDE_C.findall(report)))
    found.update(asked=len(re.findall(r'all \d+ questions asked again', report)))
    found.update(full=len(FULL.findall(report)), sliced=len(SLICE.findall(report)))
    return found


# What a check that rests on an index says: how it went, and why each body is checked again.
SLICE = re.compile(r'^reuse: slice: (\d+) of (\d+) files, (\d+) of (\d+) declarations; \d+% of the text$', re.M)
FULL = re.compile(r'^reuse: full: (.+)$', re.M)
BESIDE_C = re.compile(r'^reuse: linked \d+ of \d+ definitions, beside C$', re.M)
BODIES = re.compile(r'^reuse: \d+ bodies checked, ', re.M)
WORK = re.compile(r'/kova-objects-[0-9a-f]+(?:/\.work-[0-9a-f]+)?')  # where C is compiled and linked, which a linker's error names
# How many calls fit on the stack isn't the program's: where it begins differs from run to run of one binary.
OVERFLOW = re.compile(r'(panic: stack overflow at .*(?:\n +in .*)*)')
RECHECK = 'reuse: recheck after marks\n'
FIRST = re.compile(r'^reuse: index: ', re.M)
AGAIN = re.compile(r'^reuse: again: (\S+) (.+?): (text|imports|uses|type|constant|literal|member|new|said)\b ?(.*)$', re.M)


def most_read(report):
    """How much of a program's text the looks at an edit read together, of the program with the most: a command may build several."""
    read = [0]
    for share, last, _ in re.findall(r'^reuse: (?:round \d+, (\d+)% of the text.*|slice: .*; (\d+)% of the text|(full: .*))$', report, re.M):
        read[-1] += int(share or last or 0)
        if not share:
            read.append(0)
    return max(read)


def steady(text):
    """Without what differs between two runs of one binary."""
    return OVERFLOW.sub(lambda m: re.sub(r' × \d+$', ' × N', m[1], flags=re.M), text)


# ─────────────────────────────────────────────────────────────────────────────────────────────


COMMANDS = tuple(CLEAN)
LINKING = 1 / 2  # the share of a mode's edits that end well and must have linked kept code: a third of the cases exports, calls C or is only a `main`
WITH_C, LINKING_C = ('written', 'cases'), 1 / 5  # the modes that always have programs with C, and the share of those
MADE = {'check': 'sources', 'build': 'products', 'run': 'output', 'test': 'functions'}  # what each must show of some program
TIMEOUT = 300  # of one command, however busy the machine: none takes a minute on an idle one
RUN_TIMEOUT = 120  # of a program with its build
RUNNING = set()  # the compilers that run now


def bounded(argv, timeout=TIMEOUT, **where):
    """A command's exit code and what it says, or that it didn't end in `timeout` seconds, and then it is killed."""
    with subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors='replace', **where) as ran:
        RUNNING.add(ran)
        try:
            out, err = ran.communicate(timeout=timeout)
            return ran.returncode, out, err
        except subprocess.TimeoutExpired:
            ran.kill()
            return f'none after {timeout} s', '', ''
        finally:
            RUNNING.discard(ran)


def stopped(number, _):
    """Whoever stops the lanes stops what they run too: a compiler that never ends would go on alone."""
    for ran in list(RUNNING):
        ran.kill()
    os._exit(128 + number)


@dataclass
class Edit:
    name: str
    files: dict  # the whole program after it: text or bytes by path
    cwd: str = '.'  # where the command runs
    what: str = ''  # what a random edit does
    says: tuple = ()  # the codes a clean command must give, or the edit shows nothing
    one_body: bool = False  # nothing is said, and no other body is touched: a check of everything is a fault
    sliced: bool = False  # whatever is said, a check of everything is a fault
    looks: int | None = None  # the most that a build may take at the program before a slice has all that is to be made
    here: bool = False  # in the directory whose build filled the store, not in the other
    old: bool = False  # the store was filled hours ago, so a command may replace it
    by: str | None = None  # the command that runs it, if not the program's
    target: str | None = None  # and what it builds
    renew: bool = False  # a check must leave a new index for the next edit
    alone: bool = False  # a file outside of a package, for which only a check keeps anything
    must_link: bool = False  # must succeed and, when making code, link a kept definition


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
    waits: bool = False  # the program doesn't end by itself, or prints nothing, so no lane runs it
    proves: bool = True  # whether the clean checks ask for the proof too: of a program as large as the compiler it takes minutes, and `itself` asks once
    least: float | None = None  # the share of bodies kept and definitions linked that each edit must pass, if any
    least_built: bool = True  # whether `least` holds for more than a check
    quiet: bool = False  # before any edit it must say nothing, as a body that does is checked again for that alone
    harm: int = 0  # so many times, the last edit again with a store damaged in another place
    keeps_headers: bool = False  # an edit may leave a header unread, whose entry then stays in the index of a slice
    limits: bool = False  # a slice may be too large, as for users
    keep_cache: bool = False  # exercise reuse of a previous edit, not just the original index
    watch: str | None = None  # always include this file when comparing names
    chained: bool = False  # each edit from what the one before left, as with --chain
    together: bool = False  # the first two commands start at once, in two directories
    led: dict = field(default_factory=dict)  # a `main` and a test for it, but for a check: without them no code is made

    def leading(self):
        """The program with them."""
        return replace(self, files=self.files | self.led, edits=[replace(edit, files=self.led | edit.files) for edit in self.edits],
                       targets=dict.fromkeys(('build', 'run'), led_to.PROGRAM) | self.targets)


@dataclass
class Result:
    parts: dict
    report: str


@dataclass(frozen=True)
class Link:
    """In place of a file's text: a link to `to`."""
    to: str


def tree(root, skip=('kova-out', '.git')):
    """The files below `root` by path. Read twice in each run, so by the plainest calls: all threads share one Python."""
    found = {}

    def read(folder, before):
        with os.scandir(folder) as entries:
            for entry in sorted(entries, key=lambda entry: entry.name):
                if entry.name in skip:
                    continue
                if entry.is_dir(follow_symlinks=False):
                    read(entry.path, before + entry.name + '/')
                elif entry.is_symlink():
                    found[before + entry.name] = Link(os.readlink(entry.path))
                elif entry.is_file():
                    with open(entry.path, 'rb', buffering=0) as file:
                        found[before + entry.name] = file.read()
    if os.path.isdir(root):
        read(root, '')
    return found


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
            (root / path).unlink(missing_ok=True)
            if isinstance(data, Link):
                (root / path).symlink_to(data.to)
            else:
                (root / path).write_bytes(data)


# What a command says that throws away its image with kept code, since the C side of the program's file can't do for it, and starts over.
THROWN = 'reuse: the C side is a clean build\'s to tell'


def image(dump, thrown=0):
    """A test image's functions by name, and the order of its parts; not those of the first `thrown` images. The lines are sorted, and those of
    functions don't name their image: of these it leaves the ones with code that the last image has."""
    functions, order = {}, {}
    for line in dump.splitlines():
        kind, *row = line.split('\t')
        if kind == 'frag':
            functions.setdefault(' '.join(row[:2]), []).append(row[3:])
        elif kind != 'frag-order':
            order[' '.join([kind, *row[:3]])] = row[3:]
        elif (nth := int(row[0]) - thrown) > 0:
            order[' '.join([kind, str(nth), *row[1:3]])] = row[3:]
    if thrown:
        left = {row[0] for row in order.values() if row}
        functions = {name: kept for name, rows in functions.items() if (kept := [row for i, row in enumerate(rows) if row[0] in left and row not in rows[:i]])}
    return {'functions': functions, 'order': order}


def whole_below(path):
    """The file that a small one of a worktree rests on (src/reuse/reuse.kova), which is of no use without it."""
    compiler, place, *digest = path.name.split('-')
    return path.with_name('-'.join([compiler, place[:16], *digest])) if digest and len(place) == 32 else None


class Runner:
    """Runs one command on a program. The store is filled in one directory and reused in another, as worktrees do."""

    def __init__(self, kova, folder, program, command):
        self.first, self.other = folder / 'first', folder / 'other'
        self.stores = {way: folder / f'store-{way}' for way in RESTS_ON}
        self.dump = folder / 'image'
        self.program, self.command = program, command
        self.kova, self.target = str(kova), program.targets.get(command, '.')
        self.cache = folder / 'cache'
        self.timeout = min(TIMEOUT, RUN_TIMEOUT) if command == 'run' else TIMEOUT
        kept = {name: value for name, value in os.environ.items() if not name.startswith('KOVA_INTERNAL')}
        self.env = kept | {'XDG_CACHE_HOME': str(self.cache)} | program.env
        self.env.pop('KOVA_TEST_FRESH', None)  # the cases set it, and `kova test` keeps nothing then
        self.git = folder / 'git'  # of both directories
        for path in (self.git, self.first, self.other, *self.stores.values()):
            path.mkdir(parents=True)

        self.left = {}  # the program as the build that filled the store left it
        self.names = None  # the file whose names a check tells the meaning of

    def stored(self, way):
        return [path for path in sorted(self.stores[way].rglob('*')) if path.is_file()]

    def run(self, edit, *, way=None, fill=False, mark_rounds=None):
        """Clean, or reusing by `way`. `fill`: in the directory whose build fills the store."""
        root = self.first if fill or edit.here else self.other
        command = edit.by or self.command
        reuse = way is not None
        if reuse and edit.old:
            for path in self.stored(way):
                os.utime(path, (path.stat().st_atime, path.stat().st_mtime - 3 * 3600))
        put(root, edit.files)  # and no products of an earlier run
        cwd = root / edit.cwd
        (cwd / '.git').write_text(f'gitdir: {self.git}\n')
        env = self.env | (switches(self.stores[way], way) if reuse else switches(self.stores['record'], on=False))
        if mark_rounds is not None:
            env['KOVA_INTERNAL_TIDY'] = str(mark_rounds)
        if reuse and self.program.limits:
            env['KOVA_INTERNAL_REUSE_MIN'] = '1'
        if command in ('check', 'build') and not reuse and self.program.proves:
            env |= PROVE_READS
        if command == 'test':
            env['KOVA_INTERNAL_RESULT_HASHES'] = str(self.dump)
            if not self.program.run_tests:
                env['KOVA_INTERNAL_RESULT_HASHES_ONLY'] = '1'
        told = self.dump.with_name('names')
        if self.names:
            env |= {'KOVA_INTERNAL_NAMES': str(told), 'KOVA_INTERNAL_NAMES_OF': self.names}
        told.unlink(missing_ok=True)
        self.dump.unlink(missing_ok=True)
        if reuse and self.program.keep_cache:
            env['XDG_CACHE_HOME'] = str(self.cache.with_name('edits'))
        else:
            shutil.rmtree(self.cache, ignore_errors=True)  # whole products are kept there too
        command = FILLED_BY.get(command, command) if fill else command
        argv = [self.kova, command, *(() if reuse else CLEAN[command]), edit.target or self.target]
        code, out, err = bounded(argv, self.timeout, cwd=cwd, env=env)
        products = {str(p.relative_to(cwd)): hashlib.sha256(p.read_bytes()).hexdigest()
                    for p in (cwd / 'kova-out').rglob('*') if p.is_file()}
        dump = self.dump.read_text(errors='replace') if self.dump.exists() else ''
        parts = {'exit': code, 'output': steady(out), 'diagnostics': WORK.sub('/kova-objects', steady(REPORT.sub('', err))), 'sources': tree(root),
                 'products': products, **image(dump, err.count(THROWN))}
        if self.names:
            parts['names'] = told.read_text() if told.exists() else ''
        return Result(parts, ''.join(REPORT.findall(err)))


def index_unlike(runner, edit, report):
    """What in the index that a slice just left isn't as a check of the whole program leaves it, but for the largest type,
    of which a slice only knows that there was one, and `LIVE`: a slice leaves it on a body that nothing leads to any
    more, as each later change of what it holds is followed, and may not know of one that is led to now, which a later
    slice then holds for nothing."""
    def left():
        path = max(runner.stored('index'), key=lambda path: path.stat().st_mtime_ns)
        parts = index_dump.parts(path)
        if runner.program.keeps_headers:
            parts.pop('headers')
        program = parts.pop('program')
        parts['decls'] = index_dump.without_flag(parts['decls'], 'live')
        return {'program': program[:16] + program[20:], **parts}, path

    by_slice, path = left()
    dumped = list(index_dump.dump(index_dump.parts(path)))
    own = runner.stores['index']
    runner.stores['index'] = own.parent / 'store-whole'
    runner.stores['index'].mkdir()
    try:
        # Either run can reuse an index instead of writing one after a repair. Make the
        # whole check index exactly the pass that last wrote the slice's index.
        written, _, _ = report.rpartition('reuse: index: written')
        runner.run(edit, way='index', mark_rounds=written.count(RECHECK) if RECHECK in report else None)
        if not runner.stored('index'):
            return ['a check of the whole program leaves no index']
        whole, path = left()
        if whole == by_slice:
            return []
        lines = difflib.unified_diff(list(index_dump.dump(index_dump.parts(path))), dumped, 'whole', 'by a slice', lineterm='', n=0)
        return [f'the index differs in {", ".join(name for name in whole if whole[name] != by_slice[name])}:',
                *('    ' + line[:300] for line in islice(lines, 30))]
    finally:
        shutil.rmtree(runner.stores['index'])
        runner.stores['index'] = own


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
            if part == 'sources':
                texts = [(of.get(names[0]) or b'').decode(errors='replace').splitlines() if isinstance(of.get(names[0]), bytes) else [] for of in (want, got)]
                found += ['    ' + line[:200] for line in islice(difflib.unified_diff(*texts, one, other, lineterm='', n=0), 12)]
        elif isinstance(want, str) and isinstance(got, str):
            lines = difflib.unified_diff(want.splitlines(), got.splitlines(), one, other, lineterm='', n=1)
            found.append(f'{part}:\n' + '\n'.join('    ' + line[:300] for line in islice(lines, 90)))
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


CODE = re.compile(r'\b(?:error|warning)\[([\w-]+)\]')


def codes(result):
    return set(CODE.findall(result.parts['output'] + result.parts['diagnostics']))


def unfound(clean, report, before, after):
    """The bodies of files that weren't edited with a message in the clean check, that the slice's check didn't ask for. One message
    is enough to have everything checked, so without this one body found would hide all that were missed."""
    asked = {(path, name) for path, name, _, _ in AGAIN.findall(report)}
    same = {path: text for path, text in after.items() if before.get(path) == (text.encode() if isinstance(text, str) else text)}
    of, missed = bodies(same), []
    for path, line, code, message in MESSAGE.findall(clean.parts['output'] + '\n' + clean.parts['diagnostics']):
        inside = [name for name, first, last in of.get(path, []) if first <= int(line) <= last]
        if inside and (path, inside[0]) not in asked and not OF_ALL.match(f'{code}: {message}'):
            missed.append(f'{path}:{line}: {code} in `{inside[0]}`, which the slice didn\'t ask for')
    return missed


def has_package(files):
    """Whether a check or a build of them may keep something. Of a file that stands alone nothing is kept or said."""
    return any(Path(path).name == 'kova.toml' for path in files)


def index_faults(command, clean, reused, counts, edit, before=None):
    """What a check that rests on an index must say of itself."""
    wrong = []
    # A check that finds no index is a first one, and says of the index that it leaves instead.
    # One that ends before its bodies, as at a dependency that isn't there, has nothing to say.
    # Adding marks starts another indexed check, unlike growing a slice within one check.
    # A build says how it went for each of its programs, so it can have several verdicts.
    if (command == 'check' or not edit.alone) and has_package(edit.files):
        passes = clean.report.split(RECHECK)
        reused_passes = reused.report.split(RECHECK)
        if len(passes) != len(reused_passes):
            wrong.append(f'expected {len(passes)} checks, got {len(reused_passes)}')
        for first, later in zip(passes, reused_passes):
            if not BODIES.search(first) or (not edit.one_body and FIRST.search(later)):
                continue
            said = len(FULL.findall(later)) + len(SLICE.findall(later))
            if not said or (command == 'check' and said != 1):
                wrong.append('it must say once that it checked a slice, or everything and why: ' + (later.strip() or 'nothing'))
    # A slice with a part left out says what the program doesn't, and is right to give up at that.
    if before is not None and not os.environ.get('KOVA_LANE_DROP') and re.search(r'^reuse: full: said (?!refused)', reused.report, re.M):
        wrong += unfound(clean, reused.report, before, edit.files)
    everything = counts['full']
    if command != 'check' and (command == 'run' or counts['sliced'] or not clean.parts['products']):
        everything -= FULL.findall(reused.report).count('none')  # what has no `main` makes no code, so it leaves no file
    if command != 'check':
        everything -= FULL.findall(reused.report).count('context')  # it reads no package that its program doesn't import
    # In a small program one file is more than what a slice is tried for.
    a_builds = edit.looks and command == 'test'  # the edit is measured for a build: the image of the tests reaches other code
    if not os.environ.get('KOVA_LANE_BOUND') and not os.environ.get('KOVA_LANE_DROP'):
        if edit.sliced and not a_builds and everything:
            wrong.append('a slice must tell, yet everything was checked: ' + FULL.search(reused.report)[1])
        if edit.must_link and command != 'check' and (not counts['linked'] or THROWN in reused.report):
            wrong.append('the edit must link kept code')
    # Each round has to have more than the one before. The check is right to end them, but what was wanted never came.
    if again := re.search(r'^reuse: full: (.* again)$', reused.report, re.M):
        wrong.append(f'a slice had what it wants: {again[1]}')
    # What looks that don't tell enough may cost has a bound.
    read = most_read(reused.report)
    if os.environ.get('KOVA_LANE_BOUND') and read > (50 if command == 'check' else 100):
        wrong.append(f'the looks at one edit may read as much as the program has together: they read {read}%')
    # The link count includes a slice discarded before a clean retry.
    if edit.looks and command == 'build' and THROWN in reused.report:
        wrong.append('the C checks discarded the slice and forced a clean build')
    looks = 1 + len(re.findall(r'^reuse: round ', reused.report, re.M))
    if edit.looks and command != 'check' and not a_builds and (looks > edit.looks or not counts['linked']):
        wrong.append(f'a slice must have all that is to be made by look {edit.looks} and link the rest: it took {looks}')
    if edit.one_body and everything and not (os.environ.get('KOVA_LANE_BOUND') and re.search('full: (far|other: size)', reused.report)):
        wrong.append('one body changed and nothing is said, yet everything was checked: ' + FULL.search(reused.report)[1])
    return wrong


def judge(command, clean, reused, least, way='record', edit=None, before=None):
    """What is wrong with a reusing command, and what it did."""
    counts = counted(reused.report)
    wrong = unusable(clean) + differences(clean, reused)
    if way == 'index':
        return wrong + re.findall(r'^reuse: (wrong: .*)', reused.report, re.M) + index_faults(command, clean, reused, counts, edit, before), counts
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
    if least is None:
        return []
    if command in ('build', 'run'):  # allow for `main` and startup
        counts = counts - Counter(checked=1, compiled=2)
    found = shares(counts)
    if command == 'check':
        del found['definitions linked']
    return [f'{what}: {share or 0:.0%}, more than {least:.0%} expected' for what, share in found.items() if (share or 0) <= least]


class Lanes:
    # `chain`: each edit from what the one before left, in the same worktree.
    def __init__(self, kova, commands, work, jobs, *, chain=False, names=0, seed=0, ways=('record',), verbose=False, repeat=lambda name, command: name):
        self.ways = ways
        self.kova, self.commands, self.work, self.jobs = kova, commands, work, jobs
        self.verbose, self.repeat = verbose, repeat
        self.chain, self.names, self.seed = chain, names, seed
        self.lock = threading.Lock()
        self.failed = 0

    def say(self, *lines):
        with self.lock:
            print(*lines, sep='\n', flush=True)

    def fail(self, program, edit, command, wrong, *, stale=False):
        with self.lock:
            self.failed += 1
            name = edit.name or program.name
            label = 'STALE' if stale else 'FAIL'
            print(f'{label} {name}: {command}', *(['  after: ' + edit.what] if edit.what else []), *('  ' + line for line in wrong),
                  '  again: ' + self.repeat(name, command), sep='\n', flush=True)

    def told(self, program, command):
        """Each edit, with `--names` once for each file whose names are asked for: that is one file at a time, as a slice that has the
        bodies of all files leaves nothing out that a name could rest on."""
        for edit in program.edits:
            files = sorted(path for path in edit.files if path.endswith('.kova')) if self.names and (edit.by or command) == 'check' else []
            chosen = []
            if program.watch in files:
                files.remove(program.watch)
                chosen.append(program.watch)
            if files or chosen:
                # Forcing a whole file can put the slice over its limit.
                edit = replace(edit, one_body=False, sliced=False)
                chosen += random.Random(f'{edit.name} {self.seed}').sample(files, min(self.names - len(chosen), len(files)))
            yield from [(edit, str(Path(path).relative_to(edit.cwd)) if Path(path).is_relative_to(edit.cwd) else path) for path in chosen] or [(edit, None)]

    def compare(self, program, command, *, again):
        """One program under one command: fill, then the edits from that store. What the reusing commands did."""
        totals = Counter()
        if command != 'check':
            if not program.led and command not in program.targets:
                program = replace(program, led=led_beside(self.kova, program.files))
            if program.led:
                program = program.leading()
        with tempfile.TemporaryDirectory(dir=self.work) as folder:
            runner = Runner(self.kova, Path(folder), program, command)
            base = Edit('', program.files, program.cwd)
            clean = runner.run(base, fill=True)
            if clean.parts['exit'] != 0 and program.must_build:
                self.fail(program, base, command, ['the program must build: ' + clean.parts['diagnostics'] + clean.parts['output']])
                return totals
            wrong = unusable(clean)
            if program.quiet and (clean.parts['exit'] != 0 or codes(clean)):
                wrong.append('it says something before any edit: ' + clean.parts['output'] + clean.parts['diagnostics'])
            changed = []
            for way in self.ways:
                if program.together:
                    alone = [clean, runner.run(base)]  # the second may be another command
                    with ThreadPoolExecutor(2) as both:
                        runs = [both.submit(runner.run, base, way=way, fill=fill) for fill in (True, False)]
                        changed += [line for want, run in zip(alone, runs) for line in differences(want, run.result())]
                else:
                    changed += differences(clean, runner.run(base, way=way, fill=True))
                # With no bodies to check, the build still has to emit the same C checks and wrappers.
                if FILLED_BY.get(command, command) == 'build' and any(path.endswith(('.c', '.h')) for path in base.files):
                    changed += differences(clean, runner.run(base, way=way, fill=True), other='unchanged build')
            runner.left = tree(runner.first)  # it may have written types
            if wrong or changed:
                self.fail(program, base, command, ['while filling', *wrong, *changed], stale=bool(changed))
            of = command
            for edit, runner.names in self.told(program, of):
                command = edit.by or of
                clean = runner.run(edit)
                if runner.names == names_programs.ROWS and program.watch == names_programs.ROWS:
                    if faults := list(names_programs.wrong_rows(clean.parts['names'], edit.files[runner.names])):
                        self.fail(program, edit, command, faults)
                missing = set(edit.says) - codes(clean) if command == 'check' else ()  # a build reads no file of tests
                if missing:
                    self.fail(program, edit, command, [f'shows nothing: a clean run must say {", ".join(sorted(missing))}, '
                                                       f'and says {", ".join(sorted(codes(clean))) or "nothing"}'])
                built = clean.parts['exit'] == 0
                if edit.must_link and not built:
                    self.fail(program, edit, command, ['the edit must build: ' + clean.parts['diagnostics'] + clean.parts['output']])
                totals.update(runs=1, built=built, shown=built and bool(clean.parts[MADE[command]]))
                for way in self.ways:
                    there = set(runner.stored(way))
                    totals.update(self.reused(runner, program, edit, command, way, clean))
                    # A worktree that had to be checked whole has an index of its own then. The next edit is of the first text.
                    left = [path for path in runner.stored(way) if path not in there]
                    if self.chain or program.chained:  # the next is from this one alone, or, where it left none, from what this one was from
                        if left and not edit.target:  # a check and a build have a file each
                            for path in there - set(left) - {whole_below(path) for path in left}:
                                path.unlink(missing_ok=True)
                        continue
                    if left and there and not program.together:
                        if again:
                            self.reused(runner, program, edit, command, way, clean, ', by its own')
                        for path in left:
                            path.unlink()
            if program.harm:
                self.harmed(runner, program, program.edits[-1], command, clean)
        return totals

    def reused(self, runner, program, edit, command, way, clean, what=''):
        """One edit in one way against its clean run."""
        reused = runner.run(edit, way=way)
        least = None if what or command != 'check' and (not program.least_built or edit.name in ALL_MADE) else program.least
        # After several edits in turn, or a damaged store, the store isn't of the program's first text.
        before = None if what or self.chain or program.chained or program.together or edit.cwd != program.cwd else runner.left
        wrong, counts = judge(command, clean, reused, least, way, edit, before)
        merged = way == 'index' and 'reuse: index: written' in reused.report and not FULL.search(reused.report)
        if edit.renew and not what and command == 'check' and way == 'index' and not merged:
            wrong.append('the slice must leave an index')
        if merged:
            wrong += index_unlike(runner, edit, reused.report)
            counts['merged'] = 1
        # Such a build is a clean one, so nothing else shows it. Where that has no image either, the program is why.
        if clean.parts['exit'] == 0:
            wrong += re.findall(r'^reuse: fault: .*', reused.report, re.M)
        stale = clean.parts != reused.parts
        if stale:  # reuse isn't to blame if a clean run doesn't repeat itself
            again = differences(clean, runner.run(edit))
            if again:
                stale = False
                wrong += ['two clean runs differ too:', *again]
        if way == 'index' and clean.parts['exit'] != 0:  # what fails must not be kept as good
            again = differences(clean, runner.run(edit, way=way))
            stale |= bool(again)
            wrong += [f'once more: {line}' for line in again]
        if command != 'check' and clean.parts['exit'] == 0 and clean.parts[MADE[command]] and has_package(edit.files):
            counts.update(made=1, linking=counts['linked'] != 0)
            if counts['sliced']:
                counts.update(made_sliced=1, linking_sliced=counts['linked'] != 0)
            if counts['beside_c']:
                counts.update(made_c=1, linking_c=counts['linked'] != 0)
        if runner.names and not wrong and way == 'index' and counts['sliced'] and not counts['full']:
            counts['names'] = clean.parts['names'].count('\n')
        if wrong:
            told = [f'  {line}' for line in reused.report.splitlines() if FULL.match(line) or SLICE.match(line) or line.startswith('reuse: round')]
            self.fail(program, edit, command, [f'by the {way}{what}', *told, *wrong], stale=stale)
        elif self.verbose:
            self.say(f'ok {edit.name}: {command} by the {way}{what}: ' + ('' if clean.parts['exit'] == 0 else 'refused; ')
                     + ', '.join(f'{n} {what}' for what, n in counts.items() if n),
                     *(f'    {line}' for line in reused.report.splitlines() if AGAIN.match(line) or FULL.match(line) or line.startswith('reuse: round')))
        if program.limits and SLICE.search(reused.report) and not FULL.search(reused.report) and most_read(reused.report) > 51:
            counts.update({'past half': 1, 'past half, linked': counts['linked'] != 0, 'past half, marked': any('c::noted' in str(text) for text in edit.files.values())})
        counts.update('why ' + re.sub(r'\d+', 'N', why)[:60] for why in FULL.findall(reused.report))
        return {f'{way} {what}': n for what, n in counts.items()}

    def harmed(self, runner, program, edit, command, clean):
        """A damaged store is no store: `program.harm` places of each stored file changed, cut off there, and emptied."""
        for way in self.ways:
            whole = {path: path.read_bytes() for path in runner.stored(way)}
            if not whole:
                self.fail(program, edit, command, [f'by the {way}: nothing is stored to damage'])
            for path, data in whole.items():
                places = sorted({len(data) * k // program.harm for k in range(program.harm)} | {len(data) - 1})
                for how, harmed in [('changed at', lambda at: data[:at] + bytes([data[at] ^ 0x41]) + data[at + 1:]),
                                    ('cut off at', lambda at: data[:at])]:
                    for at in places:
                        for old in runner.stored(way):
                            old.unlink()
                        for name, bytes_ in whole.items():
                            name.write_bytes(harmed(at) if name == path else bytes_)
                        self.reused(runner, program, edit, command, way, clean, f', its file {how} byte {at} of {len(data)}')

    def mode(self, name, programs, least, part=False):
        """Every program under every command. `least`: the share that all of it together must reuse; None for any. `part`:
        only some of the mode's edits, which may rightly reuse nothing."""
        programs = list(programs)
        commands = [command for command in self.commands if command != 'run' or any(not p.waits for p in programs)] or self.commands
        with ThreadPoolExecutor(self.jobs) as pool:
            work = [(command, pool.submit(self.compare, program, command, again=name != 'directed')) for program in programs for command in commands
                    if not (command == 'run' and program.waits)
                    # An edit that another command builds isn't of the tests.
                    and not (command == 'test' and any(edit.by for edit in program.edits))]
            totals = {command: Counter() for command in commands}
            for command, done in work:
                totals[command].update(done.result())
        for command, n in totals.items():
            self.say(f'{name}: {command}: {n["runs"]} edits, {n["built"]} build')
            wrong = []
            if not n['runs']:
                wrong = ['nothing was compared']
            elif least is not None and not n['shown']:  # a library has no products, but not every program is one
                wrong = [f'no program builds with {MADE[command]} to compare']
            for way in self.ways:
                of = Counter({what.partition(' ')[2]: k for what, k in n.items() if what.startswith(way + ' ')})
                self.say(f'{name}: {command} by the {way}: bodies kept {of["kept"]}, checked {of["checked"]}; ' + (
                    f'a slice {of["sliced"]} times, which left {of["merged"]} indexes, everything {of["full"]}' if way == 'index' else
                    f'definitions linked {of["linked"]}, compiled {of["compiled"]}; {of["restarts"]} restarts; '
                    f'questions asked again by {of["asked"]}; everything {of["full"]}'),
                    *(f'  {k} times everything: {what[4:]}' for what, k in of.most_common() if what.startswith('why ')))
                if of['past half']:
                    self.say(f'  looks read over half of the text {of["past half"]} times: {of["past half, linked"]} link kept code, '
                             f'{of["past half, marked"]} have C behind the type')
                if self.names and way == 'index' and command == 'check':
                    self.say(f'  {of["names"]} names of a slice mean what they do in a clean check')
                    if not of['names']:
                        wrong.append('no names of a slice were compared')
                if way == 'index':
                    if least is not None and not of['sliced']:
                        wrong.append('no edit was checked by a slice')
                    if of['made']:
                        self.say(f'  kept code is linked in {of["linking"]} of {of["made"]} that end well, {of["linked"]} definitions beside {of["compiled"]} made; {of["small"]} small files left')
                        self.say(f'  of programs that link C, in {of["linking_c"]} of {of["made_c"]}')
                    linking, made = of['linking'], of['made']
                    if name == 'commits' and command in ('build', 'test'):
                        # Several commits can require a whole check for the same change, as for a C mark
                        # the slice can't prove. Only a successful slice can link kept code.
                        linking, made = of['linking_sliced'], of['made_sliced']
                        self.say(f'  of images built by a slice, in {linking} of {made}')
                    if least is not None and command != 'check' and linking <= made * LINKING:
                        wrong.append(f'kept code is linked in {linking} of {made}: it says too little of that')
                    elif command != 'check' and n['shown'] and not of['linking'] and not part:
                        wrong.append('no kept code is linked by any edit: it says nothing of that')
                    if least is not None and command != 'check' and name in WITH_C and of['linking_c'] <= of['made_c'] * LINKING_C:
                        wrong.append(f'kept code is linked in {of["linking_c"]} of the {of["made_c"]} that link C: it says too little of those')
                elif not wrong:
                    wrong += too_little(command, of, least)
            for line in wrong:
                self.failed += 1
                self.say(f'FAIL {name}: {command}: {line}')


# ── Bodies alone ─────────────────────────────────────────────────────────────────────────────

# What `KOVA_INTERNAL_SLICE=each` says of each body, and a clean check's messages.
ALONE = re.compile(r'^reuse: alone: (\S+) (.+?): (silent|said ([\w-]+)?.*)$', re.M)
MESSAGE = re.compile(r'^(\S+?):(\d+):\d+: (?:error|warning)\[([\w-]+)\]: (.*)', re.M)
ERROR = re.compile(r'^(\S+?):(\d+):\d+: error\[', re.M)
# Said of a body by what looks at the whole program, so that no body alone can say it; what a slice does for each instead.
OF_ALL = re.compile('|'.join((
    r'(?:unused-function|unused-type|unused-constant|unused-import|least-authority|endless-instance): ',  # stored lists of all bodies
    r'c-call-mark: ',  # a stored list of what calls C
    r'type-too-big: ',  # the program's biggest type
    r'duplicate-test: ',  # each test's name in the index
    r'program-name: ',  # the manifest, which has a changed one checked in full
    r'export-name: ',  # as has any changed export, on which both of these rest
    r'c-callback: `c::\w+` is the C entry of this package',
)))


def bodies(files):
    """By file, each function and test with a body: its name as the compiler shows it, its first and its last line."""
    found = {}
    for path, text in files.items():
        if path.endswith('.kova') and not isinstance(text, Link):
            text = text if isinstance(text, str) else text.decode(errors='replace')
            for d in mutate.scan(path, text)[1]:
                if d.kind in ('fn', 'iterator', 'test'):
                    owner = d.receiver and re.match(r'(?:\w+::)?(\w+)', d.receiver)[1]
                    quoted = re.search(r'test ("(?:[^"\\]|\\.)*")', d.header)
                    name = f'test {quoted[1]}' if quoted else f'{owner}.{d.name}' if owner else str(d.name)
                    found.setdefault(path, []).append((name if re.search(r'\w$|"$', name) else (f'{owner}.operator' if owner else 'operator'),
                                                       d.start + 1, d.end))
    return found


@dataclass
class Alone:
    wrong: list  # the messages of a clean check in a body that says nothing alone
    had: int  # the bodies with one that were asked, and those with one
    spoke: int
    asked: int
    needless: list  # what is said alone where the clean check says nothing: it has everything checked, and hides nothing


def missed_alone(files, said):
    alone, needless = {}, {}
    for path, name, how, code in ALONE.findall(said):
        if not how.startswith('said refused'):  # then all is checked
            alone.setdefault((path, name), []).append(how != 'silent')
            if how != 'silent':
                needless[path, name] = f'{code} in `{name}` of {path}'
    wrong, had, spoke = [], set(), set()
    of, messages = bodies(files), MESSAGE.findall(said)
    for path, line, code, message in messages:
        inside = [name for name, first, last in of.get(path, []) if first <= int(line) <= last]
        if OF_ALL.match(f'{code}: {message}') or not inside:
            continue
        spoke.add((path, inside[0]))
        if (path, inside[0]) not in alone:
            continue
        had.add((path, inside[0]))
        if not any(alone[path, inside[0]]):
            wrong.append(f'{path}:{line}: {code} in `{inside[0]}`, which alone says nothing')
    return Alone(wrong, len(had), len(spoke), sum(map(len, alone.values())), [] if messages else list(needless.values()))


def alone(lanes, kova, only, work):
    """The mode `alone`. How much it asked, for the caller to see that it asked something."""
    def programs():
        for trap in (*index_programs.traps(), *far_programs.traps()):
            if any(only in (None, trap.name, f'{trap.name}: {t.name}') for t in trap.tries):
                base = {path: text.decode() for path, text in formatted(kova, trap.files).items()}
                for t in trap.tries:
                    if only in (None, trap.name, f'{trap.name}: {t.name}'):
                        yield Program(trap.name, base, [Edit(f'{trap.name}: {t.name}', edited(base, t.changes))])
        yield from cases(kova, only, work)

    def ask(program):
        with tempfile.TemporaryDirectory(dir=work) as folder:
            runner = Runner(kova, Path(folder), program, 'check')
            edit = program.edits[-1]
            # The switch takes the sources as a check leaves them: the first may format them, or write what a fix adds.
            runner.run(edit)
            runner.env['KOVA_INTERNAL_SLICE'] = 'each'
            ran = runner.run(Edit(edit.name, tree(runner.other), edit.cwd))
            said = ran.parts['output'] + '\n' + ran.parts['diagnostics'] + '\n' + ran.report
            files = tree(runner.other / edit.cwd)
            found = missed_alone(files, said)
            if found.needless and lanes.verbose:
                lanes.say(f'needless {edit.name}: {", ".join(found.needless)}')
            refused = len(re.findall(r'^reuse: alone: .*: said refused: ', said, re.M))
            code = ran.parts['exit']  # that bodies are skipped is what this switch does
            crashed = [] if isinstance(code, int) and code >= 0 else [f'it crashed or never ended: exit {code}']
            if found.wrong or crashed:
                lanes.fail(program, edit, 'check', found.wrong + crashed + [ran.parts['diagnostics'][-600:]] * bool(crashed))
            return Counter(asked=found.asked, refused=refused, had=found.had, spoke=found.spoke if found.asked else 0, missed=len(found.wrong), needless=len(found.needless),
                           programs=1, silent=not found.asked)

    totals = Counter()
    with ThreadPoolExecutor(lanes.jobs) as pool:
        for n in pool.map(ask, programs()):
            totals.update(n)
    lanes.say(f'alone: {totals["asked"]} bodies of {totals["programs"]} programs asked alone, {totals["refused"]} refused, {totals["silent"]} programs without any, as where a declaration is wrong; '
              f'{totals["had"]} of {totals["spoke"]} with a message in the others, {totals["missed"]} messages missed; {totals["needless"]} speak alone in a program that says nothing')
    if not totals['asked'] or totals['had'] * 2 < totals['spoke'] or totals['silent'] * 4 > totals['programs']:
        lanes.failed += 1
        lanes.say('FAIL alone: too few of the bodies with a message were asked alone')


def turned(files, rng):
    """The program with its files and each file's declarations in another order, by a function that gives any edit of it the same."""
    keys = {}

    def key(name):
        return keys.setdefault(name, rng.random())

    def of(files):
        out = {}
        for path, text in files.items():
            if not path.endswith('.kova') or path.endswith('.test.kova'):
                out[path] = text
                continue
            folder, _, name = path.rpartition('/')
            put_at = path if name == 'main.kova' or not folder.startswith('src') else f'{folder}/{"zyxwvutsrq"[int(key(path) * 10)]}_{name}'
            if text is None:  # the edit removes it
                out[put_at] = None
                continue
            lines, found = mutate.scan(path, as_text(text))
            first = found[0].start if found else len(lines)
            # What stands between two declarations goes with the second.
            starts = [first, *(d.end for d in found[:-1])]
            texts = [(key((path, d.kind, d.receiver, d.name)), ''.join(lines[start:d.end]).strip('\n')) for start, d in zip(starts, found)]
            rest = ''.join(lines[found[-1].end:]) if found else ''
            out[put_at] = ''.join(lines[:first]) + '\n\n'.join(text for _, text in sorted(texts)) + '\n' + rest
        return out
    return of


def orders(lanes, kova, seed, n, only, work):
    """The mode `orders`: which bodies a check by the index does again must not rest on the order of files or declarations."""
    rng = random.Random(f'orders {seed}')
    programs = [*trapped(kova), *deep(kova, seed, n, None)]

    def ask(program, chance):
        edits = [edit for edit in program.edits if only in (None, program.name, edit.name)]
        if not edits:
            return Counter()
        of, found = turned(program.files, chance), []
        for turn in (lambda files: files, of):
            with tempfile.TemporaryDirectory(dir=work) as folder:
                runner = Runner(kova, Path(folder), program, 'check')
                base = runner.run(Edit('', turn(program.files), program.cwd), way='index', fill=True)
                first, runs = set(runner.stored('index')), []
                for edit in edits:
                    runs.append(runner.run(Edit(edit.name, turn(edit.files), edit.cwd), way='index'))
                    for path in set(runner.stored('index')) - first:  # the next is from the first text's too
                        path.unlink()
            found.append([(run.parts['exit'], bool(FULL.search(run.report)), {name for _, name, _, _ in AGAIN.findall(run.report)}, run) for run in (base, *runs)])
        for edit, one, other in zip((Edit('', {}), *edits), *found):
            # Text with a syntax error is another text in another order.
            if one[:3] != other[:3] and not any('full: said refused' in run[3].report for run in (one, other)):
                lanes.fail(program, edit, 'check', [f'in another order: exit {one[0]} and {other[0]}, everything checked {one[1]} and {other[1]}, '
                                                   f'again only in the first {sorted(one[2] - other[2])}, only in the second {sorted(other[2] - one[2])}',
                                                   *(line for run in (one, other) for line in run[3].report.splitlines() if 'full:' in line)])
        return Counter(edits=len(edits), again=sum(len(run[2]) for run in found[0]))

    totals = Counter()
    with ThreadPoolExecutor(lanes.jobs) as pool:
        for one in pool.map(ask, programs, [random.Random(rng.random()) for _ in programs]):
            totals.update(one)
    lanes.say(f'orders: {totals["edits"]} edits, each in two orders; {totals["again"]} bodies checked again')
    if not totals['edits'] or not only and not totals['again']:
        lanes.failed += 1
        lanes.say('FAIL orders: nothing was compared')


# ── The modes ────────────────────────────────────────────────────────────────────────────────

def formatted(kova, files):
    """The sources as a development command leaves them: generated ones aren't always formatted."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder) / 'src'
        root.mkdir()
        put(root, files)
        subprocess.run([str(kova), 'check', '.'], cwd=root, stdin=subprocess.DEVNULL, capture_output=True,
                       env=os.environ | switches(folder, on=False) | {'XDG_CACHE_HOME': folder})
        return tree(root)


def built(kova, files, target):
    """What a clean build says of the sources."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder) / 'src'
        root.mkdir()
        put(root, files)
        ran = subprocess.run([str(kova), 'build', '--no-cache', target], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                             env=os.environ | switches(folder, on=False) | {'XDG_CACHE_HOME': folder})
        return ran.stdout + ran.stderr


def led_beside(kova, files):
    """What `led_to` adds to a program, as `kova` formats it; nothing where it can't."""
    led = led_to.led_to({path: as_text(text) if path.endswith('.kova') else text for path, text in files.items()},
                        lambda made: built(kova, made, led_to.PROGRAM))
    return {path: text.decode() for path, text in formatted(kova, led).items() if path not in files} if led else {}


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


# After these a build makes all code again: no list says which code rests on them.
ALL_MADE = ('a C macro\'s value', 'a nested C struct gains a field', 'a C function\'s body',
            'the first operator of a module nobody imports')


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
        if new is None:
            del files[path]
        elif old is None:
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
        Edit('another worktree', at('x/y/two', '../../../lib'), 'x/y/two')], cwd='one', run_tests=True, must_build=True, least=0,
                   least_built=False)  # what a dependency's path tells is part of what each body of its user rests on


def dependency_import():
    """A dependency's unreached errors are hidden, but a missing import is a file error."""
    source = 'lib/src/lib.kova'
    files = {'kova.toml': holes.TOML.format('app') + '\n[deps]\nlib = { path = "lib" }\n', 'src/main.kova': 'fn main() {}\n',
             'lib/kova.toml': holes.TOML.format('lib'), 'lib/js.js': '/** @returns {number} */\nexport function count() { return 3; }\n',
             source: 'import js\n\npub fn made() f64 {\n    return js::count()\n}\n'}
    missing = replaced(files, (source, 'import js\n\n', ''), (source, 'made', 'another'))
    return Program('dependency import', files, [Edit('an uncalled function loses its import', missing, says=('missing-import',)),
                                                 Edit('an invalid file name', files | {'src/Bad.kova': 'fn bad() {}\n'}, says=('file-name',))],
                   targets=dict.fromkeys(COMMANDS, '.'))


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


def ways_to_headers():
    """A C header that is another file than it was, or is reached in another way, while each file looked at before is as it was."""
    good, bad = (f'#include <stdint.h>\nstatic inline {kind} app_one(void) {{ return 1; }}\n' for kind in ('int32_t', 'int64_t'))
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', 'src/withc.kova': 'import c\n\n#c(never_blocks)\npub fn one() i32 {\n    return c::app_one()\n}\n',
             'src/aside.kova': 'pub fn aside() u32 {\n    return 1\n}\n'}
    both = files | {'good.h': good, 'bad.h': bad, 'c.h': Link('good.h')}
    yield Program('c.h is a link', both, [Edit('it leads to another file', both | {'c.h': Link('bad.h')}, says=('type-mismatch',))], quiet=True)
    part = files | {'c.h': '#include "src/part.h"\n', 'src/part.h': good, 'src/real.h': good}
    yield Program('a header by a link', part, [Edit('the file becomes a link to the same text', part | {'src/part.h': Link('real.h')}, says=('c-left-out',))], quiet=True)
    package = {f'package/{path}': text for path, text in (files | {'c.h': '#include "../common/part.h"\n'}).items()}
    yield Program('a header beside the package', package | {'common/part.h': good}, [
        Edit('another in the other worktree', package | {'common/part.h': bad}, 'package', says=('type-mismatch',))], cwd='package', quiet=True)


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


def needs():
    """What an image needs of the runtime for some of its code: the hash seed read at the start, an I/O backend. In a body that is kept, it
    must be found; in one that nothing calls, as an operator of a type of which a kept body holds values, it must not."""
    kinds = [
        ('a hash seed', 'import std\n', 'fn made() u64 {\n    var m = Map<u64, u64>.new()\n    m->put(1, 2)\n    return m.get(1) ?? 0\n}\n', {}),
        ('a simulated world', 'import std\nimport std::testing\n', 'fn made() u64 {\n    let sim = testing::World.new(1)\n    sim.set_parallelism(3)\n    let io: std::Io = sim.io()\n'
         '    let cpu = io.cpu()\n    return u64(cpu.parallelism())\n}\n', {}),
        ('a thread-bound C function', 'import c\nimport std\n', '#c(thread_bound)\nfn made() u64 {\n    return c::two()\n}\n',
         {'c.h': '#include <stdint.h>\nstatic inline uint64_t two(void) { return 2; }\n'})]
    for what, imports, made, more in kinds:
        used = f'{imports}\n{made}\nfn kept() u64 {{\n    return made() + 1\n}}\n\nstruct Held implements std::Equality {{\n    s: String,\n}}\n\n' \
            'fn (a: Held) == (b: Held) bool {\n    return u64(a.s.len() + b.s.len()) == made()\n}\n\nfn count(all: []Held) u64 {\n    return u64(all.len())\n}\n\n' \
            'fn held() u64 {\n    return count([])\n}\n'

        def program(value, other=1):
            return {'kova.toml': 'name = "needs"\nversion = "0.1.0"\n', 'src/used.kova': used, **more,  # noqa: B023
                    'src/gate.kova': f'fn gate() u64 {{\n    return {value}\n}}\n', 'src/other.kova': f'fn other() u64 {{\n    return {other}\n}}\n',
                    'src/gate.test.kova': 'import std::testing\n\ntest "gate" {\n    testing::expect(gate() < 9)\n}\n',
                    'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${gate()} ${other()}\\n", io)\n}\n'}

        ways = {'a kept body': 'kept()', 'a type held': 'held()'}
        yield Program(f'{what}, by nothing', program('u64(1)'), [Edit(f'{what}: by {way}', program(value)) for way, value in ways.items()], run_tests=True, must_build=True)
        for way, value in ways.items():
            yield Program(f'{what}, by {way}', program(value), [Edit(f'{what}: by {way}, and another body', program(value, 2))], run_tests=True, must_build=True)


def list_default():
    """Move a call to a std leaf from a field default into the constructor. The test slice omits
    the C export; whether the checker read the leaf's body must not decide whether to copy it."""
    item = 'src/item.kova'
    files = {
        'kova.toml': holes.TOML.format('app'),
        item: 'struct Item {\n    n: u32 = 1,\n    list: List<u32> = List<u32>.new(),\n}\n\n'
        'fn Item.make() Item {\n    return Item{ .. }\n}\n',
        'src/api.kova': 'pub export c fn version() u32 {\n    return 1\n}\n',
        'src/main.kova': 'fn main() {\n    Item.make()\n}\n',
        'src/empty.kova': 'fn check_empty(xs: List<u32>) {\n    if xs.len() != 0 {\n        panic("not empty")\n    }\n}\n',
        'src/item.test.kova': 'test "empty" {\n    let item = Item.make()\n    check_empty(item.list)\n}\n'}
    moved = replaced(files, (item, ' = List<u32>.new()', ''), (item, 'Item{ .. }', 'Item{ list: List<u32>.new(), .. }'))
    return Program('list default', files, [Edit('a list initializer moves into the constructor', moved)], run_tests=True, must_build=True)


def dropped_hash():
    """A map that is still there when nothing puts into it any more: its copy, which nothing calls, would hash."""
    main, kinds = 'src/main.kova', 'src/kinds.kova'
    files = {
        'kova.toml': 'name = "totals"\nversion = "0.1.0"\n',
        kinds: 'import std\n\nenum Kind implements std::Equality, std::Hash {\n    Small,\n    Large,\n}\n\nstruct Counts {\n    files: u64,\n    lines: u64,\n}\n\n'
        'fn kind(n: u64) Kind {\n    if n > 9 {\n        return Kind.Large\n    }\n    return Kind.Small\n}\n',
        main: 'import std\nimport std::stdout\n\nfn add(totals: mut Map<Kind, Counts>, n: u64) {\n    totals->put(kind(n), Counts{ files: 1, lines: n })\n}\n\n'
        'fn collect() List<Map<Kind, Counts>> {\n    var all = List<Map<Kind, Counts>>.new()\n    all->push(Map<Kind, Counts>.new())\n    return all\n}\n\n'
        'fn main(io: std::Io) !std::IoError {\n    var all = collect()\n    add(mut all[0], 12)\n'
        '    try stdout::print("${all[0].len()}\\n", io)\n}\n'}
    gone = edited(files, [(main, '    totals->put(kind(n), Counts{ files: 1, lines: n })\n', '    if n == 2 && totals.len() == 9 {\n        panic("none")\n    }\n')])
    return Program('totals', files, [Edit('the last use of a hash goes', gone)], run_tests=True, must_build=True)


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
             'src/reached.kova': 'import std::ptr\n\n#c(never_blocks)\nc fn callback(f: ?c fn()) {\n'
             '    if f != null {\n        ptr::call(f)\n    }\n}\n\n'
             '#c(never_blocks)\npub fn address() ?c fn(?c fn()) {\n    return callback\n}\n'}
    return Program('refused', files, [Edit('nothing, where errors were', files)])


def unreached():
    """An error that nothing reaches, which is only a warning, keeps the check from asking for a type left out after it."""
    source = ('fn unused() i32 {\n    return "x"\n}\n\nfn number() i32 {\n    return 3\n}\n\n'
              'pub fn later() i32 {\n    let x = number()\n    return x + 1\n}\n')
    files = {'kova.toml': 'name = "unreached"\nversion = "0.1.0"\n', 'src/main.kova': source}
    return Program('unreached', files, [Edit('the error goes', dict(files, **{'src/main.kova': source.replace('"x"', '1')}))])


def hidden():
    """What can't be checked is said only where nothing else is wrong: it lies in a file that nobody edits."""
    wrong = 'pub fn wrong() u32 {\n    return "x"\n}\n'
    files = {'kova.toml': 'name = "hidden"\nversion = "0.1.0"\n', 'src/wrong.kova': wrong,
             'src/item.kova': 'pub struct Item {\n    n: u32,\n}\n\npub struct Other {\n    k: u32,\n}\n\n'
             'pub fn (a: Item) + (b: Other) Other {\n    return Other{ k: a.n + b.k }\n}\n',
             'src/use.kova': 'pub fn (p: Item).go(o: Other) u32 {\n    return (p + o).n\n}\n'}
    return Program('hidden', files, [Edit('the only error goes', dict(files, **{'src/wrong.kova': wrong.replace('"x"', '1')}), says=('cannot-check',))])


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


def typed_long():
    """A line that is too long once its type is written, in a file that an earlier check left with that type."""
    files = {'kova.toml': 'name = "long"\nversion = "0.1.0"\n',
             'src/pair.kova': 'pub struct Pair<A, B> {\n    pub first: A,\n    pub second: B,\n}\n\npub fn pair_of<A, B>(a: own A, b: own B) Pair<A, B> {\n    return Pair<A, B>{ first: own a, second: own b }\n}\n',
             'src/both.kova': 'pub fn both(words: List<String>, others_of_them: List<String>) usize {\n    let kept = pair_of(words.clone(), others_of_them.clone())\n    return kept.first.len()\n}\n'.replace(
                 'words', 'the_first_words'),
             'src/other.kova': 'pub fn other() u32 {\n    return 1\n}\n'}
    return Program('typed, a long line', files, [Edit('the long line as it was', files), Edit('the long line as it was, and another body', replaced(files, ('src/other.kova', '1', '2')))])


def beside_a_library():
    """A program built after a library that C calls, in one build, and the same program built alone."""
    files = {'kova.toml': 'name = "beside"\nversion = "0.1.0"\npublic = ["leaf", "gen"]\n', 'src/beside.kova': 'export c fn beside_three() u32 {\n    return 3\n}\n',
             'src/gen/pack.kova': 'pub fn pack<T>(x: own T) String {\n    return "${List<T>.from([own x])}"\n}\n',
             'src/leaf/item.kova': 'pub enum Item {\n    One {\n        it: u32,\n    },\n    None,\n}\n\npub fn item() Item {\n    return Item.One{ it: 1 }\n}\n\npub fn (i: Item).rank() u32 {\n    match i {\n        Item.One => return 1\n        Item.None => return 2\n    }\n}\n',
             'cmd/shows/main.kova': 'import std\nimport std::stdout\nimport beside::gen\nimport beside::leaf\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${gen::pack(leaf::item())}\\n", io)\n}\n'}
    changed = replaced(files, ('src/leaf/item.kova', 'return 1', 'return 3'))
    for filled, target in ('cmd/shows', '.'), ('.', 'cmd/shows'):
        yield Program(f'{target} after {filled}', files, [Edit(f'built as {target}, after {filled}', changed, by='build', target=target)], targets=dict.fromkeys(COMMANDS, filled), must_build=True)


def wire_locals():
    """What the compiler writes for `deserialize` has locals, whose names give way to what the module or the file has: a function or an import,
    there from the start, new and gone. Nobody names any of them, and the bytes differ in the places that traces tell."""
    price = ('import std::serde\n\npub struct Price implements serde::Deserialize, serde::Serialize {\n    pub cents: u64 #key("cents"),\n'
             '    pub more: ?List<List<u64>> #key("more"),\n}\n')
    files = {
        'kova.toml': 'name = "names"\nversion = "0.1.0"\n',
        'src/money/money.kova': price,
        'src/money/names.kova': 'pub fn other() u32 {\n    return 1\n}\n',
        'src/index/index.kova': 'pub fn far() u32 {\n    return 1\n}\n',
        'src/n.kova': 'pub fn n() u32 {\n    return 1\n}\n',
        'src/main.kova': 'import names::money\nimport std\nimport std::json\nimport std::serde\nimport std::stdout\n\nfn used() String {\n'
                         '    let r: money::Price!serde::DocumentError = json::deserialize<money::Price>("{\\"cents\\":5,\\"more\\":[[1]]}")\n    if r.error != null {\n        return "no"\n    }\n'
                         '    let text: String!serde::SerializeError = json::serialize(r)\n    if text.error != null {\n        return "bad"\n    }\n'
                         '    return "${r.cents}"\n}\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${used()} ${n()}\\n", io)\n}\n',
        'src/main.test.kova': 'test "used" {\n    if used() != "5" || n() == 9 {\n        panic("none")\n    }\n}\n'}
    of = 'src/money/names.kova'
    body = [('src/n.kova', 'return 1', 'return 2')]
    import_ = files | {'src/money/money.kova': price.replace('import std::serde\n', 'import names::index\nimport std::serde\n').replace(
        '\npub struct', '\npub fn far() u32 {\n    return index::far()\n}\n\npub struct')}
    function = lambda name: f'pub fn {name}() u32 {{\n    return 1\n}}\n'
    has = {'nothing': files, 'an import': import_}
    # Each written method replaces a generated one. The other still uses the field marks.
    for method, text in (
        ('serialize', 'pub fn (p: Price).serialize(s: mut serde::Serializer) !serde::SerializeError {\n'
                      '    try s->write_text("${p.cents}")\n}\n'),
        ('deserialize', 'pub fn Price.deserialize(d: mut serde::Deserializer) Price!serde::DeserializeError {\n'
                        '    try d->skip()\n    return Price{ cents: 5, more: null }\n}\n'),
    ):
        has[f'a written `{method}`'] = files | {'src/money/manual.kova': 'import std::serde\n\n' + text}
    for name in 'index', 'slot_0', 'd', 'seen', 'v', 's', 'd_1', 'slot_1':
        has[f'a function `{name}`'] = files | {of: files[of] + '\n' + function(name)}
    has['the type on another line'] = files | {'src/money/money.kova': price.replace('\n\npub', '\n\n// A price.\npub')}
    has['a function `index`, and `index2`'] = files | {of: files[of] + '\n' + function('index') + '\n' + function('index2')}
    for what, there in has.items():
        edits = [Edit(f'{what}: a body elsewhere', edited(there, body), one_body=True)]
        edits += [Edit(f'{what}, then {after}', then) for after, then in has.items() if after != what and 'nothing' in (what, after)]
        yield Program(f'a written method\'s locals beside {what}', there, edits, run_tests=True, must_build=True)


def held():
    """What a body knows of a type only through the type that holds it."""
    source = (
        'pub struct Ping {\n    pub far: Far,\n    pub pongs: List<Pong>,\n}\n\n'
        'pub struct Pong {\n    pub pings: List<Ping>,\n}\n\n'
        'pub struct Rest {\n    pub n: i64 = 1,\n    // Tag.\n    pub tag: i64 = 2,\n}\n\n'
        'pub fn ping() Ping {\n    return Ping{ far: Far{ n: 1 }, pongs: List<Pong>.new() }\n}\n\n'
        'pub struct Far {\n    pub n: i64,\n}\n')
    main = ('import std\nimport std::stdout\nimport held::rows\n\n'
            'fn far() i64 {\n    let p = rows::ping()\n    return p.far.n\n}\n\n'
            'fn filled() i64 {\n    let r = rows::Rest{ n: 5, .. }\n    return r.n + r.tag\n}\n\n'
            'fn same() i64 {\n    return 1\n}\n\n'
            'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${far()} ${filled()} ${same()}\\n", io)\n}\n')
    rows = 'src/rows/rows.kova'
    files = {'kova.toml': 'name = "held"\nversion = "0.1.0"\n', 'src/main.kova': main, rows: source,
             'src/main.test.kova': 'import std::testing\n\ntest "all" {\n    testing::expect(far() + filled() + same() == 9)\n}\n'}
    return Program('held', files, [Edit(what, replaced(files, (rows, old, new))) for what, old, new in (
        # None moves what follows: places are part of the answers, and would hide that the rest is missing.
        ('what one of two types that hold each other holds', 'pub n: i64,', 'pub n: u64,'),
        ('the value of a default that a literal leaves out', 'i64 = 2', 'i64 = 3'),
        ('a field is private, at the same place', '// Tag.\n    pub tag', '// The tag.\n    tag'),
    )], run_tests=True, must_build=True)


def taken_items():
    """A part that moves out of a loop's item has a mark for whether the item still has it: a body gets one or loses it, by its own text or by the type."""
    rows, main = 'src/rows/rows.kova', 'src/main.kova'
    files = {'kova.toml': 'name = "taken"\nversion = "0.1.0"\n',
             rows: 'pub struct Row<T> {\n    pub n: u32,\n    pub name: String,\n    pub more: T,\n}\n\n'
             'pub iterator rows<T>(n: u32, make: fn(u32) T) Row<T> {\n    for i in 0..<n {\n        yield Row<T>{ n: i, name: "row ${i}", more: make(i) }\n    }\n}\n\n'
             'pub fn made(n: u32) u32 {\n    return n\n}\n',
             main: 'import std\nimport std::stdout\nimport taken::rows\n\n'
             'fn names(want: u32) String {\n    var kept = List<String>.new()\n    for r in rows::rows(4, rows::made) {\n        if r.n == want {\n'
             '            kept->push(r.name.clone())\n        }\n    }\n    return "${kept}"\n}\n\n'
             'fn others<T>(want: u32, make: fn(u32) T) String {\n    var kept = List<T>.new()\n    for r in rows::rows(4, make) {\n        if r.n == want {\n'
             '            continue\n        }\n        kept->push(own r.more)\n    }\n    return "${kept}"\n}\n\n'
             'fn main(io: std::Io) !std::IoError {\n    try stdout::print("${names(1)} ${others(2, rows::made)}\\n", io)\n}\n',
             'src/main.test.kova': 'import std::testing\nimport taken::rows\n\ntest "all" {\n    testing::expect(names(9) == "[]" && names(1) != "[]" && others(2, rows::made) != "[]")\n}\n'}
    moved = replaced(files, (main, 'r.name.clone()', 'own r.name'))
    owned = ((rows, 'pub fn made(n: u32) u32 {\n    return n\n', 'pub fn made(n: u32) String {\n    return "more ${n}"\n'),)
    yield Program('items stay whole', files, [Edit('a part of an item moves', moved, one_body=True), Edit('a part of an item owns memory now', replaced(files, *owned))],
                  run_tests=True, must_build=True)
    yield Program('items lose a part', replaced(moved, *owned), [
        Edit('no part of an item moves', replaced(files, *owned), one_body=True), Edit('a part of an item is plain data now', moved)], run_tests=True, must_build=True)


def led_far():
    """Code that is made again for what it holds, far down: only the code before leads to each function, from a `main` with several definitions."""
    inner, last = 'src/low/inner.kova', 8
    steps = ''.join(f'fn (h: mut Holder)->step{i}() u32 {{\n    return h->step{i + 1}() + {i}\n}}\n\n' for i in range(last))
    main = ('import std\nimport std::stdout\nimport far::low\n\nstruct Holder {\n    all: List<low::Inner>,\n}\n\n' + steps
            + f'fn (h: mut Holder)->step{last}() u32 {{\n    h.all->push(low::Inner.new())\n    return u32(h.all.len())\n}}\n\n'
            'fn counted() u32 {\n    var h = Holder{ all: List<low::Inner>.new() }\n    return h->step0()\n}\n\nfn same() u32 {\n    return 1\n}\n\n'
            'fn main(args: []String, io: std::Io) u8!std::IoError {\n    let n: u32\n    let cpu: std::Cpu = io.cpu()\n'
            '    taskgroup (cpu) {\n        n = spawn counted()\n    }\n    try stdout::print("${n} ${same()}\\n", io)\n    return u8(args.len())\n}\n')
    files = {'kova.toml': 'name = "far"\nversion = "0.1.0"\n', 'src/main.kova': main,
             inner: 'pub struct Inner {\n    n: u32 = 1,\n}\n\npub fn Inner.new() Inner {\n    return Inner{ .. }\n}\n\npub fn (i: Inner).number() u32 {\n    return i.n\n}\n',
             'src/main.test.kova': 'import std::testing\n\ntest "same" {\n    testing::expect(same() == 1)\n}\n'}
    renamed = replaced(files, (inner, '    n: u32 = 1,\n', '    m: u32 = 1,\n'), (inner, 'return i.n\n', 'return i.m\n'))
    larger = replaced(files, (inner, '    n: u32 = 1,\n', '    n: u32 = 1,\n    more: u64 = 2,\n'))
    return Program('led far', files, [Edit('a private field gets another name', renamed, sliced=True, looks=1),
                                      Edit('a type gets a private field', larger, sliced=True, looks=2)], must_build=True)


def repaired_index():
    """Neither small edit alone warrants a new index, but both together do after `own` is restored."""
    files = {'kova.toml': holes.TOML.format('marks'),
             'src/add.kova': 'pub fn add(xs: mut List<String>, s: own String) {\n    xs->push(s)\n}\n',
             'src/number.kova': 'pub fn number() u32 {\n    return 1\n}\n',
             'src/more.kova': '\n'.join(f'pub fn other{i}() u32 {{\n    return {i}\n}}\n' for i in range(80))}
    changed = replaced(files, ('src/number.kova', 'return 1', 'return 2'))
    return Program('repaired index', files, [Edit('another body changes', changed, sliced=True, renew=True)], must_build=True)


def large_file():
    """A body that is worth another index, in a file that is much of the program: only that body is read again for it."""
    def body(name, n):
        lines = ''.join(f'    if n == {i} {{\n        return n + {n + i}\n    }}\n' for i in range(8))
        return f'pub fn {name}(n: u32) u32 {{\n{lines}    return n\n}}\n'
    one, names = 'src/large.kova', [f'part{i}' for i in range(12)]
    files = {'kova.toml': 'name = "large"\nversion = "0.1.0"\n', one: '\n'.join(body(name, 10 * i) for i, name in enumerate(names)),
             **{f'src/small{k}.kova': '\n'.join(body(f'small{k}_{i}', 100 * k + i) for i in range(3)) for k in range(7)},
             'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${' + ' + '.join(f'{name}(1)' for name in names[:4]) + '}\\n", io)\n}\n',
             'src/main.test.kova': 'import std::testing\n\ntest "a part" {\n    testing::expect(part1(9) == 9)\n}\n'}
    first = replaced(files, (one, 'return n + 32\n', 'return n + 33\n'))
    # The same text stays edited across the next commands. A name in a skipped body must still
    # bring it back, at its new line, even when the error comes from a different file.
    small = 'src/small0.kova'
    call = replaced(first, (one, 'return n + 31\n', '// }\n        return small0_0(n)\n'),
                    ('src/main.kova', 'fn main(', '// Print the first four parts.\nfn main('))
    moved = replaced(call, (one, 'pub fn part3', '// Includes the closing brace in a comment.\npub fn part3'))
    wrong = replaced(moved, (small, 'small0_0(n: u32)', 'small0_0(n: u32, extra: u32)'))
    # Each file is parsed again even when only its documentation changes.
    docs = files.copy()
    for path in (small, 'src/small1.kova'):
        docs[path] = '/// A small part.\n' + files[path]
    edits = [Edit('only documentation in two files', docs, sliced=True, renew=True),
             Edit('one body of a large file', first, one_body=True),
             Edit('a new call in that body', call), Edit('a line above the call', moved),
             Edit('the callee needs another argument', wrong, says=('argument-count',), sliced=True),
             Edit('a fix outside the large file', replaced(moved, (small, 'return n + 0\n', 'return n + 9\n'))),
             Edit('syntax in that body breaks', replaced(moved, (one, 'small0_0(n)', 'small0_0(')), says=('syntax',)),
             Edit('a nested declaration', replaced(moved, (one, '// }', 'fn inside() {}')), says=('local-function',)),
             Edit('the file needs formatting', replaced(moved, (one, 'small0_0(n)', 'small0_0( n )')))]
    return Program('large file', files, edits, limits=True, keep_cache=True)


def unused_twin():
    main, user = 'src/main.kova', 'src/use.kova'
    files = {'kova.toml': 'name = "cells"\nversion = "0.1.0"\n',
             'src/cell.kova': ('struct Cell<T> {\n    value: T,\n}\n\n'
                               '#also_mut\nfn (c: Cell<T>).get() T in c {\n    return c.read()\n}\n\n'
                               '#also_mut\nfn (c: Cell<T>).read() T in c {\n    return c.value\n}\n'),
             user: 'fn go() u8 {\n    return Cell<u8>{ value: 2 }.get()\n}\n',
             main: 'fn main() {\n    debug_print(go())\n}\n'}
    other = replaced(files, (main, 'go()', 'go() +% 1'))
    both = replaced(other, (user, 'return Cell<u8>{ value: 2 }.get()',
                            'var c = Cell<u8>{ value: 2 }\n    c->get().* = 3\n    return c.get()'))
    yield Program('unused twin', files, [
        Edit('only the reader is called', other, says=('unused-function',), sliced=True),
        Edit('call the writable twin too', both, sliced=True),
        Edit('remove the writable call', other, says=('unused-function',), sliced=True),
    ], chained=True, must_build=True)

    # One writable method calls only itself. An interface uses only the reader of another.
    extra = {'src/views.kova': ('interface View {\n    fn (v: Self).peek() u8 in v\n}\n\n'
                                'struct Crate implements View {\n    n: u8,\n}\n\n'
                                '#also_mut\nfn (b: Crate).peek() u8 in b {\n    return b.n\n}\n\n'
                                '#also_mut\nfn (b: Crate).item() u8 in b {\n    if b.n == 0 {\n'
                                '        return b.item()\n    }\n    return b.n\n}\n\n'
                                'pub fn item() u8 {\n    return Crate{ n: 1 }.item()\n}\n')}
    yield Program('other twin uses', both | extra, [
        Edit('remove a call beside recursive and interface uses', other | extra, says=('unused-function',), sliced=True),
    ], must_build=True)


def named_by_edited():
    """What an edited file uses of its module, where nobody else does: a variant can have the name of the type that it holds.
    Then one body after another in files of their own, each check from the index that the one before left."""
    kinds, user = 'src/kinds.kova', 'src/user.kova'
    files = {'kova.toml': 'name = "named"\nversion = "0.1.0"\n',
             'src/held.kova': 'struct Ruled {\n    n: u32,\n}\n\nstruct Plain {\n    n: u32,\n}\n\nconst MOST: u32 = 9\n',
             kinds: 'enum Kind {\n    Ruled {\n        by: Ruled,\n    },\n    None,\n}\n\nfn (k: Kind).read() u32 {\n    match k {\n        Kind.Ruled => return k.by.n\n        Kind.None => return 0\n    }\n}\n\npub fn one() u32 {\n    return Kind.None.read() + 1\n}\n\npub fn zero() u32 {\n    return 0\n}\n',
             user: 'pub fn two() u32 {\n    let p = Plain{ n: MOST }\n    return p.n\n}\n\npub fn three() u32 {\n    return one() + 2\n}\n',
             'src/other.kova': 'pub fn four() u32 {\n    return three() + 1\n}\n\npub fn five() u32 {\n    return 5\n}\n'}
    # So much text that one small body alone is no reason for another index.
    files['src/long.kova'] = '// Nothing but text.\n' * 500 + 'pub const LONG: u32 = 1\n'
    first = replaced(files, (kinds, '{\n    return 0\n', '{\n    return 7\n'))
    second = replaced(first, (user, 'one() + 2', 'one() + 4'))
    third = replaced(second, ('src/other.kova', 'return 5\n', 'return 6\n'))
    unused = replaced(third, (user, 'n: MOST', 'n: 3'))
    again = replaced(unused, (kinds, '    Ruled {\n        by: Ruled,\n    },\n', '    Ruled {\n        by: u32,\n    },\n'), (kinds, 'k.by.n', 'k.by'))
    return Program('named by edited files', files, [
        Edit('a body beside the enum', first, one_body=True), Edit('a body beside the other use', second, one_body=True),
        Edit('a body in a third file', third, one_body=True), Edit('a constant is used no more', unused, says=('unused-constant',), sliced=True),
        Edit('nor is the type that the variant held', again, says=('unused-constant', 'unused-type'), sliced=True),
        Edit('as at first', files)], chained=True, quiet=True)


def callback():
    """An external call, not an inline wrapper: keep the adapter, then make it again for a new use."""
    call = 'src/call.kova'
    signature = 'int32_t visit(int32_t (*f)(void *), void *ctx)'
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n\n[c]\nsources = ["visit.c"]\n',
             'c.h': f'#include <stdint.h>\n{signature};\n', 'visit.c': '#include "c.h"\n' + signature + ' { return f(ctx); }\n',
             'src/count.kova': 'struct Count {\n    n: i32 = 2,\n}\n\nc fn read(count: Count) i32 {\n    return count.n\n}\n',
             call: 'import c\n\n#c(blocks)\nfn call() i32 {\n    let count = Count{ .. }\n    return c::visit(read, count)\n}\n',
             'src/result.kova': 'fn result() i32 {\n    return call() + 1\n}\n',
             'src/result.test.kova': 'test "result" {\n    debug_print(result())\n}\n',
             'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${result()}\\n", io)\n}\n'}
    yield Program('callback', files, [Edit('keep the call', replaced(files, ('src/result.kova', '+ 1', '+ 2')), sliced=True, looks=1),
                                      Edit('make the call', replaced(files, (call, 'read, count)', 'read, count) + 1')))], must_build=True)
    # Even without tests, a callback roots a test image. Don't add a test beside it.
    empty = {path: text for path, text in files.items() if path not in ('src/main.kova', 'src/result.test.kova')}
    yield Program('callback without tests', empty, [Edit('unchanged callback', empty)], targets={'test': '.'})
    # A helper in a test file, not just the test itself, cannot supply the ordinary program's callback.
    helper = 'src/pass.test.kova'
    both = files | {helper: files[call].replace('fn call()', 'fn for_test()') + '\ntest "visit" {\n    debug_print(for_test())\n}\n'}
    only = both | {call: 'fn call() i32 {\n    return 7\n}\n'}
    yield Program('callback in a test helper', both, [
        Edit('only the test helper passes it', only, says=('c-callback',)),
        Edit('restore the ordinary call', both),
        Edit('check the helper again', replaced(only, (helper, 'read, count)', 'read, count) + 1')), says=('c-callback',)),
    ], chained=True, must_build=True)
    bound = replaced(files, (call, '#c(blocks)', '#c(thread_bound)'))
    yield Program('thread-bound callback', bound, [Edit('beside the call', replaced(bound, ('src/result.kova', '+ 1', '+ 2')))], must_build=True)


def constant_defaults():
    # A deleted declaration can leave only a head to check. Dropping its default
    # would hide the error, even in a package without C or any function bodies.
    remaining = {'kova.toml': 'name = "items"\nversion = "0.1.0"\n',
                 'src/item.kova': 'pub struct Item {\n    pub mid: u32 = BASE,\n}\n'}
    before = remaining | {'src/base.kova': 'pub const BASE: u32 = 2\n'}
    yield Program('constant in a default', before, [
        Edit('remove the constant', remaining, says=('constant-value',)),
        Edit('restore the constant', before),
    ], chained=True)

    # A C name keeps this initializer in the slice even when no body needs checking.
    path = 'src/item.kova'
    files = {'kova.toml': 'name = "items"\nversion = "0.1.0"\n',
             'c.h': '#define LOW 1\n#define HIGH 3\n',
             path: 'import c\n\nconst BASE: u32 = 2\n\n'
                   'struct Options {\n    low: u32,\n    mid: u32 = BASE,\n    high: u32,\n}\n\n'
                   'struct Bundle {\n    item: Options,\n}\n\n'
                   'const NESTED: Bundle = Bundle{ item: Options{ low: c::LOW, high: c::HIGH, .. } }\n\n'
                   'fn value() u32 {\n    return NESTED.item.mid\n}\n',
             'src/main.kova': 'fn main() {\n    debug_print(value())\n}\n',
             'src/item.test.kova': 'test "value" {\n    debug_print(value())\n}\n'}
    changed = replaced(files, (path, 'BASE: u32 = 2', 'BASE: u32 = 4'))
    wrapped = replaced(changed, (path, 'import c', 'import c\nimport std'),
                       (path, 'struct Bundle {', 'struct Bundle implements std::Equality {'),
                       (path, 'struct Options {', 'struct Options implements std::Equality {'),
                       (path, 'item: Options,', 'item: Options = Options{ low: c::LOW, high: c::HIGH, .. },'),
                       (path, 'Bundle{ item: Options{ low: c::LOW, high: c::HIGH, .. } }', 'Bundle{ .. }'))
    yield Program('constant defaults', files, [
        Edit('unchanged nested literal', files, sliced=True),
        Edit('change the default through a constant', changed),
        Edit('remove the default', replaced(changed, (path, ' = BASE', '')), says=('missing-field',)),
        Edit('take the nested literal from an implementing type', wrapped),
        Edit('unchanged nested default', wrapped, sliced=True),
    ], chained=True, must_build=True)

    # Losing the assertion for DEF moves the wrapper that expands line(). The linked
    # program then gives a different answer even though none of its Kova bodies changed.
    files = files | {
        'c.h': 'typedef unsigned int Count;\n#define DEF 1\nstatic inline int line(void) { return 0; }\n#define line() __LINE__\n',
        path: 'import c\n\nstruct Item {\n    n: c::Count = c::DEF,\n}\n\n'
              '#c(never_blocks)\nfn value() u32 {\n    return Item{ .. }.n + u32(c::line())\n}\n',
    }
    yield Program('C name in a default', files, [Edit('unchanged wrapper', files, sliced=True)], must_build=True)


def changed_side():
    # The reader sees enumerators, so removing A doesn't change the declarations. The C compiler
    # expands each checked name twice. Without A's assertion it reads B as zero, not one: neither
    # keeping the old checks nor checking just the edited file would report the disagreement.
    call = 'src/call.kova'
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n',
             'c.h': 'enum { A = 0, B = 1 };\n#ifndef __ARO_EMULATE__\n#define A (__COUNTER__ / 2)\n#define B (__COUNTER__ / 2)\n#endif\n'
                    'static inline int first(void) { return 1; }\nstatic inline int next(void) { return 2; }\n',
             call: 'import c\n\n#c(never_blocks)\nfn value() i32 {\n    return c::first() + i32(c::A)\n}\n',
             'src/other.kova': 'import c\n\nfn other() i32 {\n    return i32(c::B)\n}\n',
             'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${value() + other()}\\n", io)\n}\n'}
    yield Program('changed C checks', files, [
        Edit('add a wrapper', replaced(files, (call, 'c::first()', 'c::first() + c::next()')), sliced=True, looks=1),
        Edit('an omitted check now fails', replaced(files, (call, ' + i32(c::A)', ''))),
    ], must_build=True)

    # Delete a whole declaration: no body needs rechecking, but B's assertion still
    # has to be generated from the field default or the build succeeds incorrectly.
    remaining = {'kova.toml': files['kova.toml'], 'c.h': files['c.h'],
                 'src/main.kova': 'import c\n\nstruct Item {\n    n: i32 = i32(c::B),\n}\n\n'
                                  '#c(never_blocks)\nfn main() {\n    debug_print(Item{ .. }.n + c::first())\n}\n'}
    before = remaining | {call: 'import c\n\npub fn extra() i32 {\n    return i32(c::A)\n}\n'}
    yield Program('C check in a default', before, [Edit('remove the earlier check', remaining)], must_build=True)


def threaded_sites():
    """Only kept code calls the large marked function. The other site leaves the image on the second edit."""
    call, result = 'src/call.kova', 'src/result.kova'
    lines = ''.join(f'    if n == {i} {{\n        return c::read_number({i})\n    }}\n' for i in range(5))
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n',
             'c.h': '#include <stdint.h>\nstatic inline int32_t read_number(int32_t n) { return n; }\n',
             call: 'import c\n\n#c(thread_bound)\nfn first(n: i32) i32 {\n' + lines + '    return c::read_number(n)\n}\n\n'
             '#c(thread_bound)\nfn second() i32 {\n    return c::read_number(2)\n}\n\nfn kept() i32 {\n    return first(1)\n}\n',
             result: 'fn result() i32 {\n    return kept() + second() + 1\n}\n',
             'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${result()}\\n", io)\n}\n'}
    return Program('threaded sites', files, [
        Edit('keep both sites', replaced(files, (result, '+ 1', '+ 2')), sliced=True, looks=1),
        Edit('only the indirect call remains', replaced(files, (result, ' + second()', ''))),
        Edit('move the marks', replaced(files, (call, 'import c\n', 'import c\n\n// Calls.\n'))),
    ], limits=True, must_build=True)


def marked_for_code():
    """Marked functions that reach C only by the cleanup of what they hold, and are there for their code alone: too many for the first look, which can't tell of them."""
    def body(name, n, first='', mark='', last='n'):
        lines = ''.join(f'    if n == {i} {{\n        return n + {n + i}\n    }}\n' for i in range(8))
        return f'{mark}fn {name}(n: i32) i32 {{\n{first}{lines}    return {last}\n}}\n'
    item, holders, others = 'src/low/item.kova', [f'holder{i}' for i in range(5)], [f'other{i}' for i in range(10)]
    files = {'kova.toml': 'name = "marked"\nversion = "0.1.0"\n',
             'c.h': '#include <stdint.h>\nstatic inline int32_t noted(int32_t n) { return n; }\n',
             'src/low/calls.kova': 'import c\n\n#c(never_blocks)\nfn call(n: i32) i32 {\n    return c::noted(n)\n}\n',
             item: 'import std\n\npub struct Item implements std::Cleanup {\n    pub n: i32 = 1,\n}\n\npub fn Item.new() Item {\n    return Item{ .. }\n}\n\n'
             '#c(never_blocks)\nfn (item: mut Item)->cleanup() {\n    item.n = call(item.n)\n}\n',
             'src/main.kova': 'import std\nimport std::stdout\nimport marked::low\n\n'
             + '\n'.join([body(name, 10 * i, '    let item = low::Item.new()\n', '#c(never_blocks)\n', 'n + item.n') for i, name in enumerate(holders)]
                         + [body(name, 100 * i) for i, name in enumerate(others)])
             + '\nfn main(io: std::Io) !std::IoError {\n    var sum: i32 = 0\n' + ''.join(f'    sum += {name}(1)\n' for name in holders + others)
             + '    try stdout::print("${sum}\\n", io)\n}\n'}
    larger = replaced(files, (item, '    pub n: i32 = 1,\n', '    pub n: i32 = 1,\n    more: i64 = 2,\n'))
    # It has more to clean up, which the first look finds out: it ends before it is known whether there is an error.
    owns = replaced(files, (item, '    pub n: i32 = 1,\n', '    pub n: i32 = 1,\n    more: String = "some",\n'))
    return Program('marked for code', files, [Edit('what they hold gets a private field', larger, sliced=True, looks=2),
                                              Edit('what they hold gets a private field that owns memory', owns, sliced=True, looks=3)], must_build=True, limits=True)


def trapped(kova, leads=False):
    """The programs of index_programs.py and far_programs.py. `leads`: with what lets them be built, where that can be."""
    for trap in (*index_programs.traps(), *far_programs.traps()):
        base = {path: text.decode() for path, text in formatted(kova, trap.files).items()}
        led = led_beside(kova, base) if leads else {}
        edits = []
        for t in trap.tries:
            files = edited(base, t.changes)
            if t.same_places and {path: len(text) for path, text in files.items()} != {path: len(text) for path, text in base.items()}:
                raise ValueError(f'{trap.name}: {t.name}: it must move nothing')
            edits.append(Edit(f'{trap.name}: {t.name}', files, says=t.says, one_body=t.silent, sliced=t.sliced))
        own = [str(Path(path).parent) for path in base if re.fullmatch(r'cmd/\w+/main\.kova', path)]  # the library beside it has no code
        # Compare diagnostics of the edit, including missing marks, before any repair.
        yield Program(trap.name, base, edits, quiet=trap.quiet, led=led, env={'KOVA_INTERNAL_TIDY': '0'},
                      targets=dict.fromkeys(('build', 'run'), own[0]) if own else {})


def one_after_another():
    """Edits after edits, in two worktrees, with the store replaced between them, back again, and with a damaged one."""
    one, two, main = 'src/a/one.kova', 'src/a/two.kova', 'src/main.kova'
    files = {
        'kova.toml': 'name = "turns"\nversion = "0.1.0"\n',
        one: 'pub fn first() u32 {\n    return 1\n}\n\npub struct Held {\n    pub n: u32,\n}\n\npub fn held() Held {\n    return Held{ n: first() }\n}\n',
        two: 'pub fn second() u32 {\n    return held().n + first()\n}\n\npub fn third() u32 {\n    return second()\n}\n',
        main: 'import std\nimport std::stdout\nimport turns::a\n\nfn main(io: std::Io) !std::IoError {\n'
        '    try stdout::print("${a::second()} ${a::third()} ${a::held().n}\\n", io)\n}\n'}
    body = edited(files, [(one, '    return 1\n', '    return 7\n')])
    # Every declaration after it gets another number.
    more = edited(body, [(one, 'pub fn first() u32 {', 'pub fn before() u32 {\n    return 2\n}\n\npub fn first() u32 {')])
    signed = edited(more, [(one, 'pub n: u32', 'pub n: i32'), (one, 'n: first()', 'n: 3')])
    gone = edited(more, [(one, 'pub fn held() Held {\n    return Held{ n: first() }\n}\n', '')])
    # The same text, and a name that is now another file's.
    across = edited(files, [(one, 'pub fn first() u32 {\n    return 1\n}\n\n', ''), (two, None, files[two] + '\npub fn first() u32 {\n    return 1\n}\n')])
    swapped = edited(files, [(two, 'fn second() u32 {\n    return held().n + first()', 'fn third() u32 {\n    return held().n + first()'),
                             (two, 'fn third() u32 {\n    return second()', 'fn second() u32 {\n    return third()')])
    turns = [('one body', body, {'one_body': True}), ('one more function before the others', more, {'old': True}),
             ('then a field gets another type', signed, {'says': ('type-mismatch',)}), ('in the first worktree, as at first', files, {'here': True}),
             ('then a function goes, in the other', gone, {'says': ('unknown-function',), 'old': True}), ('as before that', more, {'here': True, 'old': True}),
             ('a field gets another type after all', signed, {'says': ('type-mismatch',), 'here': True}),
             ('as at first, in the other', files, {'old': True}), ('a function moves to another file', across, {'old': True}),
             ('two functions change names', swapped, {'old': True}), ('back once more', files, {'here': True}),
             ('and a field gets another type', edited(files, [(one, 'pub n: u32', 'pub n: i32'), (one, 'n: first()', 'n: 3')]), {'says': ('type-mismatch',)})]
    # In that order: each edit starts from what the one before it left.
    yield Program('turns', files, [Edit(f'turn {i}: {what}', then, **more_) for i, (what, then, more_) in enumerate(turns)], must_build=True,
                  quiet=True, together=True, harm=8)


def unformatted(kova):
    """The check that fills the store formats the file: what it stores must be of the text that it leaves."""
    one, two = 'src/one.kova', 'src/two.kova'
    bad = {
        'kova.toml': 'name = "bad"\nversion = "0.1.0"\n',
        one: 'pub   fn   first(  )   u32   {\n        return     1\n}\n\n\n\n\npub struct   Held   {\n  pub n:   u32,\n}\n\n\n\n'
        'pub fn   held(  )  Held {\n  return   Held{   n:   first(  )   }\n}\n',
        two: 'pub   fn second(  )   u32 {\n      return   held(  ).n   +   first(  )\n}\n\n\n\npub fn   third(  )  u32 {\n  return   second(  )\n}\n'}
    good = {path: text.decode() for path, text in formatted(kova, bad).items()}
    if any(good[path] == bad[path] for path in (one, two)):
        raise ValueError('a check must format these files')
    typed = [(one, 'pub n: u32', 'pub n: i32'), (one, 'n: first()', 'n: 3')]
    body = [(one, 'return 1\n', 'return 7\n')]
    yield Program('unformatted', bad, [
        Edit('as a check left the badly formatted files', good, here=True),
        Edit('one body, in a file that was badly formatted', edited(good, body), one_body=True, here=True),
        Edit('the badly formatted files again', bad),
        Edit('one of them, badly formatted again', good | {one: bad[one]}),
        Edit('a field gets another type, where all was badly formatted', edited(good, typed), says=('type-mismatch',)),
        Edit('that, in a file still badly formatted', good | {one: bad[one].replace('n:   u32', 'n:   i32').replace('n:   first(  )', 'n:   3')},
             says=('type-mismatch',))], quiet=True)
    yield Program('formatted', good, [Edit('a formatted file is badly formatted', good | {one: bad[one]})], quiet=True)


def changed_heads():
    """Change the element without touching either container. A written operator displaces the derived one in another file."""
    item, count = 'src/item.kova', 'src/count.kova'
    fields = '    key: u32 = 3,\n    value: u32 = 5,\n'
    tags = '    First,\n    Last,\n'
    files = {
        'kova.toml': index_programs.MANIFEST,
        count: 'const COUNT: usize = 2\n',
        'src/label.kova': 'fn label() String {\n    return "page"\n}\n',
        item: 'import std\n\nenum Side implements std::Equality {\n' + tags + '}\n\nstruct Item implements std::Equality {\n'
              + fields + '    side: Side = Side.First,\n}\n',
        'src/page.kova': 'struct Page {\n    cells: [COUNT]Item,\n    tail: u32,\n}\n\n'
                         'fn page() Page {\n    return Page{ cells: [COUNT]Item.filled(Item{ .. }), tail: 7 }\n}\n',
        'src/read.kova': 'fn (p: Page).read() String {\n    let xs = List<Item>.from([p.cells[1], Item{ value: 9, .. }])\n'
                         '    let x: Item = xs[1]\n    return "${label()} ${same(xs)} ${x.key} ${xs[0].value} ${x.side} ${p.cells.len()} ${p.tail}"\n}\n',
        'src/same.kova': 'fn same(xs: List<Item>) bool {\n    return xs[0] == xs[1]\n}\n',
        'src/main.kova': 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${page().read()}\\n", io)\n}\n',
        'src/page.test.kova': 'test "page" {\n    if page().read().len() == 0 {\n        panic("empty")\n    }\n}\n'}
    grown = replaced(files, (item, fields, '    extra: u64 = 8,\n' + fields))
    longer = replaced(grown, (count, '= 2', '= 4'))
    both = replaced(longer, (item, '= 5', '= 6'))
    reordered = replaced(grown, (item, fields, '    value: u32 = 5,\n    key: u32 = 3,\n'))
    moved = replaced(reordered, (item, tags, '    Last,\n    First,\n'))
    changed = replaced(moved, (item, 'struct Item', '// A different default.\nstruct Item'), (item, '= 5', '= 6'))
    manual = changed | {'src/equal.kova': 'fn (a: Item) == (b: Item) bool {\n    return a.key == b.key\n}\n'}
    miss = replaced(changed, ('src/page.kova', 'tail: 7', 'tail: pages()'))
    found = miss | {'src/more.kova': 'fn pages() u32 {\n    return 8\n}\n'}
    shadow = found | {'src/extra.kova': 'pub fn xs() u32 {\n    return 1\n}\n'}
    guarded = replaced(found, ('src/more.kova', 'fn pages', 'import std::cpu::x86_64\n\n#cpu(x86_64::ssse3)\nfn pages'))
    edits = [Edit(name, after, must_link=True) for name, after in (
        ('grow the plain element', grown), ('change length and default', both), ('undo only the default', longer),
        ('restore the length', grown), ('swap fields', reordered), ('swap variants', moved),
        ('move and change a default', changed), ('override derived equality', manual), ('restore derived equality', changed))]
    edits += [Edit('call a missing function', miss, says=('unknown-function',)), Edit('supply the function', found, must_link=True),
              Edit('a new function conflicts with a local', shadow, says=('shadowing',)),
              Edit('require a CPU feature', guarded, says=('cpu-call',)), Edit('restore the element', files, must_link=True)]
    return Program('changed heads', files, edits, chained=True, quiet=True, run_tests=True)


def dispatch():
    """Keep the caller's file fixed, even when the slot moves. Both Writers have a write."""
    def files(*, first=False, owns=False, cleanup=False, printing=False, second=False, use='One', installed=False):
        slot = '    fn (w: Self).size() usize\n' if first else ''
        interface = ('import std\n\npub interface Writer {\n' + slot +
                     '    fn (w: mut Self)->write(bytes: []u8, io: std::Io) !std::IoError\n}\n')
        caller = ('import std\n\npub fn send(w: mut Writer, io: std::Io) !std::IoError {\n'
                  '    try w->write("abc".bytes(), io)\n}\n\n'
                  'pub fn through_std(w: mut std::Writer, io: std::Io) !std::IoError {\n'
                  '    try w->write("abc".bytes(), io)\n}\n')
        call = 'through_std' if installed else 'send'
        main = ('import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n'
                f'    var w = {use}{{ .. }}\n    try {call}(mut w, io)\n    try stdout::print("${{w.n}}\\n", io)\n}}\n')

        def writer(name, scale):
            field = '    text: String = "yes",\n' if owns else ''
            drop = ', std::Cleanup' if cleanup else ''
            io = 'io' if printing else '_'
            return ('import std\n' + ('import std::stdout\n' if printing else '') +
                    f'\nstruct {name} implements Writer, std::Writer{drop} {{\n{field}    n: usize = 0,\n}}\n\n'
                    f'pub fn (w: {name}).size() usize {{\n    return w.n\n}}\n\n'
                    f'fn (w: mut {name})->write(bytes: []u8, {io}: std::Io) !std::IoError {{\n'
                    f'    w.n += bytes.len() * {scale}\n' + ('    try stdout::print("sent", io)\n' if printing else '') + '}\n' +
                    (f'\nfn (_: mut {name})->cleanup() {{}}\n' if cleanup else ''))

        return {'kova.toml': 'name = "calls"\nversion = "0.1.0"\n', 'src/main.kova': main, 'src/send.kova': caller,
                'src/slots.kova': interface, 'src/one.kova': writer('One', 1)} | ({'src/two.kova': writer('Two', 2)} if second else {})

    return Program('dispatch', files(), [
        Edit('another implementation', files(second=True)),
        Edit('only the new one is reached', files(second=True, use='Two')),
        Edit('a slot before write', files(second=True, use='Two', first=True)),
        Edit('remove the slot', files(second=True, use='Two')),
        Edit('remove the implementation', files()),
        Edit('the writer owns text', files(owns=True)),
        Edit('the writer has cleanup', files(owns=True, cleanup=True)),
        Edit('the method performs I/O', files(printing=True)),
        Edit('the installed slot instead', files(printing=True, installed=True)),
        Edit('back to the first program', files()),
    ], must_build=True, chained=True)


def kit(kova, *, directed=False):
    # Select before formatting: every description edit builds a fresh source tree.
    def select(edits, *names):
        if not directed:
            return edits
        by_name = dict(edits)
        return [(name, by_name[name]) for name in names]

    description = reuse_programs.described()
    plain = select(text_edits(), 'a constant three away', 'a String added, two structs deep',
                   'a function moves to another file, same line', 'a generic function changes')
    interfaces = select(described_edits(), 'an interface gains a first method')
    headers = select(c_edits(), "a C macro's value")
    for name, c, texts, changes in (('kit', False, plain, interfaces), ('kit with C', True, headers, [])):
        base = {path: text.decode() for path, text in formatted(kova, reuse_programs.sources(description, c=c)).items()}
        edits = [Edit(what, edited(base, change)) for what, change in texts]
        edits += [Edit(what, formatted(kova, reuse_programs.sources(change(description), c=c))) for what, change in changes]
        yield Program(name, base, edits, run_tests=True, must_build=True, least=1 / 3)


def directed(kova, **_):
    # Fill once per program. In particular, try both ways of silently changing
    # a generated method: an import takes a local name, or a written method
    # replaces it without changing a word of the type declaration.
    yield from kit(kova, directed=True)
    # Import discovery may have deferred the line index. Compare the errors
    # after a successful build to the same errors with an empty store.
    main = 'cmd/run/main.kova'
    body = '\n\nfn main() {\n    app::go()\n}\n'
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', 'src/lib.kova': 'pub fn go() {}\n', main: 'import app' + body}
    edits = [Edit(text, files | {main: text + body}, says=(code,)) for text, code in (
        ('import app as\nx', 'syntax'), ('import\napp', 'syntax'), ('import app::{\n    go,\n}', 'import-names'))]
    yield Program('unfinished imports', files, edits, targets={'build': 'cmd/run', 'check': 'cmd/run'}, must_build=True)
    files = wire_programs.sources(set())
    edits = [Edit(key, wire_programs.sources({key})) for key in ('import4', 'read5', 'write0', 'alias', 'module', 'field', 'key2')]
    edits.append(Edit('a default', replaced(files, ('src/leaf/leaf.kova', 'a: u32 = 1', 'a: u32 = 9'))))
    yield Program('wire', files, edits, must_build=True)
    yield from constant_defaults()
    yield from changed_side()
    yield threaded_sites()
    yield marked_for_code()
    yield dropped_hash()


def written(kova, commands=('check',), **_):
    yield from kit(kova)
    yield changed_heads()
    yield dispatch()
    yield elsewhere()
    yield dependency_import()
    yield from elsewhere_with_c()
    yield from ways_to_headers()
    yield keyed()
    yield from wire_locals()
    yield held()
    yield from taken_items()
    yield led_far()
    yield from beside_a_library()
    yield repaired_index()
    yield large_file()
    yield named_by_edited()
    yield from unused_twin()
    yield from callback()
    yield from constant_defaults()
    yield from changed_side()
    yield threaded_sites()
    yield marked_for_code()
    yield passes()
    yield from needs()
    yield list_default()
    yield dropped_hash()
    yield endless()
    yield unread()
    yield callers()
    yield around()
    yield refused()
    yield unreached()
    yield hidden()
    yield sized()
    yield typed()
    yield typed_long()
    yield from trapped(kova, set(commands) != {'check'})
    yield from one_after_another()
    yield from unformatted(kova)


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


def methods(kova, seed, n, only, **_):
    """A declaration, a requirement and uses of the same spelling, each in a different file."""
    for i in range(n):
        if only and only.split(':')[0] != str(i):
            continue
        rng = random.Random(f'methods {seed} {i}')
        word, other = rng.sample(('size', 'count', 'read', 'last', 'get'), 2)
        types = [f'Item{k}' for k in range(rng.randint(5, 12))]
        rng.shuffle(types)
        impl, plain, spare = types[:3]
        face, test = 'src/interface.kova', 'src/use.test.kova'
        files = {'kova.toml': index_programs.MANIFEST,
                 'src/main.kova': f'fn main() {{\n    if through({impl}{{ n: 1 }}) != 1 {{\n        panic("size")\n    }}\n}}\n',
                 face: f'pub interface Sized {{\n    fn (x: Self).{word}() u32\n}}\n',
                 LOW: index_programs.public(index_programs.GUARD),
                 'src/use.kova': 'import app::low\n\npub fn through(x: Sized) u32 {\n    return x.' + word + '()\n}\n\n'
                                 'pub fn work() {}\n\npub fn go() {\n    hold low::make() {\n        work()\n    }\n}\n',
                 test: 'import std::testing\n\ntest "calls" {\n'
                       f'    testing::expect(through({impl}{{ n: 1 }}) == {plain}{{ n: 1 }}.{word}())\n}}\n'}

        def method(t, name):
            return f'pub fn (x: {t}).{name}() u32 {{\n    return x.n\n}}\n'

        for t in types:
            implements = ' implements Sized' if t == impl else ''
            heads = [method(t, other)]
            if t != spare:
                heads.append(method(t, word))
            rng.shuffle(heads)
            files[f'src/{t.lower()}.kova'] = f'pub struct {t}{implements} {{\n    n: u32,\n}}\n\n' + '\n'.join(heads)
        files['src/box.kova'] = ('pub struct Crate<T> {\n    n: u32,\n    value: T,\n}\n\n' + method('Crate<T>', word)
                                 + f'\npub fn boxed(b: Crate<{plain}>) u32 {{\n    return b.{word}()\n}}\n')
        files['src/default.kova'] = 'pub struct Default {\n    n: u32 = 1,\n}\n'
        # Holding the types needs their first methods, but not every method of those names.
        args = ', '.join(f'_: {t}' for t in types[1:])
        files['src/held.kova'] = f'pub fn held(_: u32, {args}) u32 {{\n    return 0\n}}\n'
        guard = LOW
        if rng.randrange(2):
            guard = 'dep/' + LOW
            files[guard] = files.pop(LOW)
            files['dep/kova.toml'] = 'name = "dep"\nversion = "0.1.0"\npublic = ["low"]\n'
            files['kova.toml'] += '\n[deps]\ndep = { path = "dep" }\n'
            files['src/use.kova'] = files['src/use.kova'].replace('app::low', 'dep::low')
        target = f'src/{plain.lower()}.kova'
        base = method(plain, word)
        edits = []

        def change(label, *changes):
            name = f'{i}: {label}'
            if only in (None, str(i), name):
                edits.append(Edit(name, replaced(files, *changes)))

        change('held', ('src/held.kova', 'return 0', 'return 1'))
        change('require another', (face, word, other))
        change('rename implementation', (f'src/{impl.lower()}.kova', word, 'more'))
        change('move', (target, base, method(spare, word)))
        change('delete', (target, base, ''))
        change('duplicate', (face, files[face], files[face] + '\n' + base))
        change('field', (target, '    n: u32,', f'    n: u32,\n    {word}: u32 = 0,'))
        change('guard method', (guard, files[guard], files[guard] + '\n' + method('Guard', word)))
        change('generic', ('src/box.kova', method('Crate<T>', word), method('Crate<T>', other)))
        change('default', ('src/default.kova', '= 1', f'= {plain}{{ n: 1 }}.{word}()'))
        change('test', (test, f'.{word}()', f'.{other}()'))
        change('add', (target, base, base + '\n' + method(spare, word)))
        change('add and reshape', (target, base, base + '\n' + method(spare, word)),
               ('src/default.kova', '= 1', f'= {spare}{{ n: 1 }}.{word}()'))
        if edits:
            yield Program(str(i), files, edits, quiet=True)

        # Change the implementer while the dispatch and the other methods of that name stay put.
        path = f'src/{spare.lower()}.kova'
        missing = replaced(files, (path, f'struct {spare} ', f'struct {spare} implements Sized '),
                           ('src/main.kova', '!= 1', '!= 2'), (test, '== ', '== 1 + '),
                           *((caller, f'through({impl}', f'through({spare}') for caller in ('src/main.kova', test)))
        added = missing | {'src/new.kova': method(spare, word).replace('return x.n', 'return x.n + 1')}
        generic = replaced(added, ('src/use.kova', 'through(x: Sized)', 'through<T: Sized>(x: T)'))
        turns = [Edit(f'{i}: missing method', missing, says=('missing-function',)),
                 Edit(f'{i}: new implementer', added, must_link=True),
                 Edit(f'{i}: redundant bound', generic, says=('interface-parameter',)),
                 Edit(f'{i}: original implementer', files, must_link=True)]
        chain = Program(f'{i}: implementer', files, turns, chained=True, quiet=True, run_tests=True)
        if only in (None, str(i)) or picked(chain, only):
            yield chain


def wire(kova, seed, n, only, **_):
    for i in range(n):
        if only is None or only == str(i):
            edits = [Edit(str(i), files, what=f'edit {j}: {what}') for j, (what, files) in enumerate(wire_programs.edits(seed, i), 1)]
            yield Program(str(i), wire_programs.sources(set()), edits, chained=True, must_build=True, run_tests=True)


def moved(kova, seed, n, only, **_):
    for i in range(n):
        if only in (None, str(i)):
            (_, first, *_), *turns = moved_programs.edits(seed, i)
            edits = [Edit(str(i), files, what=what, says=says, by=by, target='.') for what, files, says, by in turns]
            yield Program(str(i), first, edits, chained=True, quiet=True)
            yield Program(f'{i}, by one command', first, [edit for edit in edits if not edit.by], chained=True, quiet=True)


def deep(kova, seed, n, only, **_):
    for i in range(n) if only is None else [int(only.split('.')[0])]:
        rng = random.Random(f'deep {seed} {i}')
        first = d = deep_programs.random_program(rng)
        base = formatted(kova, deep_programs.sources(first))
        with tempfile.TemporaryDirectory() as folder:
            put(Path(folder), base)
            ran = subprocess.run([str(kova), 'check', '.'], cwd=folder, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                 env=os.environ | switches(folder, on=False) | {'XDG_CACHE_HOME': str(Path(folder) / 'kova-out')})
        # A use that the types don't allow to begin with goes, so that each message is an edit's.
        refused = {path for path, *_ in MESSAGE.findall(ran.stdout + '\n' + ran.stderr)}
        edits = []
        for j in range(8):
            # One change to the program as at first or to the one before; or several at once.
            what, d = deep_programs.random_changes(rng, d if j % 2 else first, rng.randint(2, 5) if j % 4 == 2 else 1)
            files = {path: text for path, text in formatted(kova, deep_programs.sources(d)).items() if path not in refused}
            if only in (None, f'{i}.{j}', str(i)):
                edits.append(Edit(f'{i}.{j}', files, what=what))
        yield Program(f'deep {i}', {path: text for path, text in base.items() if path not in refused}, edits)


# Programs of this repository, with the share of the edits each gets.
PACKAGES = {'bench/ape/kova': 4, 'bench/lox/kova': 2, 'bench/json/kova': 1, 'bench/loc/kova': 1, 'bench/llm_server/kova': 1}
SERVERS = ('kvserver', 'llm_server')  # they wait for requests, so `run` never ends
AT_ONCE = 20  # edits from one store, which one worker makes


def package_files(kova, package):
    """The sources of one of PACKAGES as text, with declarations outside of bodies that name its types."""
    def text(files):
        return {path: text.decode() if path.endswith('.kova') else text for path, text in files.items()}
    return text(formatted(kova, planted.with_values(text(tree(ROOT / package)))))


def merged(files, changes):
    """`files` after all of `changes`, each of which maps some paths to a new text; None where two of them touch the same lines."""
    out = {}
    for path in {path for change in changes for path in change}:
        lines, parts = as_text(files.get(path, '')).splitlines(True), []
        for change in changes:
            if path in change:
                new = as_text(change[path]).splitlines(True)
                parts += [(i, j, new[a:b]) for how, i, j, a, b in difflib.SequenceMatcher(None, lines, new, False).get_opcodes() if how != 'equal']
        parts.sort(key=lambda part: part[:2])
        if any(last >= first for (_, last, _), (first, _, _) in zip(parts, parts[1:])):
            return None
        for first, last, new in reversed(parts):
            lines[first:last] = new
        out[path] = ''.join(lines)
    return out


def as_text(text):
    return text if isinstance(text, str) else text.decode()


def several(files, edits, rng, share=4):
    """`edits`, (what, changes) each, where every fourth is two to five of them at once: what one change adds to look for
    can come after the search for what another did."""
    edits = list(edits)
    for i in range(0, len(edits), share):
        chosen = [edits[i], *rng.sample(edits, min(len(edits), rng.randint(1, 4)))]
        both = merged(files, [changed for _, changed in chosen])
        if both:
            edits[i] = ' and '.join(what for what, _ in chosen), both
    return edits


def package_edits(kova, package, seed, n):
    """`n` random edits: of a declaration, and of a number or operator in a body, in turn."""
    with tempfile.TemporaryDirectory() as folder:
        base = Path(folder)
        put(base / 'pkg', package_files(kova, package))
        files = {str(Path(path).relative_to('pkg')): text for path, text in tree(base).items()}
        rng = random.Random(f'{seed} {package}')
        declared = iter(mutate.pick(mutate.Tree(base, 'pkg', tests=False), rng, n - n // 2))
        bodies = cached_builds.body_edits(base, rng, sys.maxsize)
        made = [next(bodies if i % 2 else declared) for i in range(n)]
        made = [(f'{kind} {what}', {str(Path(path).relative_to('pkg')): text for path, text in changes.items()}) for kind, what, changes in made]
        for what, changed in several(files, made, rng):
            yield what, files, files | changed


def random_edits(kova, seed, n, only, **_):
    share = n / sum(PACKAGES.values())
    for package, weight in PACKAGES.items():
        name = package.split('/')[1]
        count = round(share * weight)
        if only is not None:
            if only.split(':')[0] != name:
                continue
        edits = []
        for i, (what, files, changed) in enumerate(package_edits(kova, package, seed, count)):
            if only in (None, name, f'{name}:{i}'):
                edits.append(Edit(f'{name}:{i}', changed, what=what))
        for k in range(0, len(edits), AT_ONCE):
            yield Program(name, files, edits[k:k + AT_ONCE], must_build=True, waits=name in SERVERS)


def planted_edits(kova, seed, n, only, **_):
    share = n / sum(PACKAGES.values())
    for package, weight in PACKAGES.items():
        name = package.split('/')[1]
        if only is not None and only.split(':')[0] != name:
            continue
        files, rng = package_files(kova, package), random.Random(f'{seed} {name}')
        edits = [Edit(f'{name}:{i}', files | changed, what=what)
                 for i, (what, changed) in enumerate(several(files, planted.edits(files, rng, round(share * weight)), rng))]
        edits = [edit for edit in edits if only in (None, name, edit.name)]
        for k in range(0, len(edits), AT_ONCE):
            yield Program(name, files, edits[k:k + AT_ONCE], must_build=True, waits=name in SERVERS)


# Of mutate.py's edits, those that others may be refused for.
FAR = ('rename', 'retype', 'delete', 'mark', 'const', 'implements', 'constraint', 'add-field', 'interface')
TRIES = 12  # for each edit wanted: most tries change nothing for others, or stop the check in the edited file
NATURES = planted.TYPES * 2 + planted.HEADS  # an error in a body that names nothing edited comes of a type


def errors_elsewhere(kova, files, changed, folder):
    """The bodies outside the edited files in which a clean check has an error, each as its text, or the line of one in no body.
    None of them if an edited file has a message too: it alone has everything checked, and would hide that such a body was missed."""
    root = Path(folder) / 'try'
    root.mkdir(exist_ok=True)
    put(root, files | changed)
    ran = subprocess.run([str(kova), 'check', '.'], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                         errors='replace', env=os.environ | switches(folder, on=False) | {'XDG_CACHE_HOME': str(folder)})
    if any(path in changed for path, *_ in MESSAGE.findall(ran.stdout + '\n' + ran.stderr)):
        return []
    found = []
    for path, line in ERROR.findall(ran.stdout + '\n' + ran.stderr) if ran.returncode else []:
        if path in files and path not in changed:
            of = [(first, last) for _, first, last in bodies({path: files[path]}).get(path, []) if first <= int(line) <= last]
            found.append(''.join(files[path].splitlines(True)[of[0][0] - 1:of[0][1]]) if of else files[path].splitlines(True)[int(line) - 1])
    return found


def names_changed(files, changed):
    """The names of the declarations that differ."""
    def declared(all_):
        return {(path, d.name, d.text) for path in changed for d in mutate.scan(path, all_.get(path, ''))[1]}
    return {name for _, name, _ in declared(files) ^ declared(changed) if name}


def aimed_edits(kova, seed, n, only, work, jobs=4, **_):
    share = n / sum(PACKAGES.values())
    for package, weight in PACKAGES.items():
        name = package.split('/')[1]
        if only is not None and only.split(':')[0] != name:
            continue
        files = package_files(kova, package)
        want, rng = round(share * weight), random.Random(f'{seed} {name}')
        with tempfile.TemporaryDirectory(dir=work) as folder:
            put(Path(folder) / 'pkg', files)
            half = want * TRIES // 2
            far = [(f'{kind} {what}', {str(Path(path).relative_to('pkg')): text for path, text in changes.items()})
                   for kind, what, changes in mutate.pick(mutate.Tree(folder, 'pkg', tests=False), rng, half, kinds=FAR)]
            near = list(planted.edits(files, rng, half, kinds=NATURES))
            # Each named by its try, so that it can be repeated without the others.
            tries = [(f'{name}:{i}', *edit) for i, edit in enumerate(edit for pair in zip_longest(near, far) for edit in pair if edit)]
            tries = [t for t in tries if only in (None, name, t[0])]

            def hidden(a_try):
                """Whether its errors lie elsewhere (else None), and one where nothing edited is named."""
                what, _, changed = a_try
                with tempfile.TemporaryDirectory(dir=folder) as own:
                    hit = errors_elsewhere(kova, files, changed, own)
                names = names_changed(files, changed)
                return any(not names & set(re.findall(r'\w+', text)) for text in hit) if hit else None

            with ThreadPoolExecutor(jobs) as pool:
                found = [(a_try, how) for a_try, how in zip(tries, pool.map(hidden, tries)) if how is not None]
        # First those that no search for a name finds: they are where a stale body is missed.
        found = sorted(found, key=lambda one: not one[1])[:want]
        edits = [Edit(key, files | changed, what=what) for (key, what, changed), _ in found]
        print(f'aimed: {name}: {len(edits)} of {want} edits, from {len(tries)} tries; {sum(how for _, how in found)} with an error '
              'where nothing edited is named', flush=True)
        for k in range(0, len(edits), AT_ONCE):
            yield Program(name, files, edits[k:k + AT_ONCE], must_build=True, waits=name in SERVERS)


def git(*args):
    return subprocess.run(['git', *args], cwd=ROOT, check=True, capture_output=True).stdout


def commit_range(count):
    """BASE..LAST, for the last `count` commits that changed the compiler."""
    if '..' in str(count):
        return count
    import compiler_package
    last = git('log', '--first-parent', '--format=%H', f'-{count}', '--', *compiler_package.PARTS).decode().split()
    return f'{git("rev-parse", last[-1] + "^").decode()[:12]}..{last[0][:12]}'


def commits(kova, n, only, work, **_):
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
    files = at(base)
    edits = [Edit(commit[:12], at(commit)) for commit in chosen]

    def accepted(commit, files):
        with tempfile.TemporaryDirectory(dir=work) as folder:
            root = Path(folder)
            put(root, files)
            code, out, err = bounded([kova, 'check', '.'], cwd=root, env=env | switches(root, on=False))
            if code == 1 and 'error[' in out + err:
                return False
            if code != 0:
                raise RuntimeError(f'checking {commit}: exit {code}\n{out}{err}')
            return True

    # After a change that breaks the language, this compiler refuses its own sources from before it, and little is kept of a
    # program with an error. So the first store is of the first commit that it accepts. If that is the last one, the edit is a
    # line more in one of its files.
    if not accepted(base, files):
        for k, edit in enumerate(edits):
            if accepted(edit.name, edit.files):
                print(f'commits: this compiler refuses the sources before {edit.name}: the store is of that one', flush=True)
                base, files, edits = edit.name, edit.files, edits[k + 1:]
                break
        else:
            raise RuntimeError(f'no compiler sources accepted in {n}')
    # Require a slice in another checkout even if every real commit changed a header. Older
    # sources included the reader through `..` and could share only within one checkout.
    # Do this last so it cannot replace the original store.
    path = 'src/lexer/lexer.kova'
    edits.append(Edit(f'{base}-line', files | {path: b'// A line more.\n' + files[path]}, what=f'{path}: a line more',
                      here='src/host/kova_cread.h' in files, sliced=True))
    yield Program(base, files, [edit for edit in edits if only in (None, base, edit.name)], waits=True, proves=False,
                  targets={'build': 'cmd/kova', 'run': 'cmd/kova'}, env={name: value for name, value in env.items() if os.environ.get(name) != value})


def cases(kova, only, work, blank=False, **_):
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
        files, runs = tree(case), case / 'runs.txt'
        # A server ends by a signal, or, as kvserver, only if its argument is wrong; `run` gives none.
        waits = name in SERVERS or runs.is_file() and '& kill' in runs.read_text()
        target = case_files.target(case)
        alone = target.endswith('.kova')
        if blank:
            # A main can't be missing, and what a file that is only a comment lacks is said nowhere.
            sources = [path for path, data in files.items() if path.endswith('.kova') and not path.startswith('.') and not isinstance(data, Link)][:4]
            for path in sources:
                before = files | {path: b'fn main() {}\n' if path.endswith('main.kova') else b'// Nothing.\n'}
                yield Program(f'{name} {path}', before, [Edit(f'{name}: {path} arrives', files, alone=alone)], quiet=False, waits=waits, targets=dict.fromkeys(COMMANDS, target),
                              env={key: value for key, value in env.items() if os.environ.get(key) != value and key != 'XDG_CACHE_HOME'})
            continue
        yield Program(name, files, [Edit(name, files, alone=alone)], waits=waits, targets=dict.fromkeys(COMMANDS, target),
                      env={key: value for key, value in env.items() if os.environ.get(key) != value and key != 'XDG_CACHE_HOME'})


def packages(lanes, command):
    """Two small roots at the normal threshold. Share the library and cache, not the program."""
    with tempfile.TemporaryDirectory(dir=lanes.work) as folder:
        root = Path(folder)
        project = root / 'project'
        env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_') and k != 'KOVA_TEST_FRESH'}
        # Keep the normal size threshold but disable executable receipts: patching the previous
        # executable bypasses the link whose definition count we check below.
        env.update(XDG_CACHE_HOME=str(root / 'cache'), KOVA_INTERNAL_REUSE='yes', KOVA_INTERNAL_REUSE_REPORT='1')
        files = {}
        for app, bias in [('one', 1), ('two', 2)]:
            files[app + '/kova.toml'] = holes.TOML.format('app') + '\n[deps]\nlib = { path = "../lib" }\n'
            files[app + '/src/main.kova'] = f'''import lib

fn value() u8 {{
    return lib::value() + {bias}
}}

fn main() u8 {{
    return value()
}}
'''
            files[app + '/src/value.test.kova'] = f'''import std::testing

test "answer" {{
    testing::expect(value() == {40 + bias})
}}
'''
        files['lib/kova.toml'] = holes.TOML.format('lib')
        files['lib/src/lib.kova'] = 'import lib::common\n\npub fn value() u8 {\n    return common::answer()\n}\n'
        files['lib/src/bulk.kova'] = '// ' + 'a' * 70000 + '\n'
        files['lib/src/ignored.test.kova'] = 'not a test file to parse here\n'
        source = 'lib/src/common/value.kova'
        base = '''import lib::kova_toml

struct Row {
    n: u8 = 40,
}

pub fn answer() u8 {
    if kova_toml::VERSION == "0.1.0" {
        let row = Row{ .. }
        return row.n
    }
    return 42
}
'''
        files[source] = base
        original = files.copy()
        pairs = 0

        def compare(name, app='one', *, fail=False, error=False, slice_required=False, target='.'):
            nonlocal pairs

            def run(*flags):
                cwd = project / app
                code, out, err = bounded([lanes.kova, command, *flags, target], cwd=cwd, env=env)
                output = re.sub(r', \d+ cached', '', out.replace('cached  ', 'pass  '))
                return Result({'exit': code, 'output': output, 'diagnostics': REPORT.sub('', err),
                               'sources': tree(project), 'products': tree(cwd / 'kova-out')}, ''.join(REPORT.findall(err))), out

            put(project, files)
            warm, out = run()
            put(project, files)
            clean, _ = run('--no-cache')
            wrong = differences(clean, warm)
            failed_test = command == 'test' and fail
            messages = out + warm.parts['diagnostics']
            if warm.parts['exit'] != int(error or failed_test) or (error and 'error[unknown-field]' not in messages):
                wrong.append('unexpected result: ' + messages)
            if name == 'private warning' and ('warning[' in messages or warm.parts['sources'][source] != files[source].encode()):
                wrong.append('a library warning or rewrite reached its caller')
            if failed_test and ('FAIL  ' not in out or '"answer"' not in out):
                wrong.append('the unchanged test must fail: ' + out)
            if command == 'test' and name == 'repeat' and 'cached  ' not in out:
                wrong.append('no cached pass before changing the library')
            counts = counted(warm.report)
            if slice_required and (not counts['sliced'] or command == 'build' and not counts['linked']):
                wrong.append('expected reuse: ' + warm.report)
            if name == 'unselected' and (counts['sliced'] or 'index: written' in warm.report or 'written true' in warm.report):
                wrong.append('counted an unselected module: ' + warm.report)
            if wrong:
                lanes.failed += 1
                lanes.say(f'FAIL packages: {command} {app} {name}', *wrong)
            pairs += 1

        compare('first')
        compare('repeat', slice_required=True)
        compare('second root', 'two')
        files[source] = base.replace('40', '41')
        for app in ('one', 'two'):
            compare('library edit', app, fail=True, slice_required=True)
        files[source] = base.replace('return row.n', 'let unused: u8 = 1\n        return   row.n')
        compare('private warning')
        files[source] = base.replace('row.n', 'row.missing')
        compare('error', error=True)
        files[source] = base
        compare('repair')
        files['lib/kova.toml'] = holes.TOML.format('lib').replace('0.1.0', '0.2.0')
        compare('manifest only', fail=True)
        for path in list(files):
            if path.startswith('lib/'):
                files['moved/' + path[4:]] = files.pop(path)
        manifest = files['one/kova.toml'].replace('../lib', '../moved')
        files['one/kova.toml'] = manifest
        compare('move', fail=True)
        files['moved/kova.toml'] = holes.TOML.format('lib')
        compare('restore version')
        files['extra/kova.toml'] = holes.TOML.format('extra')
        files['extra/src/lib.kova'] = files['moved/src/lib.kova'].replace('lib::', 'extra::')
        files['extra/src/common/value.kova'] = base.replace('lib::', 'extra::').replace('40', '10')
        files['one/kova.toml'] += 'extra = { path = "../extra" }\n'
        main = files['one/src/main.kova']
        files['one/src/main.kova'] = 'import extra\n' + main.replace('lib::value()', 'lib::value() + extra::value()')
        compare('add namesake', fail=True)
        files['extra/src/common/value.kova'] = files['extra/src/common/value.kova'].replace('10', '0')
        compare('edit namesake')
        files['one/kova.toml'], files['one/src/main.kova'] = manifest, main
        compare('remove namesake')
        # A large unimported module must not qualify a small selection, even with an old index.
        target = 'src/value.test.kova' if command == 'test' else 'cmd/show'
        if command != 'test':
            files['one/cmd/show/main.kova'] = main
        compare('selected', target=target)
        files['moved/src/spare/bulk.kova'] = files.pop('moved/src/bulk.kova')
        compare('unselected', target=target)
        lanes.say(f'local packages: {command}: {pairs} cached vs --no-cache')

        project = root / 'apps'
        files = original
        pairs = 0
        git_packages(lanes.kova, project, env, files, compare, target)
        lanes.say(f'Git packages: {command}: {pairs} cached vs --no-cache')


def git_packages(kova, project, env, files, compare, target):
    """Only the fetched source is large enough. Change its pin without touching the caller."""
    import case_files
    root = project.parent
    case = root / 'fixture'
    library = {p[4:]: text for p, text in files.items() if p.startswith('lib/')}
    # The two tags differ only in the version read by answer().
    for version in ('0.1.0', '0.2.0'):
        library['kova.toml'] = holes.TOML.format('lib').replace('0.1.0', version)
        put(case / 'repos/lib' / version, library)
    env.update((k, v) for k, v in case_files.environment(case, root, []).items() if k.startswith('GIT_'))
    manifest = 'one/kova.toml'
    local = files[manifest]
    files[manifest] = holes.TOML.format('app')

    def add(dep):
        put(project, files)
        subprocess.run([kova, 'add', dep], cwd=project / 'one', env=env, check=True, timeout=TIMEOUT)
        files[manifest] = (project / manifest).read_text()
        return files[manifest]

    first = add('https://git.example/lib@0.1.0')
    compare('first pin')
    compare('repeat', slice_required=True)
    second = add('lib@0.2.0')
    compare('upgrade', fail=True)
    files['two/kova.toml'] = second
    files[manifest] = first
    compare('restore pin')
    compare('other pin', 'two', fail=True)
    compare('first pin again', slice_required=True)
    main = 'one/src/main.kova'
    caller = files[main]
    files[main] = caller.replace('+ 1', '+ 2')
    compare('root edit', fail=True, slice_required=True)
    files[main] = caller
    compare('undo root edit')
    files['lib/src/common/value.kova'] = files['lib/src/common/value.kova'].replace('40', '41')
    files[manifest] = local
    compare('switch to path', fail=True)
    files[manifest] = first
    compare('switch back')
    files['bridge/kova.toml'] = first.replace('name = "app"', 'name = "bridge"')
    files['bridge/src/lib.kova'] = 'import lib\n\npub fn value() u8 {\n    return lib::value()\n}\n'
    files[manifest] = local.replace('lib', 'bridge')
    files[main] = caller.replace('lib', 'bridge')
    compare('transitive')
    compare('transitive repeat', slice_required=True)
    files['bridge/kova.toml'] = second.replace('name = "app"', 'name = "bridge"')
    compare('transitive upgrade', fail=True)

    # A focused build checks the size again after discovering imports.
    if target == 'cmd/show':
        files['one/cmd/show/main.kova'] = files[main]
    compare('selected Git dependency', target=target, fail=True)
    compare('selected Git repeat', target=target, fail=True, slice_required=True)


SHELL_HOST = sys.platform == 'linux' and os.uname().machine == 'x86_64'


def receipt_env(root):
    # A private release must use its own runtime, not the development launcher's pins.
    omit = ('KOVA_INTERNAL_', 'KOVA_SELFHOST_') if SHELL_HOST else ('KOVA_INTERNAL_',)
    env = {k: v for k, v in os.environ.items() if not k.startswith(omit) and k != 'CC'}
    return dict(env, PATH='/usr/bin:/bin', XDG_CACHE_HOME=str(root / 'cache'))


def final_text(kova, root):
    """A rewrite leaves the same program and receipt as writing the checked text directly."""
    import fcntl
    import time

    cache = root / 'cache'
    env = dict(receipt_env(root), KOVA_INTERNAL_REUSE_REPORT='1')
    src = root / 'src'
    main = src / 'main.kova'
    product = root / 'kova-out/dev/app'
    cmd = [kova, 'build', '.']
    put(root, {'kova.toml': holes.TOML.format('app'),
               'src/pad.kova': '// ' + 'a' * 70000 + '\n'})

    def build(text, clean=False):
        main.write_text(text)
        # Even equal-size edits with the same modification time must miss the receipt.
        os.utime(main, ns=(1, 1))
        code, out, err = bounded(cmd + (['--no-cache'] if clean else []), cwd=root, env=env)
        assert not code, err
        return out, REPORT.sub('', err), main.read_text(), product.read_bytes()

    def pair(text):
        expected = build(text, True)
        actual = build(text)
        assert actual == expected, (actual[:3], expected[:3])
        stamp = product.stat().st_ctime_ns
        hit = build(actual[2])
        assert product.stat().st_ctime_ns == stamp, ('no receipt', actual[:3], hit[:3])
        assert hit == build(actual[2], True), hit[:3]
        return actual

    base = 'fn main() u8 {\n    return 1\n}\n'
    edit = base.replace('1', '2')
    raw = edit.replace('return ', 'return   ')
    histories = []
    for change in (raw, edit):
        if cache.exists():
            shutil.rmtree(cache)
        pair(base)
        history = []
        for text in (change, base.replace('1', '3')):
            pair(text)
            history.append({name: tree(cache / 'kova' / name) for name in ('programs', 'store-v1')})
        histories.append(history)
    for left, right in zip(*histories):
        for name, files in left.items():
            other = right[name]
            assert files and files == other, (name, [p for p in files.keys() | other.keys() if files.get(p) != other.get(p)])

    # Leave one receipt in place while a different build publishes, as on interruption
    # between publication and saving the new receipt. Then damage the repaired output.
    expected = build(base)
    assert build(edit, True)[-1] != expected[-1]
    assert build(base) == expected
    original = expected[-1]
    for damage in ('byte', 'short', 'other', 'link', 'missing'):
        before = product.stat()
        if damage == 'byte':
            product.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
            os.utime(product, ns=(before.st_atime_ns, before.st_mtime_ns))
        elif damage == 'short':
            product.write_bytes(original[:-1])
        elif damage == 'other':
            other = root / 'other'
            other.write_bytes(bytes(len(original)))
            other.chmod(before.st_mode)
            other.replace(product)
        else:
            product.unlink()
            if damage == 'link':
                other.write_bytes(original)
                other.chmod(before.st_mode)
                product.symlink_to(other)
        assert build(base) == expected and not product.is_symlink(), damage

    # Start with a whole image, not an edit of a different executable.
    shutil.rmtree(cache)
    assert build(base) == expected
    # A missing image, a damaged image or a damaged leaf table costs a hash, not a rebuild.
    for path in (cache / 'kova/programs').iterdir():
        data = path.read_bytes()
        start = data.find(original)
        if start < 0:
            continue
        for offset in (start, start + len(original), None):
            if offset is None:
                path.unlink()
            else:
                bad = bytearray(data)
                bad[offset] ^= 1
                path.write_bytes(bad)
            before = product.stat().st_ctime_ns
            assert build(base) == expected and product.stat().st_ctime_ns == before, offset
        # Identical damage to both files must not let the old digest stand.
        bad = bytearray(data)
        bad[start] ^= 1
        path.write_bytes(bad)
        product.write_bytes(bad[start:start + len(original)])
        assert build(base) == expected
        break
    else:
        assert not SHELL_HOST, 'no saved executable'

    # The first spelling must miss even when it returns after a successful rewrite.
    for _ in range(2):
        assert 'formatted  ' in pair(raw)[1]
    tidy = (ROOT / 'tests/cases/tooling/dev_tidy/src/main.kova').read_text()
    tidy = tidy.replace('fn main() {', 'fn main()  {\n    let unused: u8 = 4')
    lead = pair(tidy)[1]
    assert all(word in lead for word in ('formatted  ', 'marked  ', 'typed  ', 'warning[unused-local]')), lead

    # Hold the source directory until the replacement is staged, then save in the editor.
    before = product.read_bytes()
    main.write_text(raw)
    directory = os.open(src, os.O_DIRECTORY)
    fcntl.flock(directory, fcntl.LOCK_EX)
    with subprocess.Popen(cmd, cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            deadline = time.monotonic() + 10
            while not any(re.fullmatch('kova-rewrite-[0-9a-f]{16}', f.name) for f in src.iterdir()):
                assert proc.poll() is None and time.monotonic() < deadline, 'rewrite not staged'
                time.sleep(.005)
            main.write_text(base)
        finally:
            os.close(directory)
        out, err = proc.communicate(timeout=10)
        assert proc.returncode and not out and b'check the new text' in err, err
    assert main.read_text() == base and product.read_bytes() == before

    # The output lock holds publication after the checked text has reached disk.
    main.write_text(raw)
    directory = os.open(product.parent, os.O_DIRECTORY)
    fcntl.flock(directory, fcntl.LOCK_EX)
    with subprocess.Popen(cmd, cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            deadline = time.monotonic() + 10
            while main.read_text() != edit:
                assert proc.poll() is None and time.monotonic() < deadline, 'rewrite not published'
                time.sleep(.005)
            main.write_text(base)
        finally:
            os.close(directory)
        out, err = proc.communicate(timeout=10)
        assert not proc.returncode, err
    assert main.read_text() == base
    # Check the receipt before a clean build can replace the product.
    assert build(base) == build(base, True)

    # Inferred types can change the file's imports as well as the function body.
    put(src / 'kinds', {'kind.kova': 'pub struct Kind {\n    pub n: u8,\n}\n'})
    put(src / 'shapes', {'shape.kova': 'import app::kinds\n\npub fn kind(n: u8) kinds::Kind {\n    return kinds::Kind{ n: n }\n}\n'})
    lead = pair('import app::shapes\n\nfn main() u8 {\n    let k = shapes::kind(1)\n    return k.n\n}\n')[1]
    assert 'added  ' in lead and 'typed  ' in lead, lead


def shell_receipt(kova, root):
    """Exercise the C boundary, not just replay of a complete executable."""
    env = dict(receipt_env(root), KOVA_INTERNAL_REUSE_REPORT='1', LIBRARY_PATH=str(root))
    clang = shutil.which('clang', path=env['PATH'])
    if not SHELL_HOST or not clang:
        print('C shell: not run: needs Linux x86-64 and system Clang')
        return
    main = root / 'src/main.kova'
    exe = root / 'kova-out/dev/app'
    put(root, {'kova.toml': holes.TOML.format('app') + '\n[c]\nlibs = ["members"]\nsources = ["side.c"]\n',
               'side.c': 'int side;\n',
               'c.h': 'unsigned char first(void);\nunsigned char second(void);\nunsigned char extra_alias(void);\n',
               # Adding more between head and tail moves the callee but not its caller.
               'src/pad.kova': 'fn head() u8 {\n    return tail()\n}\n\nfn tail() u8 {\n    return 0\n}\n\n'
                               '// ' + 'a' * 70000 + '\n',
               'first.c': 'extern unsigned char entered(void);\nstatic _Thread_local unsigned char n = 2;\n'
                          '__attribute__((constructor)) static void begin(void) { n += 3; }\n'
                          'unsigned char first(void) { return n + entered(); }\n'
                          'unsigned char extra_target(void) { return 2; }\n'
                          'unsigned char extra_alias(void) __attribute__((alias("extra_target")));\n',
               'second.c': 'unsigned char second(void) { return 11; }\n'})

    def archive(*members):
        for member in members:
            subprocess.run([clang, '-ffunction-sections', '-fPIC', '-c', member + '.c'], cwd=root, check=True)
        subprocess.run(['ar', 'rcs', 'libmembers.a', 'first.o', 'second.o'], cwd=root, check=True)

    archive('first', 'second')
    text = ('import c\n\nexport c fn entered() u8 {\n    return 4 + head()\n}\n\n'
            '#c(never_blocks)\nfn main() u8 {\n    return c::first() + 1\n}\n')

    def build(clean=False):
        code, out, err = bounded([kova, 'build', '.', *(['--no-cache'] if clean else [])], cwd=root, env=env)
        assert not code, err
        return (out, REPORT.sub('', err), exe.read_bytes(), bounded([exe], cwd=root, env=env)), err

    def pair(source, result, shell=None):
        main.write_text(source)
        if len(source) > 70000:
            # Format the long expression before comparing diagnostics.
            build(True)
        expected, _ = build(True)
        actual, report = build()
        assert actual == expected, (report, actual[:2], expected[:2])
        assert actual[-1] == (result, '', ''), actual[-1]
        if shell and packs:
            assert shell in report, (shell, report)
        return report

    for packs in (True, False):
        if not packs:
            # This internal override disables executable receipts, so compare only the products.
            env.update(KOVA_INTERNAL_NO_STD_PACK='1', XDG_CACHE_HOME=str(root / 'without'))
        initial = pair(text, 10, 'new C shell')
        if packs:
            assert list((root / 'cache/kova/programs').glob('shell-*')), initial
        pair(text.replace('return 4', 'return 6'), 12, 'kept C shell')
        pair(text.replace('return 4', 'return 7'), 13, 'kept C shell')
        pair(text, 10)
        # A reference to an alias retains another section of an already linked member.
        for source, value, live in ((text.replace('+ 1', '+ c::extra_alias()'), 11, True), (text, 10, False)):
            pair(source, value)
            symbols = subprocess.check_output(['nm', '-g', exe], text=True).split()
            assert ('extra_target' in symbols) == live and ('extra_alias' in symbols) == live
        # Another archive member, a retargeted import, and back to the original member.
        pair(text.replace('+ 1', '+ c::second()'), 20)
        pair(text.replace('c::first()', 'c::second()'), 12)
        pair(text, 10)
        extra = text.replace('+ 1', '+ more()') + '\nfn more() u8 {\n    return 8\n}\n'
        line = text.replace('    return c::first() + 1',
                            '    let n: u8 = c::first()\n    return n + 2')
        for source, value in ((line, 11), (text, 10), (line, 11), (extra, 17)):
            pair(source, value, 'kept C shell')
        # Change the C boundary, then patch the replacement image before reverting.
        boundary = extra.replace('+ more()', '+ more() + c::second()')
        pair(boundary, 28, 'new C shell')
        pair(boundary.replace('return 8', 'return 7'), 27, 'kept C shell')
        pair(extra.replace('return 8', 'return 7'), 16, 'new C shell')
        # Removing second linked a new image against a new whole index. Reverting to
        # text selects the original index, which cannot use that image's slot map.
        pair(text, 10, 'new C shell')
        if packs:
            # Explicit system Clang is still eligible, but changing its command invalidates the link.
            env.update(CC='clang', XDG_CACHE_HOME=str(root / 'explicit'))
            assert 'new C shell' in pair(text, 10)
            assert 'kept C shell' in pair(line, 11)
            assert 'new C shell' in pair(boundary, 28)
            pair(text, 10)
            other = root / 'other'
            other.mkdir()
            env['CC'] = f'{clang} -L{other} -L{root}'
            changed = pair(text.replace('return 4', 'return 7'), 13)
            assert 'new C shell' in changed and 'kept C shell' not in changed, changed
            assert 'kept C shell' in pair(text.replace('return 4', 'return 8'), 14)
            # Same command, but the first -L now supplies the archive.
            (root / 'replacement.c').write_text('unsigned char first(void) { return 20; }\n')
            subprocess.run([clang, '-fPIC', '-c', 'replacement.c'], cwd=root, check=True)
            subprocess.run(['ar', 'rcs', other / 'libmembers.a', 'replacement.o'], cwd=root, check=True)
            changed = pair(text.replace('return 4', 'return 9'), 21)
            assert 'new C shell' in changed and 'kept C shell' not in changed, changed
            del env['CC']
            env['XDG_CACHE_HOME'] = str(root / 'cache')
            # A script found before the archive is a new link, not a reusable image.
            # A prior image must not stand in for it, even on a second edit.
            script = root / 'libmembers.so'
            script.write_text('INPUT ( replacement.o )\n')
            for n in (6, 7):
                changed = pair(text.replace('return 4', f'return {n}'), 21)
                assert 'kept C shell' not in changed and 'refilled C shell' not in changed, changed
            cache = env['XDG_CACHE_HOME']
            env['XDG_CACHE_HOME'] = str(root / 'script')
            pair(text, 21)
            assert not list((root / 'script/kova/programs').glob('shell-*'))
            env['XDG_CACHE_HOME'] = cache
            script.unlink()
            pair(text, 10)
            # Finding the usual Clang is not enough when it will run another linker.
            path = env['PATH']
            linker = root / 'ld'
            shutil.copyfile(shutil.which('ld', path=path), linker)
            linker.chmod(0o755)
            env['PATH'] = f'{root}:{path}'
            custom = pair(text.replace('return 4', 'return 8'), 14)
            assert 'C shell' not in custom, custom
            env['PATH'] = path
            linker.unlink()
        # Remove a symbol present in the original whole, not just in a replacement image.
        env['XDG_CACHE_HOME'] = str(root / ('remove' if packs else 'remove-no-pack'))
        pair(extra, 17)
        pair(text, 10, 'kept C shell')
        pair(text + '\nexport c fn other_entry() u8 {\n    return 2\n}\n', 10)
        # A reused export's adapter still names the parameter in its null-pointer panic.
        named = text.replace('import c', 'import c\nimport std::ptr') + '\nexport c fn read_entry(item: Ptr<u8>) u8 {\n    return ptr::read(item)\n}\n'
        pair(named, 10)
        pair(named.replace(' + 1', ' + 2'), 11)
        pair(text, 10)
        # The compact walk succeeds, then the library's lookup evidence fails. Loading omitted
        # packets must also restore block ends (without them the text and data holes shrink).
        first = root / 'first.c'
        before = first.read_text()
        env['XDG_CACHE_HOME'] = str(root / ('archive' if packs else 'archive-no-pack'))
        pair(text, 10)
        for version, value in ((before.replace('n += 3', 'n += 5'), 14), (before, 12)):
            first.write_text(version)
            archive('first')
            changed = pair(text.replace('return 4', 'return 6'), value)
            if packs:
                assert 'reuse: C shell:' in changed and 'new C shell' in changed, changed
        if packs:
            # Above 2 MiB, two successive 64 KiB data increases cross just one class.
            env['XDG_CACHE_HOME'] = str(root / 'large')
            large = root / 'src/large.kova'
            large.write_text('fn data() String {\n    return "' + 'b' * (33 * 65536) + '"\n}\n')
            reports = []
            for blocks in range(1, 4):
                literal = 'a' * (blocks * 65536)
                body = f'let s: String = "{literal}"\n    return s.bytes()[usize(c::first())] +% data().bytes()[0]'
                reports.append(pair(text.replace('return c::first() + 1', body), 195))
            large.unlink()
            assert sum('kept C shell' in r for r in reports) == 1, reports
            # Replace the image without replacing the whole index. The next walk must
            # restore a reverted body even though its name and size never changed.
            env['XDG_CACHE_HOME'] = str(root / 'mixed')
            side = root / 'side.c'
            steady = root / 'src/steady.kova'
            steady.write_text('fn step0() u8 {\n    return 0\n}\n' + ''.join(
                f'\nfn step{i}() u8 {{\n    return step{i - 1}()\n}}\n' for i in range(1, 41)))
            base = text.replace('+ 1', '+ step40() + more()') + '\nfn more() u8 {\n    return 1\n}\n'
            base += '\n#c(never_blocks)\npub fn added() u8 {\n    return c::second()\n}\n'
            assert 'new C shell' in pair(base, 10)
            programs = root / 'mixed/kova/programs'
            original = set(programs.iterdir())
            side.write_text('int side = 1;\n')
            assert 'new C shell' in pair(base.replace('return 1', 'return 3'), 12)
            assert 'kept C shell' in pair(base, 10)
            # Add and remove a packet while a new import forces a different C link.
            added = base.replace('+ more()', '+ more() + added()')
            for version, value in ((added, 21), (base, 10)):
                linked = pair(version.replace('return 1', 'return 3'), value + 2)
                assert 'new C shell' in linked and 'slice:' in linked, linked
                # Lose any small index. The image must work with the whole alone.
                for path in set(programs.iterdir()) - original:
                    if path.is_file():
                        path.unlink()
                assert 'kept C shell' in pair(version, value)
                assert 'kept C shell' in pair(version.replace('return 4', 'return 6'), value + 2)
            # The final item before the index is the slot map. A bad checksum is
            # not permission to read the image in the whole file's order.
            anchor, = programs.glob('shell-*')
            image = bytearray(anchor.read_bytes())
            image[int.from_bytes(image[-12:-8], 'little') - 1] ^= 1
            anchor.write_bytes(image)
            assert 'kept C shell' not in pair(base.replace('return 4', 'return 7'), 13)
            side.write_text('int side;\n')
            steady.unlink()
            # Each header change forces a new whole. Even while old indexes survive there
            # is only one linked image. Removal is a miss, not loss of the saved code.
            cache = root / 'replace'
            env['XDG_CACHE_HOME'] = str(cache)
            programs = cache / 'kova/programs'
            header = root / 'c.h'
            original = header.read_text()
            extra = root / 'src/extra.kova'
            for i in range(10):
                header.write_text(original + f'unsigned char unused{i}(void);\n')
                extra.write_text(f'export c fn extra{i}() u8 {{\n    return 1\n}}\n')
                assert 'new C shell' in pair(text, 10)
                anchor, = programs.glob('shell-*')
                assert anchor.stat().st_size >= exe.stat().st_size
            anchor.unlink()
            missing = pair(text.replace('return 4', 'return 6'), 12)
            assert 'new C shell' in missing and 'slice:' in missing, missing
            extra.unlink()
            header.write_text(original)
            main.write_text(text)
            expected, _ = build(True)
            with ThreadPoolExecutor(2) as pool:
                for built, _ in pool.map(lambda _: build(), range(2)):
                    assert built == expected
            anchor, = programs.glob('shell-*')
            # Re-establish the proof now that the archive stamp changed. Damage only the image.
            cache = root / 'damage'
            env['XDG_CACHE_HOME'] = str(cache)
            literal = text.replace('return 4', 'let word = "alpha"\n    return word[0] - 93')
            pair(literal, 10)
            for word in ('bravo', 'cello'):
                report = pair(literal.replace('alpha', word), 10 + ord(word[0]) - ord('a'))
                assert 'kept C shell' in report, report
            anchor, = (cache / 'kova/programs').glob('shell-*')
            with anchor.open('r+b') as f:
                image = f.read().find(b'\x7fELF\x02\x01\x01')
                assert image >= 0
                f.seek(image)
                f.write(b'!')
            damaged = pair(text.replace('return 4', 'return 8'), 14)
            assert 'kept C shell' not in damaged and 'refilled C shell' not in damaged, damaged
        # A table in an edited file can be emitted again with unchanged absolute fixups.
        # Changing the target in place or swapping two entries still needs new relative rows.
        env['XDG_CACHE_HOME'] = str(root / ('pointers' if packs else 'pointers-no-pack'))
        table = 'const NAMES: [2]String = ["alpha", "bravo"]'
        lookup = text.replace('import c', 'import c\n\n' + table).replace(
            'return c::first() + 1', 'let i = usize(c::first() % 2)\n    return NAMES[i][0] + 1')
        pair(lookup, 99)
        pair(lookup.replace('+ 1', '+ 2'), 100, 'kept C shell')
        pair(lookup.replace('bravo', 'cello'), 100, 'kept C shell')
        pair(lookup.replace('"alpha", "bravo"', '"bravo", "alpha"'), 98, 'kept C shell')
        pair(lookup.replace('[2]String', '[3]String').replace('"bravo"]', '"bravo", "cello"]'), 99, 'kept C shell')
        pair(text, 10, 'new C shell')
        if packs:
            # Leave enough unchanged definitions for edits to use the saved code index.
            pad = root / 'src/pad.kova'
            original = pad.read_text()
            steps = ''.join(f'\nfn step{i}() u8 {{\n    return step{i + 1}()\n}}\n' for i in range(16))
            pad.write_text(original.replace('return tail()', 'return step0()') + steps.replace('step16()', 'tail()'))
            env['XDG_CACHE_HOME'] = str(root / 'tables')
            for edit in link_edits.pointer_tables(text):
                pair(*edit)
            pad.write_text(original)
        # Cross a data size class, then shrink; old padding must not leak into the product.
        pair(text.replace('return 4', 'return u8("' + 'a' * 70000 + '".len() % 17)'), 6 + 70000 % 17)
        pair(text, 10)

    # The compiler's ID belongs to C. A generated literal at a page boundary can spell the
    # marker too. Adding or removing it must not change which slot a clean link stamps.
    env.pop('KOVA_INTERNAL_NO_STD_PACK', None)
    env['XDG_CACHE_HOME'] = str(root / 'identity')
    exe = root / 'kova-out/dev/kova_compiler'
    tag = 'Kova:compiler:v1Kova:content-id:'
    put(root, {'kova.toml': holes.TOML.format('kova_compiler') + '\n[c]\nsources = ["id.c"]\n',
               'src/pad.kova': '// ' + 'a' * 70000 + '\n',
               'c.h': 'unsigned char first(void);\n',
               'id.c': f'static const volatile char slot[96] __attribute__((aligned(4096))) = "{tag}";\n'
                       'unsigned char first(void) { return slot[0]; }\n'})
    source = ('import c\n\n#c(never_blocks)\nfn main() u8 {\n'
              '    let s = "' + tag + '"\n    return c::first() + s[0]\n}\n')
    other = source.replace(tag, 'X' + tag[1:])
    pair(other, ord('K') + ord('X'))
    pair(source, 2 * ord('K'))
    pair(other, ord('K') + ord('X'))


def package_sources(kova, root):
    """Enough bodies for workers, with both package sources and a generated C wrapper."""
    env = receipt_env(root)
    steps = ''.join(f'\nfn step{i}(n: u8) u8 {{\n    return step{i - 1}(n) +% 1\n}}\n' for i in range(1, 401))
    files = {'kova.toml': holes.TOML.format('app') + '\n[c]\nsources = ["first.c", "second.c"]\n',
             'c.h': 'unsigned char answer(void);\n',
             'src/main.kova': 'import c\n\n#c(never_blocks)\nfn main() u8 {\n    return step400(c::answer())\n}\n'
                              '\nfn step0(n: u8) u8 {\n    return n\n}\n' + steps + '\n// ' + 'a' * 70000 + '\n'}

    def build(*flags):
        result = bounded([kova, 'build', *flags, '.'], cwd=root, env=env)
        return result, tree(root / 'kova-out')

    put(root, files | {'first.c': '#error first_failed\n', 'second.c': '#error second_failed\n'})
    failed = build()
    assert failed == build('--no-cache') and failed[0][0] == 1, failed[0]
    assert 'first_failed' in failed[0][2] and 'second_failed' not in failed[0][2], failed[0]
    # Even a C rejection that finishes first must yield to a late frame-layout error.
    frame = (ROOT / 'tools/core_cases/wide_frame/src/main.kova').read_text().split('fn main(')[0]
    main = files['src/main.kova'].replace('step400(c::answer())', 'step400(big(c::answer()))')
    (root / 'src/main.kova').write_text(main + '\n' + frame.rstrip() + '\n')
    scratch = root / 'tmp'
    scratch.mkdir()
    env['TMPDIR'] = str(scratch)
    for command in ('build', 'run'):
        failed = bounded([kova, command, '--release', '.'], cwd=root, env=env)
        assert failed == bounded([kova, command, '--release', '--no-cache', '.'], cwd=root, env=env), failed
        assert failed[0] == 1 and 'error[target-limit]' in failed[2] and 'first_failed' not in failed[2], failed
        assert not list(scratch.glob('kova-objects-*')), list(scratch.iterdir())

    put(root, files | {'first.c': 'unsigned char answer(void) { return 12; }\n', 'second.c': 'int other;\n'})
    cold = build()
    assert not cold[0][0] and cold[1] and cold == build() == build('--no-cache'), cold[0]

    # Prime the development cache with the same source. Release must not reuse its object.
    (root / 'first.c').write_text('#ifdef __OPTIMIZE__\n#define VALUE 12\n#else\n#define VALUE 13\n#endif\n'
                                 'unsigned char answer(void) { return VALUE; }\n')
    assert not build()[0][0]
    env['KOVA_INTERNAL_CODE_WORKERS'] = '8'
    parallel, products = build('--release')
    env['KOVA_INTERNAL_CODE_WORKERS'] = '1'
    serial, clean = build('--release', '--no-cache')
    assert not parallel[0] and not serial[0] and products == clean, (parallel, serial)


def library_receipt(kova, root):
    """One selection, three products: never reuse a subset, even after same-size damage."""
    env = dict(receipt_env(root), CC='cc')
    put(root, {'kova.toml': holes.TOML.format('app') + '\n[c]\nsources = ["answer.c"]\n',
               'c.h': 'unsigned char answer(void);\n',
               'answer.c': 'unsigned char answer(void) { return 11; }\n',
               'src/main.kova': 'import c\n\n#c(never_blocks)\nexport c fn app_read() u8 {\n    return c::answer()\n}\n'})
    products = [root / 'kova-out/dev' / name for name in ('libapp.a', 'libapp.so', 'app.h')]

    def build(*flags):
        code, out, err = bounded([kova, 'build', *flags, '.'], cwd=root, env=env)
        assert not code and out.splitlines() == [str(p.relative_to(root)) for p in products], (code, out, err)
        return err, [p.read_bytes() for p in products]

    def stamps():
        return [p.stat().st_ctime_ns for p in products]

    def hit():
        before = stamps()
        assert build() == expected and stamps() == before, 'unchanged library rebuilt'

    expected = build('--no-cache')
    assert build() == expected
    hit()
    size = len(expected[1][-1]).to_bytes(4, 'little')
    receipt, = (p for p in (root / 'cache/kova/store-v1').glob('*/*') if p.is_file() and p.read_bytes().endswith(size))
    for path in [*products, receipt]:
        old = path.stat()
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 1
        path.write_bytes(data)
        os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
        before = stamps()
        assert build() == expected, path.name
        assert all(a != b for a, b in zip(before, stamps())), path.name
        hit()
    (root / 'answer.c').write_text('unsigned char answer(void) { return 12; }\n')
    changed = build()
    assert changed != expected and changed == build('--no-cache')
    expected = changed
    hit()


def apple_receipts(kova, root):
    """A hit leaves the signed file alone; a miss reproduces a clean build, warnings included."""
    app = root / 'app'
    product = app / 'kova-out/dev/app'
    early, late = root / 'early', root / 'late'
    for directory in (early, late):
        directory.mkdir(parents=True)
    env = dict(receipt_env(root), CPATH=f'{early}:{late}')
    main = ('import c\n\n#c(never_blocks)\nfn main() u8 {\n    let unused: u8 = 4\n'
            '    return c::answer()\n}\n')
    manifest = holes.TOML.format('app')
    header = late / 'value.h'
    header.write_text('#define VALUE 1\n')
    source = '#include <value.h>\nunsigned char answer(void) { return VALUE; }\n'
    put(app, {'kova.toml': manifest + '\n[c]\nsources = ["answer.c"]\n', 'src/main.kova': main,
              'c.h': 'unsigned char answer(void);\n', 'answer.c': source})

    def build(*flags):
        result = bounded([kova, 'build', *flags, '.'], cwd=app, env=env)
        assert not result[0] and 'warning[unused-local]' in result[2], result
        return result, product.read_bytes()

    def pair(*, reusable=True):
        before = product.stat().st_ino if product.exists() else None
        result = build()
        current = product.stat().st_ino
        assert current != before, 'stale receipt'
        again = build()
        assert again[0] == result[0], ('different diagnostics on repeat', result[0], again[0])
        assert again[1] == result[1], 'different executable on repeat'
        if reusable:
            assert product.stat().st_ino == current, 'unchanged build replaced the executable'
        else:
            assert product.stat().st_ino != current, 'trusted a user-owned compiler'
        assert build('--no-cache') == result, 'receipt differs from clean build'
        return result[1]

    original = pair()
    stamp = header.stat()
    header.write_text('#define VALUE 2\n')
    os.utime(header, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    changed = pair()
    assert changed != original
    (early / header.name).write_text('#define VALUE 3\n')
    assert pair() != changed
    env['ANOTHER_INPUT'] = 'different'
    pair()
    wrapper = root / 'cc'
    wrapper.write_text('#!/bin/sh\nexec /usr/bin/cc "$@"\n')
    wrapper.chmod(0o755)
    env['CC'] = str(wrapper)
    pair(reusable=False)
    env['CC'] = '/usr/bin/cc'
    pair()
    developer = subprocess.check_output(['/usr/bin/xcode-select', '-p'], text=True).strip()
    env['DEVELOPER_DIR'] = developer
    pair()
    # Switch the selection without changing the environment or the machine's xcode-select.
    if developer.endswith('/Contents/Developer'):
        selected = root / 'Developer'
        selected.symlink_to(developer)
        env['DEVELOPER_DIR'] = str(selected)
        pair()
        selected.unlink()
        selected.symlink_to(root / 'missing')
        assert bounded([kova, 'build', '.'], cwd=app, env=env)[0], 'stale developer selection'
        env['DEVELOPER_DIR'] = developer
    env['SDKROOT'] = subprocess.check_output(['/usr/bin/xcrun', '--show-sdk-path'], text=True).strip()
    expected = pair()
    product.unlink()
    assert pair() == expected
    product.write_bytes(expected[:-1] + bytes([expected[-1] ^ 1]))
    assert pair() == expected
    subprocess.run(['xattr', '-w', 'com.apple.quarantine', '0081;00000000;Test;', product], check=True)
    assert pair() == expected
    (app / 'kova.toml').write_text(manifest)
    (app / 'c.h').write_text(source.replace('unsigned char', 'static inline unsigned char'))
    before = pair()
    (early / header.name).write_text('#define VALUE 4\n')
    assert pair() != before
    (app / 'c.h').unlink()
    (app / 'src/main.kova').write_text('fn main() u8 {\n    let unused: u8 = 4\n    return 1\n}\n')
    pair()


def receipts(lanes):
    """Keep the cache, executable and working directory across the edit. Only observe the build."""
    def compare(target):
        with tempfile.TemporaryDirectory(dir=lanes.work) as folder:
            root = Path(folder)
            project = root / 'project'
            app = project / 'app'
            # Keep code at the normal threshold without making the compiler check a large program.
            steps = '\n'.join(f'pub fn step{i}(n: u8) u8 {{\n    return n +% {i}\n}}\n' for i in range(4))
            calls = ' +% '.join(f'lib::step{i}(n)' for i in range(4))
            main = f'import lib\n\nfn main() u8 {{\n    let n: u8 = value()\n    return {calls}\n}}\n'
            pad = '\n// ' + 'a' * 70000 + '\n'
            lib = holes.TOML.format('lib')
            if target == '.':
                put(project / 'lib', {'kova.toml': lib, 'src/steps.kova': steps + pad})
                put(app, {'kova.toml': holes.TOML.format('app') + '\n[deps]\nlib = { path = "../lib" }\n',
                          'src/main.kova': main})
            else:
                put(app, {'kova.toml': lib, 'src/steps.kova': steps + pad, 'cmd/show/main.kova': main})
            source = app / ('src' if target == '.' else target) / 'value.kova'
            source.write_text('fn value() u8 {\n    return 1\n}\n')
            env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')}
            env.update(XDG_CACHE_HOME=str(root / 'cache'), KOVA_INTERNAL_REUSE_REPORT='1')

            def build(*flags):
                code, out, err = bounded([lanes.kova, 'build', *flags, target], cwd=app, env=env)
                products = tree(app / 'kova-out')
                return Result({'exit': code, 'output': out, 'diagnostics': REPORT.sub('', err),
                               'sources': tree(project), 'products': products}, ''.join(REPORT.findall(err)))

            first = build()
            source.write_text('fn value() u8 {\n    return   2\n}\n')
            edited = tree(project)
            warm = build()
            put(project, edited)  # undo any rewrites and remove the product before the clean build
            clean = build(*CLEAN['build'])
            wrong = differences(clean, warm)
            executable = 'dev/app' if target == '.' else 'dev/show'
            for label, result in (('first', first), ('clean', clean)):
                product = result.parts['products'].get(executable)
                if result.parts['exit'] or not isinstance(product, bytes) or not product:
                    wrong.append(f'{label} build failed to produce {executable}: ' + result.parts['diagnostics'])
            if first.parts['products'].get(executable) == clean.parts['products'].get(executable):
                wrong.append('the edit did not change the executable')
            if clean.parts['sources'].get(str(source.relative_to(project))) != b'fn value() u8 {\n    return 2\n}\n':
                wrong.append('the clean build did not format the edit')
            counts = counted(warm.report)
            if 'reuse: receipt: sources changed\n' not in warm.report:
                wrong.append('no receipt checked the edited sources')
            if not counts['sliced'] or counts['full'] or not counts['linked']:
                wrong.append('expected a slice that links kept code: ' + warm.report)
            if target == '.':
                # Both versions reach live code, including on the edit after each bump.
                versions = project / 'lib/src/version.kova'
                versions.write_text('import lib::kova_toml\n\npub fn version() String {\n    return kova_toml::VERSION\n}\n')
                def value(n):
                    source.write_text('import app::kova_toml\nimport lib\n\nfn value() u8 {\n'
                                      '    if kova_toml::VERSION == lib::version() {\n'
                                      f'        return {n}\n    }}\n    return {n + 1}\n}}\n')

                value(1)
                previous = build()
                for package, version, n in [('app', '0.2.0', 1), ('app', '0.3.0', 5), ('lib', '0.3.0', 7)]:
                    manifest = project / package / 'kova.toml'
                    manifest.write_text(re.sub(r'0\.\d+\.0', version, manifest.read_text()))
                    for edit in (n, n + 2):
                        value(edit)
                        warm = build()
                        clean = build(*CLEAN['build'])
                        wrong.extend(differences(clean, warm))
                        if warm.parts['exit'] or warm.parts['products'] == previous.parts['products']:
                            wrong.append(f'{package} {version}: expected a changed product: ' + warm.parts['diagnostics'])
                        route = 'full: context' if package == 'lib' and edit == n else 'slice:'
                        if 'reuse: ' + route not in warm.report:
                            wrong.append(f'{package} {version}: expected {route}: ' + warm.report)
                        previous = warm
            return target, counts, wrong

    with ThreadPoolExecutor(min(2, lanes.jobs)) as pool:
        for target, counts, wrong in pool.map(compare, ('cmd/show', '.')):
            lanes.say(f'receipts: build {target}: {counts["linked"]} definitions linked, {counts["compiled"]} compiled')
            if wrong:
                lanes.failed += 1
                lanes.say(f'FAIL receipts: build {target}', *wrong)


def itself(kova, work):
    """Whether the proof that the clean checks here ask for holds for the compiler's own sources."""
    root = Path(tempfile.mkdtemp(dir=work))
    for name in ('src', 'cmd', 'c.h', 'kova.toml'):
        copy = shutil.copytree if (ROOT / name).is_dir() else shutil.copy
        copy(ROOT / name, root / name)
    done = subprocess.run([str(kova), 'check', '.'], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          errors='replace', env=os.environ | switches(root, on=False) | PROVE_READS)
    if done.returncode:
        print(f'FAIL the compiler itself: exit {done.returncode}\n' + (done.stdout + done.stderr)[-6000:])
    return int(done.returncode != 0)


def arriving(kova, only, work, **_):
    """Each case, after the same without what one of its files has: that all of a message's file is new, whatever it is, is no
    reason to check everything."""
    # A failure while filling names the program (case path), an edit names the arrival (case: path arrives).
    case = only.partition(' ')[0].removesuffix(':') if only else None
    for program in cases(kova, case, work, blank=True):
        if only == case or picked(program, only):
            yield program


def arriving_tests(kova, only, work, **_):
    # Compare again using the index written after the file arrived, when even its users can be absent.
    for name in ('function_values: src/capabilities.test.kova arrives', 'serde_json: src/builtin_calls.test.kova arrives'):
        if only in (None, name, name.partition(':')[0]):
            program, = arriving(kova, name, work)
            yield program


def some(named, seed, n):
    """`n` of the (name, …) pairs, each picked by its own name: one more in the list hardly ever changes which."""
    return sorted(named, key=lambda pair: hashlib.sha256(f'{seed} {pair[0]}'.encode()).digest())[:n]


VARIED_EDITS = 12


def varied(kova, seed, n, only, work, **_):
    import case_files
    from chunks import case_paths
    cc = os.environ.get('CC', '').split() or ['cc']
    paths = sorted(case_paths(ROOT).items())
    if only is None and n < len(paths):
        paths = some(paths, seed, n)
    for name, case in paths:
        if only is not None and only.split(':')[0] not in (name, name + '/apart') or (case / 'internals.txt').is_file():
            continue
        tmp = Path(tempfile.mkdtemp(dir=work))
        if case_files.missing(case, tmp, cc):
            continue
        env = case_files.environment(case, tmp, cc)
        env = {key: value for key, value in env.items() if os.environ.get(key) != value and key != 'XDG_CACHE_HOME'}
        # Links belong to the fixture, not to the sources we split, move and edit.
        original = tree(case)
        fixture = {path: data for path, data in original.items() if isinstance(data, Link)}
        if fixture:  # Even a top-level text file can be a link's target.
            fixture.update((path, data) for path, data in original.items() if '/' not in path and path.endswith('.txt'))
        try:
            files = {path: data.decode() if path.endswith(('.kova', '.toml')) else data for path, data in original.items()
                     if path not in fixture and ('/' in path or not path.endswith('.txt'))}
        except UnicodeDecodeError:
            continue
        for which, program, target in ((name, files, case_files.target(case)), (name + '/apart', case_edits.apart(files), '.')):
            if program is None or (only is not None and only.split(':')[0] != which):
                continue
            if which == name and target != '.':
                continue  # a check of one file uses no index
            made = [Edit(f'{which}:{i}', changed | fixture, what=what)
                    for i, (what, changed) in enumerate(case_edits.chains(program, random.Random(f'{seed} {which}'), VARIED_EDITS))]
            if only is not None and ':' in only:
                made = made[:int(only.split(':')[1]) + 1]
            yield Program(which, program | fixture, made, targets=dict.fromkeys(COMMANDS, target), env=env, keeps_headers=True, chained=True)


def silent_part(kova, files, uses, show):
    """`files` as a check leaves them, without those of `uses` that it says something of; None if it says something of another."""
    for _ in range(12):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'app'
            put(root, files)
            ran = subprocess.run([str(kova), 'check', '.'], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors='replace',
                                 env=os.environ | switches(folder, on=False) | {'XDG_CACHE_HOME': str(Path(folder) / 'cache')})
            left = {path: text.decode() for path, text in tree(root).items()}
        said = MESSAGE.findall(ran.stdout + '\n' + ran.stderr)
        if show:
            for path, line, code, message in said:
                print(f'left out: {path}:{line}: {code}: {message}', flush=True)
        refused = {path for path, *_ in said}
        if not refused:
            return left if ran.returncode == 0 else None
        if any(not path.startswith(uses) for path in refused):
            return None
        files = {path: text for path, text in left.items() if path not in refused}
    return None


def with_turns(name, base, edits, turns, only):
    """The edits of `base`, each alone, and `turns`, one after the other, up to the one that `only` names."""
    single = [Edit(f'{name}: {i}', files, what=what) for i, (what, files) in enumerate(edits)]
    single = [edit for edit in single if only in (None, name, edit.name)]
    if single:
        yield Program(name, base, single, quiet=True)
    chain = [Edit(f'{name}: turn {i}', files, what=what) for i, (what, files) in enumerate(turns)]
    last = [i for i, edit in enumerate(chain) if only in (None, name, edit.name)]
    if last:
        yield Program(f'{name}, in turn', base, chain[:last[-1] + 1], chained=True)


def pairs(kova, seed, n, only, verbose=False, **_):
    every = feature_pairs.programs()
    if only is None and n < len(every):
        every = some(every, seed, n)
    for name, made in every:
        if only is not None and only.partition(':')[0] != name:
            continue
        files, change = made()
        base = silent_part(kova, files, ('src/use_', 'src/head_'), verbose)
        if base is None:  # as a constant of a type that no constant can have
            continue
        edits = [(what, base | text) for what, text in change]
        turns = random.Random(f'{seed} {name}').choices([*edits, *[('as it was', base)] * (len(edits) // 3)], k=20)
        yield from with_turns(name, base, edits, turns, only)


def built_pairs(kova, seed, n, only, jobs=4, **_):
    """Edits of the programs of `pairs`, each with the uses that still build after it, and what leads to them."""
    every = [one for one in feature_pairs.programs() if one[0].endswith('uses')]

    def of(at):
        rng = random.Random(f'{seed} {at}')
        name, made = rng.choice(every)
        files, change = made()
        base = silent_part(kova, files, ('src/use_',), False)
        if base is None:
            return []
        out = []
        for what, text in rng.sample(change, min(4, len(change))):
            edited = silent_part(kova, base | text, ('src/use_',), False)
            if edited is None:
                continue
            kept = {path: base[path] for path in base if path in edited}
            changed, without = {path: edited[path] for path in text}, set()
            for _ in range(5):
                led, calls = led_to.calling({path: t for path, t in kept.items() if 'use_' in path}, without)
                led = {path: t for path, t in led.items() if 'every' in path}
                led = {path: t.decode() for path, t in formatted(kova, kept | led).items() if path in led}
                wrong = {key for now in (kept, kept | changed) for line in map(int, re.findall(rf'^{led_to.EVERY}:(\d+):', built(kova, now | led, led_to.PROGRAM), re.M))
                         for key, first, end in calls if first <= line <= end}
                if not wrong:
                    break
                without |= wrong
            else:
                continue
            out.append(Program(f'built {at}: {name}: {what}', kept, [Edit(f'built {at}: {name}: {what}', kept | changed, what=what)], led=led))
        return out
    wanted = range(n) if only is None else [int(only.split()[1].rstrip(':'))]
    with ThreadPoolExecutor(jobs) as pool:
        for found in pool.map(of, wanted):
            yield from (program for program in found if only in (None, program.name))


def names(kova, only, **_):
    env = {'KOVA_INTERNAL_TIDY': '0'}  # Compare the edits, not a repaired copy.
    made = list(names_programs.edits())
    for program in with_turns('names', names_programs.BASE, made, made, only):
        yield replace(program, watch='src/use/use.kova', env=env)
    if only in (None, 'names: rows'):
        files = names_programs.BASE | {names_programs.ROWS: names_programs.EXAMPLE, 'src/testing/count.kova': names_programs.CHECKS,
                                       'c.h': 'struct point { int x; };\n#define match 0\nint point_x(void);\n'}
        broken = files | {names_programs.ROWS: names_programs.BROKEN}
        edits = [Edit('names: rows', files), Edit('names: failed type read', broken, says=('unknown-type',))]
        yield Program('names: rows', files, edits, watch=names_programs.ROWS, quiet=True, env=env)
    if only in (None, 'names: values'):
        earlier = 'src/use/earlier.test.kova'
        files = names_programs.BASE | {names_programs.ROWS: names_programs.VALUES, earlier: 'const BEFORE: usize = 1\n',
                                       'src/use/earlier.kova': 'const EXTRA: usize = 0\n'}
        edits = [Edit('unrelated body', files | names_programs.changed('src/text/m_other.kova', '+ 1', '+ 2')),
                 Edit('file-local slots', files | {names_programs.ROWS: names_programs.LOCAL_SLOTS}),
                 Edit('files read each other', files | {earlier: 'const BEFORE: usize = COUNT - 1\n'}),
                 Edit('failed values', files | {names_programs.ROWS: names_programs.FAILED_VALUES}, says=('constant-cycle',))]
        yield Program('names: values', files, edits, watch=names_programs.ROWS, quiet=True, env=env)


def named(kova, seed, n, only, verbose=False, **_):
    for name, files, change, turns in named_pairs.programs(seed, n):
        if only is not None and only.partition(':')[0] != name:
            continue
        base = silent_part(kova, files, ('src/uses/', 'src/use_'), verbose)
        if base is None:
            sys.exit(f'named: {name}: a check says something of it as it is')
        yield from with_turns(name, base, [(what, base | text) for what, text in change], [(what, base | text) for what, text in turns], only)


def code(kova, seed, n, only, **_):
    for i in range(n):
        name = f'code {i}'
        if only is not None and only.partition(':')[0] != name:
            continue
        rng = random.Random(f'{seed} {name}')
        base = code_programs.new_state(rng)
        targets = ('.', 'cmd/one', 'cmd/two') if base['library'] else ('.',)
        single = []
        for k in range(6):
            what, state = code_programs.change(rng, base)
            if k > 3:
                more, state = code_programs.change(rng, state)
                what += '; ' + more
            single.append(Edit(f'{name}: {k}', code_programs.files(state), 'app', what, target='.' if base['library'] else None))
        single = [edit for edit in single if only in (None, name, edit.name)]
        if single:
            yield Program(name, code_programs.files(base), single, 'app', must_build=True, run_tests=base['c'])
        # In turn: one or two at once, an error that the next mends, an edit taken back; and by another command each time.
        for kind in ('turn', 'command'):
            states, state, turns = [base], base, []
            for k in range(14):
                how = rng.random()
                if how < 0.12 and not state['wrong']:
                    what, state = 'an error', code_programs.broken(rng, code_programs.change(rng, state)[1] if rng.random() < 0.5 else state)
                elif how < 0.3:
                    what, state = 'an earlier text', rng.choice(states)
                else:
                    what, state = code_programs.change(rng, state | {'wrong': None})
                    if how > 0.75:
                        more, state = code_programs.change(rng, state)
                        what += '; ' + more
                if not state['wrong']:
                    states.append(state)
                target = rng.choice(targets) if kind == 'command' else targets[-1]
                by = rng.choice(COMMANDS) if kind == 'command' else None
                turns.append(Edit(f'{name}: {kind} {k}', code_programs.files(state), 'app', what, by='build' if by == 'run' and target == '.' and base['library'] else by, target=target))
            last = [k for k, edit in enumerate(turns) if only in (None, name, edit.name)]
            if last:
                yield Program(f'{name}, by {kind}s', code_programs.files(base), turns[:last[-1] + 1], 'app', dict.fromkeys(COMMANDS, targets[-1]), chained=True, run_tests=base['c'])


def shared(kova, seed, n, only, **_):
    """Real limits: a first look may leave out what is there for its code alone, and the next one has it."""
    for i in range(n):
        name = f'shared {i}'
        if only is not None and only.partition(':')[0] != name:
            continue
        rng = random.Random(f'{seed} {name}')
        base = shared_types.new_state(rng)
        single = []
        for k in range(4):
            what, state = shared_types.change(rng, base, True)
            single.append(Edit(f'{name}: {k}', shared_types.files(state), 'app', what))
        single = [edit for edit in single if only in (None, name, edit.name)]
        if single:
            yield Program(name, shared_types.files(base), single, 'app', must_build=True, limits=True, run_tests=True)
        # The type, then something small, and so on; at times back to an earlier text.
        states, state, turns = [base], base, []
        for k in range(10):
            if rng.random() < 0.1:
                what, state = 'an earlier text', rng.choice(states)
            else:
                what, state = shared_types.change(rng, state, k % 2 == 0)
            states.append(state)
            turns.append(Edit(f'{name}: turn {k}', shared_types.files(state), 'app', what))
        last = [k for k, edit in enumerate(turns) if only in (None, name, edit.name)]
        if last:
            yield Program(f'{name}, by turns', shared_types.files(base), turns[:last[-1] + 1], 'app', chained=True, limits=True, run_tests=True)


# Each mode, its usual count, and the share its edits together must reuse. One edit may rightly reuse nothing, and most cases are
# small or refused.
MODES = {'methods': (methods, 4, 0), 'directed': (directed, None, 0), 'written': (written, None, 1 / 2), 'programs': (programs, 4, 1 / 3), 'wire': (wire, 3, 0), 'moved': (moved, 2, None), 'deep': (deep, 12, None),
         'random': (random_edits, 60, 1 / 5),
         'planted': (planted_edits, 60, 0), 'aimed': (aimed_edits, 60, None),  # none builds
         'commits': (commits, 5, 1 / 2), 'cases': (cases, None, 0), 'arriving': (arriving, None, None),
         'arriving-tests': (arriving_tests, None, None), 'varied': (varied, 60, None),
         'pairs': (pairs, 60, None), 'built': (built_pairs, 60, None), 'named': (named, 30, None), 'names': (names, None, None), 'code': (code, 20, 1 / 5), 'shared': (shared, 20, None)}

# Standalone comparisons outside the matrix of commands and stores.
PROOFS = ('questions', 'itself', 'receipts', 'packages')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('modes', nargs='+', metavar='MODE[=N]')
    parser.add_argument('--seed', type=int)
    parser.add_argument('--only', help='one edit, program or case, as a failure names it')
    parser.add_argument('--commands', default=','.join(USED_BY), help='default: those that reuse')
    parser.add_argument('--ways', default=','.join(USED_WAYS), help='what they reuse: ' + ', '.join(RESTS_ON))
    parser.add_argument('--jobs', type=int, default=4)
    parser.add_argument('--chain', action='store_true', help='each edit from what the one before left')
    parser.add_argument('--names', type=int, default=0, metavar='N', help='compare what the names mean too, in N files of each edited program, one at a time (the mode names: 2)')
    parser.add_argument('-v', '--verbose', action='store_true')
    args = parser.parse_args(argv)
    if sys.platform not in ('linux', 'darwin'):
        modes = [mode for mode in args.modes if mode.partition('=')[0] != 'receipts']
        if modes != args.modes:
            print('receipts: not run: needs Linux or macOS')
        if not modes:
            return 1
        args.modes = modes
    commands = [command for command in args.commands.split(',') if command]
    if not commands or set(commands) - set(COMMANDS):
        parser.error('no command reuses yet: name some with --commands' if not commands else 'unknown command')
    ways = args.ways.split(',')
    if set(ways) - set(RESTS_ON):
        parser.error('unknown way')
    seed = int(git('rev-parse', 'HEAD')[:8], 16) if args.seed is None else args.seed
    print(f'reuse: seed {seed}, commands {", ".join(commands)}, by the {", ".join(ways)}', flush=True)
    failed = 0
    with tempfile.TemporaryDirectory(prefix='kova-reuse.', dir='/var/tmp') as work:
        for text in args.modes:
            name, _, count = text.partition('=')
            if name not in (*MODES, *PROOFS, 'alone', 'orders'):
                parser.error(f'unknown mode {name}')
            make, usual, least = MODES.get(name, (None, None, None))
            n = commit_range(count or usual) if name == 'commits' else int(count or usual or 0)

            def repeat(what, command, mode=f'{name}={n}' if n else name):
                return shlex.join(['python3', 'tools/incremental/reuse.py', str(args.kova), mode, f'--seed={seed}',
                                   f'--only={what}', f'--commands={command}', f'--ways={args.ways}', *([f'--names={args.names}'] if args.names else [])])

            lanes = Lanes(args.kova.resolve(), commands, work, args.jobs, chain=args.chain, names=args.names or (name == 'names') * 2, seed=seed, ways=ways, verbose=args.verbose, repeat=repeat)
            if name == 'alone':
                alone(lanes, args.kova.resolve(), args.only, work)
                failed += lanes.failed
                continue
            if name == 'packages':
                for command in dict.fromkeys(FILLED_BY.get(c, c) for c in commands):
                    packages(lanes, command)
                failed += lanes.failed
                continue
            if name == 'receipts':
                with tempfile.TemporaryDirectory(dir=lanes.work) as folder:
                    root = Path(folder)
                    compiler = lanes.kova
                    if sys.platform == 'darwin':
                        apple_receipts(compiler, root)
                        continue
                    if SHELL_HOST:
                        import verify_switch
                        compiler = verify_switch.private_release(compiler, compiler.with_name('kova-runtime'), root / 'release')
                    for proof in (final_text, library_receipt, shell_receipt, package_sources):
                        proof(compiler, root / proof.__name__)
                receipts(lanes)
                failed += lanes.failed
                continue
            if name == 'questions':
                failed += planted_questions.main([str(args.kova)])
                continue
            if name == 'itself':
                failed += itself(args.kova.resolve(), work)
                continue
            if name == 'orders':
                orders(lanes, args.kova.resolve(), seed, n or 40, args.only, work)
                failed += lanes.failed
                continue
            chosen = make(args.kova.resolve(), seed=seed, n=n, only=args.only, work=work, jobs=args.jobs, ways=ways, commands=commands, verbose=args.verbose)
            if args.only and name in ('directed', 'written'):
                chosen = [p for p in chosen if picked(p, args.only)]
            lanes.mode(name, chosen, None if args.only else least, part=bool(args.only))
            failed += lanes.failed
    print(f'reuse: {failed} failed' if failed else 'reuse: passed')
    return int(failed != 0)


def picked(program, only):
    """Keep the named edit and, in a chain, the steps that built the store it reads."""
    if only != program.name and program.chained:
        for i, edit in enumerate(program.edits):
            if edit.name == only:
                del program.edits[i + 1:]
                return True
        return False
    if only != program.name:
        program.edits = [edit for edit in program.edits if edit.name == only]
    return bool(program.edits)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, stopped)
    sys.exit(main())
