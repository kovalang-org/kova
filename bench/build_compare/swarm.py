#!/usr/bin/env python3
"""The worktree-swarm lifecycle: K agent tasks at once, each a git worktree of one built repo, a first build, 20
edits each followed by a rebuild (and, in the test loop, the test command), then one release build."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import shutil
import subprocess as sp
import sys
from threading import Barrier, Event
import time

from graph import SIZES, Graph, source_lines
import run
from run import CGROUP, LIBC, AdmissionWatch, capture, dump

LANES = ('kova', 'go', 'rust', 'go-trimpath', 'rust-shared')
WIDTHS = (1, 4, 8, 16, 32)
LOOPS = ('build', 'test')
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
MACHINE = {'kova': 'xdg-cache', 'go': 'go-cache', 'go-trimpath': 'go-cache', 'rust': None, 'rust-shared': 'rust-build'}
WARMED = ('xdg-cache', 'go-cache')  # warmed once per run, copied into each cell of a lane that keeps it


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


def commands(lane):
    lang = language(lane)
    if lang == 'kova':
        return dict(build=['@kova@', 'build', '.'], release=['@kova@', 'build', '--release', '.'],
                    test=['@kova@', 'test', '.'], exe=f'kova-out/dev/{BIN}', release_exe=f'kova-out/release/{BIN}')
    if lang == 'go':
        return dict(build=['go', 'build'], release=['go', 'build'], test=['go', 'test', './...'],
                    exe=BIN, release_exe=BIN)
    return dict(build=['cargo', 'build', '--offline'], release=['cargo', 'build', '--offline', '--release'],
                test=['cargo', 'test', '--offline'], exe=f'target/debug/{BIN}', release_exe=f'target/release/{BIN}')


def account(argv, cwd, env, log, capture_stdout=False):
    start = time.monotonic_ns()
    with log.open('ab') as out:
        out.write(f'$ {" ".join(map(str, argv))}\n'.encode())
        out.flush()
        p = sp.Popen(argv, cwd=cwd, env=env, stdout=sp.PIPE if capture_stdout else out, stderr=out, stdin=sp.DEVNULL)
        stdout = p.stdout.read() if capture_stdout else b''
        _, status, usage = os.wait4(p.pid, 0)
    wall = time.monotonic_ns() - start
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


def task(spec, env, log):
    """One agent's task: a list of operations run in order. Returns one record per timed operation."""
    records = []
    for op in spec:
        if 'copy' in op:
            for src, dst in op['copy']:
                Path(dst).write_bytes(Path(src).read_bytes())
            continue
        if op['op'] == 'worktree':
            rec = add_worktree(op, env, log)
        else:
            stdout, rec = account(op['argv'], op['cwd'], env, log)
        rec.setdefault('retries', 0)
        rec.update(op=op['op'], edit=op.get('edit'), kind=op.get('kind'))
        records.append(rec)
        if 'exe' in op:
            exe = Path(op['cwd']) / op['exe']
            stdout, check = account([exe], op['cwd'], env, log, capture_stdout=True)
            if stdout != f'{op["checksum"]}\n'.encode():
                raise ValueError(f'{exe}: expected {op["checksum"]}, got {stdout!r}; see {log}')
            check.update(op='check', edit=op.get('edit'), kind=op.get('kind'), retries=0)
            records.append(check)
    return records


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


def worker(plan_path):
    """Inside a fresh scope: start every task at one barrier, then report each task and the group."""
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
    if not smoke and (cpus != config['cpus'] or len(cpus) != 12):
        raise ValueError(f'need all 12 logical CPUs: {cpus}')
    tasks = config['tasks']
    start = None

    def start_batch():
        nonlocal start
        start = time.monotonic_ns()

    barrier = Barrier(len(tasks), action=start_batch)

    def go(i, spec):
        barrier.wait()
        records = task(spec, config['env'], plan_path.parent / f'task{i:02}.log')
        return dict(end_ns=time.monotonic_ns() - start, ops=records)

    peaks, stop = dict.fromkeys(('total', *PROCESS), 0), Event()
    with ThreadPoolExecutor(max_workers=1) as watch:
        sampler = watch.submit(sample, cgroup / 'memory.stat', stop, peaks)
        try:
            with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
                futures = [pool.submit(go, i, spec) for i, spec in enumerate(tasks)]
        finally:
            stop.set()
    sampler.result()  # a failed read fails the scope rather than leaving a partial peak
    events = dict(line.split() for line in (cgroup / 'memory.events').read_text().splitlines())
    if int(events['oom_kill']):
        # A tool killed for memory fails in its own way (cargo exits 101): the scope's count says why.
        print(json.dumps(dict(failed=f'out of memory: {events["oom_kill"]} processes killed', cgroup=group)))
        return
    results = [f.result() for f in futures]
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise ValueError('a command left an unwaited descendant; process-tree CPU is incomplete')
    peak = int((cgroup / 'memory.peak').read_text())
    print(json.dumps(dict(cpus=cpus, cgroup=group, tasks=results, peak_bytes=peak,
                          process_peak_bytes=peaks.pop('total'), process_part_peak_bytes=peaks,
                          wall_ns=max(r['end_ns'] for r in results))))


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


class States:
    """Each task's 20 programs and their checksums, shared by every lane of a cell."""

    def __init__(self, tests):
        self.cache = {}
        self.tests = tests

    def get(self, size, seed, t):
        key = size, seed, t
        graph = Graph.seeded(size, seed, self.tests)
        if key not in self.cache:
            edits = graph.task_edits(seed * 64 + t)
            self.cache[key] = (graph.checksum(), [(kind, g, g.checksum()) for kind, g in edits])
        return graph, *self.cache[key]


def cell(root, lane, size, k, seed, loop, env, args, cpus, states):
    """One lane × size × K: build the repo's main checkout off the clock, then K tasks at once, then K releases."""
    cmd = {name: [args.kova if a == '@kova@' else a for a in argv] if isinstance(argv, list) else argv
           for name, argv in commands(lane).items()}
    lang = language(lane)
    # A lane with a warmed cache starts from its own copy, so what the cache grows by is this cell's. Temporary
    # files go to the cell's scratch too: on the worktrees' filesystem, charged to the group like every other file.
    if MACHINE[lane] in WARMED:
        sp.run(['cp', '-a', '--reflink=auto', args.out / MACHINE[lane], root / MACHINE[lane]], check=True)
    (root / 'tmp').mkdir()
    env = dict(env, XDG_CACHE_HOME=str(root / 'xdg-cache'), GOCACHE=str(root / 'go-cache'), TMPDIR=str(root / 'tmp'))
    machine = root / MACHINE[lane] if MACHINE[lane] else None

    def machine_usage():
        return usage(machine)['tool'] if machine else None  # the lane keeps none

    disk = dict(machine=dict(start=machine_usage()))
    if lane == 'go-trimpath':
        env['GOFLAGS'] = '-trimpath'
    if lane == 'rust-shared':
        env['CARGO_BUILD_BUILD_DIR'] = str(root / 'rust-build')
    repo = root / 'repo'
    graph, checksum, _ = states.get(size, seed, 0)
    sources = graph.sources(lang)
    tracked = frozenset(sources)
    write_tree(repo, sources)
    log = root / 'setup.log'
    sp.run([*GIT, 'init', '-q'], cwd=repo, check=True)
    sp.run([*GIT, 'add', '-A'], cwd=repo, check=True)
    sp.run([*GIT, 'commit', '-q', '-m', 'program'], cwd=repo, check=True, env=dict(env, GIT_AUTHOR_DATE='2026-01-01T00:00:00Z', GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'))
    setup = {}
    _, setup['build'] = account(cmd['build'], repo, env, log)
    if loop == 'test':
        _, setup['test'] = account(cmd['test'], repo, env, log)
    disk.update(repo=usage(repo, tracked))
    disk['machine']['setup'] = machine_usage()
    expected = {}
    tasks = []
    for t in range(k):
        _, first, edits = states.get(size, seed, t)
        wt = root / f'wt{t:02}'
        ops = [dict(op='worktree', argv=[*GIT, 'worktree', 'add', '-q', '-B', f'task{t:02}', str(wt)], cwd=str(repo))]

        def rebuild(edit, kind, checksum):
            ops.append(dict(op='build', argv=cmd['build'], cwd=str(wt), exe=cmd['exe'], checksum=checksum,
                            edit=edit, kind=kind))
            if loop == 'test':
                ops.append(dict(op='test', argv=cmd['test'], cwd=str(wt), edit=edit, kind=kind))

        rebuild(0, 'first', first)
        before = sources
        for n, (kind, g, c) in enumerate(edits, 1):
            after = g.sources(lang)
            changed = {name: text for name, text in after.items() if before.get(name) != text}
            assert changed and after.keys() == before.keys()
            stage = root / 'edits' / f't{t:02}' / f'{n:02}'
            write_tree(stage, changed)
            ops.append(dict(op='edit', copy=[[str(stage / name), str(wt / name)] for name in changed]))
            rebuild(n, kind, c)
            before = after
        expected[wt] = before, edits[-1][2]
        tasks.append(ops)
    (root / 'dev').mkdir()
    os.sync()  # the main checkout's build is written back before the clock starts, not during a lane's loop
    dev = scope(root / 'dev', tasks, env, args.smoke, cpus)
    if 'failed' in dev:
        return dict(lane=lane, size=size, k=k, seed=seed, loop=loop, setup=setup, dev=dev, release=dev)
    disk['machine']['dev'] = machine_usage()
    disk['worktrees'] = [dict(dev=usage(wt, tracked)) for wt in expected]
    for wt, (files, _) in expected.items():
        for name, text in files.items():
            if (wt / name).read_text() != text:
                raise ValueError(f'build rewrote source: {wt / name}')
    (root / 'release').mkdir()
    os.sync()
    release = scope(root / 'release', [[dict(op='release', argv=cmd['release'], cwd=str(wt), exe=cmd['release_exe'],
                                              checksum=c)] for wt, (_, c) in expected.items()], env, args.smoke, cpus)
    if 'failed' not in release:
        disk['machine']['release'] = machine_usage()
        for record, wt in zip(disk['worktrees'], expected):
            record['release'] = usage(wt, tracked)
    return dict(lane=lane, size=size, k=k, seed=seed, loop=loop, setup=setup, dev=dev, release=release, disk=disk)


def run_matrix(args):
    cpus = sorted(os.sched_getaffinity(0))
    if not args.smoke:
        if len(cpus) != 12 or 'KOVA_HEAVY_TOKEN' in os.environ or 'KOVA_HEAVY_QUIET' in os.environ:
            raise ValueError('timing requires a direct session on all 12 logical CPUs')
    if args.out.exists():
        raise ValueError('output must not exist; never reuse a measured application cache')
    args.out.mkdir()
    filesystem = capture('stat', '-f', '-c', '%T', args.out)
    if not args.smoke and filesystem == 'tmpfs':
        # Files there stay in memory: a large cell's worktrees would fill its memory limit.
        raise ValueError('output must be on a disk-backed filesystem, not tmpfs')
    env = dict(os.environ, GOCACHE=str(args.out / 'go-cache'), XDG_CACHE_HOME=str(args.out / 'xdg-cache'))
    os.environ.setdefault('XDG_RUNTIME_DIR', f'/run/user/{os.getuid()}')
    os.environ.setdefault('DBUS_SESSION_BUS_ADDRESS', 'unix:path=' + os.environ['XDG_RUNTIME_DIR'] + '/bus')
    counts = {size: {lang: source_lines(Graph.seeded(size, 1611, args.tests_per_unit).sources(lang))
                     for lang in ('kova', 'go', 'rust')} for size in args.sizes}
    tests = {size: Graph.seeded(size, 1611, args.tests_per_unit).test_count for size in args.sizes}
    machine = dict(cpus=cpus, cpu=next(line.partition(':')[2].strip() for line in
                                       Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')),
                   kernel=os.uname().release, mem_total=Path('/proc/meminfo').read_text().splitlines()[0],
                   filesystem=filesystem)
    tools = dict(zip(('zig', 'go', 'rustc', 'cargo', 'git'),
                     (capture('zig', 'version'), capture('go', 'version'), capture('rustc', '-Vv'),
                      capture('cargo', '-V'), capture('git', '--version'))))
    tools.update(kova_sha256=capture('sha256sum', args.kova).split()[0],
                 repo_head=capture('git', '-C', run.ROOT, 'rev-parse', 'HEAD'))
    receipt = dict(smoke=args.smoke, lines=counts, tests_per_unit=args.tests_per_unit, tests=tests, machine=machine,
                   tools=tools, loop=args.loop,
                   lanes=args.lanes, sizes=args.sizes, widths=args.widths, cells=[], discarded=[])
    run.warm(args.out, env, args.kova)
    states = States(args.tests_per_unit)
    watch = AdmissionWatch(args.gate)
    if not args.smoke:
        capture(args.gate, 'status')
    for rep in range(1 if args.smoke else args.rounds):
        if not args.smoke:
            while (load := os.getloadavg())[0] >= 1.5 or watch.holders():
                print(f'waiting for idle host: load {load[0]:.2f}', file=sys.stderr, flush=True)
                time.sleep(15)
        order = args.lanes[rep % len(args.lanes):] + args.lanes[:rep % len(args.lanes)]
        for size in args.sizes:
            for k in args.widths:
                for lane in order:
                    if size == 'hello' and lane != 'kova':
                        continue
                    if lane == 'rust-shared' and k > 1 and not args.shared_k:
                        # Concurrent worktrees sharing one build directory get each other's binaries (REPORT.md).
                        continue
                    for retry in range(16):
                        # Every lane of a cell gets one program and the same edits; a retry gets a fresh program.
                        seed = ((rep * 8 + list(SIZES).index(size)) * 8 + args.widths.index(k)) * 16 + retry + 1
                        root = args.out / f'r{rep}-{size}-k{k}-{lane}-{retry}'
                        root.mkdir()
                        print(f'round {rep + 1}: {args.loop} {size} K={k} {lane}', file=sys.stderr, flush=True)
                        with watch:
                            before = dict(load=os.getloadavg(), holders=watch.holders())
                            result = cell(root, lane, size, k, seed, args.loop, env, args, cpus, states)
                            result.update(round=rep, load_before=before['load'], holders_before=before['holders'],
                                          load_after=os.getloadavg(), holders_after=watch.holders(),
                                          holding_events=watch.events())
                        shutil.rmtree(root)
                        if args.smoke or not (result['holders_before'] or result['holders_after']
                                              or result['holding_events']):
                            receipt['cells'].append(result)
                            break
                        print(f'discarding: holders {result["holders_after"]} {result["holding_events"]}',
                              file=sys.stderr, flush=True)
                        receipt['discarded'].append({n: v for n, v in result.items() if n not in ('dev', 'release')})
                    else:
                        raise ValueError('16 discarded attempts in a row')
                    dump(args.out / 'receipt.json', receipt)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '_scope':
        worker(Path(sys.argv[2]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=lambda s: Path(s).resolve(), help='new output directory in scratch')
    parser.add_argument('--kova', required=True, type=lambda s: str(Path(s).resolve()))
    parser.add_argument('--gate', type=Path, default=run.ROOT / 'tools/heavy.sh', help='heavy.sh to observe')
    parser.add_argument('--smoke', action='store_true', help='one round, checksums only; use the gate test class')
    parser.add_argument('--loop', choices=LOOPS, default='build')
    parser.add_argument('--lanes', nargs='+', choices=LANES, default=list(LANES))
    parser.add_argument('--sizes', nargs='+', choices=list(SIZES), default=['hello', '1k', '10k', '50k'])
    parser.add_argument('--widths', nargs='+', type=int, default=list(WIDTHS))
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--tests-per-unit', type=int, default=1, metavar='N',
                        help='tests per unit; above 1, main also gets one test that calls every unit')
    parser.add_argument('--shared-k', action='store_true', help='also run rust-shared with K > 1 (fails its check)')
    run_matrix(parser.parse_args())


if __name__ == '__main__':
    main()
