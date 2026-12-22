#!/usr/bin/env python3
"""The execution and reporting engine for tools/test.py main and full."""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed, wait
from contextlib import ExitStack, closing, contextmanager
from dataclasses import asdict, dataclass, replace
from functools import cache, partial
import hashlib
import heapq
import importlib.util
from itertools import count
import datetime
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

sys.dont_write_bytecode = True
from chunks import (CASE_JOBS, CASE_SHARDS, CLASSES, PYTHON_RUNNER, CaseLanes, Lane, case_paths, case_rows,
                    case_runner, check_rows, class_counts, compiler, development_group, diagnostic_only, group, select, stage_cases, subject)
from extras import BENCHMARKS, benchmark_tiers
from preflight import (EVERY_MACHINE, TIME, TIMEOUT, WORKER_EXTRA, check_tool_capabilities, native_lane,
                       native_only, required_tools, shard_needs_zig)
import case_files
import verdicts
import verify_switch
import zig_reference
from bootstrap import seed
import facts_check
from verdicts import SUMMARY

SOURCE_ROOT = Path(__file__).resolve().parents[2]
ROOT = SOURCE_ROOT
# The Python unit tests of the folder it runs in, its modules side by side.
UNITTESTS = [sys.executable, '-B', str(Path(__file__).with_name('unittests.py'))]


def driver_digest():
    """The sources of this driver, which plans the lanes, writes their commands and judges their output."""
    digest = hashlib.sha256()
    sources = (SOURCE_ROOT / 'tools/gate').glob('*.py')
    for path in [SOURCE_ROOT / 'tools/gate/case_containment.c',
                 SOURCE_ROOT / 'tools/test.py', SOURCE_ROOT / 'tools/facts_check.py',
                 SOURCE_ROOT / 'tools/bootstrap/seed.py', SOURCE_ROOT / 'tools/kova_output.py',
                 SOURCE_ROOT / 'tools/core_acceptance.py', SOURCE_ROOT / 'tools/core_lox.py',
                 SOURCE_ROOT / 'bench/scoreboard_inputs.py', SOURCE_ROOT / 'bench/lox/oracle.py',
                 SOURCE_ROOT / 'tools/soundness/value_fuzz.py',
                 *sorted(p for p in sources if not p.name.startswith('test_'))]:
        digest.update(f'{path.relative_to(SOURCE_ROOT)}\0'.encode() + path.read_bytes() + b'\0')
    return digest.hexdigest()


# A lane's verdict holds for another run only if the same driver code produced it.
DRIVER = driver_digest()
PLAN_VERSION = 5
DEFAULT_SCOPE = 'tasks,simulated_tasks,cancel,taskgroup'
# These caps start after admission and only end a hung command: allow slow builds, and suites that share the
# machine's CPUs with the run's other commands. Time-boxed suites stop themselves well before the cap.
BUILD_WALL_CAP = '1h'
SUITE_WALL_CAP = '30m'
# A target lane's cap also covers its wait for the Mac, which runs one heavy run at a time: the run in progress
# (another of the run's target lanes, or one run ahead of them) and the lane itself.
REMOTE_WALL_CAP = '1h'
# In place, on the lane's own machine (a hosted runner of its target: 3 or 4 CPUs where the shared Mac gives it 7),
# the lane is the run's whole work: a hosted job's 6 hours but for its setup, the build and the report.
IN_PLACE_WALL_CAP = '5h'


@cache
def target_cases():
    """tools/target_cases.py: the target lanes and what each runs on its machine."""
    sys.path.insert(0, str(SOURCE_ROOT / 'tools'))
    import target_cases as module
    return module


@cache
def routing():
    """tools/test.py, whose table routes changed paths to lanes."""
    spec = importlib.util.spec_from_file_location('kova_test_routing', SOURCE_ROOT / 'tools/test.py')
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()


@contextmanager
def in_checkout(root):
    """Run the driver against a detached tree, even for commits predating the driver."""
    global ROOT
    previous = ROOT
    ROOT = root
    try:
        yield
    finally:
        ROOT = previous


def tracked_zig_files():
    for entry in git('ls-files', '--stage', '-z', '--', '*.zig', ':(exclude)vendor/**').split('\0'):
        if entry:
            metadata, path = entry.split('\t', 1)
            mode = metadata.split()[0]
            if mode in ('100644', '100755'):
                yield path


def case_names(paths):
    return {path.split('/')[3] for path in paths.split('\0') if path.startswith('tests/cases/') and path.count('/') >= 4}


def changed_cases(base, names):
    # Conservative: any changed tracked file in a case can change an action,
    # including package sources, dependencies, default tests and host builds.
    paths = git('diff', '--name-only', '--no-renames', '-z', base, 'HEAD', '--', 'tests/cases/')
    return names & case_names(paths)


def sanitized_cases(executable, filters, changed, classes=None):
    # The ordinary pass runs the explicit sanitizer and host actions, and the runner leaves
    # them to it; this lane sanitizes the default tests and the other plain actions. `full`
    # (`classes`) adds the host-only and sanitizer-only cases: the lane's whole scope before
    # `main`. Every executable case under the sanitizers has never run green.
    special = {name for name, row in (classes or {}).items() if row.get('class') in ('host-only', 'sanitizer-only')}
    return (select(executable, filters) | changed | special) & executable


def kill_tree(pid, sig=signal.SIGTERM):
    """Signal a process and its descendants: `timeout` and a token's command run in groups
    of their own, which a signal to ours wouldn't reach."""
    children = {}
    for stat in Path('/proc').glob('[0-9]*/stat'):
        try:
            fields = stat.read_text().rsplit(')', 1)[1].split()
        except (OSError, IndexError):
            continue
        children.setdefault(int(fields[1]), []).append(int(stat.parent.name))
    tree, i = [pid], 0
    while i < len(tree):
        tree += children.get(tree[i], [])
        i += 1
    for p in tree:
        try:
            os.kill(p, sig)
        except ProcessLookupError:
            pass


def write(path, text):
    tmp = path.with_name(path.name + '.new')
    tmp.write_text(text)
    tmp.replace(path)


@dataclass
class Step:
    lane: str
    label: str
    rc: int
    wall: float | None
    cpu: float | None
    summary: list[str]

    start: float | None = None  # seconds after the run started, once admitted
    end: float | None = None
    rss: int | None = None  # KiB, the largest process of the command

    def errors(self, *, allowed=(0,)):
        if self.rc not in allowed:
            return [f'exit {self.rc}']
        if self.wall is None or self.cpu is None:
            return ['missing wall/CPU receipt']
        return []


def summary_lines(log):
    with log.open(errors='replace') as f:
        return [line.rstrip('\n') for line in f if SUMMARY.match(line)]


def case_seconds(row, clock):
    micros = (row.get('timing') or {}).get(f'{clock}_us')
    return micros / 1_000_000 if micros is not None else None


class RetryFailed(ValueError):
    """A previously red check is still red; do not dispatch the rest."""


class Slots:
    """`n` slots, each holder taking one or more; the waiter with the lowest rank goes first, then the earliest."""

    def __init__(self, n):
        self.n = self.free = n
        self.queue, self.tickets = [], count()
        self.cond = threading.Condition()

    @contextmanager
    def hold(self, rank, check=lambda: None, n=1):
        """Wait for `n` slots (all of them, if there are fewer), calling `check` (which may raise) while waiting."""
        ticket = (rank, next(self.tickets))
        n = max(1, min(n, self.n))
        with self.cond:
            heapq.heappush(self.queue, ticket)
            try:
                while not (self.free >= n and self.queue[0] == ticket):
                    check()
                    self.cond.wait(0.5)
            except BaseException:
                self.queue.remove(ticket)
                heapq.heapify(self.queue)
                self.cond.notify_all()
                raise
            heapq.heappop(self.queue)
            self.free -= n
            self.cond.notify_all()
        try:
            yield
        finally:
            with self.cond:
                self.free += n
                self.cond.notify_all()


def table_fixture():
    return () if target_cases().host_target() == 'linux-x86_64' else ('c-table-fixture',)


def link_reference_tools(target, prefix):
    for name in ('cases', *table_fixture()):
        target.with_name(name).symlink_to(prefix / 'bin' / name)


class Gate:
    def __init__(self, directory, config, sha, lock_fd=None, verbose=False):
        self.root = ROOT
        self.verbose = verbose
        self.directory = directory
        runs = directory / 'runs'
        runs.mkdir(exist_ok=True)
        self.artifacts = Path(tempfile.mkdtemp(prefix='run-', dir=runs))
        write(self.artifacts / 'candidate', sha + '\n')
        self.tmp = directory / 'tmp'
        self.prefix = self.tmp / 'release'
        self.lock_fd = lock_fd
        self.tmp.mkdir(exist_ok=True)
        if config.get('development_groups') and any(config.get(k) for k in ('compiler', 'reference_prefix', 'shard')):
            raise ValueError('full development groups require a separate bootstrap')
        self.config = config
        self.rank = lane_rank(config)
        self.sha = sha
        self.env = {k: v for k, v in os.environ.items()
                    if k not in {'CC', 'KOVA_HEAVY_DIR', 'KOVA_PROBE_RELEASE', 'KOVA_PROBE_ZIG_SHA256',
                                 'KOVA_PROBE_COMPILER', 'KOVA_PROBE_THREADS'}
                    and not k.startswith('KOVA_INTERNAL_')}
        self.env.update(TMPDIR=str(self.tmp), PYTHONDONTWRITEBYTECODE='1', LC_ALL='C',
                        NO_COLOR='1', GOMAXPROCS='2', GOFLAGS='-p=2')
        self.verdicts = {}
        self.receipts = {}
        self.compilers = {}
        self.bootstrap = None
        self.candidate_env = {}
        self.identities = {}
        self.compiler_roles = {self.tmp / name / 'bin/kova': 'zig-' + name for name in ('debug', 'release', 'std-pack')}
        self.compiler_roles[self.prefix / 'bin/kova-threads'] = 'zig-release'
        self.candidate = self.tmp / 'candidate/bin/kova'
        self.compiler_roles[self.candidate] = 'candidate'
        self.compiler_roles[self.candidate.with_name('kova-threads')] = 'candidate-threaded'
        self.reused = set()
        self.interrupted = None
        self.stopping = None
        self.halted = set()
        self.children = set()
        self.lock = threading.Lock()
        self.started = time.monotonic()
        self.commands, self.build_slots = host_slots()
        self.slots, self.builds = Slots(self.commands), Slots(self.build_slots)
        self.needs = {}  # lane → the lanes it waited for, for the critical path

    def import_worker(self, bootstrap):
        extra = WORKER_EXTRA[self.config['shard']]
        if extra == 'zig-reference':
            self.reference = bootstrap.parent / 'zig-reference'
            verify_switch.verify_reference(self.root, self.reference, self.sha)
        elif extra == 'fixtures':
            (bootstrap.parent / 'fixtures').rename(self.prefix)
            verify_switch.verify_pair(self.prefix, self.sha, 'fixture')
        if self.config['shard'] in ('package', 'probes'):
            self.env['XDG_CACHE_HOME'] = str(bootstrap / 'cache')
            seed.compiler_deps(self.root, self.env, stage=False)
        return verify_switch.import_install(self.root, bootstrap, self.sha)

    def stage_compiler(self, source):
        # Probes and C table parity locate their fixtures relative to the real
        # executable. Keep the supplied install intact and pin its bytes once.
        if reference := self.config.get('reference_prefix'):
            self.prefix.symlink_to(reference, target_is_directory=True)
            self.compiler_roles[self.prefix / 'bin/kova'] = 'zig-reference'
        target = self.candidate
        target.parent.mkdir(parents=True)
        shutil.copy2(source, target)
        with target.open('rb') as binary:
            if binary.read(4) != b'\x7fELF':
                raise ValueError(f'--candidate needs the compiler binary, not a script: {source}')
        if self.config.get('compiler') and shard_needs_zig(self.config.get('shard')) and not native_only(self.config):
            link_reference_tools(target, self.prefix)
        runtime = source.with_name('kova-runtime')
        if runtime.exists():
            target.with_name('kova-runtime').symlink_to(runtime)
        if needs_threads(self.config):
            self.threaded = verify_switch.threaded_digest(source)
            shutil.copy2(source.with_name('kova-threads'), target.with_name('kova-threads'))

    def record_compiler(self, lane, path):
        with self.lock:
            if path not in self.identities:
                if path.name == 'cases' or path in (PYTHON_RUNNER, ROOT / 'tools/difftest.py'):
                    digest = verdicts.compiler_digest(path)
                    self.identities[path] = digest, f'runner: {path.name} sha256={digest}'
                else:
                    self.identities[path] = verdicts.compiler(path, self.compiler_roles[path])
            digest, line = self.identities[path]
            if path == self.candidate and self.bootstrap and 'compiler_sha256' in self.bootstrap:
                if digest != self.bootstrap['compiler_sha256']:
                    raise ValueError('candidate compiler differs from bootstrap')
            if subject(self.config, lane) == 'development' and self.compiler_roles.get(path) in ('candidate', 'candidate-threaded'):
                line += f' source={self.sha}'
            lines = self.compilers.setdefault(lane, [])
            if line not in lines:
                lines.append(line)

    def used_candidate(self, lane):
        return any(line.startswith('compiler: candidate ') for line in self.compilers.get(lane, ()))

    def verify_compilers(self):
        verdicts.verify_compilers(self.identities)
        if self.bootstrap and verify_switch.assets(self.candidate) != self.bootstrap['assets']:
            raise ValueError('development runtime changed during the run')
        for lane, (state, _) in self.verdicts.items():
            if (state == 'pass' and group(lane) in DEVELOPMENT_LANES and subject(self.config, lane)
                    and not self.used_candidate(lane)):
                raise ValueError(f'{lane}: no candidate compiler recorded')

    def preflight(self):
        # tls_suites describes the whole plan, not the worker partition.
        config = self.config
        if not shard_needs_zig(config.get('shard')):
            config = config | {'tls_suites': False}
        self.tools = required_tools(config, self.env)
        check_tool_capabilities(config, self.tools, self.env, self.tmp)

    def failed(self, lane):
        return (self.directory / lane / 'failed').is_file()

    def start(self, lane):
        self.verdicts[lane] = ('incomplete', [])

    def finish(self, lane, failures=()):
        if failures and lane in self.halted:
            self.verdicts[lane] = ('incomplete', [f'stopped: {self.stopping}'])
            return
        self.verdicts[lane] = ('FAIL' if failures else 'pass', list(failures))
        path = self.directory / lane / 'failed'
        if failures:
            path.parent.mkdir(exist_ok=True)
            write(path, '\n'.join(failures))
        else:
            path.unlink(missing_ok=True)

    def skip(self, lane, why):
        self.verdicts[lane] = ('skip', [why])

    def reuse(self, lane):
        """Take main's pass for `lane` (the plan's `reuse`), with what it keeps in `<directory>/<lane>/`."""
        main = Path(self.config['reuse']['directory'])
        receipts = os.path.relpath(main / self.config['reuse']['receipts'] / lane, self.directory)
        self.reused.add(lane)
        self.compilers[lane] = self.config['reuse'].get('compilers', {}).get(lane, [])
        self.verdicts[lane] = ('pass', [f'reused from main {main.name}: [receipts]({receipts}/)'])
        if (main / lane).is_dir():
            link(main / lane, self.directory / lane)

    def stop(self, why):
        """Stop every running command and start no other; the lanes it stops stay incomplete."""
        with self.lock:
            if self.stopping:
                return
            self.stopping = why
            self.halted = {lane for lane, (verdict, _) in self.verdicts.items() if verdict == 'incomplete'}
            for proc in self.children:
                kill_tree(proc.pid)

    def stop_retry(self, lane):
        raise RetryFailed(f'{lane}: previous failure is still red; remaining checks not dispatched')

    def write_jsonl(self, path, rows):
        write(path, ''.join(json.dumps(row) + '\n' for row in rows))

    def run(self, lane, label, argv, *, kind='test', cwd=None, suite_cap=False, cap=None,
            prepare=None, evidence=(), env=None, cpus=1):
        self.check_interrupt()
        folder = self.artifacts / lane
        folder.mkdir(exist_ok=True)
        status = folder / f'{label}.status.json'
        log = folder / f'{label}.log'
        timer = folder / f'{label}.time'
        # Only this command may supply its required evidence.
        for path in (status, timer, *evidence):
            path.unlink(missing_ok=True)
        cap = cap or (SUITE_WALL_CAP if suite_cap else BUILD_WALL_CAP if kind == 'build' else None)
        deadline = [TIMEOUT, '--verbose', '--kill-after=8s', cap] if cap else []
        # A run's commands queue nowhere, on any machine (host_slots sizes the run to it): on Linux each runs in a
        # delegated scope of its own, which the case runner needs for its per-case limits; on macOS, directly.
        scope = target_cases().DELEGATED
        cmd = ['nice', '-n', '19', *scope, TIME, '-q', '-f', '%e %U %S %M', '-o', timer,
               *deadline, *argv]
        with self.admitted(lane, kind, cpus):
            if prepare:
                prepare()
            sweep = lane == 'release-compile' and subject(self.config, lane)
            native = development_group(self.config, lane)
            if native:
                if self.prefix / 'bin/cases' in argv:
                    raise ValueError(f'{lane}: unexpected reference runner')
                env = (env or {}) | self.candidate_env
            elif self.config.get('development_groups') and self.candidate in argv:
                raise ValueError(f'{lane}: unexpected candidate in reference command')
            if lane in THREADED and subject(self.config, lane):
                if self.candidate not in argv:
                    raise ValueError(f'{lane}: expected the candidate')
                env = dict(env or {}, KOVA_INTERNAL_VERIFY_LOWERED='1')
            if native and lane == 'std-pack':
                expected = [sys.executable, '-B', PYTHON_RUNNER, self.candidate] if label == 'run' else [self.candidate]
                if argv[:len(expected)] != expected:
                    raise ValueError('std-pack: expected the candidate and Python case runner')
                checked_runtime(self, lane, self.candidate)
            if native and lane == 'facts-matrix' and label.startswith('token-'):
                if (self.candidate not in argv or '--verdict-only' not in argv
                        or env.get('KOVA_INTERNAL_FACTS_CENSUS') != str(folder / 'reports')):
                    raise ValueError(f'{lane}: expected the candidate with a verdict-only census')
            matrix_token = lane == 'matrix' and label.startswith('token-')
            if sweep or (native and (group(lane) in (*CASE_LANES, 'bench', 'difftest', 'hand-probes', 'native-accept')
                                     or matrix_token)):
                if self.candidate not in argv or '--verify-lowered' not in argv:
                    raise ValueError(f'{lane}: expected the candidate with lowered verification')
            for index, arg in enumerate(argv):
                if arg in self.compiler_roles:
                    if lane == 'core' and index and argv[index - 1] == '--llvm-oracle':
                        if arg != self.prefix / 'bin/kova':
                            raise ValueError('core: expected the Zig LLVM oracle')
                        self.record_compiler(lane, arg)
                        continue
                    if subject(self.config, lane) and group(lane) in CANDIDATE_LANES and self.compiler_roles[arg] != 'candidate':
                        raise ValueError(f'{lane}: expected the candidate, got {arg}')
                    self.record_compiler(lane, arg)
                    if lane in THREADED and (lane != 'facts-probes' or label == 'native'):
                        fixture = arg.with_name('kova-threads')
                        self.record_compiler(lane, fixture)
                        if arg == self.candidate:
                            if self.identities[fixture][0] != self.threaded:
                                raise ValueError('threaded fixture differs from staged compiler')
                            env = dict(env or {}, KOVA_PROBE_COMPILER=self.identities[arg][0],
                                       KOVA_PROBE_THREADS=self.threaded)
                        # Only the frozen reference lacks Kova's linked compiler ID.
                        # Match its measured bytes even when facts_check copies it.
                        if self.compiler_roles[arg].startswith('zig-'):
                            env = dict(env or {}, KOVA_PROBE_ZIG_SHA256=self.identities[arg][0])
            for runner in (self.prefix / 'bin/cases', PYTHON_RUNNER, ROOT / 'tools/difftest.py'):
                if runner in argv:
                    self.record_compiler(lane, runner)
            if self.verbose:
                print(f'{lane}/{label}: {kind} (log: {log})', flush=True)
            start = time.monotonic() - self.started
            if argv[:2] == ['zig', 'build']:
                with zig_reference.checkout(cwd or self.root) as checkout:
                    rc = self.spawn(cmd, log, cwd=checkout, env=env)
            else:
                rc = self.spawn(cmd, log, cwd=cwd, env=env)
            # The install runs this compiler to generate the std packs and prefix image.
            if argv[:2] == ['zig', 'build'] and {'install', 'check-docs'}.intersection(argv):
                installed = argv[argv.index('-p') + 1] / 'bin/kova'
                if not rc or installed.is_file():
                    self.record_compiler(lane, installed)
            end = time.monotonic() - self.started
        if self.interrupted:
            self.check_interrupt()
        wall = cpu = rss = None
        if timer.is_file() and timer.stat().st_size:
            times = [float(t) for t in timer.read_text().split()]
            if len(times) != 4 or not all(math.isfinite(t) and t >= 0 for t in times):
                raise ValueError(f'{timer}: invalid wall, CPU and memory receipt')
            wall, user, system, rss = times
            cpu, rss = user + system, int(rss)
        result = Step(lane, label, rc, wall, cpu, summary_lines(log), round(start, 1), round(end, 1), rss)
        record = asdict(result)
        if sweep or (native and self.candidate in argv):
            record['compiler_sha256'] = self.identities[self.candidate][0]
        write(status, json.dumps(record))
        self.receipts.setdefault(lane, []).append(result)
        if self.verbose:
            print(f'{lane}/{label}: exit {rc}', flush=True)
        return result

    @contextmanager
    def admitted(self, lane, kind, cpus=1):
        """`cpus` of the run's slots (a slot is a CPU), and for a build one of the build slots: the longest lanes
        first."""
        with ExitStack() as held:
            if kind == 'build':
                held.enter_context(self.builds.hold(self.rank(lane), self.check_interrupt))
            held.enter_context(self.slots.hold(self.rank(lane), self.check_interrupt, cpus))
            yield

    def spawn(self, cmd, log, *, cwd, env):
        """Run `cmd` to its end, logging to `log`; its exit status."""
        with log.open('w') as out:
            out.write(f'$ {shlex.join(map(str, cmd))}\n')
            out.flush()
            # These commands have their own sessions. Reap them before removing the checkout.
            proc = subprocess.Popen(cmd, cwd=cwd or self.root, env=dict(self.env, **(env or {})), stdin=subprocess.DEVNULL,
                                    stdout=out, stderr=subprocess.STDOUT, start_new_session=True,
                                    pass_fds=() if self.lock_fd is None else (self.lock_fd,))
            with self.lock:
                self.children.add(proc)
                if self.stopping:
                    kill_tree(proc.pid)
            try:
                while True:
                    try:
                        return proc.wait(timeout=0.5)
                    except subprocess.TimeoutExpired:
                        if self.interrupted:
                            kill_tree(proc.pid)
                            return proc.wait(timeout=8)
            except BaseException:
                kill_tree(proc.pid, signal.SIGKILL)
                proc.wait()
                raise
            finally:
                with self.lock:
                    self.children.discard(proc)

    def alarm(self, lane, label, failures):
        """Print a red command as it ends: its exit, its log, and the lines that say why."""
        if lane in self.halted:
            return  # stopped for another lane's red, which said why
        log = self.artifacts / lane / f'{label}.log'
        rc = next((s.rc for s in reversed(self.receipts.get(lane, [])) if s.label == label), None)
        why = [f for f in failures if not re.fullmatch(r'exit -?\d+', f)][:5]
        lines = list(dict.fromkeys([*why, *(verdicts.excerpt(log, 15) if log.is_file() else [])]))[:15]
        with self.lock:
            print(f'FAIL {lane}/{label}{"" if rc is None else f" (exit {rc})"}  log: {log}',
                  *(f'  {line[:200]}' for line in lines), sep='\n', flush=True)

    def check_interrupt(self):
        if self.interrupted:
            raise ValueError(f'interrupted by {signal.Signals(self.interrupted).name}')
        if self.stopping:
            raise ValueError(f'stopped: {self.stopping}')

    def check(self, lane, argv, *, validate, **kwargs):
        self.start(lane)
        step = self.run(lane, 'run', argv, **kwargs)
        failures = step.errors() + [v for v in validate(step.summary) if v]
        failures += [f'missing receipt: {path}' for path in kwargs.get('evidence', ()) if not path.is_file()]
        if failures:
            self.alarm(lane, 'run', failures)
        self.finish(lane, failures)
        return not failures

    def state(self, error=None):
        verdicts = Counter(verdict for verdict, _ in self.verdicts.values())
        if self.interrupted or isinstance(error, KeyboardInterrupt):
            return 'incomplete'
        return 'FAIL' if verdicts['FAIL'] or isinstance(error, RetryFailed) else (
            'incomplete' if error or verdicts['incomplete'] else 'pass')

    def summary(self, error=None, *, elapsed):
        """The lines stdout ends with: the result, lane counts and times; REPORT.md has the rest."""
        state = self.state(error)
        lanes = {}
        for lane, (verdict, _) in sorted(self.verdicts.items()):
            lanes.setdefault(verdict, []).append(lane)
        counts = [f'{len(lanes[v])} {word} ({", ".join(lanes[v])})'
                  for v, word in (('FAIL', 'failed'), ('incomplete', 'incomplete')) if v in lanes]
        reused = f' ({len(self.reused)} reused from main)' if self.reused else ''
        elsewhere = sorted(lane for lane, (verdict, why) in self.verdicts.items()
                           if verdict == 'skip' and why and why[0].startswith(NOT_HERE))
        counts += [f'{len(lanes.get("pass", []))} passed{reused}', f'{len(lanes.get("skip", []))} skipped'
                   + (f' ({len(elsewhere)} {NOT_HERE}: {", ".join(elsewhere)})' if elsewhere else '')]
        cpu = sum(s.cpu or 0 for steps in self.receipts.values() for s in steps)
        lines = [f'{state.upper()} {elapsed:.0f}s wall · {cpu:.0f}s CPU · ' + ', '.join(counts)]
        walls = {lane: sum(s.wall or 0 for s in steps) for lane, steps in self.receipts.items()}
        if self.config.get('compiler') or self.config.get('development_groups'):
            tested = sorted(lane for lane in self.verdicts if self.used_candidate(lane))
            lines.append('  candidate compiler: ' + (', '.join(tested) or 'not exercised'))
        if state == 'pass' and walls:
            lines.append('  ' + ' · '.join(f'{lane} {wall:.0f}s' for lane, wall in
                                           sorted(walls.items(), key=lambda item: -item[1])))
        return lines + [f'report: {self.directory / "REPORT.md"}']

    def spans(self):
        """Each lane's first command start and last command end, in seconds after the run started."""
        return {lane: (min(s.start for s in timed), max(s.end for s in timed))
                for lane, steps in self.receipts.items() if (timed := [s for s in steps if s.start is not None])}

    def critical_path(self):
        """The lane that ended last, after the lane it needed that ended last, and so on back."""
        spans = self.spans()
        path = [max(spans, key=lambda lane: spans[lane][1])] if spans else []
        while path and (before := [n for n in self.needs.get(path[-1], ()) if n in spans]):
            path.append(max(before, key=lambda lane: spans[lane][1]))
        return path[::-1]

    def report(self, error=None, *, elapsed=None):
        def cost(steps, field):
            times = [getattr(s, field) for s in steps if getattr(s, field) is not None]
            return f'{sum(times):.2f}' if times else '—'

        def at(lane, end):
            return f'{spans[lane][end]:.0f}' if lane in spans else '—'

        def rss(steps):
            peaks = [s.rss for s in steps if s.rss is not None]
            return f'{max(peaks) / 1024:.0f}' if peaks else '—'

        spans = self.spans()
        critical = self.critical_path()

        cfg = self.config
        state = self.state(error)
        artifacts = self.artifacts.relative_to(self.directory)
        lines = ['# Native test report', '', f'Candidate `{self.sha}`; base `{cfg["base"]}`.',
                 f'Logs and receipts: [{artifacts}]({artifacts}/).',
                 scope_line(cfg),
                 *sample_lines(cfg, [lane for lane, (verdict, _) in self.verdicts.items() if verdict != 'skip']),
                 '', f'Result: **{state}**.',
                 '', 'Start and end: seconds after the run started, from a lane\'s first command to its last. '
                 'Wall and CPU sum its commands in seconds, excluding waits for a slot; peak RSS is its largest '
                 'process, in MB.',
                 '', '| Lane | Verdict | Start | End | Wall | CPU | Peak RSS |', '|---|---|---:|---:|---:|---:|---:|']
        for lane, (verdict, _) in sorted(self.verdicts.items()):
            steps = self.receipts.get(lane, [])
            if subject(cfg, lane) and verdict == 'pass':
                verdict += ' (candidate)' if self.used_candidate(lane) else ' (reference only)'
            verdict += ' (reused from main)' if lane in self.reused else ''
            lines.append(f'| {lane} | {verdict} | {at(lane, 0)} | {at(lane, 1)} | {cost(steps, "wall")} | '
                         f'{cost(steps, "cpu")} | {rss(steps)} |')
        if self.bootstrap:
            lines += ['', self.bootstrap['builder'], f"Runtime: {self.bootstrap['runtime']} assets={self.bootstrap['assets']}"]
        if critical:
            lines += ['', 'Critical path (each lane after the lane it needed that ended last): ' + ' → '.join(
                f'{lane} {spans[lane][0]:.0f}–{spans[lane][1]:.0f} s' for lane in critical) + '.']
        if elapsed is not None:
            cpu = sum(s.cpu or 0 for steps in self.receipts.values() for s in steps)
            lines += ['', f'Elapsed: {elapsed:.2f} s (includes token waits); run CPU: {cpu:.2f} s.']
            if elapsed > 0:
                lines += [f'CPU/wall: {cpu / elapsed:.2f}.']
        if error:
            lines += ['', 'Run stopped: ' + str(error)]
        lines += ['', '## Verdict lines', '']
        for lane, (verdict, details) in sorted(self.verdicts.items()):
            lines += [f'### {lane}: {verdict}', '']
            lines += [f'- {line}' for line in self.compilers.get(lane, ())]
            lines += [f'- {detail}' for detail in details]
            for s in sorted(self.receipts.get(lane, []), key=lambda step: step.label):
                log = artifacts / lane / f'{s.label}.log'
                when = '' if s.start is None else f', {s.start:.0f}–{s.end:.0f} s'
                lines += [f'- [`{s.label}`]({log}): exit {s.rc}{when}']
                if s.summary:
                    lines += ['', '```text', *s.summary, '```']
            path = self.artifacts / lane / 'cases.jsonl'
            if path.is_file():
                rows = [json.loads(line) for line in path.read_text().splitlines()]
                counts = Counter(row.get('status') for row in rows)
                if counts and None not in counts:
                    lines += ['', f'{len(rows)} rows: ' + ', '.join(f'{k}: {v}' for k, v in sorted(counts.items()))]
            lines.append('')

        ordinary = self.directory / 'ordinary-cases.jsonl'
        if ordinary.is_file():
            current = class_counts(json.loads(line) for line in ordinary.read_text().splitlines())
            previous = cfg.get('previous')
            title = '## Case classes' + (' (partial coverage)' if any(
                self.verdicts.get(lane, ('incomplete', []))[0] not in {'pass', 'skip'}
                for lane in ('cases', 'cases-diagnostics')) else '')
            lines += [title, '', '| Class | Current | Previous green |', '|---|---:|---:|']
            for cls in CLASSES:
                before = previous[cls] if previous is not None else '—'
                lines.append(f'| {cls} | {current[cls]} | {before} |')
            lines.append('')

        parsed = [(p.parent.name, json.loads(line))
                  for p in sorted(self.artifacts.glob('*/cases.jsonl'))
                  for line in p.read_text().splitlines()]
        lines += ['## Slowest cases', '']
        for clock in ('wall', 'cpu'):
            samples = [(s, lane, row['case']) for lane, row in parsed
                       if (s := case_seconds(row, clock)) is not None]
            lines += [f'### By {clock.upper() if clock == "cpu" else clock}', '']
            if not samples:
                lines += ['No per-case timings in the runner receipts.', '']
                continue
            lines += ['| Seconds | Lane | Case |', '|---:|---|---|']
            lines += [f'| {s:.3f} | {lane} | {case} |' for s, lane, case in sorted(samples, reverse=True)[:cfg["slowest"]]]
            lines.append('')
        write(self.directory / 'REPORT.md', '\n'.join(lines))
        # What `reuse` reads: each lane's verdict and CPU-s (None if no command ran), and who judged them.
        write(self.directory / 'verdicts.json', json.dumps({
            'driver': DRIVER, 'receipts': str(artifacts), 'bootstrap': self.bootstrap,
            'compilers': {lane: self.compilers.get(lane, []) for lane in sorted(self.verdicts)},
            'lanes': {lane: [verdict, sum(s.cpu or 0 for s in steps) if (steps := self.receipts.get(lane)) else None]
                      for lane, (verdict, _) in sorted(self.verdicts.items())},
            # Seconds after the run started: each lane's first command start and last command end.
            'timeline': {lane: list(span) for lane, span in sorted(spans.items())}, 'critical_path': critical},
            indent=1) + '\n')


def host_slots():
    """Commands at once and how many of them may be optimised builds, from the machine: a command per CPU, and an
    optimised build per 16 GB of memory, at least one. A ReleaseSafe compile of the compiler peaks at about 7 GB,
    and the rest of the run needs room beside it: on GitHub's runners (16 GB) two would not fit."""
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count() or 1
    memory = os.sysconf('SC_PHYS_PAGES') * os.sysconf('SC_PAGE_SIZE')
    return cpus, max(1, memory // (16 << 30))


def scope_line(cfg):
    tier = tier_title(cfg)
    if cfg.get('shard'):
        return f"Scope: {tier} --shard {cfg['shard']}."
    return f'Scope: {tier}' + (f' --only {cfg["only"]}.' if cfg.get('only') else '.')


def sample_lines(cfg, lanes):
    """What REPORT.md's head says of the `lanes` that ran a sample of their cases (MAIN_SAMPLE), a paragraph each."""
    return [line for lane in sorted(lanes) if sampled(cfg, lane) for line in (
        '', f'Sample: `{lane}` ran each pass over a sample of its cases, 3 a subject of those its ratchet names as '
            'passing, judged on those alone (its `target cases:` lines say how many of how many); `full` runs every '
            'case.')]


def case_classes(g, scope):
    g.start('case-classes')
    # In a mixed run the ordinary pass owns the inventory. --list ignores the compiler argument.
    runner = case_runner(g, g.config.get('only') or 'cases')
    step = g.run('case-classes', 'run', [*runner, '-', g.root / 'tests/cases', '--list'])
    if errors := step.errors():
        g.alarm('case-classes', 'run', errors)
        raise ValueError(f'case-classes: {errors}')
    log = g.artifacts / 'case-classes/run.log'
    with log.open() as lines:
        rows = [json.loads(line) for line in lines if line.startswith('{"case":')]
    classes = {row['case']: row for row in rows if row['case'] in scope}
    if len(rows) != len({row['case'] for row in rows}) or classes.keys() != scope:
        raise ValueError('missing or duplicate case classes')
    class_counts(classes.values())
    return classes


STD_CASES = ('std-pack', 'std-pack-diff', 'std-prefix-diff')
# Execute just one development test pair per case limit. Populate the shared
# body store before verification and reuse, once for each pack setting.
PREFIX_PASSES = ('release', 'check', 'build', 'build-packed',
                 *(f'test-{cache}{suffix}' for suffix in ('', '-packed') for cache in ('off', 'populate', 'verify', 'reuse')))


# Every lane, for the plan `--dry-run` prints and REPORT.md's skips. A lane starts as soon as the lanes it
# needs (`needs`) have passed; the last group waits for a free slot in this order, the longest first.
STAGES = (
    ('Source checks, first', ('zig-fmt',)),
    ('Stage 0, beside the builds (a red stops the run)', ('debug-units', 'python-tests', 'kova-check', 'compiler-package')),
    ('Builds', ('release-build', 'std-pack-build', 'case-containment', 'case-classes')),
    ('Lanes, longest first', ('matrix', 'ownership-fuzz', 'value-fuzz', 'facts-matrix', 'release-compile',
                              'core', 'native-probes', 'facts-probes', 'release-units', 'facts', 'cases',
                              'cases-diagnostics', 'sanitized-runtime', 'written-static', 'checking-heap',
                              'core-acceptance', 'core-lox', 'test-slow', 'incremental', 'check-cache', 'fragment-cache', 'hand-probes', 'tls-suites', 'native-accept',
                              'linux-arm64', 'linux-arm64-16k', 'macos-arm64', 'bench', 'difftest', 'check-docs', 'facts-value',
                              'runtime-conformance', 'c-table-parity', *STD_CASES)),
)
ORDER = tuple(lane for _, lanes in STAGES for lane in lanes)


def queue_lane(lane):
    # Case chunks share a rank and keep their round-robin queue.
    return 'cases' if lane in CASE_LANES or lane == 'case lanes' else group(lane)


def lane_rank(cfg):
    positions = {lane: i for i, lane in enumerate(cfg.get('lane_order', ORDER))}
    return lambda lane: positions.get(queue_lane(lane), len(positions))


WHOLE_FULL = re.compile(r'[0-9a-f]{40}(?:-branch)?')


def green_full_receipts(root):
    """Completed whole full runs, newest first. Lane-only receipts aren't comparable."""
    found = []
    for result in (root / 'full').glob('*/result'):
        if WHOLE_FULL.fullmatch(result.parent.name):
            try:
                if result.read_text().strip() == 'pass':
                    found.append((result.stat().st_mtime_ns, result.parent))
            except OSError:
                continue
    return [path for _, path in sorted(found, reverse=True)]


def timed_lane_order(receipts):
    """Rank by the latest measured wall time per queue lane; keep the fallback for missing lanes."""
    tail = dict.fromkeys(map(queue_lane, STAGES[-1][1]))
    measured = {}
    for receipt in receipts:
        sample = {}
        try:
            with (receipt / 'REPORT.md').open() as report:
                for line in report:
                    if line.startswith('## '):
                        break
                    if not line.startswith('| '):
                        continue
                    cells = line.strip().strip('|').split('|')
                    if len(cells) != 7:
                        continue
                    lane, verdict, _, _, wall, _, _ = (cell.strip() for cell in cells)
                    key = queue_lane(lane)
                    if key not in tail or verdict != 'pass':
                        continue
                    try:
                        seconds = float(wall)
                    except ValueError:
                        continue
                    if math.isfinite(seconds) and seconds >= 0:
                        sample[key] = max(sample.get(key, 0), seconds)
        except (OSError, UnicodeError):
            continue
        measured = sample | measured
        if measured.keys() == tail.keys():
            break
    # The shared queues are ranked by their longest member, not the sum of parallel work.
    known = iter(sorted(measured, key=lambda lane: (-measured[lane], ORDER.index(lane))))
    # A missing measurement keeps the lane's original slot in the order.
    return [*ORDER[:-len(STAGES[-1][1])], *(next(known) if lane in measured else lane for lane in tail)]


# The self-checking programs: `main` runs these seeds; `full` runs chunks of five minutes from a seed
# that moves each day (the plan records it, so a resume and a replay start there too).
VALUE_FUZZ_COUNT = 1000
VALUE_FUZZ_SEEDS = f'0..{VALUE_FUZZ_COUNT - 1}'
VALUE_FUZZ_CHUNKS = 2
VALUE_FUZZ_DAY = 100_000  # seeds a day: far more than the chunks reach
VALUE_FUZZ_STRIDE = VALUE_FUZZ_DAY // VALUE_FUZZ_CHUNKS  # seeds between chunks, which run side by side
# `full`'s ownership chunks run side by side, each from its own seed: five minutes reach a few thousand.
OWNERSHIP_FUZZ_STRIDE = 1_000_000


def value_fuzz_start(day):
    return day.toordinal() % 10_000 * VALUE_FUZZ_DAY


@dataclass(frozen=True)
class Support:
    """Discover the build steps available in this checkout."""
    test_slow: bool
    probe_tier: bool

    @classmethod
    def at(cls, sha):
        steps = git('show', f'{sha}:build.zig')
        probes = git('show', f'{sha}:tests/probes/run.py')
        return cls('b.step("test-slow",' in steps, '--tier' in probes)



def probe_plan(cfg, support):
    """native-probes' extra flags, and whether its verdict pins every epoll row; None: not run."""
    lanes = cfg['lanes']
    if not {'native-probes', 'runtime-probes'} & lanes.keys():
        return None
    tier = ('full' if cfg.get('full') else 'fast') if support.probe_tier else None
    every = cfg.get('full') or 'native-probes' in lanes
    flags = [f'--tier={tier}'] * bool(tier) + ([] if every else ['--filter=' + ','.join(routing().RUNTIME_PROBES)])
    return flags, every and tier != 'fast'


# Partition an already routed plan. Every case worker checks its own containment
# and full inventory, then runs a disjoint slice of each selected mode.
PREPARE_SHARDS = ('bootstrap', 'zig-reference', 'fixtures')
SHARDS = (*PREPARE_SHARDS, *WORKER_EXTRA)


def lane_shards(lane):
    if lane in (*CASE_LANES, 'case-classes', 'case-containment'):
        return CASE_SHARDS
    if lane in ('release-build', 'zig-fmt'):
        return ('fixtures',)
    if lane == 'compiler-package':
        return ('package',)
    if lane in ('debug-units', 'python-tests', 'kova-check', 'test-slow'):
        return ('checks',)
    if lane in ('native-probes', 'difftest', 'c-table-parity'):
        return ('probes',)
    return ('suites',)


def case_slice(names, shard):
    return set(sorted(names)[CASE_SHARDS.index(shard)::len(CASE_SHARDS)])


def plan(cfg, support):
    """Each lane of this gate: whether it runs, and why. `batch` follows it, `--dry-run` prints it.
    Without the trigger reasons, a row names everything its lane's commands and selection depend on
    besides the commit and the baselines they compare with: `full` reuses a lane `main` passed with an
    equal row (`lane_rows`)."""
    lanes, full = cfg['lanes'], cfg.get('full')
    fixtures = '' if cfg.get('only') == 'release-compile' else ', case runner'
    if fixtures and table_fixture():
        fixtures += ' and C table fixture'
    release_build = (True, 'ReleaseSafe -Dverify-lowered=true kova' + fixtures)
    rows = {
        'zig-fmt': (True, 'zig fmt --check on tracked Zig files outside vendor/'),
        'debug-units': (True, 'Debug units; installs the Debug kova'
                        + ('' if subject(cfg, 'kova-check') else ' for kova-check')),
        'python-tests': (True, '; '.join(
            ['gate/ and tools/ Python unit tests, private references in every file, every lint, probe C hosts'] +
            [f'{folder}: {"; ".join(why)}' for folder, why in python_suites(cfg).items()])),
        'kova-check': (True, '`kova check` of every selected case on the Debug kova'),
        'release-build': release_build,
        'case-containment': (True, 'cgroup v2 delegation and case cleanup'),
        'case-classes': (True, 'case inventory'),
        'cases': (True, 'ordinary pass, executable cases'),
        'cases-diagnostics': (True, 'ordinary pass, diagnostic-only cases, CC=gcc'),
        'checking-heap': (True, f'cases matching {", ".join(cfg.get("heap_filter", ()))} and executable cases changed since '
                          + cfg['base'][:12]),
        'difftest': (True, 'seeds 0..127 against the recorded results'
                     + ('; lowered verification' if development_group(cfg, 'difftest') else '')),
        'test-slow': (support.test_slow,
                      ('Debug slow units' if support.test_slow else 'build.zig defines no test-slow')),
        'check-docs': (True, 'verify every docs/*.md file and ```kova code block'),
    }

    def triggered(lane, what):
        if lane not in lanes:
            return False, 'not triggered'
        return True, f'{what}; ' + '; '.join(lanes[lane])

    sanitized = ', '.join(cfg.get('sanitized_filter', ()))
    rows['sanitized-runtime'] = triggered('sanitized-runtime', f'deduplicated, cases matching {sanitized}' + (
        ', host-only, sanitizer-only and executable cases' if full else ' and executable cases')
        + ' changed since ' + cfg['base'][:12])
    if cfg.get('all_cases'):
        rows['checking-heap'] = (True, 'every executable case')
        rows['sanitized-runtime'] = triggered('sanitized-runtime', 'every executable case')
    rows['written-static'] = triggered('written-static', 'program actions of executable cases')
    for lane in CASE_LANES:
        if lane in rows and development_group(cfg, lane):
            run, reason = rows[lane]
            rows[lane] = run, reason + '; lowered verification'
    probes = probe_plan(cfg, support)
    rows['native-probes'] = (True, 'flags: ' + (' '.join(probes[0]) or 'none, every probe') + '; ' +
                             '; '.join(dict.fromkeys(lanes.get('native-probes', []) + lanes.get('runtime-probes', [])))
                             ) if probes else (False, 'not triggered')
    rows['release-units'] = triggered('release-units', 'ReleaseSafe units')
    rows['native-accept'] = triggered('native-accept', 'traced native acceptance, both program tiers')
    rows['bench'] = triggered('bench', f'{len(BENCHMARKS)} benchmark status builds' +
                              ('; development compiler with lowered verification' if development_group(cfg, 'bench') else ''))
    rows['tls-suites'] = triggered('tls-suites', 'every default suite and fuzz target')
    rows['hand-probes'] = triggered('hand-probes', 'hand-written soundness probes in all required modes')
    fuzz = cfg.get('ownership_fuzz') or 0
    rows['ownership-fuzz'] = triggered('ownership-fuzz', f'{fuzz} chunk(s) of five minutes' + ' side by side' * (fuzz > 1) + ', from seed(s) '
                                       + ', '.join(str(i * OWNERSHIP_FUZZ_STRIDE) for i in range(fuzz)))
    start = cfg.get('value_fuzz_start', 0)
    rows['value-fuzz'] = triggered('value-fuzz', 'the decline set, then ' + (
        f'{VALUE_FUZZ_CHUNKS} chunks of five minutes side by side, from seeds '
        + ', '.join(str(start + i * VALUE_FUZZ_STRIDE) for i in range(VALUE_FUZZ_CHUNKS)) if full
        else f'seeds {VALUE_FUZZ_SEEDS}'))
    rows['matrix'] = triggered('matrix', 'every row soundness/gen.py writes, in all required modes')
    rows['runtime-conformance'] = triggered('runtime-conformance', "the runtime's C suite built and run on this "
                                            'machine, for ' + ', '.join(conformance_targets()))
    rows['c-table-parity'] = (True, 'C declaration and include receipt bytes against ' +
                              ('native Zig fixture' if table_fixture() else 'reviewed vectors'))
    rows['core'] = (True, 'core route lint and executable agreement checks')
    # On the lane's own machine it runs in place: nothing to reach.
    here = target_cases().IN_PLACE_LANE
    for lane, pages in REMOTE_TARGET_LANES.items():
        why = ('every case\'s programs built for linux-arm64 and run natively '
               + ('on this machine' if lane == here else
                  f'in the arm64 Linux VM ({pages}-page kernel) through tools/remote_run.py')
               + ', against tests/targets/linux-arm64.txt, then the native probes '
               "but those whose header says x86-64-only, and difftest seeds 0..127"
               + ('' if lane == here else '; an unreachable Mac fails it' if lane in REMOTE_REQUIRED
                  else '; an unreachable Mac skips it as not run'))
        rows[lane] = (True, why) if lane == 'linux-arm64' else triggered(lane, why)
    rows['macos-arm64'] = (True, 'the ordinary pass of ' + (
                               'a sample of the cases (each pass over 3 a subject of those its ratchet names as '
                               'passing; full: every case)' if sampled(cfg, 'macos-arm64') else 'every case') + ' '
                           + ('on this machine' if here == 'macos-arm64' else 'on the Mac through tools/remote_run.py')
                           + ', against '
                           'tests/targets/macos-arm64.txt, and its written pass (`--mode=written-static`, kova\'s own '
                           'Mach-O linker), against tests/targets/macos-arm64-written.txt, and its checking-heap pass '
                           '(`--mode=checked-heap`), against tests/targets/macos-arm64-checked-heap.txt, then the native '
                           'probes but those tools/target_cases.py skips '
                           'there, difftest seeds 0..127 and the unit tests' + (
                               ', and the TLS suites that run on macOS' if cfg.get('tls_suites') else '')
                           + ('' if here == 'macos-arm64' else '; an unreachable Mac fails it'))
    for lane, why in (
            ('incremental', 'body keys against result hashes over pairs of trees'),
            ('check-cache', 'development checks of every case: cold, verify every hit, reuse'),
            ('fragment-cache', 'development fragments of every case: cold, verify every hit, reuse'),
            ('std-pack-build', 'ReleaseFast kova with native hosted and written std packs and case runner'),
            ('std-pack', 'Python native case pass with verified candidate packs' if development_group(cfg, 'std-pack')
             else 'native case pass with reference packs; candidate qualification pending'),
            ('std-pack-diff', 'every packed development fragment against source, by form and symbol'),
            ('std-prefix-diff', 'installed std declarations image vs the same rows produced without it, in both tiers, with and without packs and caching'),
            ('release-compile', 'Python runner: ordinary release compilations, chunks of 24' +
             ('; development compiler with lowered verification' if development_group(cfg, 'release-compile') else '')),
            ('core-acceptance', 'executed shape probes in both tiers with lowered verification'),
            ('core-lox', 'native Lox interpreter against frozen outputs with heap checks and ASan'),
            ('facts', 'checked-body census of the corpus and the benchmark builds'),
            ('facts-probes', 'ownership and native probes'),
            ('facts-matrix', 'facts census for every generated soundness verdict'),
            ('facts-value', 'fixed value generator seeds')):
        rows[lane] = triggered(lane, why)
    if subject(cfg, 'kova-check'):
        rows['kova-check'] = (True, '`kova check` of every selected case on the candidate')
    if cfg.get('compiler') == 'development':
        mode = cfg.get('command_qualification', DEFAULT_COMMAND_MODE)
        rows['compiler-package'] = (True, 'development bootstrap: build and test compiler/, verify candidate facts census, '
                                    f'formatter, command ratchet ({mode}), check inventories and receipts')
    required = partial(prerequisites, cfg=cfg)
    if only := cfg.get('only'):
        needed = required(only)
        if only == target_cases().IN_PLACE_LANE:  # a target's machine: its lane, and what every machine runs
            needed |= EVERY_MACHINE
        rows = {lane: (run, why) if lane in needed
                else (False, '--only ' + only) for lane, (run, why) in rows.items()}
    rows.update((lane, (False, why)) for lane, (run, _) in rows.items() if run and (why := not_here(lane)))
    # The native ReleaseSafe build is also needed wherever one of its consumers runs.
    if not rows['release-build'][0] and any(run and 'release-build' in required(lane)
                                            for lane, (run, _) in rows.items()):
        rows['release-build'] = release_build
    if reference := cfg.get('reference_prefix'):
        for lane in ('debug-units', 'release-build'):
            if rows[lane][0]:
                rows[lane] = False, f'single lane with installed reference tools: {reference}'
    if shard := cfg.get('shard'):
        rows = {lane: (run, why) if shard in lane_shards(lane) else (False, 'other shard')
                for lane, (run, why) in rows.items()}
    if taken := cfg.get('reuse'):
        rows.update(dict.fromkeys(taken['lanes'], (False, 'reused from main ' + Path(taken['directory']).name[:12])))
    return rows


def conformance_targets():
    """runtime-conformance's targets here: the host's C library, and on Linux the processor's musl, which the static
    bundle links."""
    return ['host', *([f'{platform.machine()}-linux-musl'] if sys.platform == 'linux' else [])]


# The lanes that run `kova-threads`: the threaded probes. Cases build with `kova` alone, on the backend
# it selects (tests/cases/README.md).
THREADED = ('native-probes', 'facts-probes')


def needs_threads(cfg):
    # The prepare job builds the pair once for the probes worker. All three
    # hosted selections (runtime subset, fast and full) use threaded variants.
    if cfg.get('shard') not in (None, 'bootstrap', 'probes'):
        return False
    if only := cfg.get('only'):
        return only in THREADED
    return bool(set(cfg.get('lanes', ())) & {*THREADED, 'runtime-probes'})


def probe_names(flags):
    options = dict(flag.split('=', 1) for flag in flags)
    probes = target_cases().load_probe_runner().discover(ROOT / 'tests/probes', options.get('--filter'),
                                                        tier=options.get('--tier', 'full'))
    return [probe.name for probe in probes]


CASE_LANES = ('cases', 'sanitized-runtime', 'cases-diagnostics', 'checking-heap', 'written-static',
              'release-compile')
# Single-lane diagnostics can consume installed fixtures instead of building them.
INSTALLED_LANES = {'kova-check', 'difftest', 'core', 'c-table-parity', 'cases', 'cases-diagnostics', 'checking-heap'}
CANDIDATE_LANES = {
    *INSTALLED_LANES, 'core-acceptance', 'core-lox', 'check-docs', *THREADED, 'native-accept', 'bench', 'tls-suites',
    'incremental', 'check-cache', 'fragment-cache', 'hand-probes', 'ownership-fuzz',
    'value-fuzz', 'matrix', 'facts', 'facts-matrix', 'facts-value', *CASE_LANES, *STD_CASES,
}

DEVELOPMENT_LANES = CANDIDATE_LANES | {'compiler-package'}


ORDINARY = ('cases', 'cases-diagnostics')

# Full groups with a development subject. Core still needs the reference LLVM oracle.
FULL_NATIVE = {*CASE_LANES, 'bench', 'core', 'core-acceptance', 'core-lox', 'difftest', 'facts', 'facts-matrix', 'facts-value', 'hand-probes',
               'matrix', 'native-accept', 'std-pack', 'tls-suites', *THREADED}


def development_roles(tier, only, host='linux-x86_64'):
    """Default subjects, saved with the plan so a resume checks the same selection."""
    if host != 'linux-x86_64':
        if host == 'linux-arm64' and tier == 'full' and only in (None, '', host, 'std-pack'):
            return {'development_groups': ['std-pack']}
        return {}
    if tier == 'main' and (not only or only in DEVELOPMENT_LANES):
        return {'compiler': 'development'}
    if tier == 'full' and (not only or only in FULL_NATIVE):
        supported = CANDIDATE_LANES - {'std-pack-diff', 'std-prefix-diff'}
        if unsupported := FULL_NATIVE - supported:
            raise ValueError(f'unsupported development groups: {sorted(unsupported)}')
        return {'development_groups': [only] if only else sorted(FULL_NATIVE)}
    return {}


# The target lanes on the Mac's arm64 Linux VM, with its kernel's page size; tools/target_cases.py runs them, and
# the one on the Mac itself.
REMOTE_TARGET_LANES = {'linux-arm64': '4 KiB', 'linux-arm64-16k': '16 KiB'}
# A target lane with a route to the Mac (KOVA_REMOTE_HOST; without one it is planned as not run here, not_here)
# that can't reach it (the Mac or its VM unreachable) is never passed: one named here fails, so main can't pass
# without it; another (linux-arm64 is no supported target yet) is skipped as "not run".
REMOTE_REQUIRED = {'macos-arm64'}
# The target lanes `main` runs over a sample of their cases (tools/target_cases.py --sample: each pass over 3 cases a
# subject of those its ratchet names as passing, the probes, difftest and unit tests whole), judged on those cases
# alone; `full` runs them whole. The macOS lane: every case of its three passes takes about an hour of a hosted
# macOS runner (3 cores), and `main` runs every 30 minutes; the sample's three passes take about 2 minutes there, the
# whole job about 16.
MAIN_SAMPLE = {'macos-arm64'}
REMOTE_NOT_RUN = 75
# How not_here's reasons start.
NOT_HERE = 'not run here'


def not_here(lane):
    """Why this machine doesn't run `lane`, or None when it does. One rule for every machine: a lane of x86-64 Linux
    needs x86-64 Linux; a target lane runs in place on its own machine (tools/target_cases.py IN_PLACE_LANE), else on
    the target's machine through tools/remote_run.py when there is a route to the Mac (KOVA_REMOTE_HOST), else not
    here. So GitHub's x86-64 runner leaves the target lanes to the runners of their targets, which run them in place.
    A lane of EVERY_MACHINE runs on any."""
    if lane in EVERY_MACHINE:
        return None
    remote = target_cases().REMOTE_LANES.get(lane)
    if remote is None:
        here = target_cases().host_target()
        return None if here == 'linux-x86_64' else f'{NOT_HERE}: it needs x86-64 Linux, not {here}'
    if lane == target_cases().IN_PLACE_LANE or os.environ.get('KOVA_REMOTE_HOST'):
        return None
    pages = target_cases().PAGE_SIZES.get(remote.host)
    return (f'{NOT_HERE}: no route to the Mac (KOVA_REMOTE_HOST unset), and this is no {remote.target} machine'
            + (f' with {pages // 1024} KiB pages' if pages else ''))


def sampled(cfg, lane):
    """Whether the plan `cfg` runs target lane `lane` over a sample of its cases (MAIN_SAMPLE)."""
    return lane in MAIN_SAMPLE and not cfg.get('full')


def left_to_others(cfg, support):
    """The lanes of the plan `cfg` this machine leaves to others (not_here). A pass of the rest is this machine's
    share of the tier, not the tier's: it never moves the tier's green ref."""
    return sorted(lane for lane, (run, why) in plan(cfg, support).items() if not run and why.startswith(NOT_HERE))


def target_lane(g, lane, tls=False, sample=False):
    """A target lane on the target's machine: tools/target_cases.py runs it there and judges it against the
    ratchet; `tls`: the TLS suites run too, where the target has them; `sample`: each pass over its sample."""
    g.start(lane)
    report = g.artifacts / lane / 'cases.jsonl'
    tc = target_cases()
    target = tc.REMOTE_LANES[lane].target
    native = tc.NATIVE[target]
    in_place = lane == tc.IN_PLACE_LANE
    tls = tls and bool(native.tls)
    step = g.run(lane, 'run', [sys.executable, '-B', ROOT / 'tools/target_cases.py', 'remote', lane, report, '--first',
                               *(['--tls'] if tls else []), *(['--sample'] if sample else [])], cwd=ROOT,
                 cap=IN_PLACE_WALL_CAP if in_place else REMOTE_WALL_CAP,
                 cpus=CASE_JOBS if in_place else 1)
    if step.rc == REMOTE_NOT_RUN and lane not in REMOTE_REQUIRED:
        g.skip(lane, next((line.strip() for line in step.summary if 'not run' in line), 'not run: the Mac is out of reach'))
        return True
    name = re.escape(target)
    required = [('target host:', r'target host: .+'),
                *((f'target cases: {p.ratchet}:', rf'target cases: {re.escape(p.ratchet)}: \d+ passed .+'
                   + (r'; a sample: \d+ of the \d+ cases .+' if sample else ''))
                  for p in native.passes),
                ('target probes:', rf'target probes: {name}: \d+ passed, .+'), ('difftest:', verdicts.DIFFTEST)]
    g.compilers[lane] = [line for line in step.summary if line.startswith(('compiler: zig-target ', 'compiler: seed-target '))]
    binaries = ['zig-target kova', 'zig-target kova-threads']
    if in_place and tc.hosted_seed(target):
        binaries.append('seed-target kova')
    for binary in binaries:
        start = f'compiler: {binary} '
        required.append((start, start + r'sha256=[0-9a-f]{64} version=.+'))
    if native.units:
        required.append(('target units:', rf'target units: {name}: passed'))
    if tls:
        required += [(None, pattern) for suite in native.tls
                     for pattern in ([verdicts.fuzz(t) for t in verdicts.FUZZ_TARGETS] if suite == 'fuzz'
                                     else [verdicts.TLS[suite]])]
        required.append(('target tls-suites:', rf'target tls-suites: {name}: \d+ passed, 0 failed.*'))
    failures = step.errors() + [v for v in (verdicts.require(step.summary, pattern, candidates=start)
                                            for start, pattern in required) if v]
    if failures:
        g.alarm(lane, 'run', failures)
    g.finish(lane, failures)
    return not failures


def prerequisites(lane, *, cfg):
    needed = {lane}
    if lane in (*CASE_LANES, 'facts', 'facts-probes'):
        needed.add('case-containment')
    if lane == 'sanitized-runtime' and cfg.get('full') or lane in ORDINARY:
        needed.add('case-classes')
    # Shared containment still uses the installed runner in a mixed full run.
    mixed = cfg.get('development_groups') and 'case-containment' in needed
    if native_only(cfg) or (native_lane(cfg, lane) and not mixed):
        return needed
    if lane == 'kova-check':
        needed.add('debug-units')
    if lane in STD_CASES:
        needed.add('std-pack-build')
    if (needed & {'case-containment', 'case-classes'} or lane in (
            'difftest', 'native-probes', 'native-accept', 'bench', 'tls-suites', 'incremental', 'check-cache', 'fragment-cache', 'hand-probes', 'ownership-fuzz',
            'value-fuzz', 'matrix', 'c-table-parity', 'core', 'core-acceptance', 'core-lox', 'facts', 'facts-matrix', 'facts-value')):
        needed.add('release-build')
    return needed


def needs(lane, *, cfg, release, builds):
    """The lanes `lane` waits for: the builds, containment and inventory it reads (prerequisites), with
    the Debug units before what shares their install. `release`: the run builds the ReleaseSafe kova;
    `builds`: the optimised builds the machine runs at once (host_slots)."""
    lane = group(lane)
    # With one build slot, start the compiler most lanes need first.
    if lane == 'std-pack-build':
        return {'release-build'} if release and builds == 1 else set()
    if lane in ('release-build', 'debug-units', 'python-tests'):
        return set()  # each builds what it uses
    # release-units builds its own tests too, but after release-build: the compilers come first for the build slots.
    if lane in ('case-containment', 'case-classes', 'check-docs', 'release-units') and not native_lane(cfg, lane):
        return {'release-build'} if release else set()
    if lane == 'test-slow':
        return {'debug-units'}
    return prerequisites(lane, cfg=cfg) - {lane}


def available_lanes(tier):
    excluded = {'compiler-package'} if tier == 'full' else routing().FULL_ONLY
    return tuple(lane for lane in ORDER if lane not in excluded)


def lane_rows(cfg, support):
    """plan()'s rows without why each lane was triggered: what each lane runs, to compare two plans."""
    return plan(dict(cfg, lanes=dict.fromkeys(cfg['lanes'], []), python=dict.fromkeys(cfg.get('python', {}), []),
                     reuse=None), support)


def compatible_verdicts(directory):
    """Read only verdicts judged by this driver."""
    try:
        saved = json.loads((directory / 'verdicts.json').read_text())
    except (OSError, ValueError):
        return None
    return saved if isinstance(saved, dict) and saved.get('driver') == DRIVER else None


def reuse(cfg, support, main):
    """The lanes of the whole plan `cfg` to take from `main`, the directory of `main`'s run on the same
    commit: each planned there with an equal row and passed, and needed by no lane that runs. A
    prerequisite of a lane that runs, and the other lane of the ordinary pass, run too. Nothing is
    taken if another driver judged main's lanes: both rows come from this one.
    None if there are none; else main's directory, receipts folder and each reused lane's CPU-s."""
    saved = compatible_verdicts(main)
    if saved is None:
        return None
    try:
        previous = read_plan(main, main.name)
        if previous.get('compiler') != cfg.get('compiler'):
            return None
        theirs = lane_rows(previous, support)
        verdicts, receipts = saved['lanes'], saved['receipts']
    except (OSError, ValueError, KeyError, TypeError):
        return None
    ours = lane_rows(cfg, support)
    reused = {lane for lane, row in ours.items()
              if row[0] and theirs.get(lane) == row and verdicts.get(lane, (None,))[0] == 'pass'
              and subject(previous, lane) == subject(cfg, lane)
              and (not subject(cfg, lane) or previous.get('builder') == cfg.get('builder'))}
    while True:
        runs = {lane for lane, (run, _) in ours.items() if run} - reused
        if runs & set(ORDINARY):
            runs.update(ORDINARY)
        needed = set().union(runs, *(prerequisites(lane, cfg=cfg) for lane in runs))
        if not needed & reused:
            break
        reused -= needed
    if not reused:
        return None
    return dict(directory=str(main), receipts=receipts,
                compilers={lane: saved['compilers'][lane] for lane in reused},
                lanes={lane: verdicts[lane][1] for lane in sorted(reused)})


def link(source, target):
    """Hard-link the file or folder `source` at `target`; copy across file systems."""
    def one(src, dst):
        try:
            os.link(src, dst)
        except OSError:
            shutil.copy2(src, dst)

    if source.is_dir():
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(source, target, symlinks=True, copy_function=one)
    else:
        target.unlink(missing_ok=True)
        one(source, target)


def configure(tier, only, changed, previous, *, branch=False):
    """The plan of a run."""
    full = tier == 'full' or branch
    # Without a usable range, run every routed lane, not the full-only lanes.
    wide = not changed.paths or not routing().matches(changed)
    if wide and not full:
        lanes = {lane: ['no routable changes'] for lane in routing().GATE_TRIGGERED}
    else:
        lanes = routing().gate_lanes(changed, full=full)
    # A target's own machine runs its lane alone (test.py's --only), as the whole tier's: with the TLS suites where the
    # tier has them.
    tls_suites = 'tls-suites' in lanes if not only or only == target_cases().IN_PLACE_LANE else only == 'tls-suites'
    if only:
        lanes.setdefault(only, ['--only ' + only])
    # A case mode's lane adds the routed cases of a route that leaves that mode to main; full, every such route's.
    routed = routing().main_cases(changed, full=full or wide)
    config = dict(base=changed.base, tier=tier, branch=branch, full=full, only=only, slowest=10,
                  lanes=lanes, all_cases=wide, python=routing().python_suites(changed, full=full or wide),
                  heap_filter=[*DEFAULT_SCOPE.split(','), *routed.get('checked-heap', ())],
                  sanitized_filter=[*DEFAULT_SCOPE.split(','), 'channels_crawler',
                                    *routed.get('sanitized-runtime', ())],
                  tls_suites=tls_suites,
                  ownership_fuzz=4 if full else 1, value_fuzz_start=value_fuzz_start(datetime.date.today()))
    if previous.is_file():
        config['previous'] = class_counts(json.loads(line) for line in previous.read_text().splitlines())
    return config


def tier_title(cfg):
    tier = cfg.get('tier', 'full' if cfg.get('full') else 'main')
    return tier + (' --branch' if cfg.get('branch') else '')


def headline(cfg, changed, head, *, dry=False):
    """One line: the tier, base to candidate, the changed paths' routes, and any scope."""
    title = tier_title(cfg) + (' (dry run)' if dry else '')
    line = routing().headline(title, changed, routing().matches(changed), head[:12])
    if cfg.get('compiler'):
        line += f" · compiler {cfg['compiler']}"
    if groups := cfg.get('development_groups'):
        line += ' · ' + ', '.join(groups) + ': development compiler'
    if reference := cfg.get('reference_prefix'):
        line += f' · reference tools {reference}'
    return line + (f' · only {cfg["only"]}' if cfg.get('only') else '')


def print_plan(cfg, support, changed, *, sha, verbose=False):
    rows = plan(cfg, support)
    print(headline(cfg, changed, sha, dry=True))
    if verbose:
        for path in changed.paths:
            print(f'  {path}')
    skipped = []
    reused = (cfg.get('reuse') or {}).get('lanes', {})
    runs = {lane for lane, (run, _) in rows.items() if run}
    commands, builds = host_slots()
    if verbose:
        print(f'{commands} commands at once, at most {builds} of them optimised builds; '
              'a lane starts once the lanes it runs after have passed, then the longest first')
    rank = lane_rank(cfg)
    for title, lanes in STAGES:
        if verbose:
            print(f'{title}:')
        for lane in sorted(lanes, key=rank) if 'lane_order' in cfg else lanes:
            if lane == 'compiler-package' and lane not in rows:
                continue
            run, why = rows[lane]
            if lane in reused:
                cpu = reused[lane]
                print(f'  reuse {lane:<19} {why}' + ('' if cpu is None else f' ({cpu:.0f} CPU-s)'))
            elif run or verbose:
                after = sorted(needs(lane, cfg=cfg, release='release-build' in runs, builds=builds) & runs,
                               key=rank)
                print(f'  {"run " if run else "skip"}  {lane:<19} {why}' + (f' · after {", ".join(after)}' if run and after else ''))
            else:
                skipped.append(lane)
    if reused:
        cpu = sum(filter(None, reused.values()))
        print(f'  reused: {len(reused)} lanes passed in main {Path(cfg["reuse"]["directory"]).name[:12]}, '
              f'{cpu:.0f} CPU-s of its run')
    if skipped:
        print('  skip: ' + ', '.join(skipped))


def ordinary_rows(coverage, lanes, executable, diagnostics, shard, failed=()):
    """Check each partition before merging: a union alone would hide an overlap."""
    rows = {}
    for lane, names in (('cases', executable), ('cases-diagnostics', diagnostics)):
        if lane in lanes:
            expected = case_slice(names, shard) if shard else names
            # A red chunk can lack rows. Keep its partial report for diagnosis.
            if lane not in coverage or (lane not in failed and coverage[lane].keys() != expected):
                raise ValueError(f'{lane}: ordinary receipts disagree with the case inventory')
            rows.update(coverage[lane])
    return rows


def batch(g):
    cfg = g.config
    prefix = g.prefix
    debug = g.tmp / 'debug'
    packed = g.tmp / 'std-pack'
    kova = partial(compiler, g, prefix)
    support = Support.at(g.sha)
    rows = plan(cfg, support)
    reused = (cfg.get('reuse') or {}).get('lanes', {})
    for lane, (run, why) in rows.items():
        if lane in reused:
            g.reuse(lane)
        elif not run:
            g.skip(lane, why)
    if set(ORDINARY) <= reused.keys():
        link(Path(cfg['reuse']['directory']) / 'ordinary-cases.jsonl', g.directory / 'ordinary-cases.jsonl')
    runs = {lane for lane, (run, _) in rows.items() if run}
    if 'zig-fmt' in runs:
        paths = list(tracked_zig_files())
        if not paths:
            g.skip('zig-fmt', 'no tracked Zig files outside vendor/')
        elif not g.check('zig-fmt', routing().zig_fmt_command(paths), validate=lambda _: ()):
            raise ValueError('Zig format check failed')

    scope, diag, changed = set(), set(), set()
    check_paths = {}
    if runs.intersection((*CASE_LANES, 'facts', 'kova-check', 'check-cache', 'fragment-cache', 'case-classes', *STD_CASES)):
        scope = case_names(git('ls-files', '-z', '--', 'tests/cases/'))
        if not scope:
            raise ValueError('no cases in the checkout')
        paths = case_paths(g.root)
        missing = sorted(n for n in scope if n not in paths or not (paths[n] / 'expected.txt').is_file())
        if missing:
            raise ValueError('missing expected.txt: ' + ', '.join(missing))
        check_paths = {name: paths[name] for name in scope}
        changed = scope if cfg.get('all_cases') else changed_cases(cfg['base'], scope)
        diag = {n for n in scope if diagnostic_only(paths[n])}

    def zig(lane, *args, into=prefix, optimize='ReleaseSafe', install=(), clean_prefix=False, units=False):
        flags = [f'-Doptimize={optimize}']
        if cfg.get('shard') == 'fixtures':
            flags.append('-Dcpu=baseline')  # consumed on other x86-64 runners
        if optimize == 'ReleaseSafe':
            flags.append('-Dverify-lowered=true')

        def validate(lines):
            yield verdicts.build(lines, units)
            for name in install:
                path = into / 'bin' / name
                if not path.is_file() or not os.access(path, os.X_OK):
                    yield f'missing installed executable: {path}'

        def clear_install():
            if into.exists():
                shutil.rmtree(into)

        # An optimized unit-test run is mostly an optimized compile of the whole compiler,
        # minutes of one core: it takes a build's cap, as a suite's would fail it on a busy host.
        return g.check(lane, ['zig', 'build', *args, '--summary', 'all', '-p', into, *flags],
                       validate=validate, cwd=ROOT, kind='test' if optimize == 'Debug' else 'build',
                       prepare=clear_install if clean_prefix else None)

    runner = case_runner(g)
    controls = PYTHON_RUNNER in runner
    confirmation = 'cases: watchdog controls passed' if controls else 'cases: cgroup v2 containment ready'
    fixtures = () if cfg.get('only') == 'release-compile' else ('cases-runner', *table_fixture())
    jobs = {
        'debug-units': partial(zig, 'debug-units', 'test-units', 'install', into=debug, optimize='Debug',
                               install=('kova',), clean_prefix=True, units=True),
        'std-pack-build': partial(zig, 'std-pack-build', 'install', 'cases-runner',
                                  into=packed, optimize='ReleaseFast', install=('kova', 'cases'), clean_prefix=True),
        'python-tests': partial(python_tests, g),
        'compiler-package': partial(compiler_package, g, kova('compiler-package')),
        'kova-check': partial(kova_check, g, prefix if cfg.get('reference_prefix') else debug, check_paths),
        'check-cache': partial(kova_check, g, prefix, check_paths, 'check-cache'),
        'fragment-cache': partial(kova_check, g, prefix, check_paths, 'fragment-cache'),
        # The builds share the install folder, emptied before they start.
        'release-build': partial(zig, 'release-build', 'install', *fixtures,
                                 install=('kova', 'cases', *table_fixture()) if fixtures else ('kova',)),
        'case-containment': partial(g.check, 'case-containment',
                                    [*runner, '--check-containment' if controls else '--check-cgroups'],
                                    validate=lambda lines: [None if confirmation in lines else 'missing ' + confirmation]),
    }
    classes = {}

    def inventory():
        classes.update(case_classes(g, scope))
        if development_group(cfg, 'sanitized-runtime'):
            # A misclassified case could disappear from a standalone sanitizer
            # selection before the chunk validator ever sees its receipt.
            for name in scope:
                if classes[name]['class'] != case_files.case_class(check_paths[name]):
                    raise ValueError(f'{name}: wrong case class in inventory')
        g.finish('case-classes')
        return True

    jobs['case-classes'] = inventory
    stops = {lane: 'Stage 0 is red' for lane in STAGES[1][1]} | {
        'std-pack-build': 'native std pack build failed',
        'release-build': 'ReleaseSafe compiler/runner build with lowered verification failed',
        'case-containment': f'delegated cgroup v2 containment required; see {g.artifacts / "case-containment/run.log"}'}
    probe_timings = g.artifacts / 'native-probes/probes.tsv'
    executable = scope - diag
    full = cfg.get('full')

    def case_lanes():
        # Audit the ordinary pass, including lowering. Recompute hits so no cached body skips the audit.
        contain = {'KOVA_INTERNAL_CONTAIN': '1', 'KOVA_CACHE_VERIFY': '1'}
        lanes = [Lane('cases', executable, 18, env=contain)]
        if 'sanitized-runtime' in runs:
            lanes.append(Lane('sanitized-runtime', sanitized_cases(executable, cfg['sanitized_filter'], changed,
                                                                   classes if full else None), 9, 'sanitized-runtime'))
        lanes += [Lane('cases-diagnostics', diag, 42, env={**contain, 'CC': 'gcc'}),
                  Lane('checking-heap', (select(scope, cfg['heap_filter']) | changed) - diag,
                       size=24, route='checked-heap'),
                  Lane('written-static', executable, 48, 'written-static'),
                  Lane('release-compile', scope, 24, 'release-compile')]
        selected = [lane for lane in lanes if lane.name in runs]
        if shard := cfg.get('shard'):
            selected = [replace(lane, names=case_slice(lane.names, shard)) for lane in selected]
        return CaseLanes(g, selected, CASE_JOBS)

    checks = {}
    if 'difftest' in runs:
        verified = development_group(cfg, 'difftest')
        flags = ['--verify-lowered'] if verified else []
        pattern = verdicts.DIFFTEST + ('; lowered verification' if verified else '')
        checks['difftest'] = partial(
            g.check, 'difftest', [sys.executable, ROOT / 'tools/difftest.py', kova('difftest'),
                                  '--seeds=0..127', f'--output={g.artifacts / "difftest/failures"}', *flags], cwd=ROOT,
            validate=lambda lines, p=pattern: [verdicts.require(lines, p, candidates='difftest:')])
    if 'test-slow' in runs:
        checks['test-slow'] = partial(zig, 'test-slow', 'test-slow', into=debug, optimize='Debug', units=True)
    if 'check-docs' in runs:
        if 'release-build' not in runs and not subject(cfg, 'check-docs'):
            checks['check-docs'] = partial(
                g.check, 'check-docs', ['zig', 'build', 'check-docs', '--summary', 'all',
                                       '-p', debug, '-Dverify-lowered=true'],
                validate=lambda lines: [verdicts.build(lines), verdicts.require(lines, verdicts.CHECK_DOCS)])
        else:
            def docs():
                if 'release-build' not in runs and not cfg.get('shard'):
                    # Standalone check-docs also runs the integration tests in build.zig.
                    g.start('check-docs')
                    step = g.run('check-docs', 'integration', [sys.executable, ROOT / 'tools/check_docs_integration.py', kova('check-docs')])
                    if errors := step.errors():
                        g.alarm('check-docs', 'integration', errors)
                        g.finish('check-docs', errors)
                        return False
                return g.check('check-docs', [sys.executable, ROOT / 'tools/check_docs.py', kova('check-docs')], cwd=ROOT,
                               validate=lambda lines: [verdicts.require(lines, verdicts.CHECK_DOCS)])

            checks['check-docs'] = docs
    if 'native-probes' in runs:
        flags, every = probe_plan(cfg, support)
        # A slot for each probe it runs at once: a command's scope gets an even share of the CPUs, and a probe's
        # 150 s wall limit needs about a CPU (a case's limits suit a third). Holding one, on a 4-CPU runner beside
        # three other commands, 6 of 118 probes ran out of time.
        checks['native-probes'] = partial(
            g.check, 'native-probes', [sys.executable, ROOT / 'tests/probes/run.py', kova('native-probes'),
                                       f'--jobs={CASE_JOBS}', f'--timings={probe_timings}', *flags],
            cwd=ROOT, cpus=CASE_JOBS, env={'KOVA_PROBE_RELEASE': str(kova('native-probes'))}, evidence=(probe_timings,),
            validate=partial(verdicts.probe_receipts, timings=probe_timings, names=probe_names(flags), every=every))
    if 'release-units' in runs:
        checks['release-units'] = partial(zig, 'release-units', 'test-units', units=True)
    if 'native-accept' in runs:
        verify = ['--verify-lowered'] if development_group(cfg, 'native-accept') else []
        for tier, flags in [('dev', []), ('release', ['--release'])]:
            lane = f'native-accept-{tier}'
            driver = kova(lane)
            checks[lane] = partial(g.check, lane,
                [sys.executable, ROOT / 'bench/native_accept.py', '--installed', driver, *verify, *flags],
                validate=partial(verdicts.acceptance, g.artifacts / lane / 'run.log', driver, g.sha, tier, bool(verify)))
    if 'bench' in runs:
        verify = ['--verify-lowered'] if development_group(cfg, 'bench') else []
        for name in BENCHMARKS:
            lane = f'bench-{name}'
            checks[lane] = partial(g.check, lane, [sys.executable, ROOT / 'tools/gate/extras.py',
                                  name, kova(lane), g.tmp / lane, *verify],
                                  validate=lambda lines, n=name: [verdicts.require(lines, re.escape(f'bench: {n} {tier}: pass'))
                                                                 for tier in benchmark_tiers(n)])
    if 'tls-suites' in runs:
        tools = ROOT / 'tools/tls_suites'
        verify = subject(cfg, 'tls-suites') == 'development'
        flags = ['--internal-verify-lowered'] if verify else []

        def tls(lane, script, pattern, *args):
            binary = kova(lane)
            actions = ['build --internal-verify-lowered --out-dir=. --release']
            if script == 'fuzz':
                actions[0] += ' --sanitize'
                actions.append('test --internal-verify-lowered --release')

            def validate(lines):
                yield verdicts.require(lines, pattern)
                if verify:
                    for action in actions:
                        prefix = f'tls compiler: {binary} {action} '
                        yield verdicts.require(lines, re.escape(prefix) + r'.+')

            checks[lane] = partial(g.check, lane, ['bash', tools / f'{script}.sh', binary, *flags, *args],
                                   kind='cases', suite_cap=True, validate=validate)

        for suite, pattern in verdicts.TLS.items():
            tls(f'tls-{suite}', 'x509_diff' if suite == 'x509' else suite, pattern)
        for target in verdicts.FUZZ_TARGETS:
            tls(f'tls-fuzz-{target}', 'fuzz', verdicts.fuzz(target), f'--targets={target}')
    for lane in STD_CASES:
        if lane in runs:
            checks[lane] = partial(pack_cases, g, packed, check_paths if development_group(cfg, lane) else scope, lane)
    if 'runtime-conformance' in runs:
        checks['runtime-conformance'] = partial(
            g.check, 'runtime-conformance', [sys.executable, '-B', ROOT / 'tools/runtime_conformance.py',
                                             *conformance_targets()], cwd=ROOT,
            validate=partial(verdicts.runtime_conformance, conformance_targets()))
    if 'c-table-parity' in runs:
        checks['c-table-parity'] = partial(
            g.check, 'c-table-parity', [sys.executable, '-B', ROOT / 'tools/selfhost/c_table_parity.py',
                                       g.artifacts / 'c-table-parity/fixture', kova('c-table-parity')], cwd=ROOT,
            validate=partial(verdicts.c_table, target_cases().host_target()))
    soundness_checks(g, kova, checks, runs)
    route_checks(g, prefix / 'bin/kova', checks, runs, check_paths)
    for lane in (*REMOTE_TARGET_LANES, 'macos-arm64'):
        if lane in runs:
            checks[lane] = partial(target_lane, g, lane, tls=bool(cfg.get('tls_suites')), sample=sampled(cfg, lane))

    jobs = {lane: job for lane, job in jobs.items() if lane in runs}
    release = 'release-build' in runs
    graph = {lane: needs(lane, cfg=cfg, release=release, builds=g.build_slots) for lane in [*jobs, *checks]}
    if case := [lane for lane in CASE_LANES if lane in runs]:
        cases = cache(case_lanes)

        def ordinary_pass():
            with ThreadPoolExecutor(max_workers=g.commands) as pool:
                coverage = cases().run(pool)
            ordinary = set(ORDINARY).intersection(case)
            failed = {lane for lane in ordinary if g.failed(lane)}
            rows = ordinary_rows(coverage, ordinary, executable, diag, cfg.get('shard'), failed)
            if any(row['class'] != classes[name]['class'] for name, row in rows.items()):
                raise ValueError('ordinary receipts disagree with the case classification')
            if len(ordinary) == len(ORDINARY):
                g.write_jsonl(g.directory / 'ordinary-cases.jsonl', (rows[n] for n in sorted(rows)))
            return True

        checks['case lanes'] = ordinary_pass
        graph['case lanes'] = set().union(*(needs(lane, cfg=cfg, release=release, builds=g.build_slots)
                                            for lane in case))
    # On a resumed run, what was red runs first, one at a time, and the rest only once it passes.
    retried = {lane: checks.pop(lane) for lane in sorted(checks, key=g.rank) if g.failed(lane)}
    if retried or any(any((g.directory / lane / 'failed-cases').glob('*')) for lane in case):
        def retry():
            for lane, check in retried.items():
                if not check():
                    g.stop_retry(lane)
            if case:
                cases().retry()
            return True

        for lane in checks:
            graph[lane].add('retry')
        checks['retry'], graph['retry'] = retry, set(jobs)
    jobs |= checks
    for lane, wanted in graph.items():
        g.needs[lane] = wanted & jobs.keys()
    for lane in case:
        g.needs[lane] = g.needs['case lanes']
    if release and prefix.exists():
        shutil.rmtree(prefix)
    dispatch(g, jobs, {lane: g.needs[lane] for lane in jobs}, stops)


def dispatch(g, jobs, needs, stops):
    """Run each job (lane → callable returning whether it passed) on a thread of its own as soon as every
    lane it needs (`needs`) has passed. A red lane in `stops` stops the run (Gate.stop), saying why; so
    does an error. Nothing starts after that. Raises the first error once every started job has ended."""
    passed, errors = {}, []
    cond = threading.Condition()

    def run(lane):
        ok = False
        try:
            with cond:
                while (any(n not in passed for n in needs[lane]) and all(passed.get(n, True) for n in needs[lane])
                       and not (g.stopping or g.interrupted)):
                    cond.wait(0.5)
            if all(passed.get(n) for n in needs[lane]) and not (g.stopping or g.interrupted):
                ok = bool(jobs[lane]())
                if not ok and lane in stops:
                    raise ValueError(stops[lane])
        except BaseException as exc:
            with cond:
                errors.append(exc)
            g.stop(str(exc))
        finally:
            with cond:
                passed[lane] = ok
                cond.notify_all()

    threads = [threading.Thread(target=run, args=(lane,), name=lane) for lane in sorted(jobs, key=g.rank)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    if errors:
        raise errors[0]


def pack_cases(g, prefix, scope, lane):
    """Prove the selected install's packs are usable before running the native pass."""
    g.start(lane)
    kova = compiler(g, prefix, lane)
    failures = []
    if lane == 'std-pack':
        candidate = development_group(g.config, lane)
        if candidate:
            step = g.run(lane, 'verify', [kova, '--internal-verify-std-packs', kova.with_name('kova-runtime')],
                         suite_cap=True)
            if failures := step.errors():
                g.alarm(lane, 'verify', failures)
                g.finish(lane, failures)
                return False
        # Most snapshots request release code. Prove that development tests and builds
        # actually take both packs, rather than silently falling back to embedded source.
        with tempfile.TemporaryDirectory(dir=g.tmp) as scratch:
            hello = shutil.copytree(g.root / 'tests/cases/programs/hello', Path(scratch) / 'hello')
            for cmd, form in [('test', 'hosted'), ('build', 'written')]:
                flags = ['--no-cache'] if candidate else []
                step = g.run(lane, cmd, [kova, cmd, *flags, '.'], cwd=hello, suite_cap=True,
                             env={'KOVA_INTERNAL_STD_PACK_STATS': '1', 'KOVA_TEST_FRESH': '1'})
                pattern = rf'std pack: {form} linked=([1-9]\d*)/([1-9]\d*) std operator graphs=\d+'
                error = verdicts.require(step.summary, pattern, lambda m: int(m[1]) <= int(m[2]), candidates='std pack:')
                failures += step.errors() or ([error] if error else [])
                if failures:
                    g.alarm(lane, cmd, failures)
                    g.finish(lane, failures)
                    return False
    modes = PREFIX_PASSES if lane == 'std-prefix-diff' else ('run',)
    for label in modes:
        failures += std_case_pass(g, prefix, scope, lane, label)
    g.finish(lane, failures)
    return not failures


def case_input(g, lane, scope):
    if subject(g.config, lane) or not zig_reference.MMAP_CASES.intersection(scope):
        return g.root / 'tests/cases', scope
    # Keep the runner and its exact receipt check on the same inventory.
    cases = g.tmp / (lane + '-cases')
    paths = case_paths(g.root)
    selected = {n: paths[n] for n in scope if n not in zig_reference.MMAP_CASES}
    if not cases.exists():  # prefix comparisons repeat against the same inputs
        stage_cases(selected, cases, sorted(selected))
    return cases, selected


def std_case_pass(g, prefix, scope, lane, label):
    env = {}
    if lane == 'std-prefix-diff':
        mode = label.removesuffix('-packed')
        packed = mode != label
        env['KOVA_INTERNAL_STD_PREFIX_DIFF'] = mode
        if not packed:
            env['KOVA_INTERNAL_NO_STD_PACK'] = '1'
    elif lane == 'std-pack-diff':
        env['KOVA_INTERNAL_STD_PACK_DIFF'] = '1'
    python = development_group(g.config, lane)
    runner = case_runner(g, lane) if python else [prefix / 'bin/cases']
    kova = compiler(g, prefix, lane)
    report = g.artifacts / lane / ('cases.jsonl' if label == 'run' else f'{label}.jsonl')
    diff = lane != 'std-pack'
    native = target_cases().NATIVE.get(target_cases().host_target())
    case_pass = native.passes[0] if native and not diff else None
    flags = ['--mode=check'] if diff else case_pass.flags if case_pass else []
    if python and not flags:
        flags = ['--mode=ordinary']
    cases, scope = case_input(g, lane, scope)
    step = g.run(lane, label, [*runner, kova, cases, *flags, f'--jobs={CASE_JOBS}',
                               f'--report={report}'], kind='cases', cap=IN_PLACE_WALL_CAP, evidence=(report,), env=env)
    failures = step.errors(allowed=(0, 1, 125) if case_pass else (0,))
    if python:
        import check_cases
        mode = 'written-static' if '--mode=written-static' in flags else 'ordinary'
        failures += check_cases.validate(report, scope, step.summary, mode, case_pass.ratchet if case_pass else None)
        if not case_pass:
            if failures:
                g.alarm(lane, label, failures)
            return failures
        scope = set(scope)
    try:
        rows = case_rows(report, scope)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        failures.append(str(exc))
    else:
        if case_pass:
            target = case_pass.ratchet
            ratchet = g.root / 'tests/targets' / f'{target}.txt'
            held = target_cases().parse_ratchet(ratchet.read_text()).on(qemu=False)
            problems, _, _ = target_cases().judge(target, rows, held, scope)
            failures += problems
            step.summary.append(target_cases().tally(target, rows, held))
        else:
            skipped = verdicts.target_skips(step.summary)
            if lane == 'std-pack-diff':
                skipped.update(p.parent.name for p in g.root.glob('tests/cases/*/*/internals.txt'))
            failures += check_rows(rows, None, skipped)
            failures += verdicts.cases(step.summary, 'check' if diff else None, len(scope))
        if diff:
            log = report.with_name(f'{label}.log')
            with log.open(errors='replace') as lines:
                if lane == 'std-prefix-diff':
                    failures += verdicts.prefix_diff(lines, rows, step.summary, mode, packed)
                else:
                    failures += verdicts.pack_diff(lines, rows, step.summary)
    if failures:
        g.alarm(lane, label, failures)
    return failures


def package_facts(g, lane, candidate):
    if g.compiler_roles.get(candidate) != 'candidate':
        return ['facts census requires the candidate compiler']
    receipts = []
    for case, command, *inventory in facts_check.WITNESSES:
        path = Path('tests/cases') / case / 'main.kova'
        work = g.tmp / lane / 'facts' / case
        reports, env = facts_check.census_env(work, {'XDG_CACHE_HOME': str(work / 'cache')})
        if command == 'build':
            # --no-cache bypasses the body cache, not installed packs. Count std helpers from source too.
            env['KOVA_INTERNAL_NO_STD_PACK'] = '1'
        source = work / path.name
        shutil.copyfile(g.root / path, source)
        step = g.run(lane, 'facts-' + work.name, [candidate, command, '--no-cache', source],
                     cwd=work, env=env, cap='300s')
        if errors := step.errors():
            return [f'{case}: {error}' for error in errors]
        if source.read_bytes() != (g.root / path).read_bytes():
            return [f'{case}: compiler rewrote facts input']
        try:
            report = facts_check.witness_report(reports, source, *inventory)
        except (OSError, ValueError, KeyError, TypeError) as error:
            return [f'{case}: invalid facts census: {error}']
        receipts.append(dict(candidate_sha256=g.identities[candidate][0], source=str(path), command=command, report=report))
    g.write_jsonl(g.artifacts / lane / 'facts.jsonl', receipts)
    return []


def receipt_inventory(source):
    host = target_cases().host_target()
    return [p.parent.name for p in source.glob('tests/*/receipt.toml')
            if tomllib.loads(p.read_text()).get('host', host) == host]


# Files whose declarations must be covered by both package and release tests.
UNIT_TEST_FILES = (
    'src/abi/arm_encode.test.kova',
    'src/abi/arm_immediate.test.kova',
    'src/abi/relocation.test.kova',
    'src/abi/relocation_vectors.test.kova',
    'src/abi/x86_encode.test.kova',
    'src/apply.test.kova',
    'src/ast/ast.test.kova',
    'src/build_outputs.test.kova',
    'src/c_build/compile.test.kova',
    'src/c_build/exports.test.kova',
    'src/c_build/header_cache.test.kova',
    'src/c_build/link_failure.test.kova',
    'src/c_build/macos_sdk.test.kova',
    'src/c_build/namespace.test.kova',
    'src/c_build/object_cache.test.kova',
    'src/c_build/side.test.kova',
    'src/c_build/std_objects.test.kova',
    'src/c_input.test.kova',
    'src/c_objects.test.kova',
    'src/c_table/reader.test.kova',
    'src/c_table/wire.test.kova',
    'src/diag/diag.test.kova',
    'src/diff.test.kova',
    'src/doc/doc.test.kova',
    'src/doc_api.test.kova',
    'src/doc_command.test.kova',
    'src/format_probe.test.kova',
    'src/host/c_tools.test.kova',
    'src/host/io_failure.test.kova',
    'src/host/launch.test.kova',
    'src/host/run.test.kova',
    'src/host/temp.test.kova',
    'src/hosted/launch.test.kova',
    'src/hosted/pages.test.kova',
    'src/hosted/runtime.test.kova',
    'src/image/vectors.test.kova',
    'src/image/wire.test.kova',
    'src/iterator_captures.test.kova',
    'src/link/elf_keep.test.kova',
    'src/link/elf_relocatable.test.kova',
    'src/link/link.test.kova',
    'src/link/load.test.kova',
    'src/link/macho.test.kova',
    'src/link/macho_relocatable.test.kova',
    'src/link/object_symbols.test.kova',
    'src/native_backend.test.kova',
    'src/native_release.test.kova',
    'src/native_report.test.kova',
    'src/output_products.test.kova',
    'src/package/package.test.kova',
    'src/package_io.test.kova',
    'src/parser/format.test.kova',
    'src/parser/std_index.test.kova',
    'src/seam/native_replay.test.kova',
    'src/std_assets/assets.test.kova',
    'src/store/blake3.test.kova',
    'src/store/blobs.test.kova',
    'src/store/body.test.kova',
    'src/store/body_hash.test.kova',
    'src/store/package.test.kova',
    'src/system_cc.test.kova',
    'src/target/target.test.kova',
    'src/target_route.test.kova',
    'src/test_cache.test.kova',
    'src/test_command.test.kova',
)


def compiler_package(g, candidate):
    """The staged compiler builds the package; its new compiler must reproduce the formatter."""
    lane = 'compiler-package'
    g.start(lane)
    out = g.artifacts / lane
    source, package = g.root / 'compiler', g.tmp / 'compiler'
    reference = g.reference / 'bin/kova'
    if reference.parent == Path(g.env['KOVA_SELFHOST_RUNTIME_BIN']):
        raise ValueError('reference and candidate must use separate installs')
    g.compiler_roles[reference] = 'zig-reference'
    compiler_env, env = routing().package_environment(g.root, reference.parent.parent)
    routing().mirror(source, package)
    products = {}

    def fail(label, errors):
        g.alarm(lane, label, errors)
        g.finish(lane, errors)
        return False

    if errors := package_facts(g, lane, candidate):
        return fail(g.receipts[lane][-1].label if g.receipts.get(lane) else 'facts', errors)

    rebuilt = out / 'build/kova'
    g.compiler_roles[rebuilt] = 'package'
    for label, builder, target, names in (
            ('build', candidate, package, ('kova', 'kova_format')),
            ('rebuild', rebuilt, package / 'cmd/kova_format', ('kova_format',))):
        # Leave the package's C libraries in scratch; retain only the checked executables.
        dest = g.tmp / lane / label
        dest.mkdir(parents=True)
        step = g.run(lane, label, [builder, 'build', '--no-cache', f'--out-dir={dest}', target], env=env, suite_cap=True)
        errors = step.errors() + routing().rewritten(source, package)
        (out / label).mkdir()
        for name in names:
            path = dest / name
            if path.is_symlink() or not path.is_file() or not path.stat().st_size or not os.access(path, os.X_OK):
                errors.append(f'missing or invalid product: {path}')
            else:
                saved = path.rename(out / label / name)
                products[saved] = verdicts.compiler_digest(saved)
        write(out / 'SHA256SUMS', ''.join(f'{digest}  {path.relative_to(out)}\n' for path, digest in products.items()))
        if errors:
            return fail(label, errors)

    formatter = out / 'build/kova_format'
    if products[formatter] != products[out / 'rebuild/kova_format']:
        return fail('rebuild', ['formatter builds differ; see SHA256SUMS'])
    step = g.run(lane, 'smoke', [sys.executable, '-B', g.root / 'tools/selfhost/formatter_smoke.py',
                                 '--formatter', formatter, '--scratch', g.tmp], suite_cap=True)
    errors = step.errors()
    # Rejected samples have no untidy or second pass.
    if error := verdicts.require(step.summary, 'front-end: 14 compared, 0 different, 0 unmatched, 4 skipped',
                                 candidates='front-end:'):
        errors.append(error)
    if errors:
        return fail('smoke', errors)
    errors = package_commands(g, lane, reference, rebuilt)
    if errors:
        return fail('commands', errors)

    step = g.run(lane, 'command-io', [sys.executable, '-B', g.root / 'tools/selfhost/command_io.py', candidate],
                 suite_cap=True)
    errors = step.errors()
    if error := verdicts.require(step.summary, 'command I/O: 8 passed', candidates='command I/O:'):
        errors.append(error)
    if errors:
        return fail('command-io', errors)

    catalog = g.run(lane, 'list', [candidate, 'test', '--list', package], env=env, suite_cap=True)
    if errors := catalog.errors():
        return fail('list', errors)
    rows = verdicts.command_output(out / 'list.log')
    errors = routing().rewritten(source, package) or verdicts.unit_selection(source, rows, UNIT_TEST_FILES)
    if errors:
        return fail('list', errors)
    tests = g.run(lane, 'tests', [candidate, 'test', '--no-cache', package], env=env, suite_cap=True, cpus=4)
    failures = tests.errors() or verdicts.package_results(rows, verdicts.command_output(out / 'tests.log'))
    failures += routing().rewritten(source, package)
    if failures:
        g.alarm(lane, 'tests', failures)

    for focus in UNIT_TEST_FILES:
        target = package / focus
        label = focus.removesuffix('.test.kova').replace('/', '.') + '-release'
        release = g.run(lane, label, [candidate, 'test', '--no-cache', '--release', target],
                        env=env, suite_cap=True, cpus=4)
        errors = release.errors() or routing().rewritten(source, package) or verdicts.package_results(
            verdicts.file_listing(rows, focus), verdicts.command_output(out / f'{label}.log'), selector=target)
        if errors:
            g.alarm(lane, label, errors)
            failures += errors

    # Keep the reference's recordings and verifier policy, but compile the drivers with the candidate.
    selected = receipt_inventory(source)
    completed = out / 'completed.txt'
    step = g.run(lane, 'receipts', [sys.executable, '-B', g.root / 'tools/selfhost/receipts.py', reference, package,
                                    g.tmp / 'drivers', g.tmp / 'fixtures', '--builder', candidate,
                                    '--completed', completed, '--fit-memory'], env=dict(compiler_env, KOVA_SLICE_TRACE_LINES='0'),
                 suite_cap=True, evidence=(completed,), cpus=4)
    errors = step.errors() or verdicts.completed('receipt drivers', selected,
                                                completed.read_text().splitlines() if completed.is_file() else [])
    errors += routing().rewritten(source, package)
    if errors:
        g.alarm(lane, 'receipts', errors)
    g.finish(lane, failures + errors)
    return not (failures or errors)


DEFAULT_COMMAND_MODE = 'baseline-python'


def package_commands(g, lane, reference, rebuilt):
    # Keep the verified runtime identity for candidate summary probes, as in
    # fast. The reference uses its own install, never the candidate's runtime.
    qualification = g.config.get('command_qualification', DEFAULT_COMMAND_MODE)
    argv = routing().check_arguments(reference, rebuilt, qualification, g.tmp)
    if qualification != 'baseline-python':
        g.record_compiler(lane, reference.with_name('cases'))
    report = g.artifacts / lane / 'commands.md'
    step = g.run(lane, 'commands', [
        'env', '-u', 'KOVA_SELFHOST_RUNTIME_BIN',
        f'KOVA_SELFHOST_STD_SOURCE={g.env.get("KOVA_SELFHOST_STD_SOURCE", g.root / "lib/std")}',
        sys.executable, '-B', g.root / 'tools/selfhost/cases_runner.py', *argv, '--output', report,
    ], kind='cases', suite_cap=True, cpus=3, evidence=(report, report.with_suffix('.tsv')))
    keys = routing().command_ratchet(g.root)
    cases = case_paths(g.root)
    skips = verdicts.target_skips(step.summary)
    errors = step.errors()
    errors += verdicts.qualified_checks(report.with_suffix('.tsv'), keys)
    if len(keys) < 674 or any(key[1] != 'check' for key in keys):
        errors.append('expected at least 674 check keys')
    for prefix, pattern in (
            ('command ratchet:', f'{len(keys)} keys, 0 failures'),
            ('check inventory:', rf'{len(cases)} cases, {len(skips)} skipped, [1-9]\d* actions'),
            ('check no-crash:', r'[1-9]\d* actions, 0 failures')):
        if error := verdicts.require(step.summary, f'{prefix} {pattern}', candidates=prefix):
            errors.append(error)
    return errors


def kova_check(g, prefix, scope, lane='kova-check'):
    """Check each case against its snapshot, or compare warm development checks with cold."""
    g.start(lane)
    python = target_cases().host_target() == 'linux-x86_64'
    runner = [sys.executable, '-B', PYTHON_RUNNER] if python else [prefix / 'bin/cases']
    kova = compiler(g, prefix, lane)
    env = {}
    if lane in ('check-cache', 'fragment-cache'):
        what = lane.replace('-', ' ')
        mode = 'cache-probe' if lane == 'check-cache' else 'fragment-probe'
        probe = g.run(lane, 'store', [sys.executable, ROOT / 'tools/incremental/replay_pairs.py',
                                      mode, '--kova', kova])
        error = verdicts.require(probe.summary, f'{what}: linked')
        if probe.errors() or error:
            g.finish(lane, probe.errors() or [error])
            return False
        env = {'KOVA_INTERNAL_' + lane.upper().replace('-', '_'): '1', 'KOVA_INTERNAL_CONTAIN': '1'}
        if lane == 'fragment-cache':
            # Exercise std's store keys in the case sweep as well as the separate probe.
            env['KOVA_INTERNAL_NO_STD_PACK'] = '1'
    failures = []
    if sys.platform == 'linux':
        step = g.run(lane, 'containment', [*runner, '--check-cgroups'])
        failures = step.errors() or ([] if 'cases: cgroup v2 containment ready' in step.summary
                                     else ['missing cgroup v2 containment confirmation'])
    if not failures:
        receipt = g.artifacts / lane / 'cases.jsonl'
        cases, scope = case_input(g, lane, scope)
        step = g.run(lane, 'run', [*runner, kova, cases, f'--jobs={CASE_JOBS}',
                                   f'--report={receipt}', '--mode=check'],
                     kind='cases', suite_cap=True, evidence=(receipt,), env=env)
        if python:
            import check_cases
            cache = None if lane == 'kova-check' else lane
            failures += step.errors() + check_cases.validate(receipt, scope, step.summary, cache=cache)
        else:
            rows = {}
            try:
                rows = case_rows(receipt, scope)
            except (OSError, ValueError, KeyError, TypeError) as exc:
                failures.append(str(exc))
            failed = sum(row.get('status') == 'fail' for row in rows.values())
            failures += step.errors(allowed=(0, 1)) + check_rows(rows, 'check')
            failures += [v for v in [verdicts.check(step.summary, len(scope), failed)] if v]
    if failures:
        g.alarm(lane, step.label, failures)
    g.finish(lane, failures)
    return not failures


def python_suites(cfg):
    """The routed Python unit-test folders beyond those every gate runs, each with why."""
    return {folder: why for folder, why in cfg.get('python', {}).items() if folder not in routing().GATE_PYTHON}


def python_tests(g):
    lane = 'python-tests'
    g.start(lane)
    failures = []
    for folder in (*routing().GATE_PYTHON, *python_suites(g.config)):
        label, folder = Path(folder).name, ROOT / folder
        step = g.run(lane, label, UNITTESTS, cwd=folder)
        if errors := [e for e in step.errors() + [verdicts.unittest(step.summary)] if e]:
            g.alarm(lane, label, errors)
        failures += [f'{label}: {e}' for e in errors]
    # Every tracked file: `fast` checks only the files a change touches.
    step = g.run(lane, 'private-refs', [sys.executable, '-B', ROOT / 'tools/private_refs.py', '--strict'], cwd=ROOT)
    if errors := step.errors():
        g.alarm(lane, 'private-refs', errors)
    failures += [f'private-refs: {e}' for e in errors]
    # Every lint over the whole tree: `fast` runs one only after a change to what it reads.
    checks = routing().whole_lints(ROOT)
    checks['probe-c'] = [sys.executable, '-B', ROOT / 'tests/probes/compile_c.py']
    for name, argv in checks.items():
        step = g.run(lane, name, argv, cwd=ROOT)
        if errors := step.errors():
            g.alarm(lane, name, errors)
        failures += [f'{name}: {e}' for e in errors]
    g.finish(lane, failures)
    return not failures


def checked_runtime(g, lane, binary):
    runtime = binary.with_name('kova-runtime').resolve(strict=True)
    if development_group(g.config, lane):
        env = g.candidate_env
        if (runtime != Path(env['KOVA_SELFHOST_RUNTIME_BIN']) / 'kova-runtime'
                or verify_switch.runtime(g.root, runtime.parent.parent) != env):
            raise ValueError(f'{lane}: wrong candidate runtime')
    return runtime


def facts_census(g, paths):
    lane = 'facts'
    g.start(lane)
    binary = compiler(g, g.prefix, lane)
    check_runtime = partial(checked_runtime, g, lane, binary)
    scratch = g.tmp / 'facts-census'
    work = g.artifacts / lane / 'census'
    argv = [sys.executable, '-B', g.root / 'tools/facts_check.py', 'census', binary, scratch,
            '--runner', PYTHON_RUNNER, '--receipts', work]
    step = g.run(lane, 'census', argv, kind='cases', prepare=check_runtime, evidence=(work / 'identity.json',))
    errors = step.errors()
    if not errors:
        try:
            identity = dict(compiler=g.identities[binary][0], runner=g.identities[PYTHON_RUNNER][0],
                            runtime=str(check_runtime()))
            rows = facts_check.census_rows(work, scratch, paths, identity)
            facts_check.summarize_rows(rows, 'corpus and benchmarks', specialized=True)
        except (OSError, ValueError, KeyError, TypeError, RuntimeError) as error:
            errors.append(f'invalid corpus census: {error}')
    if errors:
        g.alarm(lane, step.label, errors)
    g.finish(lane, errors)
    return not errors


def facts_value(g):
    lane = 'facts-value'
    g.start(lane)
    work = g.artifacts / lane
    binary = compiler(g, g.prefix, lane)
    check_runtime = partial(checked_runtime, g, lane, binary)

    step = g.run(lane, 'value', facts_check.value_command(binary, work, g.root), prepare=check_runtime,
                 evidence=(work / 'value-fuzz/results.tsv',))
    errors = step.errors(allowed=(0, 2))
    if not errors:
        try:
            if error := verdicts.require(step.summary, verdicts.VALUE_FUZZ, lambda m: m.groups() == ('0', '199', '200')):
                raise ValueError(error)
            reports = facts_check.value_reports(work, g.identities[binary][0], check_runtime(), step.rc)
            facts_check.summarize_rows(reports, 'value', specialized=True)
        except (OSError, ValueError, KeyError, TypeError, RuntimeError) as error:
            errors.append(f'invalid value census: {error}')
    if errors:
        g.alarm(lane, step.label, errors)
    g.finish(lane, errors)
    return not errors


def route_checks(g, kova, checks, runs, check_paths):
    acceptance = g.artifacts / 'core-acceptance/receipts'
    subject_kova = compiler(g, g.prefix, 'core-acceptance')
    lox_kova = compiler(g, g.prefix, 'core-lox')
    lox_receipt = g.artifacts / 'core-lox/lox.json'
    lox_work = g.tmp / 'core-lox'

    def scripts(lane, commands):
        g.start(lane)
        for mode, script, args, kind, jobs in commands:
            argv = [sys.executable, '-B', ROOT / 'tools' / script, *args]
            if jobs > 1:
                argv.extend(['--jobs', str(jobs)])
            timings = g.tmp / 'facts-native/native-probes.tsv' if lane == 'facts-probes' and mode == 'native' else None
            receipt = {'core-acceptance': acceptance / 'acceptance.jsonl', 'core-lox': lox_receipt}.get(lane, timings)
            prepare = partial(checked_runtime, g, lane, lox_kova) if lane == 'core-lox' else None
            step = g.run(lane, mode, argv, kind=kind, cpus=jobs, prepare=prepare, evidence=(receipt,) if receipt else ())
            errors = step.errors()
            if timings:
                errors += verdicts.probe_receipts(step.summary, timings, probe_names([]), every=True)
                if timings.is_file():
                    shutil.copy2(timings, g.artifacts / lane / 'probes.tsv')
            if not errors and lane == 'core' and mode == 'check':
                errors = verdicts.core(step.summary, g.candidate, kova, g.tools['clang'])
            if not errors and lane == 'core-acceptance':
                import core_acceptance
                errors = core_acceptance.validate(receipt, g.identities[subject_kova][0], g.root)
            if not errors and lane == 'core-lox':
                import core_lox
                errors = core_lox.validate(lox_receipt, g.identities[lox_kova][0], lox_work, g.root)
            if errors:
                g.alarm(lane, mode, errors)
                g.finish(lane, errors)
                return False
        g.finish(lane)
        return True

    if 'core' in runs:
        # Like native probes, the LLVM scale check needs a slot per worker to meet its wall limit.
        args = [compiler(g, g.prefix, 'core'), g.tmp / 'core', '--llvm-oracle', kova]
        checks['core'] = partial(scripts, 'core', [
            ('lint', 'core_lint.py', [], 'test', 1),
            ('check', 'core_check.py', args, 'cases', CASE_JOBS)])
    for lane, script, args in (
            ('core-acceptance', 'core_acceptance.py', ['--kova', subject_kova, '--out', acceptance]),
            ('core-lox', 'core_lox.py', [lox_kova, lox_work, lox_receipt])):
        if lane in runs:
            checks[lane] = partial(scripts, lane, [('run', script, args, 'cases', 1)])
    if 'facts' in runs:
        checks['facts'] = partial(facts_census, g, check_paths)
    if 'facts-value' in runs:
        checks['facts-value'] = partial(facts_value, g)
    if 'facts-probes' in runs:
        # These modes take their own tokens. An outer cases token would consume a slot while they wait.
        lane = 'facts-probes'
        checks[lane] = partial(scripts, lane, [
            (mode, 'facts_check.py', [mode, compiler(g, g.prefix, lane), g.tmp / ('facts-' + mode)], 'test', 1)
            for mode in ('probes', 'native')])


def soundness_checks(g, kova, checks, runs):
    tools = ROOT / 'tools/soundness'
    if 'incremental' in runs:
        checks['incremental'] = partial(g.check, 'incremental',
            [sys.executable, ROOT / 'tools/incremental/replay_pairs.py', 'suite', '--kova', kova('incremental')],
            env={'KOVA_CACHE': '1', 'KOVA_CACHE_VERIFY': '1'}, validate=lambda lines: [verdicts.require(lines, r'incremental: 2[0-9]{3} pairs, [1-9][0-9]* hits, 0 stale, [1-9][0-9]* world hits')])
    if 'hand-probes' in runs:
        checks['hand-probes'] = partial(hand_probes, g, kova('hand-probes'), tools)
    if 'ownership-fuzz' in runs:
        checks['ownership-fuzz'] = partial(ownership_fuzz, g, kova('ownership-fuzz'), tools, g.config['ownership_fuzz'])
    if 'value-fuzz' in runs:
        checks['value-fuzz'] = partial(value_fuzz, g, kova('value-fuzz'), tools, VALUE_FUZZ_CHUNKS if g.config.get('full') else 0,
                                       g.config.get('value_fuzz_start', 0))
    for lane in ('matrix', 'facts-matrix'):
        if lane in runs:
            checks[lane] = partial(matrix, g, kova(lane), tools, lane)


def hand_probes(g, kova, tools):
    lane = 'hand-probes'
    work = g.tmp / lane
    coverage, results = work / 'coverage.json', work / 'results.tsv'
    receipts, inventory = work / '.receipts', work / 'inventory.json'
    verify = development_group(g.config, lane)
    flags = ['--verify-lowered'] if verify else []

    def validate(lines):
        error = verdicts.hand_probes(lines)
        if error:
            return [error]
        return soundness_coverage(receipts, inventory, kova, verify, probes=tools / 'probes')

    try:
        # Without --receipts, run.py merges and scores the whole set before it exits.
        return g.check(lane, [sys.executable, '-B', tools / 'run.py', tools / 'probes',
                              '--work', work, '--kova', kova, '--seconds', '560', '-j', '2', *flags],
                       kind='cases', suite_cap=True, evidence=(coverage, results, inventory), validate=validate)
    finally:
        # Keep verdicts and failure logs, not the materialized packages.
        for path in (coverage, results, inventory, receipts / 'logs', receipts / 'plan.json', receipts / 'packed.sqlite3'):
            if path.exists():
                shutil.move(path, g.artifacts / lane / path.name)


def side_by_side(work, items):
    """`work(item)` for each item at once, each on a thread of its own; the results in order."""
    with ThreadPoolExecutor(max_workers=max(len(items), 1)) as pool:
        return list(pool.map(work, items))


def ownership_fuzz(g, kova, tools, chunks):
    """`chunks` five-minute runs side by side, chunk i from seed i × OWNERSHIP_FUZZ_STRIDE; a finding fails the lane."""
    lane = 'ownership-fuzz'
    g.start(lane)
    next_seed = r'fuzz: the next run starts at --start (\d+)'

    def chunk(i):
        seed, label = i * OWNERSHIP_FUZZ_STRIDE, f'chunk-{i + 1}'
        out = g.artifacts / lane / label / 'findings'
        step = g.run(lane, label, [sys.executable, tools / 'fuzz.py', 'run', '--minutes', '5', '-j', '2',
                                  '--kova', kova, '--out', out, '--start', str(seed)],
                     kind='cases', suite_cap=True)
        # Findings block (the 0-findings verdict), and so does exit 3, programs rejected for no
        # ownership rule (a generator bug). Exit 2 is native declines; their count and top reasons
        # are fuzz: summary lines, so REPORT.md shows them.
        failures = step.errors(allowed=(0, 2)) + [v for v in [
            verdicts.require(step.summary, verdicts.OWNERSHIP, lambda m: int(m[1]) == seed and int(m[2]) >= seed),
            verdicts.require(step.summary, next_seed, lambda m: int(m[1]) > seed)] if v]
        if failures:
            g.alarm(lane, label, failures)
        return [f'{label}: {failure}' for failure in failures]

    failures = sum(side_by_side(chunk, range(chunks)), [])
    g.finish(lane, failures)
    return not failures


def value_fuzz(g, kova, tools, chunks, start=0):
    """The decline set, then self-checking programs: seeds VALUE_FUZZ_SEEDS, or with `chunks`, that many
    five-minute chunks side by side, chunk i from seed `start` + i × VALUE_FUZZ_STRIDE. A finding or a slip
    fails the lane; a decline a program of the set records does not."""
    lane = 'value-fuzz'
    g.start(lane)
    script = tools / 'value_fuzz.py'
    step = g.run(lane, 'declines', [sys.executable, '-B', script, 'declines', '--kova', kova, '-j', '2'],
                 kind='cases', suite_cap=True)
    failures = step.errors() + [v for v in [verdicts.require(step.summary, verdicts.DECLINES)] if v]
    if failures:
        g.alarm(lane, step.label, failures)
        g.finish(lane, failures)
        return False
    next_seed = r'value-fuzz: the next run starts at --start (\d+)'

    def chunk(i):
        seed = start + i * VALUE_FUZZ_STRIDE if chunks else 0
        label, span = ((f'chunk-{i + 1}', ['--minutes', '5', '--start', str(seed)]) if chunks else
                       ('seeds', ['--seeds', VALUE_FUZZ_SEEDS]))
        step = g.run(lane, label, [sys.executable, '-B', script, 'run', *span, '-j', '2', '--kova', kova,
                                   '--out', g.artifacts / lane / label], kind='cases', suite_cap=True)
        # Exit 2: programs declined for reasons the decline set records; their counts are summary lines.
        failures = step.errors(allowed=(0, 2)) + [v for v in [
            verdicts.require(step.summary, verdicts.VALUE_FUZZ, lambda m: int(m[1]) == seed and (
                chunks or (int(m[2]), int(m[3])) == (VALUE_FUZZ_COUNT - 1, VALUE_FUZZ_COUNT))),
            verdicts.require(step.summary, next_seed,
                             lambda m: int(m[1]) > seed if chunks else int(m[1]) == VALUE_FUZZ_COUNT)] if v]
        if failures:
            g.alarm(lane, label, failures)
        return [f'{label}: {failure}' for failure in failures] if chunks else failures

    failures = sum(side_by_side(chunk, range(max(chunks, 1))), [])
    g.finish(lane, failures)
    return not failures


def matrix_window(receipts, step, previous, facts=False):
    # Only committed receipts survive a window. A claim of progress on stdout
    # must not keep a stuck runner alive or substitute for the last window.
    counts = (0, 0)
    path = receipts / 'packed.sqlite3'
    if path.exists():
        with closing(sqlite3.connect(path)) as db:
            totals = dict(db.execute('SELECT kind, count(*) FROM receipt GROUP BY kind'))
            counts = totals.get('check', 0), totals.get('run', 0)
    for phase, unit, old, new in zip(('verdict', 'execution'), ('rows', 'group-mode receipts'), previous, counts):
        lines = [line for line in step.summary if line.startswith(phase + ':')]
        if facts and phase == 'execution':
            if new or lines:
                raise ValueError('unexpected execution in verdict-only window')
            continue
        if not lines and new == old and step.rc == 75:
            continue  # The budget can expire before this phase starts.
        if new < old or len(lines) != 1 or not lines[0].startswith(f'{phase}: {new - old} {unit};'):
            raise ValueError(f'{phase} progress does not match receipts ({old} -> {new})')
    if not step.rc and counts == previous:
        raise ValueError('empty final matrix window')
    return counts


def soundness_coverage(receipts, inventory, kova, verify, *, probes=None, facts=None):
    try:
        return check_soundness(receipts, inventory, kova, verify, probes, facts)
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, RuntimeError, sqlite3.Error) as exc:
        return [f'invalid soundness coverage: {exc}']


def check_soundness(receipts, inventory, kova, verify, probes, facts):
    generated = facts_check.read_json(inventory)
    if probes is not None:
        rows = {p.stem if p.suffix == '.kova' else p.name for p in probes.iterdir()
                if p.suffix == '.kova' or (p / 'expect').is_file()}
        if rows != generated.keys():
            return ['missing or unexpected hand probes']
    plan_path = receipts / 'plan.json'
    plan = facts_check.read_json(plan_path)
    if not generated or plan['rows'] != sorted(generated) or plan['inputs_sha256'] != {
            row: entry['digest'] for row, entry in generated.items()}:
        return ['soundness plan differs from inventory']
    if (plan['mode'] is not None or plan['pack'] != (probes is None) or plan['verify_lowered'] != verify or
            plan['kova_sha256'] != verdicts.compiler_digest(kova)):
        return ['wrong soundness compiler or recipe']
    runtime = kova.resolve().with_name('kova-runtime')
    if plan['runtime_sha256'] != {p.relative_to(runtime).as_posix(): verdicts.compiler_digest(p)
                                  for p in runtime.rglob('*') if p.is_file()}:
        return ['wrong soundness runtime']
    harness = SOURCE_ROOT / 'tools/soundness'
    if plan['harness_sha256'] != {name: verdicts.compiler_digest(harness / name)
                                  for name in ('run.py', 'slices.py', 'driver.py', 'packs.py', 'packed.py')}:
        return ['wrong soundness runner']
    if facts:
        reports, generation, completion = facts
        if (plan['environment'].get('KOVA_INTERNAL_FACTS_CENSUS') != str(reports) or plan['timeout'] != 120
                or len(generation) != 1 or not generation[0].startswith(f'{len(generated)} programs in ')):
            return ['wrong matrix generation or census plan']
        with closing(sqlite3.connect(receipts / 'packed.sqlite3')) as db:
            if db.execute('SELECT id FROM plan').fetchall() != [(verdicts.compiler_digest(plan_path),)]:
                return ['stale soundness receipts']
            rows = facts_check.matrix_reports(db, generated, reports, completion)
            facts_check.summarize_rows(rows, 'matrix')
        return []
    reports = receipts if probes is None else inventory.parent
    coverage = json.loads((reports / 'coverage.json').read_text())
    if (coverage['plan'] != verdicts.compiler_digest(plan_path) or coverage['covered'] != plan['rows'] or
            coverage['missing'] or coverage['unexpected'] or coverage['unexpected_runs'] or
            coverage['rows'].keys() != generated.keys()):
        return ['incomplete, duplicate or unexpected soundness coverage']
    modes = {'heap': '--internal-checked-heap', 'address': '--sanitize', 'thread': '--sanitize=thread'}
    wanted = {}
    for row, entry in generated.items():
        result = coverage['rows'][row]
        if result['outcome'] == 'expected-reject' and entry['expected'] in ('reject', 'either') and result['group'] is None:
            continue
        group = entry['group']
        if result != {'outcome': 'pass', 'group': group} or entry['expected'] == 'reject':
            return [f'{row}: wrong soundness outcome or execution group']
        wanted[group] = entry['modes']
    if coverage['groups'].keys() != wanted.keys():
        return ['missing or unexpected soundness execution groups']
    runs = {}
    for group, required in wanted.items():
        got = coverage['groups'][group]['runs']
        if sorted(got) != sorted(required):
            return [f'{group}: wrong soundness modes']
        for mode, run in got.items():
            flags = [modes[mode], '--internal-test-timeout=120']
            if verify:
                flags.append('--internal-verify-lowered')
            if (run['status'] != 'pass' or run['flags'] != flags or
                    coverage['rows'][run['representative']]['group'] != group):
                return [f'{group}: invalid {mode} receipt']
            runs[mode + ':' + group] = run
    with closing(sqlite3.connect(receipts / 'packed.sqlite3')) as db:
        if db.execute('SELECT id FROM plan').fetchall() != [(coverage['plan'],)]:
            return ['stale soundness receipts']
        checks = set(generated)
        for kind, key, data in db.execute('SELECT kind, id, data FROM receipt'):
            if kind == 'check':
                checks.remove(key)
                result, fields = json.loads(data)
                row = coverage['rows'][key]
                entry = generated[key]
                verdict, outcome = ('accept', 'accepted') if row['group'] else ('reject', 'expected-reject')
                if (result[:3] != [key, entry['expected'], verdict] or result[5:] != [outcome, 'ok'] or
                        (fields[0] if fields else None) != row['group'] or
                        (fields and fields[2] != ('thread' in entry['modes']))):
                    return [f'{key}: wrong verdict receipt']
            elif kind != 'run' or runs.pop(key) != json.loads(data):
                return [f'{key}: invalid execution receipt']
        if checks or runs:
            return ['missing soundness receipts']
    return []


def matrix(g, kova, tools, lane='matrix'):
    facts = lane == 'facts-matrix'
    work = g.artifacts / lane
    receipts = work / 'receipts'
    g.start(lane)
    script = tools / 'run.py'
    programs = g.tmp / lane
    inventory = work / 'inventory.json'
    verify = not facts and development_group(g.config, lane)
    flags = ['--verify-lowered'] if verify else []
    options = {}
    if facts:
        reports = work / 'reports'
        reports.mkdir(parents=True)
        options = dict(env={'KOVA_INTERNAL_FACTS_CENSUS': str(reports)}, prepare=partial(checked_runtime, g, lane, kova))
        flags = ['--verdict-only']
    step = g.run(lane, 'generate', [sys.executable, '-B', tools / 'gen.py', programs, '--inventory', inventory],
                 evidence=(inventory,))
    generation = [line for line in step.summary if line.endswith(f' programs in {programs}')]
    counts = (0, 0)
    failures = step.errors()
    stalled = 0
    for attempt in [] if failures else count():
        step = g.run(lane, f'token-{attempt}', [sys.executable, script, programs,
                     '--receipts', receipts, '--slice', 'next',
                     '--seconds', '520' if facts else '560', '-j', '3' if facts else '4', '--kova', kova, *flags],
                     kind='cases', suite_cap=True, **options)
        failures = step.errors(allowed=(0, 75))
        if failures:
            break
        try:
            previous = counts
            counts = matrix_window(receipts, step, previous, facts)
        except (ValueError, sqlite3.Error) as exc:
            failures = [f'invalid matrix window: {exc}']
            break
        if step.rc == 0:
            break
        # Receipt counts only grow within a plan. Allow one empty window: an
        # interrupted batched check can be deferred to run alone on the next token.
        stalled = 0 if counts != previous else stalled + 1
        if stalled == 2:
            failures = ['no new matrix receipts in two consecutive incomplete tokens']
            break
    if not failures and facts:
        checked_runtime(g, lane, kova)
        failures = soundness_coverage(receipts, inventory, kova, verify, facts=(reports, generation, step.summary))
    elif not failures:
        step = g.run(lane, 'merge', [sys.executable, script, 'merge', receipts],
                     evidence=(receipts / 'coverage.json',))
        failures = step.errors(allowed=(0, 1))  # Exit 1 carries details in the coverage receipt.
        if not failures:
            failures = soundness_coverage(receipts, inventory, kova, verify) or step.errors()
    if failures:
        g.alarm(lane, step.label, failures)
    g.finish(lane, failures)
    return not failures


def read_plan(directory, sha):
    saved = json.loads((directory / 'plan.json').read_text())
    if saved.get('version') != PLAN_VERSION or saved.get('candidate') != sha:
        raise ValueError(f'{directory}: cannot resume this plan')
    return saved['options']


def execute(directory, config, changed, sha, lock_fd=None, *, verbose=False):
    started = time.monotonic()
    directory.mkdir(parents=True, exist_ok=True)
    if not (directory / 'plan.json').is_file():
        write(directory / 'plan.json', json.dumps({'version': PLAN_VERSION, 'candidate': sha, 'options': config},
                                                 indent=2) + '\n')
    for stale in ('REPORT.md', 'verdicts.json', 'ordinary-cases.jsonl'):
        (directory / stale).unlink(missing_ok=True)
    shutil.rmtree(directory / 'tmp', ignore_errors=True)
    g = Gate(directory, config, sha, lock_fd, verbose=verbose)
    print(headline(config, changed, sha), flush=True)
    if verbose:
        print(f'Test receipts: {directory}', flush=True)
    # A failure outside the handled exception types must not report a pass.
    error = 'run did not complete'

    def stop(signum, _frame):
        g.interrupted = signum

    handlers = {sig: signal.signal(sig, stop) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        shard = config.get('shard')
        if shard:
            installs = Path(os.environ['RUNNER_TEMP']) / 'installs'
            installs.mkdir(exist_ok=True)
        if shard == 'zig-reference':
            reference = installs / shard
            verify_switch.install_reference(ROOT, reference, portable=True)
            verify_switch.export_pair(reference, sha)
        elif (config.get('compiler') == 'development' or config.get('development_groups')) and shard != 'fixtures':
            bootstrap = g.tmp / 'bootstrap'
            try:
                if shard and shard != 'bootstrap':
                    bootstrap = installs / 'bootstrap'
                    binary, env = g.import_worker(bootstrap)
                else:
                    mode = 'hosted' if 'archive' in config['builder'] else 'main'
                    reference = not shard and not config.get('development_groups') and not native_only(config)
                    binary, env = verify_switch.bootstrap(ROOT, bootstrap, sha, mode=mode, cross=not shard,
                                                          reference=reference, threaded=needs_threads(config))
                    if reference:
                        g.reference = bootstrap / 'zig-reference'
                g.bootstrap = dict(builder=(bootstrap / 'builder.txt').read_text().strip(),
                                   runtime=env['KOVA_SELFHOST_RUNTIME_ID'], assets=verify_switch.assets(binary))
            except verify_switch.BootstrapFailure as exc:
                g.check_interrupt()
                g.finish('bootstrap', [str(exc)])
                logs = g.artifacts / 'bootstrap'
                logs.mkdir()
                for log in bootstrap.glob('*.log'):
                    log.rename(logs / log.name)
                raise
            g.bootstrap['compiler_sha256'] = verdicts.compiler_digest(binary)
            if config.get('development_groups'):
                # Full runs frozen siblings concurrently. Neither install should
                # inherit an ambient std path or the other compiler's runtime.
                g.env = {k: v for k, v in g.env.items() if not k.startswith('KOVA_SELFHOST_') and k not in env}
                g.candidate_env = env
            else:
                g.env.update(env)
            g.stage_compiler(binary)
        elif shard != 'fixtures' and config.get('compiler'):
            g.stage_compiler(Path(config['compiler']))
        if shard != 'bootstrap':
            g.preflight()
        batch(g)
        g.check_interrupt()
        g.verify_compilers()
        if g.state() == 'pass' and shard == 'bootstrap':
            verify_switch.export_install(bootstrap, installs / shard, sha)
        if g.state() == 'pass' and shard == 'fixtures':
            verify_switch.export_pair(g.prefix, sha)
            g.prefix.rename(installs / shard)
        if git('rev-parse', 'HEAD') != sha or git('status', '--porcelain'):
            raise ValueError('candidate changed during the run')
        error = None
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        error = exc if str(exc) else 'interrupted'
        print(f'test.py: {error}', file=sys.stderr)
    finally:
        elapsed = time.monotonic() - started
        try:
            shutil.rmtree(g.tmp)
            g.report(error, elapsed=elapsed)
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
    print(*g.summary(error, elapsed=elapsed), sep='\n', flush=True)
    return g.state(error)
