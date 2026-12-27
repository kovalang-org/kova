#!/usr/bin/env python3
"""The cases whose programs pass on each other target, and the lanes that run them.

  tools/target_cases.py check RATCHET REPORT [--qemu] [--record] [--new-ok]
  tools/target_cases.py remote LANE REPORT [--filter=A,B | --sample] [--tls] [--record] [--first]
  tools/target_cases.py native TARGET [--filter=A,B | --sample] [--jobs N] [--tls]
  tools/target_cases.py drop-removed

A target lane runs every case for TARGET in each of its passes, the case runner's flags NATIVE
gives it. For linux-arm64, `--mode=written-static --target=TARGET`: each case's programs (its
`runs.txt`), its default tests and its `tests.txt` lines (not `check` or `build` ones) are built
for TARGET and run, its C hosts and sanitizer lines only on TARGET's own machine, where the
compiler makes sanitized code for it. For macos-arm64, first the ordinary pass on the Mac,
kova's own route there, then the same written pass, which links with kova's own Mach-O linker,
then the checking-heap pass (`--mode=checked-heap`) over every case.
For browser-wasm, linux-arm64's pass, whose modules tools/wasm_run.mjs runs in node: no machine is its own, so
it has no `remote` or `native`, and what is said of qemu-user below holds for node. tools/browser_lane.py
runs every case in `full`, and a sample in `main`.
What they write is compared with their sections of `expected.txt` as written, never normalized
per target.
A case passes, is "not yet" (a limit of the compiler for TARGET, exactly as tests/cases/README.md
"Other targets" bounds it), fails (a crash, a wrong result, any other refusal), or doesn't run
(none of those sections, or `needs.txt` names other targets).

Each pass has its ratchet, tests/targets/RATCHET.txt, named for the target (macos-arm64's others,
macos-arm64-written and macos-arm64-checked-heap): the cases that pass there; below them, as
`qemu NAME: why`, those that pass on the target's own machine but not under qemu-user; and, as
`fail NAME: why`, those known to give a wrong result there, written by hand. `check` reads a
lane's report (the case runner's `--report` rows) and fails when a case it names as passing
doesn't pass, when a case it doesn't name as failing fails, or when a case passes that it doesn't
name as passing; a report cut off mid-row (its writer stopped) fails it in one line. A `qemu`
line is a pass on the target's machine and, for a report whose programs ran under qemu-user
(`--qemu`), a known failure. The local Python runner reports these cases as not run with their
reasons, except on an update, which tries them too. `--record` adds new passes (a known failure that
passes moves up) and drops names of cases that no longer exist; `drop-removed` drops those alone, from every
ratchet, with no lane run (the tree says which they are); nothing else removes a name, so a
case that stops passing is fixed or taken out by an edit a reviewer sees. A target with a lane
under qemu-user (TARGETS) records only there, where a pass holds on both runners, and a case that
passes only on its machine gets its `qemu` line by hand; `test.py fast` runs that lane over a
fixed sample of the passing cases (`sample`) after a change to code generation or std, and over every case
after a change to the target's back end; `--only TARGET -Dupdate=true` records with `--record`. Another (macos-arm64) records from the lane on its machine,
`remote LANE REPORT --record`. `--new-ok` reports new passes without failing, for a lane that
can't write the file (`main`, `full`).

`remote` runs LANE (REMOTE_LANES) on its target's machine through remote_run.py, the arm64 Linux
VM (`linux-arm64`, `linux-arm64-16k`) or the Mac (`macos-arm64`), on HEAD's commit, writes each
pass's rows to its report (the first to REPORT, each other to REPORT's name with its suffix after
its stem, as `-written`) and checks them apart, with `--new-ok` unless `--record`; `--first` queues it on the Mac
ahead of runs without it, as the committed tiers' lanes do (remote_run.py). It exits 75 with "not run: ..."
when the Mac or the VM is out of reach. On LANE's own machine (IN_PLACE_LANE: `linux-arm64` on arm64 Linux with
4 KiB pages, `linux-arm64-16k` with 16 KiB pages, `macos-arm64` on an Apple-silicon Mac, as GitHub's hosted runners
of those targets are) it runs `native` in place, in this checkout, on all the machine's CPUs, instead of through
remote_run.py, and judges it the same way. Either way it prints `native`'s lines as they come and judges each pass
as soon as `native` says the pass ended, so that a run cut short (a cap, a killed job) still shows how far it got,
what each finished part cost and the verdicts of the finished passes. With `--kova KOVA`,
only in place, the lane tests that installed compiler and its `kova-threads` (a hosted run's bootstrap, batch.py)
instead of kova-out/compiler's. `native` is its other side: in the checkout there, with
the development compiler and threaded fixture remote_run.py built (tools/dev_compiler.py), it runs each pass of
the cases with the Python runner, tools/gate/check_cases.py (on Linux in a delegated cgroup scope) and prints the rows, each after its ratchet's name; then the native probes
(tests/probes/run.py, paired-c-abi among them) but those whose header says `# x86-64-only`, and on macOS
`# linux-only`, each with why, tools/difftest.py's seeds DIFFTEST_SEEDS, where NATIVE says
so the Kova compiler's own package tests, and with `--tls` the TLS suites the target runs
(tools/tls_suites), and prints their verdicts. Each part (each pass, the probes, difftest, the
package tests, the TLS suites) prints `target times: TARGET: PART: W s wall, C s CPU` as it ends, a pass's after its
rows; the CPU is its commands'. A failing probe that the target's
`known_probe_failures` doesn't name, a probe skipped for a missing tool, a difftest mismatch, a
failing package test or suite fails the lane, as does a report the case runner left
cut off mid-row (it stopped before finishing, whatever its exit status): none of it is judged.

`--filter=A,B` narrows `remote` and `native` to what a change touched: a word selects cases as `test.py fast`'s
--filter does (those whose name contains it; with `=NAME`, the case of that name alone; a path, SUBJECT/NAME or
tests/cases/SUBJECT/NAME, the case there), and the native probes whose name starts with it, as tests/probes/run.py's
does; a word that selects neither is refused before the run. Each pass runs only the
selected cases, the probes only the selected probes, and difftest and the package tests don't run; `check` judges only
the selected cases, so a ratchet's other passes fail nothing, and `--record` adds only their new passes. A filtered
run on the Mac holds its lock for the build and the selected work alone, about a minute for one case, where the whole
lane holds it about ten. The whole lane (no `--filter`, `--record` included) runs only from the repository's main
checkout or the checkout a `test.py` main or full run made of its commit (RUN_CHECKOUT), as `test.py`'s main and
full do: from another linked worktree, `remote` and `native` refuse to run without `--filter`.

`--sample` runs each pass over a fixed sample of its cases (`pass_sample`): `sample`'s pick of those the pass's
ratchet names as passing, 3 a subject, the rule `test.py fast` samples linux-arm64's ratchet by, and the rest of the
lane (probes, difftest, package tests, TLS suites) whole. It reads the cases alone, so a run of a commit picks the same
cases every time, and a case recorded as passing can enter the sample. Each pass is judged on its sample's cases
alone, as `--filter`'s are: a passing case outside it fails nothing and is never "missing", and the verdict line says
it ran a sample, how many of how many. `main` runs the macOS lane this way (batch.py MAIN_SAMPLE); `full` runs it whole.
"""

import argparse
from contextlib import contextmanager
from dataclasses import dataclass, field
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import resource
import shutil
import subprocess
import sys
import tempfile
import time

from remote_run import PAGE_SIZES

sys.path.append(str(Path(__file__).resolve().parent / 'gate'))
from verdicts import compiler, verify_compilers  # noqa: E402
from chunks import CASE_JOBS, FILTER_FORMS, case_filter, select, stage_cases  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
CASES = ROOT / 'tests/cases'
PROBES = ROOT / 'tests/probes'
# Each target whose programs a lane runs on x86-64 Linux, and the command that does, for RUNNER: words between blanks.
# Node with four times its own stack, for `main` and for what waits: how much a call takes there changes as the engine
# compiles it again, so one recursion near the end of the usual 984 KB passed on some runs alone.
NODE = 'node --experimental-wasm-jspi --stack-size=4000 --wasm-stack-switching-stack-size=4000'
TARGETS = {'linux-arm64': 'qemu-aarch64-static', 'browser-wasm': f'{NODE} {ROOT}/tools/wasm_run.mjs'}
# The variable that holds the command running a program built for another target here (`kova run` reads it too).
RUNNER = 'KOVA_INTERNAL_RUNNER'
DEV_COMPILER = ROOT / 'kova-out/compiler/bin/kova'  # tools/dev_compiler.py's
NOT_RUN = 75
ROW = 'target row: '
# How native's line for each part of the lane starts, as it ends: `target times: TARGET: PART: …`.
TIMES = 'target times: '
# The seeds of tools/difftest.py the lane runs, as main's x86-64 difftest lane does.
DIFFTEST_SEEDS = '0..127'
# The cases `test.py fast` takes at most per subject (`sample`), each step's set by its cost per case against fast's
# budget: its check step from every case after a front-end or checker change (`kova check`, about 0.3 CPU-s a case),
# its linux-arm64 step from the ratchet after a change to code generation or std (an arm64 build and its run under
# qemu, about 0.85 CPU-s a case: 3 a subject cost 46 CPU-s, 5 cost 79). `--sample` takes as many from each pass's
# ratchet: `main`'s macOS lane.
CHECK_SAMPLE_PER_SUBJECT = 5
TARGET_SAMPLE_PER_SUBJECT = 3
WORD = re.compile(rb'[A-Za-z_][A-Za-z0-9_]*')
HEADER = '''# The cases whose programs pass on {target}{what}: its lane fails when one of them doesn't.
# Written by `{record}`
# (tools/target_cases.py); take a name out only by hand, with the reason in the commit.
'''
QEMU = '''
# Pass natively on {target} but not under qemu-user, each with why, written by hand: the native
# lane holds them as passes, the one under qemu-user as known failures.
'''
FAILING = '''
# Wrong on {target} today, each with why, written by hand: its lane fails on any other wrong
# result. A case here that passes moves up when its pass is recorded.
'''


def run_env(target):
    """The variables under which `kova` builds for `target` and runs what it made by TARGETS's command, or None where
    that command's program isn't on the PATH."""
    program, *words = TARGETS[target].split()
    if shutil.which(program) is None:
        return None
    return {RUNNER: ' '.join([node() if program == 'node' else program, *words])}


def node():
    """The executable behind `node` on the PATH, which may be a version manager's: that one starts the real `node`, and
    gives another exit status for one that a signal ended."""
    return subprocess.check_output(['node', '-p', 'process.execPath'], text=True).strip()


@dataclass
class Ratchet:
    passing: set = field(default_factory=set)
    failing: dict = field(default_factory=dict)  # name → why
    qemu: dict = field(default_factory=dict)  # name → why it doesn't pass under qemu-user

    def names(self):
        return self.passing | self.failing.keys() | self.qemu.keys()

    def within(self, names):
        """Its lines for the cases of `names` alone."""
        return Ratchet(self.passing & names, {n: why for n, why in self.failing.items() if n in names},
                       {n: why for n, why in self.qemu.items() if n in names})

    def on(self, qemu):
        """What a lane holds: under qemu-user a `qemu` line is a known failure, on the target's machine a pass."""
        if qemu:
            return Ratchet(set(self.passing), {**self.failing, **self.qemu})
        return Ratchet(self.passing | self.qemu.keys(), dict(self.failing))


# The file `test.py` writes into the git folder of the checkout it makes for a main or full run: that checkout
# holds the run's commit, where its lanes run whole.
RUN_CHECKOUT = 'kova-test-run'


def main_checkout(root=ROOT):
    """Whether `root` is the repository's main worktree, not one linked to it; a worktree of a bare repository, as
    remote_run.py's one checkout per host, is the main one there, and so is a main or full run's checkout."""
    def git(*args):
        return subprocess.run(['git', *args], cwd=root, text=True, stdout=subprocess.PIPE).stdout.split()
    git_dir, common_dir = git('rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir')
    return (Path(git_dir).resolve() == Path(common_dir).resolve() or (Path(git_dir) / RUN_CHECKOUT).is_file()
            or git('config', '--get', 'core.bare') == ['true'])


FILTER_HELP = f'for cases, {FILTER_FORMS}; for native probes, a part selects each whose name starts with it'
REFUSED = ('the whole lane runs only from the main checkout, not from a linked worktree: narrow it to the cases and '
           'probes your change touched with --filter=A,B. Report this refusal; do not work around it.')


def split_filter(words):
    """`--filter`'s words as (the case runner's filter parts, the probe words, the cases they select): a word selects
    cases as `test.py fast`'s --filter does (`case_filter`: a substring, `=NAME`, or a case's path, passed on as
    `=NAME`) and the native probes whose name starts with it. ValueError for a word that selects neither."""
    probes = load_probe_runner()
    paths = case_paths()
    case_parts, probe_words, unknown = [], [], []
    for word in words:
        try:
            case_parts += case_filter([word], paths)
            cases = True
        except ValueError:
            cases = False
        try:
            probes.discover(PROBES, word)
            probe_words.append(word)
        except ValueError:
            if not cases:
                unknown.append(word)
    if unknown:
        raise ValueError(f'--filter: no case and no native probe matches {", ".join(unknown)}: {FILTER_HELP}')
    return case_parts, probe_words, select(paths, case_parts)


def load_probe_runner():
    """tests/probes/run.py as a module, for its `discover`."""
    spec = importlib.util.spec_from_file_location('probe_runner', PROBES / 'run.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def host_target():
    """This machine's target, named as src/target/target.kova names it (`linux-arm64`), or None for another."""
    os_name = {'Linux': 'linux', 'Darwin': 'macos', 'Windows': 'windows'}.get(platform.system())
    arch = {'x86_64': 'x86_64', 'AMD64': 'x86_64', 'aarch64': 'arm64', 'arm64': 'arm64'}.get(platform.machine())
    return f'{os_name}-{arch}' if os_name and arch else None


def cross_c_tools(env=os.environ):
    """The programs `kova` runs here to build a program with C of its own for another Linux, as it picks
    them (src/cross_cc.kova): `$CC` when it is a Clang driver, else `clang`, and `ld.lld`."""
    words = env.get('CC', '').split()
    clang = words[0] if words and re.fullmatch(r'clang(-[0-9]+)?', os.path.basename(words[0])) else 'clang'
    return [clang, 'ld.lld']


def no_macos_archives(env=os.environ):
    """Whether this is a hosted Linux job of a run whose macOS archives no Mac built: its install links nothing for
    macOS, and what does is not run."""
    return sys.platform == 'linux' and env.get('GITHUB_ACTIONS') == 'true' and not env.get('DARWIN_MANIFEST')


def missing_cross_c_tools(target='linux-arm64', env=os.environ):
    """Those of `cross_c_tools`, or for a page Emscripten's `emcc`, this host lacks: a case `kova` refuses to build for
    one of them didn't run."""
    tools = ['emcc'] if target == 'browser-wasm' else cross_c_tools(env)
    return [tool for tool in tools if shutil.which(tool, path=env.get('PATH')) is None]


def unbuilt(rows, missing):
    """The cases of `rows` not built for want of a tool of `missing` this host lacks, each with the tool: `kova`
    refuses them ("not yet") naming it, as "there is no `clang` on the PATH". They count as not run, never as a
    pass or a failure: on a host with the tool they build."""
    found = {}
    for name, row in rows.items():
        why = row.get('first_blocker') or ''
        # Emscripten brings a page's C headers too, and `kova` then says which one it didn't find.
        tool = next((t for t in missing if f'no `{t}` on the PATH' in why or t == 'emcc' and 'error[c-header]' in why), None)
        if row['status'] == 'decline' and tool:
            found[name] = tool
    return found


def partial(target):
    """Whether the compiler's code for `target` is still partial: a lane tracks what passes there, so a limit the
    compiler names for it is "not yet" (`kova_output.target_refusal`), not a failure."""
    return target in TARGETS


def recordable(target, qemu):
    """Whether a lane may record its passes: one under qemu-user, where a pass holds on both runners, or, for a
    target with no lane under qemu-user, the one on its machine."""
    return bool(qemu) or target not in TARGETS


def record_command(ratchet, names=()):
    cases = ','.join('=' + name for name in names)  # whole names: not a longer one that contains one
    if ratchet == 'windows-arm64':
        return 'python3 tools/windows_cases.py judge RESULTS --target=windows-arm64 --record' + (f' --filter={cases}' if cases else '')
    if ratchet == 'windows-x86_64':
        return 'python3 tools/windows_cases.py vm VM --record' + (f' --filter={cases}' if cases else '')
    if ratchet in TARGETS:
        return f'python3 tools/test.py fast --only {ratchet} --filter={cases or "CASE,..."} -Dupdate=true'
    return f'python3 tools/target_cases.py remote {RATCHETS[ratchet].target} REPORT --record'


def ratchet_path(ratchet):
    return ROOT / 'tests/targets' / f'{ratchet}.txt'


def parse_ratchet(text):
    ratchet = Ratchet()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        word, _, rest = line.partition(' ')
        if word in ('fail', 'qemu'):
            name, _, why = rest.partition(':')
            if not why.strip():
                raise ValueError(f'`{line}`: a `{word}` line says why, as `{word} NAME: why`')
            kind = ratchet.failing if word == 'fail' else ratchet.qemu
            if name.strip() in ratchet.names():
                raise ValueError(f'{name.strip()} is named twice')
            kind[name.strip()] = why.strip()
        else:
            if line in ratchet.names():
                raise ValueError(f'{line} is named twice')
            ratchet.passing.add(line)
    return ratchet


def read_ratchet(target):
    path = ratchet_path(target)
    return parse_ratchet(path.read_text()) if path.is_file() else Ratchet()


def format_ratchet(target, ratchet):
    what = RATCHETS[target].what if target in RATCHETS else ''
    text = HEADER.format(target=target, what=what and f' ({what})', record=record_command(target))
    text += ''.join(f'{name}\n' for name in sorted(ratchet.passing))
    if ratchet.qemu:
        text += QEMU.format(target=target) + ''.join(
            f'qemu {name}: {why}\n' for name, why in sorted(ratchet.qemu.items()))
    if ratchet.failing:
        text += FAILING.format(target=target) + ''.join(
            f'fail {name}: {why}\n' for name, why in sorted(ratchet.failing.items()))
    return text


def corpus():
    return set(case_paths())


def case_paths():
    """Each case's directory, by its name."""
    return {p.parent.name: p.parent for p in CASES.glob('*/*/expected.txt')}


def pass_sample(case_pass, paths):
    """The cases a sampled run of `case_pass` (`--sample`) runs: `sample`'s pick of those its ratchet names as
    passing on the target's machine, TARGET_SAMPLE_PER_SUBJECT a subject, as `test.py fast`'s linux-arm64 step picks
    from its ratchet. `paths`: `case_paths()`."""
    return sample(read_ratchet(case_pass.ratchet).on(False).passing & paths.keys(), paths, TARGET_SAMPLE_PER_SUBJECT)


def sample(names, paths, per_subject):
    """A fixed spread of the cases `names` (`paths`: each one's directory): per subject directory, up to
    `per_subject`, each picked for the most features the subject's picks so far lack per unit of cost (ties: the
    cheaper, then the first by name). A case's features are the words of its Kova sources that another of `names`
    uses too (keywords, std's names, shared types), and whether it is a development build (`dev_`) or has C; its
    cost is its sources' size plus 2000 bytes, times the programs it builds (its default tests, each `tests.txt`
    line but `check`, each `runs.txt` line), which ranks most cases as their time in the lane does (not a test that runs
    long: under qemu its run costs more than its size says). It reads the
    cases alone, no list kept by hand: the same cases give the same sample, and it follows cases as they come and go."""
    shapes = {name: case_shape(paths[name]) for name in names}
    used = {}
    for words, _ in shapes.values():
        for word in words:
            used[word] = used.get(word, 0) + 1
    subjects = {}
    for name in sorted(names):
        words, cost = shapes[name]
        subjects.setdefault(paths[name].parent.name, {})[name] = ({w for w in words if used[w] > 1}, cost)
    picked = set()
    for group in subjects.values():
        covered = set()
        for _ in range(min(per_subject, len(group))):
            best = max(group, key=lambda n: (len(group[n][0] - covered) / group[n][1], -group[n][1]))
            covered |= group.pop(best)[0]
            picked.add(best)
    return picked


def case_shape(path):
    """`sample`'s view of the case at `path`: its features and its cost."""
    words, size = set(), 0
    for source in path.rglob('*.kova'):
        text = source.read_bytes()
        size += len(text)
        words.update(WORD.findall(text))
    if path.name.startswith('dev_'):
        words.add(b'#dev')
    if next(path.rglob('*.c'), None):
        words.add(b'#c')

    def actions(name):
        lines = (path / name).read_text().splitlines() if (path / name).is_file() else []
        return [line.split()[0] for line in lines if line.strip() and not line.startswith('#')]

    builds = 1 + sum(word != 'check' for word in actions('tests.txt')) + len(actions('runs.txt'))
    return words, (size + 2000) * builds


class CutReport(Exception):
    """A report with a line that is no whole row: what wrote it stopped mid-row."""


def read_rows(report):
    rows = {}
    for number, line in enumerate(Path(report).read_text().splitlines(), 1):
        try:
            row = json.loads(line)
        except ValueError:
            row = None
        if not isinstance(row, dict) or not {'case', 'status'} <= row.keys():
            raise CutReport(f'{report} is cut off: line {number} is no whole row (`{line[:60]}`); what wrote it '
                            'stopped mid-row, as a case runner that aborts or is killed (its error is above)')
        rows[row['case']] = row
    return rows


def judge(target, rows, ratchet, existing, scope=None, excused=()):
    """The lines that fail the lane, the cases that pass beyond the ratchet's passes, and the
    names it holds of cases that no longer exist. `scope` names the cases the lane ran (default:
    every case); a passing case among them that the report lacks fails too. `excused`: cases that
    didn't run here for want of a tool (`unbuilt`), which fail nothing."""
    problems = []
    for name in sorted(ratchet.passing & existing & (existing if scope is None else set(scope))):
        row = rows.get(name)
        if row is None:
            problems.append(f'FAIL {name}: passed on {target} before, now missing from the lane\'s report')
        elif name in excused:
            continue
        elif row['status'] != 'pass':
            why = row.get('first_blocker') or row['status']
            problems.append(f'FAIL {name}: passed on {target} before, now {row["status"]}: {why}')
    problems += [f'FAIL {name}: wrong result on {target}' for name, row in sorted(rows.items())
                 if row['status'] == 'fail' and name not in ratchet.names()]
    stale = sorted(ratchet.names() - existing)
    new = sorted(name for name, row in rows.items() if row['status'] == 'pass' and name not in ratchet.passing)
    return problems, new, stale


def tally(target, rows, ratchet, sampled=None):
    """The verdict line; `sampled`: (the cases a sample ran, those it was drawn from), if a sample ran."""
    counts = {status: sum(row['status'] == status for row in rows.values())
              for status in ('pass', 'decline', 'fail', 'not-run')}
    beyond = sum(row['status'] == 'pass' and name not in ratchet.passing for name, row in rows.items())
    known = sum(row['status'] == 'fail' and name in ratchet.failing for name, row in rows.items())
    return (f'target cases: {target}: {counts["pass"]} passed ({beyond} beyond the ratchet), '
            f'{counts["decline"]} not yet, {counts["fail"]} failed ({known} known), {counts["not-run"]} not run'
            + ('' if sampled is None else f'; a sample: {sampled[0]} of the {sampled[1]} cases the ratchet names as '
                                          f'passing, {TARGET_SAMPLE_PER_SUBJECT} a subject'))


def check(target, report, *, qemu=False, record=False, new_ok=False, scope=None, sampled=False, missing=(),
          out=sys.stdout):
    """Judge the lane's `report` against the ratchet named `target` (a pass's, RATCHETS); with `record`, add its
    new passes.
    `qemu`: the report's programs ran under qemu-user, not on the target's machine (`record` needs
    it); `scope`: the cases the lane ran, if not every case; `sampled`: `scope` is the pass's sample (`pass_sample`),
    which the verdict line says; `missing`: the tools this host lacks
    (`missing_cross_c_tools`). The exit status: 1 when the lane fails."""
    assert not record or recordable(target, qemu)
    try:
        rows = read_rows(report)
    except CutReport as e:
        print(f'FAIL: {target}: {e}', file=out)
        return 1
    excused = unbuilt(rows, missing)
    for name in excused:
        rows[name] = {**rows[name], 'status': 'not-run'}
    ratchet = read_ratchet(target)
    held = ratchet.on(qemu)
    existing = corpus()
    problems, new, stale = judge(target, rows, held, existing, scope, excused)
    print(tally(target, rows, held, (len(scope), len(held.passing & existing)) if sampled else None), file=out)
    for tool in sorted(set(excused.values())):
        names = sorted(name for name, t in excused.items() if t == tool)
        print(f'not run: {len(names)} case(s) build with `{tool}`, which isn\'t on the PATH here: {", ".join(names)}',
              file=out)
    for line in problems:
        print(line, file=out)
    path = ratchet_path(target).relative_to(ROOT)
    if record:
        if new or stale:
            kept = Ratchet(ratchet.passing | set(new), {n: why for n, why in ratchet.failing.items() if n not in new},
                           {n: why for n, why in ratchet.qemu.items() if n not in new}).within(existing)
            path = ratchet_path(target)
            path.parent.mkdir(exist_ok=True)
            path.write_text(format_ratchet(target, kept))
        print(f'target ratchet: {target}: recorded {len(new)} case(s), dropped {len(stale)} removed case(s)'
              + ''.join(f'\n  + {name}' for name in new) + ''.join(f'\n  - {name}' for name in stale), file=out)
        return int(bool(problems))
    if new:
        verb = 'note' if new_ok else 'FAIL'
        native = '' if qemu or target not in TARGETS else (
            ', or as `qemu NAME: why` by hand those that don\'t pass under qemu-user')
        print(f'{verb}: {len(new)} case(s) pass on {target} that {path} doesn\'t name as passing: '
              f'{", ".join(new)}; record them: {record_command(target, new)}{native}', file=out)
    # A target with no lane under qemu-user records only on its machine, which `fast` doesn't reach: a case removed
    # or renamed there is noted, not failed (it can't hide a regression), until its lane records or `drop-removed` runs.
    stale_ok = new_ok and target not in TARGETS
    if stale:
        print(f'{"note" if stale_ok else "FAIL"}: {path} names case(s) that no longer exist: {", ".join(stale)}; '
              f'drop them: {DROP_COMMAND}', file=out)
    return int(bool(problems or (stale and not stale_ok) or (new and not new_ok)))


# Which names are stale is a fact of the tree, not of a run: no lane, and no filter that would have to select a case
# that is gone.
DROP_COMMAND = 'python3 tools/target_cases.py drop-removed'


def drop_removed(out=None):
    """Take the names of cases that no longer exist out of every ratchet, saying which."""
    existing = corpus()
    dropped = False
    for target in RATCHETS:
        ratchet = read_ratchet(target)
        if stale := sorted(ratchet.names() - existing):
            ratchet_path(target).write_text(format_ratchet(target, ratchet.within(existing)))
            print(f'target ratchet: {target}: dropped {len(stale)} removed case(s)'
                  + ''.join(f'\n  - {name}' for name in stale), file=out)
            dropped = True
    if not dropped:
        print('target ratchet: no ratchet names a removed case', file=out)
    return 0


# The lanes on a target's own machine, through remote_run.py.

@dataclass(frozen=True)
class Remote:
    target: str
    host: str  # remote_run.py's --host


REMOTE_LANES = {
    'linux-arm64': Remote('linux-arm64', 'linux-arm64'),
    'linux-arm64-16k': Remote('linux-arm64', 'linux-arm64-16k'),
    'macos-arm64': Remote('macos-arm64', 'macos'),
}


@dataclass(frozen=True)
class Pass:
    """A pass of a target's lane over the cases: the case runner's flags (beside `--report`) and, for a pass beside
    the target's first, what follows the target in its ratchet's name (tests/targets/RATCHET.txt, named in its
    verdict line) and its report's stem, and what it runs, as its ratchet's header says."""
    target: str
    flags: tuple
    suffix: str = ''
    what: str = ''

    @property
    def ratchet(self):
        return self.target + self.suffix

    @property
    def part(self):
        """Its name among the parts of the lane native times."""
        return 'cases' + self.suffix

    def report(self, first):
        """Its report, beside `first`, the first pass's."""
        first = Path(first)
        return first.with_name(first.stem + self.suffix + first.suffix)


@dataclass(frozen=True)
class Native:
    """What a target's lane runs on its machine: its passes over the cases, in order, the native probes known to
    fail there, each with why, whether it runs the compiler's package tests, whether it compares builds after an edit
    with fresh ones (tools/incremental), the TLS suites (tools/tls_suites) it runs when asked."""
    passes: tuple
    share: float  # of the machine's CPUs, for the cases at once
    known_probe_failures: dict = field(default_factory=dict)
    units: bool = False
    pairs: bool = False
    tls: tuple = ()
    tls_env: dict = field(default_factory=dict)  # beside the user's, for the suites' reference tools
    tls_path: tuple = ()  # put first on the PATH, for the same


# Native probes known to fail on a target's machine, each with why, written by hand: the lane runs them and shows
# their failure, which doesn't fail it; any other failing probe does. One that passes is noted, to be taken out.
MACOS_PROBE_FAILURES = {
}
NATIVE = {
    # Linux on arm64 runs no program in memory yet: its programs and tests are written executables.
    'linux-arm64': Native((Pass('linux-arm64', ('--mode=written-static', '--target=linux-arm64')),), share=1,
                          pairs=True),
    # On macOS the ordinary pass is kova's own route there: `run` and `test` in memory, `build` through Apple's
    # linker; the written pass builds every program and test with kova's own Mach-O linker and runs it; the
    # checking-heap pass runs the ordinary one's programs and tests under the checking heap, every case where
    # x86-64 Linux's lane takes a few. Half the Mac's CPUs: it runs the VM, and other runs, beside.
    'macos-arm64': Native((Pass('macos-arm64', ('--mode=ordinary',)),
                           Pass('macos-arm64', ('--mode=written-static', '--target=macos-arm64'), '-written',
                                "written executables, linked by kova's own Mach-O linker"),
                           Pass('macos-arm64', ('--mode=checked-heap',), '-checked-heap',
                                'under the checking heap')),
                          share=0.5, known_probe_failures=MACOS_PROBE_FAILURES,
                          units=True, tls=('wycheproof', 'x509', 'limbo', 'openssl', 'bogo', 'fuzz'),
                          # The suites judge std against Go's crypto/x509 and OpenSSL, whose answers differ between
                          # versions: their expected files are Go 1.26.10's and OpenSSL 3.5's, as the x86-64 host
                          # runs, and the Mac's own are newer (Go 1.27 refuses a malformed email constraint 1.26
                          # takes; OpenSSL 4 words its alerts otherwise). Go fetches the toolchain named once;
                          # OpenSSL 3 is Homebrew's openssl@3.
                          tls_env={'GOTOOLCHAIN': 'go1.26.10'}, tls_path=('/opt/homebrew/opt/openssl@3/bin',)),
}
# Each pass of every lane, by its ratchet's name.
RATCHETS = {p.ratchet: p for native in NATIVE.values() for p in native.passes}
# A page's modules run in node wherever they were built: this target has no machine, and no lane on one.
RATCHETS['browser-wasm'] = Pass('browser-wasm', ('--mode=written-static', '--target=browser-wasm'))
# tools/windows_cases.py's, which runs the programs on another machine than it judges them on.
for target in ('windows-x86_64', 'windows-arm64'):
    RATCHETS[target] = Pass(target, ('--mode=written-static', f'--target={target}'))


def run_native(target, jobs=None, tls=False, selected=None, sampled=False, candidate=None):
    """On the target's machine, in its checkout, after remote_run.py built the development compiler: run the lane,
    print the host, the case rows and the verdict of each other part. The exit status: 0 when every part but the
    cases passed (the ratchet judges those, on the other side). `selected`: --filter's `split_filter`, if any;
    `sampled`: each pass runs its sample (`pass_sample`) alone, the rest whole. `candidate`: the installed `kova` to
    test, with its `kova-threads`, instead of kova-out/compiler's."""
    native = NATIVE[target]
    case_words, probe_words, _ = selected or ((), (), None)
    filtered = selected is not None
    machine = os.uname()
    print(f'target host: {machine.nodename}, {machine.sysname} {machine.release} {machine.machine}, '
          f'{os.sysconf("SC_PAGE_SIZE")}-byte pages', flush=True)

    @contextmanager
    def part(name):
        """Time a part of the lane: its wall and its commands' CPU, printed as it ends, so that a run cut short
        shows which parts finished and what each cost."""
        wall, cpu = time.monotonic(), children_cpu()
        yield
        print(f'{TIMES}{target}: {name}: {time.monotonic() - wall:.0f} s wall, {children_cpu() - cpu:.0f} s CPU',
              flush=True)

    with tempfile.TemporaryDirectory(prefix='kova-target-') as scratch:
        binary = Path(candidate or DEV_COMPILER)
        if not binary.is_file():
            print(f'FAIL: no compiler to test at {binary}: build it with `python3 tools/dev_compiler.py`')
            return 1
        kova = str(binary)
        roles = ('candidate', 'candidate-threaded') if candidate else ('target', 'target')
        identities = {path: compiler(path, role)
                      for path, role in zip((binary, binary.with_name('kova-threads')), roles)}
        for _, line in identities.values():
            print(line, flush=True)
        # The Linux runner and probe children need a delegated cgroup v2 subtree.
        scope = DELEGATED
        jobs = jobs or max(1, int((os.cpu_count() or 1) * native.share))
        ok = True
        if filtered:
            print(f'target filter: {target}: cases {",".join(case_words) or "none"}; probes '
                  f'{",".join(probe_words) or "none"}; difftest and package tests not run', flush=True)
        case_filter = [f'--filter={",".join(case_words)}'] if filtered else []
        paths = case_paths() if sampled else {}
        passes = native.passes if case_words or not filtered else ()
        cases = Path(scratch) / 'cases'
        if passes:
            # Outside the checkout, whose root is a package: a case with no manifest of its own would find that one.
            staged = case_paths()
            stage_cases(staged, cases, sorted(staged))
        for case_pass in passes:
            # Its rows go out before its time, the line `remote` judges the pass on.
            with part(case_pass.part):
                report = case_pass.report(Path(scratch) / 'report.jsonl')
                if sampled:  # exactly the sample's cases, each by its whole name
                    case_filter = ['--filter=' + ','.join(f'={name}' for name in sorted(pass_sample(case_pass, paths)))]
                ran = subprocess.run([*scope, sys.executable, '-B', str(ROOT / 'tools/gate/check_cases.py'), kova, str(cases), *case_pass.flags,
                                      *case_filter, f'--jobs={jobs}', f'--report={report}'], cwd=ROOT)
                if not report.is_file():
                    return ran.returncode or 1
                text = report.read_text()
                # A report that ends mid-row is from a runner that stopped before it finished, even with the exit status of a run whose cases failed. None of it is
                # judged.
                if text and not text.endswith('\n'):
                    print(f'target cases: {case_pass.ratchet}: FAIL: the case runner stopped mid-report (exit '
                          f'{ran.returncode}; its error is above): its last row is cut off', flush=True)
                    ok = False
                    continue
                for line in text.splitlines():
                    print(f'{ROW}{case_pass.ratchet} {line}')
                # A case that failed (exit 1) or declined (exit 125) is the ratchet's to judge; anything else is the
                # runner's.
                ok &= ran.returncode in (0, 1, 125)
        if probe_words or not filtered:
            with part('probes'):
                ok &= native_probes(target, native, scope, kova, Path(scratch), probe_words)
        if not filtered:
            with part('difftest'):
                ok &= subprocess.run([sys.executable, str(ROOT / 'tools/difftest.py'), kova,
                                      f'--seeds={DIFFTEST_SEEDS}', f'--output={Path(scratch) / "difftest"}'],
                                     cwd=ROOT).returncode == 0
        if native.units and not filtered:
            with part('units'):
                ok &= native_units(target, binary)
        pairs = [*(build_pairs(ROOT) if native.pairs else ()), *reuse_lanes()]
        if pairs and not filtered:
            with part('pairs'):
                ok &= native_pairs(target, binary, pairs)
        if tls:
            with part('tls-suites'):
                ok &= native_tls(target, native, kova)
        verify_compilers(identities)
    return int(not ok)


def children_cpu():
    """The CPU seconds, user and system, of this process's ended children and what they waited for."""
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


# A command's own scope: on Linux a cgroup v2 subtree the user manager delegates, which the case runner needs for its
# per-case limits; none on macOS, which has no cgroups.
DELEGATED = (['systemd-run', '--user', '--scope', '--quiet', '-p', 'Delegate=yes'] if platform.system() == 'Linux'
             else [])


def in_place_lane(target, page_size):
    """The target lane a machine of `target` with pages of `page_size` bytes runs in place, being that lane's machine:
    the lane's target, and for a lane named for a kernel page size (remote_run.py's PAGE_SIZES) that page size too."""
    return next((lane for lane, remote in REMOTE_LANES.items()
                 if remote.target == target and PAGE_SIZES.get(remote.host, page_size) == page_size), None)


# This machine's, if any (none on x86-64 Linux).
IN_PLACE_LANE = in_place_lane(host_target(), os.sysconf('SC_PAGE_SIZE'))


def native_probes(target, native, scope, kova, scratch, words=None):
    """Run every native probe but those the runner skips on this machine by their headers (`# x86-64-only`, and on
    macOS `# linux-only`), or those whose name starts with one of `words`; print the verdict; whether it passes."""
    timings = scratch / 'probes.tsv'
    runner = load_probe_runner()
    by_design = {p.name for p in runner.platform_skips(runner.discover(PROBES, None, listing=True))}
    ran = subprocess.run([*scope, sys.executable, str(ROOT / 'tests/probes/run.py'), kova,
                          f'--jobs={CASE_JOBS}', f'--timings={timings}', *([f'--filter={",".join(words)}'] if words else [])],
                         cwd=ROOT, env=dict(os.environ, KOVA_PROBE_RELEASE=kova))
    if not timings.is_file():
        print(f'target probes: {target}: FAIL: the probe runner wrote no timings (exit {ran.returncode})')
        return False
    status = dict(line.split('\t')[:2] for line in timings.read_text().splitlines()[1:])
    failed = sorted(name for name, s in status.items() if s == 'failed')
    known = [name for name in failed if name in native.known_probe_failures]
    skips = [name for name, s in status.items() if s == 'skipped']
    # Every tool a probe the lane runs needs is on the target's machine: one skipped for a missing tool is a fault
    # of its setup.
    missing = sorted(name for name in skips if name not in by_design)
    print(f'target probes: {target}: {sum(s == "passed" for s in status.values())} passed, {len(failed)} failed '
          f'({len(known)} known), {len(skips) - len(missing)} skipped by their headers, '
          f'{len(missing)} skipped for a missing tool; paired-c-abi: {status.get("paired-c-abi", "not run")}')
    for name in failed:
        why = native.known_probe_failures.get(name)
        print(f'known failure: probe {name}: {why}' if why else f'FAIL probe {name} (its log is above)')
    for name in missing:
        print(f'FAIL probe {name}: skipped for a missing tool (see its line above)')
    for name in sorted(n for n in native.known_probe_failures if status.get(n) == 'passed'):
        print(f'note: probe {name} passes: take it out of its known failures in tools/target_cases.py')
    return ran.returncode in (0, 1) and len(failed) == len(known) and not missing


def native_units(target, kova):
    """The Kova compiler's own package tests on the target's machine, the macOS ones (its SDK lookup) among them: every
    test its files declare is listed, runs and passes."""
    import compiler_package
    import cread
    from verdicts import package_results, unit_selection
    import verify_switch
    # A copy, since a development build can rewrite its sources, but inside the checkout: the tests of std's sources
    # and the guides look for them in the directories above the package.
    package = ROOT / 'kova-out/package-tests/compiler'
    shutil.rmtree(package.parent, ignore_errors=True)
    compiler_package.copy(ROOT, package)
    prefix = kova.with_name('kova-runtime').resolve(strict=True).parents[1]
    env = cread.tool_env(os.environ | verify_switch.runtime(ROOT, prefix) | cread.compiler_env(ROOT, target, env=os.environ))
    listed = subprocess.run([kova, 'test', '--list', package], cwd=ROOT, env=env, stdout=subprocess.PIPE, text=True)
    rows = listed.stdout.splitlines()
    files = sorted(str(p.relative_to(ROOT)) for p in (ROOT / 'src').rglob('*.test.kova'))
    failures = [f'exit {listed.returncode}: kova test --list'] if listed.returncode else unit_selection(ROOT, rows, files)
    if not failures:
        ran = subprocess.run([kova, 'test', '--no-cache', package], cwd=ROOT, env=env, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, errors='replace')
        failures = package_results(rows, ran.stdout.splitlines())
        if ran.returncode or failures:  # the passing tests' lines say nothing more
            print(ran.stdout, end='', flush=True)
            failures.insert(0, f'exit {ran.returncode}: kova test')
    print(f'target units: {target}: ' + (f'FAIL: {"; ".join(failures)}' if failures else 'passed'), flush=True)
    return not failures


def native_pairs(target, kova, pairs):
    """Builds after an edit against fresh ones, and reuse of an unchanged executable, which the Linux linker's own
    system calls decide: they differ between processors."""
    failed = []
    for label, script, args, env, verdict in pairs:
        ran = subprocess.run([sys.executable, '-B', str(script), kova, *args], cwd=ROOT, env=os.environ | env,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
        if ran.returncode or verdict not in ran.stdout.splitlines():
            print(ran.stdout, end='', flush=True)
            failed.append(f'{label}: exit {ran.returncode}')
    print(f'target pairs: {target}: ' + (f'FAIL: {"; ".join(failed)}' if failed else 'passed'), flush=True)
    return not failed


def build_pairs(root):
    """Each comparison: its label, script, what follows the compiler in its arguments, environment beside the caller's,
    and the line it prints when it passes."""
    pairs = ROOT / 'tools/incremental'
    source = {'KOVA_SELFHOST_STD_SOURCE': str(root / 'lib/std')}
    return (('programs', pairs / 'program_pairs.py', (), {}, 'program pairs: installed std passed'),
            ('programs-live', pairs / 'program_pairs.py', (), source, 'program pairs: live std passed'))


REUSE = ROOT / 'tools/incremental/reuse.py'
REUSE_QUICK = ('written', 'questions', 'programs=4', 'wire=3', 'planted=18', 'aimed=18', 'varied=8', '--seed=1')


def reuse_lanes(*, long=False):
    """The comparisons of what reuses a store with clean commands, as `build_pairs` gives them: what `fast` runs, or the
    long modes. None while no command reuses."""
    sys.path.append(str(REUSE.parent))
    import reuse
    if not reuse.USED_BY:
        return []
    modes = [(mode,) for mode in ('programs=150', 'random=180', 'planted=180', 'aimed=180', 'deep=150', 'commits=3', 'cases', 'arriving', 'varied=9999', 'pairs=150', 'built=30', 'named=30', 'code=15', 'shared=15', 'itself')] if long else [REUSE_QUICK]
    return [('reuse-' + args[0].partition('=')[0], REUSE, args, {}, 'reuse: passed') for args in modes]


ORDERS = ROOT / 'tools/incremental/orders.py'
ORDERS_QUICK = ('written', 'programs=4', '--seed=1')
RECORD_COST = ROOT / 'tools/incremental/record_cost.py'
TEST_PASSES = ROOT / 'tools/incremental/test_passes.py'


def order_lanes():
    """The long comparisons of what the units of a program read when they are made in another order, as `build_pairs` gives
    them."""
    return [('orders-' + mode.partition('=')[0], ORDERS, (mode,), {}, 'orders: passed')
            for mode in ('programs=150', 'packages', 'cases')]


def native_tls(target, native, kova):
    """The TLS suites that run on the target's machine, each printing its own verdict line."""
    failed = []
    env = dict(os.environ, **native.tls_env, PATH=os.pathsep.join([*native.tls_path, os.environ['PATH']]))
    for suite in native.tls:
        script = 'x509_diff' if suite == 'x509' else suite
        print(f'== tls-suites: {suite} ==', flush=True)
        if subprocess.run(['bash', str(ROOT / f'tools/tls_suites/{script}.sh'), kova], cwd=ROOT, env=env).returncode:
            failed.append(suite)
    print(f'target tls-suites: {target}: {len(native.tls) - len(failed)} passed, {len(failed)} failed'
          + ''.join(f'; FAIL {suite}' for suite in failed), flush=True)
    return not failed


def remote(lane, report, *, tls=False, record=False, first=False, selected=None, sampled=False, candidate=None):
    """Run the lane on the target's machine on HEAD's commit; write its rows to `report` and check them (with
    `record`, for a target with no lane under qemu-user, add its new passes). `selected`: --filter's `split_filter`,
    if any; `sampled`: each pass over its sample (`pass_sample`), judged on those cases alone;
    `candidate`: the installed `kova` to test, in place."""
    remote = REMOTE_LANES[lane]
    case_words, probe_words, scope = selected or ((), (), None)
    words = list(dict.fromkeys([*case_words, *probe_words]))
    native = ['tools/target_cases.py', 'native', remote.target, *(['--tls'] if tls else []),
              *([f'--filter={",".join(words)}'] if words else []), *(['--sample'] if sampled else []),
              *(['--kova', str(candidate)] if candidate else [])]
    # In place, use all the machine's CPUs (through remote_run.py, the shared Mac's `share`).
    command = ([sys.executable, *native, f'--jobs={os.cpu_count() or 1}'] if lane == IN_PLACE_LANE else
               [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', remote.host, '--at', 'HEAD',
                *(['--first'] if first else []), '--', 'python3', *native])
    passes = NATIVE[remote.target].passes if case_words or not selected else ()
    rows = {p.ratchet: [] for p in passes}
    paths = case_paths() if sampled else {}
    # The cases each pass runs: the same sample `native` picks from the same commit.
    scopes = {p.ratchet: pass_sample(p, paths) if sampled else scope for p in passes}
    judged = {}  # ratchet → its exit status

    def judge_pass(case_pass, rc=None):
        if not rows[case_pass.ratchet]:
            print(f'FAIL: the lane on {lane} wrote no case rows for {case_pass.ratchet}'
                  + ('' if rc is None else f' (exit {rc})'), flush=True)
            judged[case_pass.ratchet] = 1
            return
        path = case_pass.report(report)
        path.write_text(''.join(row + '\n' for row in rows[case_pass.ratchet]))
        judged[case_pass.ratchet] = check(case_pass.ratchet, path, record=record, new_ok=not record,
                                          scope=scopes[case_pass.ratchet], sampled=sampled)
        sys.stdout.flush()

    # Each line as it comes, so that a run cut short shows how far it got: a pass is judged as soon as its time
    # follows its rows.
    hosts = []

    def take(line):
        ratchet, _, row = line[len(ROW):].partition(' ') if line.startswith(ROW) else ('', '', '')
        if ratchet in rows:
            rows[ratchet].append(row)
            return
        print(line, flush=True)
        if line.startswith('target host: '):
            hosts.append(line)
        ended = next((p for p in passes if line.startswith(f'{TIMES}{remote.target}: {p.part}: ')), None)
        if ended and ended.ratchet not in judged:
            judge_pass(ended)

    rc = run_streamed(command, take)
    if rc == NOT_RUN and lane != IN_PLACE_LANE:  # in place, nothing is out of reach: a failure
        print(f'target cases: {lane}: not run (the Mac or its VM is out of reach; see remote_run above)')
        return NOT_RUN
    # The receipt's host line says the VM booted the kernel the lane is named for.
    if remote.host in PAGE_SIZES:
        pages = f', {PAGE_SIZES[remote.host]}-byte pages'
        if not any(line.endswith(pages) for line in hosts):
            print(f'FAIL: the lane on {lane} ran on no kernel with {PAGE_SIZES[remote.host]}-byte pages '
                  '(see `target host:` above)')
            return 1
    for case_pass in passes:
        if case_pass.ratchet not in judged:
            judge_pass(case_pass, rc)
    return int(any(judged.values()) or rc != 0)


def run_streamed(command, take):
    """Run `command` in the checkout, handing each line of its output to `take` as it comes; its exit status."""
    with subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, text=True, errors='replace') as proc:
        for line in proc.stdout:
            take(line.rstrip('\n'))
    return proc.returncode


def filter_words(text):
    words = [w for w in text.split(',') if w]
    if not words:
        raise argparse.ArgumentTypeError('expected comma-separated words')
    return words


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    c = sub.add_parser('check', help="judge a target lane's report against the ratchet")
    c.add_argument('target', metavar='RATCHET', choices=RATCHETS)
    c.add_argument('report')
    c.add_argument('--qemu', action='store_true', help="the report's programs ran under qemu-user")
    c.add_argument('--record', action='store_true', help='add cases that pass beyond the ratchet')
    c.add_argument('--new-ok', action='store_true', help='report cases beyond the ratchet without failing')
    r = sub.add_parser('remote', help="run the lane on the target's machine")
    r.add_argument('lane', choices=REMOTE_LANES)
    r.add_argument('report')
    r.add_argument('--tls', action='store_true', help='run the TLS suites too, where the target has them')
    r.add_argument('--record', action='store_true', help='add cases that pass beyond the ratchet (a target with no '
                                                         'lane under qemu-user)')
    r.add_argument('--filter', type=filter_words, metavar='A,B', help='the cases and probes to run: ' + FILTER_HELP)
    r.add_argument('--first', action='store_true', help="queue on the Mac ahead of runs without it (the committed "
                                                        "tiers' lanes)")
    sub.add_parser('drop-removed', help='take the names of cases that no longer exist out of every ratchet')
    n = sub.add_parser('native', help="the lane's side on the target's machine")
    n.add_argument('target', choices=NATIVE)
    n.add_argument('--filter', type=filter_words, metavar='A,B')
    n.add_argument('--jobs', type=int, help="cases at once (default: the target's share of the CPUs)")
    n.add_argument('--tls', action='store_true')
    for command in (r, n):
        command.add_argument('--kova', type=Path, help="test this installed compiler, on the target's own machine, "
                                                       'instead of kova-out/compiler\'s')
        command.add_argument('--sample', action='store_true', help='each pass over a fixed sample of its passing '
                                                                   f'cases, {TARGET_SAMPLE_PER_SUBJECT} a subject; '
                                                                   'the rest whole')
    args = p.parse_args(argv)
    if args.command == 'drop-removed':
        return drop_removed()
    if args.command != 'check' and args.sample and args.filter:
        p.error('--sample and --filter: one or the other')
    if args.command != 'native' and args.record and not recordable(RATCHETS[args.target].target if args.command == 'check'
                                                                    else REMOTE_LANES[args.lane].target,
                                                                    args.__dict__.get('qemu')):
        p.error('a target with a lane under qemu-user records there (`--qemu`), where a pass holds on both runners; '
                'one that holds only on its machine is a `qemu NAME: why` line')
    if args.command == 'check':
        return check(args.target, args.report, qemu=args.qemu, record=args.record, new_ok=args.new_ok)
    if not args.filter and not main_checkout():
        p.error(REFUSED)
    try:
        selected = split_filter(args.filter) if args.filter else None
    except ValueError as e:
        p.error(str(e))
    if args.command == 'remote':
        if args.kova and args.lane != IN_PLACE_LANE:
            p.error("--kova: only on the lane's own machine")
        return remote(args.lane, args.report, tls=args.tls, record=args.record, first=args.first, selected=selected,
                      sampled=args.sample, candidate=args.kova)
    if not args.kova and DEV_COMPILER.is_file():
        # Name the install to every check, as the gate does with `--kova`: a check that runs a copy of `kova` then
        # finds the original's runtime and std, whose files this install pins by identity.
        import verify_switch
        os.environ.update(verify_switch.runtime(ROOT, DEV_COMPILER.with_name('kova-runtime').resolve(strict=True).parents[1]))
    return run_native(args.target, args.jobs, args.tls, selected, args.sample, args.kova)


if __name__ == '__main__':
    sys.exit(main())
