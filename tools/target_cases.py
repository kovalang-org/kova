#!/usr/bin/env python3
"""Run and judge cases on other targets.

  tools/target_cases.py check PASS REPORT [--qemu]
  tools/target_cases.py remote LANE REPORT [--filter=A,B | --sample] [--tls] [--first]
  tools/target_cases.py native TARGET [--filter=A,B | --sample] [--jobs N] [--tls]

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

Each pass requires every runnable case to pass unless tests/targets/PASS.txt says otherwise.
`fail NAME: why` expects failure; `either NAME: why` accepts a pass or failure; `qemu NAME: why`
requires a native pass but a failure or refusal under qemu-user. `decline CAUSE` admits a compiler
refusal for that reason. Every selected case needs a report row, even when it has nothing to run.

`remote` runs LANE (REMOTE_LANES) on its target's machine through remote_run.py, the arm64 Linux
VM (`linux-arm64`, `linux-arm64-16k`) or the Mac (`macos-arm64`), on HEAD's commit, writes each
pass's rows to its report (the first to REPORT, each other to REPORT's name with its suffix after
its stem, as `-written`) and checks them apart; `--first` queues it on the Mac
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
the cases with the Python runner, tools/gate/check_cases.py (on Linux in a delegated cgroup scope) and prints the rows, each after its pass name; then the native probes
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
selected cases, the probes only the selected probes, and difftest and the package tests don't run. A filtered run on the Mac holds its lock for the build and the selected work alone, about a minute for one case, where the whole
lane holds it about ten. The whole lane (no `--filter`) runs only from the repository's main
checkout or the checkout a `test.py` main or full run made of its commit (RUN_CHECKOUT), as `test.py`'s main and
full do: from another linked worktree, `remote` and `native` refuse to run without `--filter`.

`--sample` runs each pass over a fixed sample of runnable cases (`pass_sample`), three a subject,
and the rest of the lane whole. `main` runs the macOS lane this way; `full` runs it whole.
"""

import argparse
from collections import Counter
from contextlib import contextmanager
from dataclasses import dataclass, field
import importlib.util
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
import chunks  # noqa: E402
from chunks import CASE_JOBS, FILTER_FORMS, case_filter, select, stage_cases  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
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
# its linux-arm64 step after a change to code generation or std (an arm64 build and its run under
# qemu, about 0.85 CPU-s a case: 3 a subject cost 46 CPU-s, 5 cost 79). `--sample` takes as many from each pass: `main`'s macOS lane.
CHECK_SAMPLE_PER_SUBJECT = 5
TARGET_SAMPLE_PER_SUBJECT = 3
WORD = re.compile(rb'[A-Za-z_][A-Za-z0-9_]*')


def run_env(target):
    """The variables under which `kova` builds for `target` and runs what it made by TARGETS's command, or None where
    that command's program isn't on the PATH."""
    program, *words = TARGETS[target].split()
    if shutil.which(program) is None:
        return None
    env = {RUNNER: ' '.join([node() if program == 'node' else program, *words])}
    if target == 'browser-wasm':
        env['KOVA_INTERNAL_VERIFY_LOWERED'] = '1'
    return env


def node():
    """The executable behind `node` on the PATH, which may be a version manager's: that one starts the real `node`, and
    gives another exit status for one that a signal ended."""
    return subprocess.check_output(['node', '-p', 'process.execPath'], text=True).strip()


@dataclass
class Exceptions:
    failing: dict = field(default_factory=dict)
    either: dict = field(default_factory=dict)
    qemu: dict = field(default_factory=dict)
    declines: set = field(default_factory=set)
    refused: dict = field(default_factory=dict)

    def names(self):
        return self.failing.keys() | self.either.keys() | self.qemu.keys() | self.refused.keys()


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


def blockers(row):
    return row.get('blockers') or [row.get('first_blocker') or '']


# C library headers used by cases and supplied by Emscripten, not by Kova's C reader.
# A new name fails closed: check it with the SDK before adding it here.
BROWSER_LIBC = {
    'ctype.h', 'dirent.h', 'errno.h', 'fcntl.h', 'math.h', 'netinet/in.h', 'poll.h', 'pthread.h', 'signal.h',
    'spawn.h', 'stdio.h', 'stdlib.h', 'string.h', 'sys/epoll.h', 'sys/file.h', 'sys/socket.h', 'sys/stat.h',
    'sys/sysmacros.h', 'sys/wait.h', 'time.h', 'unistd.h',
}


def needs_tool(reason, tool):
    if tool == 'emcc' and (header := re.fullmatch(r"error\[c-header\]: '(.+)' not found", reason)):
        return header[1] in BROWSER_LIBC
    return reason.startswith('error[not-supported]: ') and f'no `{tool}` on the PATH' in reason


def classify_unbuilt(rows, missing, exceptions):
    """A missing tool must explain every refusal except those already allowed for the case.
    A test can need the SDK while the program in the same package simply needs files."""
    if not missing:
        return {}
    found = {}
    for name, row in rows.items():
        if row['status'] != 'decline':
            continue
        reasons = set(map(cause, blockers(row)))
        allowed = exceptions.declines if 'emcc' in missing and name not in exceptions.names() else set()
        reasons -= allowed
        for tool in missing:
            if reasons and all(needs_tool(reason, tool) for reason in reasons):
                # Ordinary declines use the first error of each build. A missing SDK must not mask a later one.
                later = (why for why in row.get('later_errors', ()) if cause(why) not in allowed)
                if error := next((why for why in later if not needs_tool(cause(why), tool)), None):
                    row.update(status='fail', failure=error)
                else:
                    row['status'] = 'not-run'
                    found[name] = tool
                break
    return found


def partial(target):
    """Whether the documentation checks allow target refusals."""
    return target in TARGETS


def parse_exceptions(text):
    exceptions = Exceptions()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        word, _, rest = line.partition(' ')
        if word == 'decline' and rest.strip():
            exceptions.declines.add(rest.strip())
            continue
        kind = {'fail': exceptions.failing, 'either': exceptions.either, 'qemu': exceptions.qemu,
                'refuse': exceptions.refused}.get(word)
        name, _, why = rest.partition(':')
        name = name.strip()
        if kind is None or not name or not why.strip():
            raise ValueError(f'`{line}`: expected fail/either/qemu NAME: why or decline CAUSE')
        for case in name.split() if word == 'refuse' else [name]:
            if case in exceptions.names():
                raise ValueError(f'{case} is named twice')
            kind[case] = why.strip()
    return exceptions


def read_exceptions(target, root=None):
    folder = (root or ROOT) / 'tests/targets'
    files = [folder / f'{target}.txt']
    if target.startswith('android-'):
        files.append(folder / 'android.txt')
    return parse_exceptions('\n'.join(path.read_text() for path in files if path.is_file()))


def case_paths():
    """Each case's directory, by its name."""
    return chunks.case_paths(ROOT)


def runnable(case_pass, case, qemu=False):
    """Decide from the fixture, not the runner's outcome. Only target exclusions excuse a missing prerequisite."""
    import case_files
    import case_snapshot
    import written_cases
    target = case_pass.target
    if any(case_files.target_skip(line, target) for line in case_files.needs(case) if line.startswith('targets:')):
        return False
    if '--mode=ordinary' in case_pass.flags:
        return True
    if '--mode=checked-heap' in case_pass.flags:
        return case_snapshot.executable(case)
    return written_cases.runnable(case, target, native=target in NATIVE and not qemu)


def pass_sample(case_pass, paths, *, qemu=False):
    """The same selection on both sides of a remote run, independent of past results."""
    exceptions = read_exceptions(case_pass.name)
    candidates = paths.keys() - exceptions.failing.keys() - exceptions.either.keys()
    if qemu:
        candidates -= exceptions.qemu.keys()
    names = {n for n in candidates if runnable(case_pass, paths[n], qemu)}
    return sample(names, paths, case_pass.per_subject)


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


def cause(why):
    """Drop the source location and, for a missing facility, the particular caller of it."""
    diagnostic = re.sub(r'^[^:\n]+:\d+:\d+: (?=error\[)', '', why)
    diagnostic = re.sub(r'`--target=android-(?:arm64|x86_64)`', '`--target=android`', diagnostic)
    return re.sub(r"^error\[target-lacks\]: .* isn't available on `(?:browser-wasm|android-arm64|android-x86_64|ios-arm64)`: ", '', diagnostic)


def judge(target, rows, exceptions, expected, *, skipped=(), qemu=False):
    problems = []
    if not expected:
        problems.append(f'FAIL: no cases selected for {target}')
    for name in sorted(expected - rows.keys()):
        problems.append(f'FAIL {name}: missing from the lane report')
    for name in sorted(rows.keys() - expected):
        problems.append(f'FAIL {name}: unexpected case in the lane report')
    named = exceptions.names()
    for name, row in sorted(rows.items()):
        status = row['status']
        emulated = qemu and name in exceptions.qemu
        if name in skipped:
            if status != 'not-run':
                problems.append(f'FAIL {name}: expected not-run, got {status}')
        elif status == 'pass':
            if name in exceptions.failing or name in exceptions.refused or emulated:
                problems.append(f'FAIL {name}: passes on {target}; delete its exception line')
        elif (error := row.get('written_static', {}).get('build_error')) and error != exceptions.failing.get(name):
            problems.append(f'FAIL {name}: unexpected build error: {error}')
        elif status == 'fail' and target == 'ios-arm64' and name in exceptions.failing:
            lane = row.get('written_static', {})
            reason = lane.get('build_error') or lane.get('mismatch')
            if reason != exceptions.failing[name] or lane['actions']['failed'] != 1 or row.get('blockers'):
                problems.append(f'FAIL {name}: expected only {exceptions.failing[name]}, got {reason}')
        elif status == 'fail' and (name in exceptions.failing or name in exceptions.either or emulated):
            continue
        elif status == 'fail' and 'failure' in row:
            problems.append(f"FAIL {name}: {row['failure']}")
        elif status == 'decline' and name in exceptions.refused:
            reasons = set(map(cause, blockers(row)))
            if reasons != {exceptions.refused[name]}:
                problems.append(f'FAIL {name}: unexpected decline: {sorted(reasons)}')
        elif status == 'decline':
            # On a native target only its qemu exceptions may decline, and only under emulation.
            eligible = emulated if PASSES[target].target in NATIVE else name not in named
            for reason in sorted(set(map(cause, blockers(row)))):
                if not eligible or reason not in exceptions.declines:
                    problems.append(f'FAIL {name}: decline {reason or "without a reason"}')
        else:
            problems.append(f'FAIL {name}: expected a pass on {target}, got {status}')
    return problems


def tally(target, rows, exceptions, sampled=False, *, qemu=False):
    counts = Counter(row['status'] for row in rows.values())
    allowed = exceptions.failing.keys() | exceptions.either.keys()
    if qemu:
        allowed.update(exceptions.qemu)
    known = sum(row['status'] == 'fail' and name in allowed for name, row in rows.items())
    return (f'target cases: {target}: {counts["pass"]} passed, {counts["decline"]} declined, '
            f'{known} excepted, {counts["fail"] - known} failed, {counts["not-run"]} not run'
            + (f'; a sample: {len(rows)} cases, {PASSES[target].per_subject} a subject' if sampled else ''))


def check(target, report, *, qemu=False, scope=None, sampled=False, missing=(), out=sys.stdout):
    paths = case_paths()
    expected = set(paths if scope is None else scope)
    try:
        rows = chunks.case_rows(Path(report), expected)
    except (OSError, ValueError) as e:
        print(f'FAIL: {target}: {e}', file=out)
        return 1
    exceptions = read_exceptions(target)
    excused = classify_unbuilt(rows, missing, exceptions)
    skipped = {n for n in expected & paths.keys() if not runnable(PASSES[target], paths[n], qemu)}
    problems = judge(target, rows, exceptions, expected, skipped=skipped | excused.keys(), qemu=qemu)
    if target == 'browser-wasm' and (sampled or scope is None):
        counts = Counter(row['status'] for row in rows.values())
        if counts['pass'] <= counts['decline']:
            problems.append('FAIL: browser-wasm must pass more cases than it declines')
    for name in sorted(expected - paths.keys()):
        problems.append(f'FAIL {name}: not in the case list')
    for name in sorted(exceptions.names() & skipped):
        problems.append(f'FAIL {name}: nothing to run on {target}; delete its exception line')
    for name in sorted(exceptions.names() - paths.keys()):
        problems.append(f'FAIL {name}: case no longer exists; delete its line from tests/targets/{target}.txt')
    print(tally(target, rows, exceptions, sampled, qemu=qemu), file=out)
    for tool in sorted(set(excused.values())):
        names = sorted(name for name, t in excused.items() if t == tool)
        hint = ("; install Emscripten: https://emscripten.org/docs/getting_started/downloads.html"
                if tool == 'emcc' else '')
        print(f"not run: {len(names)} case(s) build with `{tool}`, which isn't on the PATH here{hint}: {', '.join(names)}",
              file=out)
    for line in problems:
        print(line, file=out)
    return int(bool(problems))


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
    the target's first, what follows the target in its pass name (tests/targets/PASS.txt, named in its
    verdict line) and its report's stem."""
    target: str
    flags: tuple
    suffix: str = ''
    per_subject: int = TARGET_SAMPLE_PER_SUBJECT

    @property
    def name(self):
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
                           Pass('macos-arm64', ('--mode=written-static', '--target=macos-arm64'), '-written'),
                           Pass('macos-arm64', ('--mode=checked-heap',), '-checked-heap')),
                          share=0.5, known_probe_failures=MACOS_PROBE_FAILURES,
                          units=True, tls=('wycheproof', 'x509', 'limbo', 'openssl', 'bogo', 'fuzz'),
                          # The suites judge std against Go's crypto/x509 and OpenSSL, whose answers differ between
                          # versions: their expected files are Go 1.26.10's and OpenSSL 3.5's, as the x86-64 host
                          # runs, and the Mac's own are newer (Go 1.27 refuses a malformed email constraint 1.26
                          # takes; OpenSSL 4 words its alerts otherwise). Go fetches the toolchain named once;
                          # OpenSSL 3 is Homebrew's openssl@3.
                          tls_env={'GOTOOLCHAIN': 'go1.26.10'}, tls_path=('/opt/homebrew/opt/openssl@3/bin',)),
}
# Each pass of every lane, by its pass name.
PASSES = {p.name: p for native in NATIVE.values() for p in native.passes}
# A page's modules run in node wherever they were built: this target has no machine, and no lane on one.
# A page lacks many desktop facilities. Four picks give about as many executions as three native picks.
PASSES['browser-wasm'] = Pass('browser-wasm', ('--mode=written-static', '--target=browser-wasm'), per_subject=4)
# Windows and mobile programs run outside the system judging them.
for target in ('windows-x86_64', 'windows-arm64', 'android-arm64', 'android-x86_64', 'ios-arm64'):
    PASSES[target] = Pass(target, ('--mode=written-static', f'--target={target}'))


def run_native(target, jobs=None, tls=False, selected=None, sampled=False, candidate=None, fresh=None):
    """On the target's machine, in its checkout, after remote_run.py built the development compiler: run the lane,
    print the host, the case rows and the verdict of each other part. The exit status: 0 when every part but the
    cases passed (the caller judges those). `selected`: --filter's `split_filter`, if any;
    `sampled`: each pass runs its sample (`pass_sample`) alone, the rest whole. `fresh`: the first of difftest's fresh seeds. `candidate`: the installed `kova` to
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
                    print(f'target cases: {case_pass.name}: FAIL: the case runner stopped mid-report (exit '
                          f'{ran.returncode}; its error is above): its last row is cut off', flush=True)
                    ok = False
                    continue
                for line in text.splitlines():
                    print(f'{ROW}{case_pass.name} {line}')
                # A case that failed (exit 1) or declined (exit 125) is the caller's to judge; anything else is the
                # runner's.
                ok &= ran.returncode in (0, 1, 125)
        if probe_words or not filtered:
            with part('probes'):
                ok &= native_probes(target, native, scope, kova, Path(scratch), probe_words)
        if not filtered:
            with part('difftest'):
                ok &= subprocess.run([sys.executable, str(ROOT / 'tools/difftest.py'), kova,
                                      f'--seeds={DIFFTEST_SEEDS}', f'--output={Path(scratch) / "difftest"}',
                                      f'--fresh={fresh}' if fresh is not None else '--memory=0..63'],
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
REUSE_QUICK = ('written', 'arriving-tests', 'receipts', 'names', 'questions', 'programs=4', 'methods=2', 'wire=3', 'moved=2', 'planted=18', 'aimed=18', 'varied=8', '--seed=1')


def reuse_lanes(*, long=False):
    """The comparisons of what reuses a store with clean commands, as `build_pairs` gives them: the native lanes or the
    long modes. None while no command reuses."""
    sys.path.append(str(REUSE.parent))
    import reuse
    if not reuse.USED_BY:
        return []
    modes = [(mode,) for mode in ('receipts', 'packages', 'programs=150', 'random=180', 'planted=180', 'aimed=180', 'deep=150', 'commits=3', 'cases', 'arriving', 'varied=9999', 'pairs=150', 'built=30', 'named=30', 'code=15', 'shared=15', 'itself')] if long else [REUSE_QUICK]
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


def cross_links(host, probe_words):
    if not probe_words:
        return False
    needed = 'links-linux' if host == 'macos' else 'links-macos'
    return any(needed in p.links for p in load_probe_runner().discover(PROBES, ','.join(probe_words)))


def remote(lane, report, *, tls=False, first=False, selected=None, sampled=False, candidate=None, fresh=None):
    """Run the lane on the target's machine on HEAD's commit; write its rows to `report` and check them.
    `selected`: --filter's `split_filter`,
    if any; `sampled`: each pass over its sample (`pass_sample`), judged on those cases alone;
    `candidate`: the installed `kova` to test, in place."""
    remote = REMOTE_LANES[lane]
    case_words, probe_words, scope = selected or ((), (), None)
    words = list(dict.fromkeys([*case_words, *probe_words]))
    native = ['tools/target_cases.py', 'native', remote.target, *(['--tls'] if tls else []),
              *([f'--filter={",".join(words)}'] if words else []), *(['--sample'] if sampled else []),
              *([f'--fresh={fresh}'] if fresh is not None else []),
              *(['--kova', str(candidate)] if candidate else [])]
    # In place, use all the machine's CPUs (through remote_run.py, the shared Mac's `share`).
    command = ([sys.executable, *native, f'--jobs={os.cpu_count() or 1}'] if lane == IN_PLACE_LANE else
               [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', remote.host, '--at', 'HEAD',
                *(['--cross'] if not selected or cross_links(remote.host, probe_words) else []),
                *(['--first'] if first else []), '--', 'python3', *native])
    passes = NATIVE[remote.target].passes if case_words or not selected else ()
    rows = {p.name: [] for p in passes}
    paths = case_paths() if sampled else {}
    # The cases each pass runs: the same sample `native` picks from the same commit.
    scopes = {p.name: pass_sample(p, paths) if sampled else scope for p in passes}
    judged = {}  # pass name → exit status

    def judge_pass(case_pass, rc=None):
        if not rows[case_pass.name]:
            print(f'FAIL: the lane on {lane} wrote no case rows for {case_pass.name}'
                  + ('' if rc is None else f' (exit {rc})'), flush=True)
            judged[case_pass.name] = 1
            return
        path = case_pass.report(report)
        path.write_text(''.join(row + '\n' for row in rows[case_pass.name]))
        judged[case_pass.name] = check(case_pass.name, path, scope=scopes[case_pass.name], sampled=sampled)
        sys.stdout.flush()

    # Each line as it comes, so that a run cut short shows how far it got: a pass is judged as soon as its time
    # follows its rows.
    hosts = []

    def take(line):
        name, _, row = line[len(ROW):].partition(' ') if line.startswith(ROW) else ('', '', '')
        if name in rows:
            rows[name].append(row)
            return
        print(line, flush=True)
        if line.startswith('target host: '):
            hosts.append(line)
        ended = next((p for p in passes if line.startswith(f'{TIMES}{remote.target}: {p.part}: ')), None)
        if ended and ended.name not in judged:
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
        if case_pass.name not in judged:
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
    c = sub.add_parser('check', help="judge a target lane's report against its exceptions")
    c.add_argument('target', metavar='PASS', choices=PASSES)
    c.add_argument('report')
    c.add_argument('--qemu', action='store_true', help="the report's programs ran under qemu-user")
    r = sub.add_parser('remote', help="run the lane on the target's machine")
    r.add_argument('lane', choices=REMOTE_LANES)
    r.add_argument('report')
    r.add_argument('--tls', action='store_true', help='run the TLS suites too, where the target has them')
    r.add_argument('--filter', type=filter_words, metavar='A,B', help='the cases and probes to run: ' + FILTER_HELP)
    r.add_argument('--first', action='store_true', help="queue on the Mac ahead of runs without it (the committed "
                                                        "tiers' lanes)")
    n = sub.add_parser('native', help="the lane's side on the target's machine")
    n.add_argument('target', choices=NATIVE)
    n.add_argument('--filter', type=filter_words, metavar='A,B')
    n.add_argument('--jobs', type=int, help="cases at once (default: the target's share of the CPUs)")
    n.add_argument('--tls', action='store_true')
    for command in (r, n):
        command.add_argument('--kova', type=Path, help="test this installed compiler, on the target's own machine, "
                                                       'instead of kova-out/compiler\'s')
        command.add_argument('--sample', action='store_true', help='each pass over a fixed sample of its runnable '
                                                                   f'cases, {TARGET_SAMPLE_PER_SUBJECT} a subject; '
                                                                   'the rest whole')
        command.add_argument('--fresh', type=int, metavar='SEED', help="run difftest's fresh memory programs, from SEED")
    args = p.parse_args(argv)
    if args.command != 'check' and args.sample and args.filter:
        p.error('--sample and --filter: one or the other')
    if args.command == 'check':
        return check(args.target, args.report, qemu=args.qemu)
    if not args.filter and not main_checkout():
        p.error(REFUSED)
    try:
        selected = split_filter(args.filter) if args.filter else None
    except ValueError as e:
        p.error(str(e))
    if args.command == 'remote':
        if args.kova and args.lane != IN_PLACE_LANE:
            p.error("--kova: only on the lane's own machine")
        return remote(args.lane, args.report, tls=args.tls, first=args.first, selected=selected,
                      sampled=args.sample, candidate=args.kova, fresh=args.fresh)
    if not args.kova and DEV_COMPILER.is_file():
        # Name the install to every check, as the gate does with `--kova`: a check that runs a copy of `kova` then
        # finds the original's runtime and std, whose files this install pins by identity.
        import verify_switch
        os.environ.update(verify_switch.runtime(ROOT, DEV_COMPILER.with_name('kova-runtime').resolve(strict=True).parents[1]))
    return run_native(args.target, args.jobs, args.tls, selected, args.sample, args.kova, args.fresh)


if __name__ == '__main__':
    sys.exit(main())
