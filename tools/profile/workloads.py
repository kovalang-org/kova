"""The work that the compiler's profile is recorded from, and the work that judges the result.

A cell is one command on one program in one state: `first` (nothing kept), `again` (nothing changed) or `edit` (a
line added to one body). The programs are this repository's own, generated, or fetched at a pinned commit. JUDGE's
are never recorded, so what they gain is what a program of someone else gains.
"""
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
from typing import NamedTuple

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / d) for d in ('tools', 'tools/gate', 'tools/incremental', 'bench')]
import cread  # noqa: E402
import planted  # noqa: E402
from build_scale import gen  # noqa: E402
from target_cases import host_target  # noqa: E402

GITHUB = 'https://github.com/kovalang-org/'
STATES = ('first', 'again', 'edit')
COMMANDS = dict(check=['check'], dev=['build'], test=['test'], release=['build', '--release'])
# A release build keeps nothing of the program's own code for the next one: its other states are the same work.
CELLS = [(command, state) for command in COMMANDS for state in (STATES[:1] if command == 'release' else STATES)]


class Program(NamedTuple):
    name: str
    source: str  # a directory of the repository, `lines=N` for a generated one, or REPO@COMMIT of GITHUB
    commands: str = 'check dev release'
    parts: dict = {}  # by command, the path in the program that it is given
    errors: int = 0  # so many mistakes planted, each in a file of its own


RECORD = (
    Program('hello', 'tests/cases/programs/hello', 'check dev test release'),
    Program('lox', 'bench/lox/kova', 'check dev test release'),
    Program('llm_server', 'bench/llm_server/kova', 'check dev test release'),  # much of std: HTTP, TLS, JSON
    Program('swarm', 'kovageddon@2676ffd65eaeecce1deed719bb27933c19947409'),  # a C library
    Program('board', 'bench/ape/kova'),
    Program('raft', 'raft@0ab684fd432ce66ea0dac60a1981f303691b6c6f', 'check test'),
    Program('100k', 'lines=100000', 'check dev test release'),
    Program('compiler', '.', 'check dev test release',  # large, and it reads C
            dict(dev='cmd/kova', release='cmd/kova', test='src/lexer')),
    Program('board-errors', 'bench/ape/kova', 'check', errors=15),
)
JUDGE = (
    Program('json', 'bench/json/kova'),
    Program('regex_logs', 'bench/regex_logs/kova'),
    Program('kvserver', 'tests/cases/programs/kvserver', 'check dev test release'),
    Program('kstash', 'kstash@cc1fed5362d0adebdb9e1ddef7c95eec00a9e06a', 'check dev test release',  # C and tests
            dict(test='src/osdisk')),
    Program('frontend', 'bench/frontend/kova'),
    Program('frontend-errors', 'bench/frontend/kova', 'check', errors=15),
)


def fetch(spec, cache):
    """The checkout of REPO@COMMIT, kept in CACHE."""
    repo, commit = spec.split('@')
    dest = cache / f'{repo}-{commit[:12]}'
    if not dest.exists():
        part = cache / f'{dest.name}.{os.getpid()}'
        subprocess.run(['git', 'init', '-q', part], check=True)
        subprocess.run(['git', '-C', part, 'fetch', '-q', '--depth=1', GITHUB + repo, commit], check=True)
        subprocess.run(['git', '-C', part, 'checkout', '-q', 'FETCH_HEAD'], check=True)
        shutil.rmtree(part / '.git')
        part.rename(dest)
    return dest


def plant(root, count):
    files = {str(p.relative_to(root)): p.read_text() for p in sorted(root.rglob('*.kova'))}
    done = set()
    for _, changed in planted.edits(files, random.Random(1), 20 * count, planted.BODIES):
        (path, text), = changed.items()
        if path not in done and len(done) < count:
            done.add(path)
            (root / path).write_text(text)
    if len(done) < count:
        raise ValueError(f'{root}: only {len(done)} of {count} mistakes planted')


class Bench:
    """One program in a directory of its own, for one compiler; run() does one cell's command."""

    def __init__(self, program, kova, work, cache):
        self.program, self.kova, self.work, self.at = program, kova, work, work / 'program'
        work.mkdir(parents=True)
        source = program.source
        if source == '.':
            for name in ('src', 'cmd', 'vendor'):
                shutil.copytree(ROOT / name, self.at / name)
            for name in ('kova.toml', 'c.h'):
                shutil.copy2(ROOT / name, self.at)
        elif source.startswith('lines='):
            gen.write_package(self.at, int(source.removeprefix('lines=')), 964)
        else:
            shutil.copytree(fetch(source, cache) if '@' in source else ROOT / source, self.at,
                            ignore=shutil.ignore_patterns('kova-out'))
        if not (self.at / 'kova.toml').exists():
            (self.at / 'kova.toml').write_text(f'name = "{program.name}"\nversion = "0.1.0"\n')
        if program.errors:
            plant(self.at, program.errors)
        self.env = dict(PATH='/usr/bin:/bin', LC_ALL='C', HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'),
                        XDG_CACHE_HOME=str(work / 'cache'))
        if source == '.':
            self.env = cread.tool_env(self.env | cread.compiler_env(ROOT, host_target()))
        self.edited, self.edits = None, 0
        # The bodies that edits go to, in an order of their own.
        self.bodies = []
        for path in sorted(self.at.glob('src/**/*.kova')) if not program.errors else ():
            if not path.name.endswith('.test.kova'):
                text = path.read_text()
                self.bodies += [(path, text, m.end()) for m in re.finditer(r'^(?:pub )?fn [^\n]*\{\n', text, re.M)]
        random.Random(1).shuffle(self.bodies)

    def clear(self):
        """Leaves nothing of any run before."""
        for name in ('home', 'tmp', 'cache', 'kova-out'):
            shutil.rmtree(self.work / name, ignore_errors=True)
            (self.work / name).mkdir()

    def edit(self):
        """One line more in one body, another one each time; the edit before is taken back."""
        if self.edited:
            self.edited[0].write_text(self.edited[1])
        self.edits += 1
        path, text, at = self.bodies[self.edits % len(self.bodies)]
        path.write_text(f'{text[:at]}    for _ in 0..<{self.edits + 1} {{}}\n{text[at:]}')
        self.edited = path, text

    def ready(self, command, state):
        """Before the first run of a cell: what an earlier command leaves."""
        self.clear()
        if self.edited:
            self.edited[0].write_text(self.edited[1])
            self.edited = None
        self.edits = 0
        if state != 'first':
            self.run(command)

    def step(self, state):
        """Before each run of a cell."""
        if state == 'first':
            self.clear()
        elif state == 'edit':
            self.edit()

    def run(self, command, wrap=()):
        """Runs the command under WRAP. Addresses are the same in every run."""
        part = self.program.parts.get(command)
        args = ['setarch', '-R', *wrap, str(self.kova), *COMMANDS[command], str(self.at / part if part else self.at)]
        with open(self.work / 'log', 'wb') as log:
            done = subprocess.run(args, cwd=self.work, env=self.env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        if done.returncode != (1 if self.program.errors else 0):
            raise SystemExit(f'{self.program.name} {command}: exit {done.returncode}\n'
                             f'{(self.work / "log").read_text(errors="replace")[-2000:]}')


def cells(programs, only=None):
    """(program, command, state) of the programs, those whose `program/command/state` matches ONLY."""
    for program in programs:
        for command, state in CELLS:
            if command in program.commands.split() and not (program.errors and state == 'edit'):
                if not only or re.search(only, f'{program.name}/{command}/{state}'):
                    yield program, command, state
