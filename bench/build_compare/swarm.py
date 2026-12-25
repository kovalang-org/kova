#!/usr/bin/env python3
"""The worktree-swarm lifecycle: K agent tasks at once, each a git worktree of one built repo, a first step, 20
edits each followed by the same step, then one release build. The step is the loop's: a build (the build loop) or the
test command alone (the test loop, which builds no executable before the release build). The program is generated in
one of its sizes, or is ape, a real program in its three versions (ape.py)."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
import json
import os
from pathlib import Path
import random
import re
import shutil
import signal
import subprocess as sp
import sys
from threading import Barrier, Event
import time

import ape
from graph import LANGUAGES, SIZES, Graph, source_lines
from graph_native import ZIG_BUILD
import run
from run import CGROUP, LIBC, AdmissionWatch, capture, dump

# Every lane in the one order the presets run them in and the reports show them: Kova, then the other languages as
# the project README orders them, each tuned lane right after its language's. The default lanes run each tool as
# installed; the others change one setting (tuned).
LANES = ('kova', 'cpp', 'rust', 'rust-shared', 'zig', 'go', 'go-trimpath', 'blood')
DEFAULT_LANES = tuple(lane for lane in LANES if lane in LANGUAGES)
GENERATED_ONLY = ('zig', 'cpp', 'blood')
PROGRAMS = (*SIZES, ape.NAME)  # the generated program's sizes, and the real program
WIDTHS = (1, 4, 8, 16, 32)
LOOPS = ('build', 'test')
# What a run measures unless a flag says otherwise. The full matrix covers the generated programs;
# the real program is selected separately with the lanes that support it.
# The headline is what the project README quotes and nothing else: three rounds of the test loop on the 50k program,
# the default lanes at 1 and 16 tasks at once, and Kova alone at 1 task on each smaller size (its floor per task).
FULL = dict(loop='build', tests_per_unit=1, rounds=3, sizes=list(SIZES), widths=list(WIDTHS), lanes=list(LANES))
HEADLINE = dict(loop='test', tests_per_unit=10, rounds=3, sizes=list(SIZES), widths=[1, 16], lanes=list(DEFAULT_LANES))
BIN = run.BIN
MEMORY_MAX = '18G'
# Seconds between reads of a scope's memory.stat (REPORT.md quotes it). A read costs the worker tens of µs of CPU.
SAMPLE_PERIOD = .005
# The memory.stat fields whose sum is a scope's process memory: anonymous memory, shared memory and in-memory files
# (Kova sends each program or test it runs to its helper in a sealed memory file), and the kernel's stacks and page
# tables for the processes. Not the page cache of files on disk, nor the kernel's other memory (slab, sockets).
PROCESS = ('anon', 'shmem', 'kernel_stack', 'pagetables')
GIT = ['git', '-c', 'user.name=bench', '-c', 'user.email=bench@example.org', '-c', 'init.defaultBranch=main',
       '-c', 'core.hooksPath=/dev/null']
# Tries of one `git worktree add`, and the backoff before the first retry (doubling, randomised): concurrent adds on
# one repository can fail when one reads another's half-written `.git/worktrees/<name>/commondir`.
WORKTREE_TRIES = 6
WORKTREE_BACKOFF = .02


def language(lane):
    return lane.split('-')[0]


# Machine-level state per lane: the directory, under a cell's scratch, that its tool keeps across projects. Cargo's
# home is left as installed and not measured (a std-only build writes only its lock and usage database there).
MACHINE = {'kova': 'xdg-cache', 'go': 'go-cache', 'go-trimpath': 'go-cache', 'rust': None, 'rust-shared': 'rust-build',
           'zig': 'zig-cache', 'cpp': None, 'blood': 'blood-home'}
# Warmed once per run, copied into each cell of a lane that keeps it.
WARMED = ('xdg-cache', 'go-cache', 'zig-cache', 'blood-home')


def usage(root, tracked=frozenset()):
    """Files under root, `.git` at the top skipped: logical bytes and bytes allocated on disk (`st_blocks`, a
    hard-linked file once), split into the tracked paths ('sources') and the rest ('tool'). Directories don't count."""
    out = {'sources': dict(bytes=0, blocks=0), 'tool': dict(bytes=0, blocks=0)}
    seen = set()
    for top, dirs, files in os.walk(root):
        if top == str(root):
            dirs[:] = [d for d in dirs if d != '.git']
            files = [f for f in files if f != '.git']
        for name in files:
            path = os.path.join(top, name)
            st = os.lstat(path)
            part = out['sources' if os.path.relpath(path, root) in tracked else 'tool']
            part['bytes'] += st.st_size
            if (st.st_dev, st.st_ino) not in seen:
                seen.add((st.st_dev, st.st_ino))
                part['blocks'] += st.st_blocks * 512
    return out


def compression(path):
    """How the filesystem holding path compresses the files it writes, from its mount options: `zstd:1`, or
    `none`."""
    options = capture('findmnt', '-n', '-o', 'OPTIONS', '-T', str(path)).split(',')
    return next((o.partition('=')[2] for o in options if o.startswith(('compress=', 'compress-force='))), 'none')


def compsize(paths):
    """What the files under paths occupy on a btrfs disk, read by `compsize` (it needs root: `sudo -n`, so a password
    prompt fails instead of waiting): bytes on disk after compression ('disk'), the same extents uncompressed, and
    the bytes the files reference. An extent shared between files (a reflinked copy) counts once in the first two.
    The filesystem is synced first: btrfs compresses what it writes when it writes it back. A path not yet created (a
    build directory before its first build) holds nothing; the sync goes through its nearest existing parent."""
    sp.run(['sync', '-f', str(next(p for p in (paths[0], *paths[0].parents) if p.exists()))], check=True)
    p = sp.run(['sudo', '-n', 'compsize', '-b', *map(str, paths)], capture_output=True, text=True)
    if p.returncode and p.stderr.strip() == 'No files.':
        return dict(disk=0, uncompressed=0, referenced=0)
    if p.returncode:
        raise ValueError(f'compsize exited {p.returncode}: {p.stderr.strip()}')
    total = next(line.split() for line in p.stdout.splitlines() if line.startswith('TOTAL '))
    return dict(disk=int(total[2]), uncompressed=int(total[3]), referenced=int(total[4]))


def on_disk_here(out, filesystem):
    """Whether the run can read what its files occupy on this disk: on btrfs, with `sudo -n compsize` allowed. A
    directory without files is the probe: compsize walks it as root and finds none."""
    if filesystem != 'btrfs':
        return False
    try:
        p = sp.run(['sudo', '-n', 'compsize', '-b', str(out)], capture_output=True, text=True)
    except FileNotFoundError:  # no sudo
        return False
    return p.returncode == 0 or p.stderr.strip() == 'No files.'


def entries(root):
    """What `usage` counts under root: its entries but `.git` (a worktree's pointer to the repository)."""
    return [path for path in sorted(Path(root).iterdir()) if path.name != '.git']


def commands(lane, binary=BIN, *, first=False):
    """Each tool's default commands. `first` starts without a Debug build directory. `split` is the separate
    step that splits the test command (ape's cells): a
    command that builds the tests without running any, before the test command; Kova's and Blood's have
    none."""
    lang = language(lane)
    if lang == 'kova':
        return dict(build=['@kova@', 'build', '.'], release=['@kova@', 'build', '--release', '.'],
                    test=['@kova@', 'test', '.'], split=None,
                    exe=f'kova-out/dev/{binary}', release_exe=f'kova-out/release/{binary}')
    if lang == 'go':
        return dict(build=['go', 'build'], release=['go', 'build'], test=['go', 'test', './...'],
                    split=['go', 'test', '-run=^$', './...'], exe=binary, release_exe=binary)
    if lang == 'zig':
        exe = f'zig-out/bin/{binary}'
        return dict(build=['zig', 'build'], release=['zig', 'build', '-Doptimize=ReleaseFast'],
                    test=['zig', 'build', 'test', '--summary', 'all'], split=['zig', 'build', 'tests-build'],
                    exe=exe, release_exe=exe)
    if lang == 'cpp':
        def preset(name, configure=False):
            return ['cmake', '--workflow' if configure else '--build', '--preset', name]
        return dict(build=preset('dev', first), release=preset('release', True), test=preset('test', first),
                    split=preset('tests-build', first), exe=f'build/debug/{binary}', release_exe=f'build/release/{binary}')
    if lang == 'blood':
        return dict(build=['blood', 'build', '--dev'], release=['blood', 'build', '--release'], test=['blood', 'test'],
                    split=None, exe=binary, release_exe=binary)
    return dict(build=['cargo', 'build', '--offline'], release=['cargo', 'build', '--offline', '--release'],
                test=['cargo', 'test', '--offline'], split=['cargo', 'test', '--offline', '--no-run'],
                exe=f'target/debug/{binary}', release_exe=f'target/release/{binary}')


def account(argv, cwd, env, log, capture_stdout=False, merge_stderr=False):
    start = time.monotonic_ns()
    with log.open('ab') as out:
        out.write(f'$ {" ".join(map(str, argv))}\n'.encode())
        out.flush()
        p = sp.Popen(argv, cwd=cwd, env=env, stdout=sp.PIPE if capture_stdout else out,
                     stderr=sp.STDOUT if merge_stderr else out, stdin=sp.DEVNULL)
        stdout = p.stdout.read() if capture_stdout else b''
        _, status, usage = os.wait4(p.pid, 0)
        wall = time.monotonic_ns() - start
        out.write(stdout)
    code = os.waitstatus_to_exitcode(status)
    record = dict(wall_ns=wall, user_us=round(usage.ru_utime * 1e6), sys_us=round(usage.ru_stime * 1e6),
                  max_rss_kib=usage.ru_maxrss)
    if code:
        error = ValueError(f'{argv} exited {code} in {cwd}; see {log}')
        error.record = record
        raise error
    return stdout, record


def add_worktree(op, env, log, tries=WORKTREE_TRIES):
    """`git worktree add -B` with bounded retries after a short randomised backoff, as a swarm's launcher would. A
    failed add leaves its branch (reset by `-B`) and at most a partial directory (removed). The record covers every
    try, the backoff included, and counts the retries; the last failure is raised."""
    start = time.monotonic_ns()
    total = dict(user_us=0, sys_us=0, max_rss_kib=0)
    for retry in range(tries):
        try:
            _, record = account(op['argv'], op['cwd'], env, log)
            failed = None
        except ValueError as error:
            record, failed = error.record, error
        total.update(user_us=total['user_us'] + record['user_us'], sys_us=total['sys_us'] + record['sys_us'],
                     max_rss_kib=max(total['max_rss_kib'], record['max_rss_kib']))
        if failed is None:
            return dict(total, wall_ns=time.monotonic_ns() - start, retries=retry)
        if retry == tries - 1:
            raise failed
        shutil.rmtree(op['argv'][-1], ignore_errors=True)
        time.sleep(random.uniform(.5, 1) * WORKTREE_BACKOFF * 2 ** retry)


def task(spec, env, log, stop=None):
    """One agent's task: a list of operations run in order. Returns one record per timed operation, or None if
    `stop` was set (another task of the cell failed) before the task ended. A failed operation raises its ValueError
    with `step` naming it."""
    records = []
    for op in spec:
        if stop is not None and stop.is_set():
            return None
        try:
            records += operation(op, env, log)
        except ValueError as error:
            error.step = dict(op=op['op'], edit=op.get('edit'), kind=op.get('kind'))
            raise
    return records


# Zig's build summary is on stderr; CTest's and Blood's summaries are on stdout. Zig and CTest don't replay test results
# per module; Blood does per test: `executed` counts the tests that ran, `passed` the replayed ones too.
TEST_SUMMARY = {'zig': r'^Build Summary: [^\n]*; (\d+)/(\d+) tests? passed',
                'cpp': r'^100% tests passed, (\d+) tests? failed out of (\d+)',
                'blood': r'^ok listed=0 picked=(?P<total>\d+) executed=(?P<ran>\d+) passed=(?P<passed>\d+) failed=0 '
                         r'skipped=0 refused=0(?: cached=\d+)?$'}


def tests_run(lang, output, packages=None, expected=None):
    if lang not in TEST_SUMMARY:
        return ape.tests_run(lang, output, packages)
    # A forced-color summary may decorate the label, counts and cached marker even when captured to a pipe.
    output = re.sub(r'\x1b\[[0-9;]*m', '', output)
    match = re.search(TEST_SUMMARY[lang], output, re.MULTILINE)
    if not match:
        if lang == 'zig' and expected is not None and re.search(r'^.*\brun test cached[ \t]*$', output, re.MULTILINE):
            return 0, expected  # Zig can replay the whole test executable, not individual tests
        raise ValueError(f'{lang} printed no test summary')
    if lang == 'blood':
        ran, passed, total = (int(match[name]) for name in ('ran', 'passed', 'total'))
    else:
        first, total = map(int, match.groups())
        ran = passed = first if lang == 'zig' else total - first
    if passed != total or (expected is not None and total != expected):
        raise ValueError(f'{lang} printed {passed}/{total} tests passed; expected {expected or total}')
    return ran, total


def operation(op, env, log):
    """One operation of a task: its records, none for an edit (a copy, off the clock)."""
    records = []
    if 'copy' in op:
        for src, dst in op['copy']:
            Path(dst).write_bytes(Path(src).read_bytes())
        return records
    exe = Path(op['cwd']) / op['exe'] if 'exe' in op else None
    before = stamp(exe) if op.get('fresh') else None
    count = op.get('count')
    if op['op'] == 'worktree':
        stdout, rec = b'', add_worktree(op, env, log)
    else:
        stdout, rec = account(op['argv'], op['cwd'], env, log, capture_stdout=count is not None,
                              merge_stderr=count is not None and count['lang'] == 'zig')
    rec.setdefault('retries', 0)
    rec.update(op=op['op'], edit=op.get('edit'), kind=op.get('kind'))
    if count is not None:
        rec['tests_run'], rec['tests'] = tests_run(output=stdout.decode(), **count)
    records.append(rec)
    if exe:
        if op.get('fresh') and stamp(exe) == before:
            raise ValueError(f'{exe}: the build left the executable as it was; see {log}')
        stdout, check = account([exe, *op.get('args', ())], op['cwd'], env, log, capture_stdout=True)
        if stdout != op['stdout'].encode():
            raise ValueError(f'{exe}: expected {op["stdout"]!r}, got {stdout!r}; see {log}')
        check.update(op='check', edit=op.get('edit'), kind=op.get('kind'), retries=0)
        records.append(check)
    return records


def stamp(path):
    """What changes when a build writes the file: None if there is none."""
    try:
        st = path.stat()
    except FileNotFoundError:
        return None
    return st.st_ino, st.st_mtime_ns, st.st_size


def sample(stat, stop, peaks):
    """Until `stop` is set, read the scope's `memory.stat` every SAMPLE_PERIOD and keep in `peaks` the highest sum
    of the PROCESS fields seen in one read (`total`) and each field's own highest value. A spike between two reads is
    missed, so each is a lower bound of the true peak (the kernel's per-CPU counters may also lag by a few MiB). Runs
    as a thread of the worker, not of any timed command: `account` takes each command's CPU from wait4, which counts
    that child and its descendants only."""
    while True:
        values = dict(line.split() for line in stat.read_text().splitlines())
        parts = {name: int(values[name]) for name in PROCESS}
        peaks['total'] = max(peaks['total'], sum(parts.values()))
        for name, value in parts.items():
            peaks[name] = max(peaks[name], value)
        if stop.wait(SAMPLE_PERIOD):
            return


def scope_us(cgroup):
    """CPU time the processes of a control group and its descendants have used, in µs."""
    return int(next(line.split()[1] for line in (cgroup / 'cpu.stat').read_text().splitlines()
                    if line.startswith('usage_usec ')))


def processes_us():
    """CPU time every process of the host has used, in µs: the sum over the top-level control groups, where systemd
    puts every process. The kernel's own threads stay in the root group and are left out: much of their work during a
    cell is the cell's (on btrfs with compression, writing back a GiB the tasks wrote costs the kernel's threads 2–5
    CPU seconds), and the scope isn't charged for it. Read from the same counters as the scope's, so the difference
    of the two is exact."""
    return sum(scope_us(group) for group in CGROUP.iterdir() if (group / 'cpu.stat').is_file())


def worker(plan_path):
    """Inside a fresh scope: start every task at one barrier, then report each task and the group, and how much CPU
    time the host's other processes used meanwhile (`other_cpu_us`: every process's CPU time less the scope's)."""
    config = json.loads(plan_path.read_text())
    if LIBC.prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        raise OSError('cannot become a child subreaper')
    group = next(line[3:] for line in Path('/proc/self/cgroup').read_text().splitlines() if line.startswith('0::'))
    cgroup = CGROUP / group.lstrip('/')
    if not cgroup.name.endswith('.scope'):
        raise ValueError(f'expected a fresh scope, got {group}')
    swap = (cgroup / 'memory.swap.max').read_text().strip()
    if swap != '0':  # set by MemorySwapMax=0; zswap takes swap space too
        raise ValueError(f'the scope may swap (memory.swap.max is {swap}, not 0): process memory swapped out would '
                         'leave the sampled peak')
    cpus = sorted(os.sched_getaffinity(0))
    smoke = config['smoke']
    if not smoke and cpus != config['cpus']:  # the run checked config['cpus'] before its first cell
        raise ValueError(f'the scope runs on CPUs {cpus}, not on the run\'s {config["cpus"]}')
    tasks = config['tasks']
    start, busy = None, {}

    def start_batch():
        nonlocal start
        busy['start'] = processes_us() - scope_us(cgroup)
        start = time.monotonic_ns()

    barrier = Barrier(len(tasks), action=start_batch)
    halt = Event()  # a task failed: the others stop at their next operation

    def go(i, spec):
        barrier.wait()
        log = plan_path.parent / f'task{i:02}.log'
        try:
            records = task(spec, config['env'], log, halt)
        except ValueError as error:
            halt.set()
            return dict(failed=str(error), task=i, step=getattr(error, 'step', None),
                        log=f'{plan_path.parent.name}/{log.name}')
        return dict(end_ns=time.monotonic_ns() - start, ops=records)

    peaks, stop = dict.fromkeys(('total', *PROCESS), 0), Event()
    with ThreadPoolExecutor(max_workers=1) as watch:
        sampler = watch.submit(sample, cgroup / 'memory.stat', stop, peaks)
        try:
            with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
                futures = [pool.submit(go, i, spec) for i, spec in enumerate(tasks)]
            busy['end'] = processes_us() - scope_us(cgroup)
        finally:
            stop.set()
    sampler.result()  # a failed read fails the scope rather than leaving a partial peak
    events = dict(line.split() for line in (cgroup / 'memory.events').read_text().splitlines())
    if int(events['oom_kill']):
        # A tool killed for memory fails in its own way (cargo exits 101): the scope's count says why.
        print(json.dumps(dict(failed=f'out of memory: {events["oom_kill"]} processes killed', cgroup=group)))
        return
    results = [f.result() for f in futures]
    failures = [r for r in results if 'failed' in r]
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        failures += [dict(failed='a command left an unwaited descendant; process-tree CPU is incomplete', task=None,
                          step=dict(op='descendants', edit=None, kind=None), log=None)]
    if failures:
        # Not a result: the cell is reported failed, with each failed step and its task's log. What a command left
        # running is stopped, so it doesn't run into the next cell.
        for pid in map(int, (cgroup / 'cgroup.procs').read_text().split()):
            if pid != os.getpid():
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        while True:
            try:
                os.waitpid(-1, 0)
            except ChildProcessError:
                break
        print(json.dumps(dict(failed=f'failed steps: {len(failures)}', failures=failures, cgroup=group)))
        return
    peak = int((cgroup / 'memory.peak').read_text())
    print(json.dumps(dict(cpus=cpus, cgroup=group, tasks=results, peak_bytes=peak,
                          process_peak_bytes=peaks.pop('total'), process_part_peak_bytes=peaks,
                          wall_ns=max(r['end_ns'] for r in results), other_cpu_us=busy['end'] - busy['start'],
                          host_cpus=os.cpu_count())))


def scope(path, tasks, env, smoke, cpus):
    dump(path / 'plan.json', dict(tasks=tasks, env=env, smoke=smoke, cpus=cpus))
    argv = [a.replace('RuntimeMaxSec=300s', 'RuntimeMaxSec=3600s') for a in run.SCOPE]
    # A group that outgrows the host is killed inside its scope (a reported result), not swapped or left to the
    # host's OOM killer.
    cmd = [*argv, '-p', f'MemoryMax={MEMORY_MAX}', '-p', 'MemorySwapMax=0', '-p', 'OOMPolicy=continue',
           *(['--slice=kova-heavy.slice'] if smoke else []), '--',
           sys.executable, '-B', __file__, '_scope', path / 'plan.json']
    with (path / 'scope.log').open('w') as err:
        proc = sp.run(cmd, stdout=sp.PIPE, stderr=err, text=True)
    if proc.returncode:
        print((path / 'scope.log').read_text(), file=sys.stderr, end='')
        raise ValueError(f'scope exited {proc.returncode}; see {path / "scope.log"}')
    return json.loads(proc.stdout)


def write_tree(root, files):
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


def warm_zig(out, env):
    """Warm the toolchain in each mode without building a measured program."""
    root = out / 'warm' / 'zig'
    write_tree(root, {'build.zig': ZIG_BUILD.replace('buildcompare', 'warm'), 'src/main.zig': '''\
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var buf: [64]u8 = undefined;
    var writer = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    try writer.interface.writeAll("ready\\n");
    try writer.interface.flush();
}

test "warm the test runner" {
    try std.testing.expect(true);
}
'''})
    cmd = commands('zig')
    for step in ('build', 'test', 'release'):
        run.checked(cmd[step], root, env, root / f'{step}.log')


def blood_toolchain():
    """The directory of the Blood release that bench/build_vs_run pins, downloaded there once."""
    bench = Path(__file__).resolve().parent.parent
    sys.path += [str(bench), str(bench / 'build_vs_run')]
    import builds
    return builds.compiler('blood')


def blood_env(env, toolchain, home):
    """Blood keeps its compiled objects under HOME and the rest of its user cache under XDG_CACHE_HOME: both go to
    `home`, as they would for a user of that name. It runs with no setting of the caller's, so without the daemon."""
    env = {name: value for name, value in env.items() if not name.startswith('BLOOD_')}
    return dict(env, PATH=f'{toolchain}:{env["PATH"]}', HOME=str(home), XDG_CACHE_HOME=str(home / '.cache'),
                XDG_STATE_HOME=str(home / '.local/state'))


def warm_blood(out, env, toolchain):
    """Fill Blood's user cache with the parts of its standard library that a small program and its test use."""
    root = out / 'warm' / 'blood'
    shutil.copytree(Path(__file__).resolve().parent.parent / 'build_vs_run/warm/blood', root)
    (out / 'blood-home').mkdir()
    cmd = commands('blood')
    for step in ('build', 'test', 'release'):
        run.checked(cmd[step], root, blood_env(env, toolchain, out / 'blood-home'), root / f'{step}.log')


class States:
    """Each task's 20 programs and what their binary prints, shared by every lane of a cell. The generated program
    prints its checksum, which every edit changes; ape's check runs `ape version`, and its unit tests check the
    edits."""

    def __init__(self, tests):
        self.cache = {}
        self.tests = tests
        self.ape = ape.Program()

    def get(self, size, seed, t):
        """(program, what its first build prints, [(kind, program, what it prints)] per edit)."""
        key = size, seed, t
        if size == ape.NAME:
            if key not in self.cache:
                self.cache[key] = [(kind, p, ape.VERSION_OUTPUT) for kind, p in self.ape.edits(seed * 64 + t)]
            return self.ape, ape.VERSION_OUTPUT, self.cache[key]
        graph = Graph.seeded(size, seed, self.tests)
        if key not in self.cache:
            edits = graph.task_edits(seed * 64 + t)
            self.cache[key] = (f'{graph.checksum()}\n', [(kind, g, f'{g.checksum()}\n') for kind, g in edits])
        return graph, *self.cache[key]


def lane_commands(lane, size, kova, *, first=False):
    return {name: [kova if a == '@kova@' else a for a in argv] if isinstance(argv, list) else argv
            for name, argv in commands(lane, ape.NAME if size == ape.NAME else BIN, first=first).items()}


def tuned(lane, env, root):
    """The one setting a tuned lane changes."""
    if lane == 'go-trimpath':
        return dict(env, GOFLAGS='-trimpath')
    if lane == 'rust-shared':
        return dict(env, CARGO_BUILD_BUILD_DIR=str(root / 'rust-build'))
    return env


def oracle(out, lanes, env, kova):
    """Off the clock, before any cell: the original's end-to-end suite against each lane's build of ape as written,
    development and release. A lane whose binary fails it is not timed."""
    root = out / 'oracle'
    suite = root / 'suite'
    write_tree(suite, ape.tracked('go'))
    env = dict(env, GOCACHE=str(root / 'go-cache'), XDG_CACHE_HOME=str(root / 'xdg-cache'))
    results = {}
    for lane in lanes:
        cmd = lane_commands(lane, ape.NAME, kova)
        repo = root / lane
        write_tree(repo, ape.Program().sources(language(lane)))
        lane_env = tuned(lane, env, repo)
        results[lane] = {}
        for tier, build, exe in ('dev', cmd['build'], cmd['exe']), ('release', cmd['release'], cmd['release_exe']):
            with (root / f'{lane}-{tier}.log').open('w') as log:
                ok = (sp.run(build, cwd=repo, env=lane_env, stdout=log, stderr=log).returncode == 0
                      and sp.run(['go', 'test', '-count=1', './e2e/'], cwd=suite, stdout=log, stderr=log,
                                 env=dict(lane_env, APE_BIN=str(repo / exe))).returncode == 0)
            results[lane][tier] = 'pass' if ok else 'fail'
            print(f'end-to-end suite, {lane} {tier}: {results[lane][tier]}', file=sys.stderr, flush=True)
    return results


def split(root, cmd, env, wt, program, seed, lang, packages):
    """Off the clock, after the release builds, in the first task's worktree: three more edits, one of each kind,
    each followed by the build, the command that builds the tests without running any (none for Kova), then the
    test command. What the test command costs after the first is mostly running the tests."""
    log, out, before = root / 'split.log', [], program
    for kind, p in program.edits(f'{seed}-split', ('leaf', 'core', 'signature')):
        old = before.sources(lang)
        write_tree(wt, {name: text for name, text in p.sources(lang).items() if old[name] != text})
        rec = dict(kind=kind, build=account(cmd['build'], wt, env, log)[1])
        if cmd['split']:
            rec['tests_build'] = account(cmd['split'], wt, env, log)[1]
        stdout, rec['test'] = account(cmd['test'], wt, env, log, capture_stdout=True)
        rec['test']['tests_run'], rec['test']['tests'] = tests_run(lang, stdout.decode(), packages)
        out.append(rec)
        before = p
    return out


def failure(op, error, log):
    """A step outside the tasks that failed (the main checkout's build or tests, the split step), in the form the
    worker reports a failed task in; `log` is relative to the cell's directory."""
    return dict(failed=f'{op} failed', failures=[dict(failed=str(error), task=None, step=dict(op=op, edit=None,
                                                                                            kind=None), log=log)])


def phase_failures(phase, record):
    """The failed steps of one phase (none for a phase killed for running out of memory: that is a result)."""
    return [dict(f, phase=phase) for f in record.get('failures', ())]


def cell(root, lane, size, k, seed, loop, env, args, cpus, states):
    """One lane × size × K: build the repo's main checkout off the clock, then K tasks at once, then K releases."""
    cmd = lane_commands(lane, size, args.kova)
    first_cmd = lane_commands(lane, size, args.kova, first=True)
    lang = language(lane)
    real = size == ape.NAME
    check_args = ['version'] if real else []
    # A lane with a warmed cache starts from its own copy, so what the cache grows by is this cell's. Temporary
    # files go to the cell's scratch too: on the worktrees' filesystem, charged to the group like every other file.
    if MACHINE[lane] in WARMED:
        sp.run(['cp', '-a', '--reflink=auto', args.out / MACHINE[lane], root / MACHINE[lane]], check=True)
    (root / 'tmp').mkdir()
    env = dict(env, XDG_CACHE_HOME=str(root / 'xdg-cache'), GOCACHE=str(root / 'go-cache'),
               ZIG_GLOBAL_CACHE_DIR=str(root / 'zig-cache'), TMPDIR=str(root / 'tmp'))
    if lang == 'blood':
        env = blood_env(env, args.blood, root / 'blood-home')
    machine = root / MACHINE[lane] if MACHINE[lane] else None

    # Each reading of disk use, off the clock: allocated bytes, and with `args.on_disk` what btrfs holds for the same
    # files after compression ('on_disk'), for a worktree as a whole.
    def machine_usage():
        if not machine:
            return None  # the lane keeps none
        out = usage(machine)['tool']
        if args.on_disk:
            out['on_disk'] = compsize([machine])
        return out

    def worktree_usage(wt):
        out = usage(wt, tracked)
        if args.on_disk:
            out['on_disk'] = compsize(entries(wt))
        return out

    def together():
        """The K worktrees and the machine-level state read in one go: an extent they share (a file one tool cloned
        into every worktree) counts once, as it does on the disk."""
        return compsize([p for wt in expected for p in entries(wt)] + ([machine] if machine else []))

    disk = dict(machine=dict(start=machine_usage()))
    env = tuned(lane, env, root)
    repo = root / 'repo'
    program, _, _ = states.get(size, seed, 0)
    sources = program.sources(lang)
    count = dict(lang=lang, packages=ape.go_tests(sources) if lang == 'go' else None)
    if lang in TEST_SUMMARY:
        count['expected'] = program.test_count
    tracked = frozenset(sources)
    write_tree(repo, sources)
    log = root / 'setup.log'
    sp.run([*GIT, 'init', '-q'], cwd=repo, check=True)
    sp.run([*GIT, 'add', '-A'], cwd=repo, check=True)
    sp.run([*GIT, 'commit', '-q', '-m', 'program'], cwd=repo, check=True, env=dict(env, GIT_AUTHOR_DATE='2026-01-01T00:00:00Z', GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'))
    setup = {}
    try:
        _, setup['build'] = account(first_cmd['build'], repo, env, log)
        if loop == 'test':
            _, setup['test'] = account(cmd['test'], repo, env, log)
    except ValueError as error:
        failed = failure('setup', error, log.name)
        return dict(lane=lane, size=size, k=k, seed=seed, loop=loop, setup=setup, dev=failed, release=failed,
                    failures=phase_failures('setup', failed))
    disk.update(repo=usage(repo, tracked))
    disk['machine']['setup'] = machine_usage()
    expected = {}
    tasks = []
    for t in range(k):
        _, first, edits = states.get(size, seed, t)
        wt = root / f'wt{t:02}'
        ops = [dict(op='worktree', argv=[*GIT, 'worktree', 'add', '-q', '-B', f'task{t:02}', str(wt)], cwd=str(repo))]

        def step(edit, kind, stdout):
            step_cmd = cmd if edit else first_cmd
            # The test loop checks no binary here: the release build at the task's end checks the last edit's output.
            if loop == 'test':
                ops.append(dict(op='test', argv=step_cmd['test'], cwd=str(wt), edit=edit, kind=kind, count=count))
            else:
                ops.append(dict(op='build', argv=step_cmd['build'], cwd=str(wt), exe=cmd['exe'], args=check_args,
                                stdout=stdout, fresh=True, edit=edit, kind=kind))

        step(0, 'first', first)
        before = sources
        for n, (kind, g, c) in enumerate(edits, 1):
            after = g.sources(lang)
            changed = {name: text for name, text in after.items() if before.get(name) != text}
            assert changed and after.keys() == before.keys()
            stage = root / 'edits' / f't{t:02}' / f'{n:02}'
            write_tree(stage, changed)
            ops.append(dict(op='edit', copy=[[str(stage / name), str(wt / name)] for name in changed]))
            step(n, kind, c)
            before = after
        expected[wt] = before, edits[-1][2], edits[-1][1]
        tasks.append(ops)
    (root / 'dev').mkdir()
    os.sync()  # the main checkout's build is written back before the clock starts, not during a lane's loop
    dev = scope(root / 'dev', tasks, env, args.smoke, cpus)
    if 'failed' in dev:
        return dict(lane=lane, size=size, k=k, seed=seed, loop=loop, setup=setup, dev=dev, release=dev,
                    failures=phase_failures('dev', dev))
    disk['machine']['dev'] = machine_usage()
    disk['worktrees'] = [dict(dev=worktree_usage(wt)) for wt in expected]
    if args.on_disk:
        disk['dev_on_disk'] = together()
    for wt, (files, _, _) in expected.items():
        for name, text in files.items():
            if (wt / name).read_text() != text:
                raise ValueError(f'a command rewrote source: {wt / name}')
    (root / 'release').mkdir()
    os.sync()
    release = scope(root / 'release', [[dict(op='release', argv=cmd['release'], cwd=str(wt), exe=cmd['release_exe'],
                                              args=check_args, stdout=c)] for wt, (_, c, _) in expected.items()],
                    env, args.smoke, cpus)
    result = dict(lane=lane, size=size, k=k, seed=seed, loop=loop, setup=setup, dev=dev, release=release, disk=disk,
                  failures=phase_failures('release', release))
    if 'failed' not in release:
        disk['machine']['release'] = machine_usage()
        for record, wt in zip(disk['worktrees'], expected):
            record['release'] = worktree_usage(wt)
        if args.on_disk:
            disk['on_disk'] = together()
        if real and loop == 'test':
            wt, (_, _, last) = next(iter(expected.items()))
            try:
                result['split'] = split(root, cmd, env, wt, last, seed, lang, count['packages'])
            except ValueError as error:
                result['failures'] += phase_failures('split', failure('split', error, 'split.log'))
    return result


def kova_build(kova):
    """The compiler's commit and build mode when it is a shared optimised install (tools/kova_at.py), else None."""
    try:
        return (Path(kova).parents[1] / 'REVISION').read_text().split('\n')[:2]
    except OSError:
        return None


def keep_logs(root, dest):
    """Copy a cell's logs and plans (not its worktrees) to dest."""
    for path in [*root.glob('*.log'), *root.glob('dev/*'), *root.glob('release/*')]:
        (dest / path.relative_to(root)).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, dest / path.relative_to(root))


def quoted(sizes):
    """The size of the generated program a headline quotes: its largest; None without one."""
    return max((size for size in sizes if size != ape.NAME), key=list(SIZES).index, default=None)


def plan(args):
    """Each round's cells in the order they run: (size, K, lane). Every round rotates the lane order by one. A lane
    whose real-program build fails the end-to-end suite is left out when the run finds it, not here. The headline runs
    every lane at every width on its quoted size only (a tuned lane at the widest only), Kova alone at the narrowest
    width on each smaller size, and the real program in the default lanes at the widest."""
    rounds = []
    widest, narrowest, top = max(args.widths), min(args.widths), quoted(args.sizes)
    for rep in range(1 if args.smoke else args.rounds):
        order = args.lanes[rep % len(args.lanes):] + args.lanes[:rep % len(args.lanes)]
        cells = []
        for size in args.sizes:
            for k in args.widths:
                for lane in order:
                    if size == 'hello' and lane not in ('kova', *GENERATED_ONLY):
                        continue
                    if args.headline and (size == ape.NAME and (k < widest or lane not in DEFAULT_LANES)
                                          or size not in (ape.NAME, top) and (lane != 'kova' or k > narrowest)
                                          or size == top and k < widest and lane not in DEFAULT_LANES):
                        continue
                    if lane == 'rust-shared' and k > 1 and not args.shared_k:
                        # Concurrent worktrees sharing one build directory get each other's binaries (REPORT.md).
                        continue
                    cells.append((size, k, lane))
        rounds.append(cells)
    return rounds


def run_matrix(args):
    """The full run polices admission: before each round it waits for an idle host, and it discards and reruns a
    cell during which a gate holder appeared. The headline records instead: it refuses to start beside a gate holder,
    then runs each cell once and keeps it, with the load and holders before and after it. A smoke does neither."""
    cpus = sorted(os.sched_getaffinity(0))
    watch = AdmissionWatch(args.gate)
    police = not args.smoke and not args.headline
    if args.headline and not args.smoke:
        # Any number of CPUs, all of them: the page names the count, and the lanes are compared within one run.
        if 'KOVA_HEAVY_TOKEN' in os.environ or 'KOVA_HEAVY_QUIET' in os.environ:
            raise ValueError('the headline runs directly, not as a tools/heavy.sh job')
        if len(cpus) != os.cpu_count():
            raise ValueError(f'the headline needs every logical CPU of the host: this process may use {len(cpus)} of '
                             f'{os.cpu_count()}; run it outside any slice or command that limits its CPUs')
        if holders := watch.holders():
            raise ValueError('a tools/heavy.sh job holds a ticket; start the headline when none does:\n'
                             + '\n'.join(holders))
    elif not args.smoke:
        if len(cpus) != 12 or 'KOVA_HEAVY_TOKEN' in os.environ or 'KOVA_HEAVY_QUIET' in os.environ:
            raise ValueError('timing requires a direct session on all 12 logical CPUs')
    if args.out.exists():
        raise ValueError('output must not exist; never reuse a measured application cache')
    args.out.mkdir()
    filesystem = capture('stat', '-f', '-c', '%T', args.out)
    if not args.smoke and filesystem == 'tmpfs':
        # Files there stay in memory: a large cell's worktrees would fill its memory limit.
        raise ValueError('output must be on a disk-backed filesystem, not tmpfs')
    args.on_disk = on_disk_here(args.out, filesystem)
    began = time.monotonic()
    # The run's start in local time with its UTC offset, as the runtime benchmarks keep theirs; pages show its date.
    date = datetime.now().astimezone().isoformat(timespec='seconds')
    env = dict(os.environ, **ape.GIT_ENV, GOCACHE=str(args.out / 'go-cache'), XDG_CACHE_HOME=str(args.out / 'xdg-cache'),
               ZIG_GLOBAL_CACHE_DIR=str(args.out / 'zig-cache'))
    env.pop('ZIG_LOCAL_CACHE_DIR', None)  # each Zig worktree keeps its own local cache
    os.environ.setdefault('XDG_RUNTIME_DIR', f'/run/user/{os.getuid()}')
    os.environ.setdefault('DBUS_SESSION_BUS_ADDRESS', 'unix:path=' + os.environ['XDG_RUNTIME_DIR'] + '/bus')
    generated = [size for size in args.sizes if size != ape.NAME]
    languages = [lang for lang in LANGUAGES if lang not in GENERATED_ONLY or lang in args.lanes]
    graphs = {size: Graph.seeded(size, 1611, args.tests_per_unit) for size in generated}
    counts = {size: {lang: source_lines(graph.sources(lang)) for lang in languages} for size, graph in graphs.items()}
    tests = {size: graph.test_count for size, graph in graphs.items()}
    machine = dict(cpus=cpus, cpu=next(line.partition(':')[2].strip() for line in
                                       Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')),
                   kernel=os.uname().release, mem_total=Path('/proc/meminfo').read_text().splitlines()[0],
                   filesystem=filesystem, compression=compression(args.out))
    tools = dict(zip(('zig', 'go', 'rustc', 'cargo', 'git'),
                     (capture('zig', 'version'), capture('go', 'version'), capture('rustc', '-Vv'),
                      capture('cargo', '-V'), capture('git', '--version'))))
    if 'cpp' in args.lanes:
        tools.update(cpp=capture('c++', '--version').splitlines()[0], cmake=capture('cmake', '--version').splitlines()[0],
                     ninja=capture('ninja', '--version'))
    args.blood = blood_toolchain() if 'blood' in args.lanes else None
    if args.blood:
        tools.update(blood=capture(args.blood / 'blood', '--version'),
                     clang=capture('clang', '--version').splitlines()[0])
    tools.update(kova=args.kova, kova_sha256=capture('sha256sum', args.kova).split()[0],
                 kova_revision=kova_build(args.kova), repo_head=capture('git', '-C', run.ROOT, 'rev-parse', 'HEAD'))
    receipt = dict(smoke=args.smoke, headline=args.headline, date=date, lines=counts,
                   tests_per_unit=args.tests_per_unit, tests=tests, machine=machine, tools=tools, loop=args.loop,
                   lanes=args.lanes, sizes=args.sizes, widths=args.widths, cells=[], discarded=[])
    rounds = plan(args)
    if ape.NAME in args.sizes:
        planned = {lane for cells in rounds for size, _, lane in cells if size == ape.NAME}
        lanes = [lane for lane in args.lanes if lane in planned]
        receipt[ape.NAME] = dict(lines={lang: ape.size(lang, ape.Program().sources(lang)) for lang in ape.LANGS},
                              tests={lang: ape.test_count(lang, ape.Program().sources(lang)) for lang in ape.LANGS},
                              oracle=oracle(args.out, lanes, env, args.kova))
        dump(args.out / 'receipt.json', receipt)
    run.warm(args.out, env, args.kova)
    if 'zig' in args.lanes:
        warm_zig(args.out, env)
    if args.blood:
        warm_blood(args.out, env, args.blood)
    states = States(args.tests_per_unit)
    if police:
        capture(args.gate, 'status')
    for rep, cells in enumerate(rounds):
        if police:
            while (load := os.getloadavg())[0] >= 1.5 or watch.holders():
                print(f'waiting for idle host: load {load[0]:.2f}', file=sys.stderr, flush=True)
                time.sleep(15)
        for size, k, lane in cells:
            if size == ape.NAME and 'fail' in receipt[ape.NAME]['oracle'][lane].values():
                continue  # red: its binary fails the original's end-to-end suite
            for retry in range(16):
                # Every lane of a cell gets one program and the same edits; a retry gets a fresh program.
                seed = ((rep * 8 + PROGRAMS.index(size)) * 8 + args.widths.index(k)) * 16 + retry + 1
                root = args.out / f'r{rep}-{size}-k{k}-{lane}-{retry}'
                root.mkdir()
                print(f'round {rep + 1}: {args.loop} {size} K={k} {lane}', file=sys.stderr, flush=True)
                with watch:
                    before = dict(load=os.getloadavg(), holders=watch.holders())
                    started = time.monotonic()
                    result = cell(root, lane, size, k, seed, args.loop, env, args, cpus, states)
                    result.update(round=rep, load_before=before['load'], holders_before=before['holders'],
                                  load_after=os.getloadavg(), holders_after=watch.holders(),
                                  holding_events=watch.events(), cell_s=round(time.monotonic() - started, 1))
                if result['failures']:
                    # A failed cell is kept with its logs, never retried for failing (a holder discards it in the
                    # full run, as it would any cell).
                    result['logs'] = f'failed/{root.name}'
                    keep_logs(root, args.out / result['logs'])
                    print(f'failed: {result["failures"][0]["failed"]}; logs in {args.out / result["logs"]}',
                          file=sys.stderr, flush=True)
                shutil.rmtree(root)
                if not police or not (result['holders_before'] or result['holders_after']
                                      or result['holding_events']):
                    receipt['cells'].append(result)
                    break
                print(f'discarding: holders {result["holders_after"]} {result["holding_events"]}',
                      file=sys.stderr, flush=True)
                receipt['discarded'].append({n: v for n, v in result.items() if n not in ('dev', 'release')})
            else:
                raise ValueError('16 discarded attempts in a row')
            receipt['duration_s'] = round(time.monotonic() - began)
            dump(args.out / 'receipt.json', receipt)
    red = [f'{lane} fails the end-to-end suite' for lane, tiers in receipt.get(ape.NAME, {}).get('oracle', {}).items()
           if 'fail' in tiers.values()]
    failed = [f'{c["lane"]} {c["size"]} K={c["k"]} round {c["round"] + 1}: {c["failures"][0]["failed"]} (logs: '
              f'{args.out / c["logs"]})' for c in receipt['cells'] if c['failures']]
    if red or failed:
        raise SystemExit('\n'.join(['the receipt is complete, but:', *red, *failed]))


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '_scope':
        worker(Path(sys.argv[2]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=lambda s: Path(s).resolve(), help='new output directory in scratch')
    parser.add_argument('--kova', required=True, type=lambda s: str(run.measured(s).resolve()))
    parser.add_argument('--gate', type=Path, default=run.ROOT / 'tools/heavy.sh', help='heavy.sh to observe')
    parser.add_argument('--smoke', action='store_true', help='one round, checksums only; use the gate test class')
    parser.add_argument('--headline', action='store_true',
                        help='the cells the project README quotes, 3 rounds of the test loop with 10 tests per '
                        'unit: 50k at K=1 and 16 (kova, cpp, rust, zig, go, blood), and kova alone at K=1 on hello, 1k '
                        'and 10k; records the load and gate holders instead of waiting for an idle host; flags given '
                        'override the preset (the largest size given is the quoted one)')
    parser.add_argument('--loop', choices=LOOPS)
    parser.add_argument('--lanes', nargs='+', choices=LANES)
    parser.add_argument('--sizes', nargs='+', choices=PROGRAMS,
                        help='sizes of the generated program, or ape, the real program')
    parser.add_argument('--widths', nargs='+', type=int)
    parser.add_argument('--rounds', type=int)
    parser.add_argument('--tests-per-unit', type=int, metavar='N',
                        help='tests per unit; above 1, main also gets one test that calls every unit')
    parser.add_argument('--shared-k', action='store_true', help='also run rust-shared with K > 1 (fails its check)')
    try:
        args = options(parser.parse_args())
    except ValueError as error:
        parser.error(str(error))
    run_matrix(args)


def options(args):
    """Fill what no flag gave from the run's preset: the headline's with --headline, else the full matrix's."""
    for name, value in (HEADLINE if args.headline else FULL).items():
        if getattr(args, name) is None:
            setattr(args, name, value)
    if ape.NAME in args.sizes and set(GENERATED_ONLY).intersection(args.lanes):
        raise ValueError(f'Zig, C++ and Blood require generated sizes ({", ".join(SIZES)}); '
                         'for --sizes ape, select lanes without zig, cpp or blood')
    return args


if __name__ == '__main__':
    main()
