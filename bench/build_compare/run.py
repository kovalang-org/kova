#!/usr/bin/env python3
"""Case A: independent cold projects followed by one body edit per project."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess as sp
import sys
from threading import Barrier
import time

from gen import LANES, Program, line_count

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent))
from build_job import job
from common import measured

WIDTHS = (1, 16)
TIERS = ('dev', 'release')
ROUNDS = 5
BIN = 'buildcompare'
SCOPE = ['systemd-run', '--user', '--scope', '--quiet', '--collect', '--expand-environment=no',
         '-p', 'MemoryAccounting=yes', '-p', 'RuntimeMaxSec=300s', '-p', 'TimeoutStopSec=3s']
CGROUP = Path('/sys/fs/cgroup')
LIBC = ctypes.CDLL(None, use_errno=True)


def dump(path, data):
    path.write_text(json.dumps(data, indent=2) + '\n')


def capture(*argv, **kw):
    return sp.check_output(argv, text=True, **kw).strip()


def build_plan(lane, tier, project, env, kova):
    exe = project / BIN
    release = tier == 'release'
    if lane == 'kova':
        argv = [kova, 'build', *(['--release'] if release else []), '.']
        exe = project / 'kova-out' / tier / BIN
    elif lane == 'go':
        argv = ['go', 'build']
    else:
        argv = ['cargo', 'build', '--offline', *(['--release'] if release else [])]
        exe = project / 'target' / ('release' if release else 'debug') / BIN
    return dict(steps=[dict(argv=argv)], cwd=str(project), env=env, exe=str(exe))


def checked(argv, cwd, env, log):
    with log.open('w') as out:
        proc = sp.run(argv, cwd=cwd, env=env, stdout=out, stderr=out, stdin=sp.DEVNULL)
    if proc.returncode:
        raise ValueError(f'{argv} exited {proc.returncode}; see {log}')


def warm(root, env, kova):
    warm = root / 'warm'
    go = warm / 'go'
    go.mkdir(parents=True)
    # Match the Go app's std closure and defaults, but never build a measured package.
    (go / 'go.mod').write_text('module example.org/warm\n\ngo 1.26\n')
    (go / 'main.go').write_text('package main\nimport "fmt"\nfunc main() { fmt.Println("ready") }\n')
    checked(['go', 'build', 'std'], go, env, warm / 'go-std.log')
    checked(['go', 'build'], go, env, warm / 'go.log')
    ko = warm / 'kova'
    (ko / 'src').mkdir(parents=True)
    (ko / 'kova.toml').write_text('name = "warm"\nversion = "0.1.0"\n')
    (ko / 'src' / 'main.kova').write_text('import std\nimport std::stdout\n\n'
                                         'fn main(io: std::Io) !std::IoError {\n'
                                         '    try stdout::print("ready\\n", io)\n}\n')
    for tier in TIERS:
        plan = build_plan('kova', tier, ko, env, kova)
        checked(plan['steps'][0]['argv'], ko, env, warm / f'kova-{tier}.log')


def worker(plan_path):
    config = json.loads(plan_path.read_text())
    if LIBC.prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        raise OSError(ctypes.get_errno(), 'cannot become a child subreaper')
    group = next(line[3:] for line in Path('/proc/self/cgroup').read_text().splitlines() if line.startswith('0::'))
    cgroup = CGROUP / group.lstrip('/')
    if not cgroup.name.endswith('.scope'):
        raise ValueError(f'expected a fresh scope, got {group}')
    cpus = sorted(os.sched_getaffinity(0))
    smoke = config['smoke']
    if not smoke:
        if cpus != config['cpus'] or len(cpus) != 12:
            raise ValueError(f'need all 12 logical CPUs: {cpus}')
        for path in (cgroup, *cgroup.parents):
            if path == CGROUP:
                break
            if (path / 'cpu.max').exists():
                quota, period = (path / 'cpu.max').read_text().split()
                if quota != 'max' and int(quota) < 12 * int(period):
                    raise ValueError(f'CPU quota in {path}: {quota}/{period}')
    jobs = config['jobs']
    start = None

    def start_batch():
        nonlocal start
        if not smoke:
            start = time.monotonic_ns()

    barrier = Barrier(len(jobs), action=start_batch)

    def run(i, spec):
        barrier.wait()
        result = job(spec, plan_path.parent / f'{i}.log', smoke)
        return result, None if smoke else time.monotonic_ns()

    with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
        pending = [pool.submit(run, i, spec) for i, spec in enumerate(jobs)]
        results, ends = zip(*(p.result() for p in pending))
    if errors := [j['error'] for j in results if 'error' in j]:
        raise ValueError('\n'.join(errors))
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise ValueError('build left an unwaited descendant; process-tree CPU is incomplete')
    result = dict(cpus=cpus, cgroup=group)
    if not smoke:
        peak = int((cgroup / 'memory.peak').read_text())
        if peak <= 0:
            raise ValueError(f'invalid memory.peak: {cgroup}')
        result.update(wall_ns=max(ends) - start, peak_bytes=peak,
                      max_rss_kib=max(j['max_rss_kib'] for j in results),
                      user_us=sum(j['user_us'] for j in results), sys_us=sum(j['sys_us'] for j in results))
        result['cpu_us'] = result['user_us'] + result['sys_us']
    print(json.dumps(result))


def scope(path, jobs, smoke, cpus):
    path.mkdir()
    dump(path / 'plan.json', dict(jobs=jobs, smoke=smoke, cpus=cpus))
    cmd = [*SCOPE, *(['--slice=kova-heavy.slice'] if smoke else []), '--',
           sys.executable, '-B', __file__, '_scope', path / 'plan.json']
    with (path / 'scope.log').open('w') as err:
        proc = sp.run(cmd, stdout=sp.PIPE, stderr=err, text=True)
    if proc.returncode:
        print((path / 'scope.log').read_text(), file=sys.stderr, end='')
        raise ValueError(f'build scope exited {proc.returncode}; see {path / "scope.log"}')
    return json.loads(proc.stdout)


def batch(run, lane, tier, seeds, env, args, cpus, counts):
    root = run / lane
    programs = [Program.seeded(seed) for seed in seeds]
    jobs, sources = [], []
    for i, program in enumerate(programs):
        project = root / f'copy{i:02}'
        source = program.write(project, lane)
        if sum(map(line_count, source.values())) != counts[lane]:
            raise ValueError(f'{project}: unexpected source line count')
        sources.append(source)
        jobs.append(build_plan(lane, tier, project, env, args.kova))
    samples = {}
    for state in ('cold', 'edit'):
        edited = state == 'edit'
        if edited:
            for program, source in zip(programs, sources, strict=True):
                program.edit(lane, source)
        sample = scope(root / state, jobs, args.smoke, cpus)
        expected = []
        for i, (spec, program, source) in enumerate(zip(jobs, programs, sources, strict=True)):
            for path, text in source.items():
                if path.read_text() != text:
                    raise ValueError(f'build rewrote generated source: {path}')
            checksum = program.checksum(edited)
            if edited and checksum == samples['cold']['checksums'][i]:
                raise ValueError(f'seed {seeds[i]}: edit did not change the checksum')
            stdout = sp.check_output([spec['exe']], cwd=spec['cwd'], env=spec['env'], timeout=30)
            if stdout != f'{checksum}\n'.encode():
                raise ValueError(f'{lane} {tier} {state} seed {seeds[i]}: expected {checksum}, got {stdout!r}')
            expected.append(checksum)
        samples[state] = dict(sample, checksums=expected)
    shutil.rmtree(root)
    return samples


class AdmissionWatch:
    """Observe holding-ticket creation (including a short holder between status checks)."""

    HEADER = struct.Struct('iIII')  # struct inotify_event, excluding the name

    def __init__(self, gate):
        self.gate = gate
        # The gate script owns its directory's default: `shared_tmp=…`, then `$shared_tmp/kova-heavy`.
        shared = next(line.partition('=')[2] for line in Path(gate).read_text().splitlines()
                      if line.startswith('shared_tmp='))
        self.directory = os.environ.get('KOVA_HEAVY_DIR', f'{shared}/kova-heavy')

    def holders(self):
        return [line for line in capture(self.gate, 'status').splitlines() if line.startswith('holding ')]

    def __enter__(self):
        self.fd = LIBC.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), 'inotify_init1')
        # IN_MOVED_TO | IN_CREATE | IN_DELETE_SELF | IN_MOVE_SELF; also get queue overflow.
        if LIBC.inotify_add_watch(self.fd, os.fsencode(self.directory), 0x80 | 0x100 | 0x400 | 0x800) < 0:
            os.close(self.fd)
            raise OSError(ctypes.get_errno(), f'inotify_add_watch: {self.directory}')
        return self

    def events(self):
        found = []
        while True:
            try:
                data = os.read(self.fd, 65536)
            except BlockingIOError:
                return found
            pos = 0
            while pos < len(data):
                _, mask, _, n = self.HEADER.unpack_from(data, pos)
                pos += self.HEADER.size
                name = os.fsdecode(data[pos:pos + n].rstrip(b'\0'))
                if name.endswith('.holding'):
                    found.append(name)
                if mask & (0x400 | 0x800 | 0x4000 | 0x8000):  # deleted/moved/overflow/ignored
                    raise ValueError(f'lost heavy.sh admission watch: inotify mask {mask:#x}')
                pos += n

    def __exit__(self, *exc):
        os.close(self.fd)


def round_runs(write, rep, attempt, env, args, cpus, counts):
    result = []
    order = LANES[rep % len(LANES):] + LANES[:rep % len(LANES)]
    for t, tier in enumerate(TIERS):
        for w, k in enumerate(WIDTHS):
            # New application inputs in every condition and attempt; each lane gets the same seed list.
            base = 1611000 + ((attempt * len(TIERS) + t) * len(WIDTHS) + w) * max(WIDTHS)
            seeds = list(range(base, base + k))
            batches = {}
            for lane in order:
                print(f'round {rep + 1} attempt {attempt + 1}: {tier} K={k} {lane}', file=sys.stderr, flush=True)
                batches[lane] = batch(write / f'{tier}-k{k}', lane, tier, seeds, env, args, cpus, counts)
            result.append(dict(tier=tier, k=k, seeds=seeds, lanes=batches))
    return result


def run(args):
    cpus = sorted(os.sched_getaffinity(0))
    watch = AdmissionWatch(args.gate)
    if not args.smoke:
        if len(cpus) != 12 or 'KOVA_HEAVY_TOKEN' in os.environ or 'KOVA_HEAVY_QUIET' in os.environ:
            raise ValueError('timing requires a direct session on all 12 logical CPUs')
    if args.out.exists():
        raise ValueError('output must not exist; never reuse a measured application cache')
    args.out.mkdir()
    env = dict(os.environ, GOCACHE=str(args.out / 'go-cache'), XDG_CACHE_HOME=str(args.out / 'xdg-cache'))
    os.environ.setdefault('XDG_RUNTIME_DIR', f'/run/user/{os.getuid()}')
    os.environ.setdefault('DBUS_SESSION_BUS_ADDRESS', 'unix:path=' + os.environ['XDG_RUNTIME_DIR'] + '/bus')
    if not args.smoke:
        capture(args.gate, 'status')  # Ensure the real gate directory exists before watching it.
    counts = {lane: sum(line_count(text) for _, text in Program.seeded(1611000).sources(lane)) for lane in LANES}
    machine = dict(cpus=cpus, cpu=next(line.partition(':')[2].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                                      if line.startswith('model name')),
                   kernel=os.uname().release, mem_total=Path('/proc/meminfo').read_text().splitlines()[0])
    tools = dict(zip(('zig', 'go', 'rustc', 'cargo'),
                     (capture('zig', 'version'), capture('go', 'version'), capture('rustc', '-Vv'), capture('cargo', '-V'))))
    with Path(args.kova).open('rb') as binary:
        tools.update(kova_sha256=hashlib.file_digest(binary, 'sha256').hexdigest(),
                     repo_head=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'))
    receipt = dict(smoke=args.smoke, case='A', lines=counts, machine=machine, tools=tools, rounds=[], discarded=[])
    warm(args.out, env, args.kova)
    attempt = 0
    while len(receipt['rounds']) < (1 if args.smoke else ROUNDS):
        rep = len(receipt['rounds'])
        scratch = args.out / f'attempt{attempt:02}'
        if args.smoke:
            samples = round_runs(scratch, rep, attempt, env, args, cpus, counts)
            receipt['rounds'].append(dict(samples=samples))
        else:
            with watch:
                holders = watch.holders()
                load = os.getloadavg()
                if load[0] >= 1.5 or holders:
                    print(f'waiting for idle host: load {load[0]:.2f}, holders {holders}', file=sys.stderr, flush=True)
                    time.sleep(15)
                    continue
                observed = dict(attempt=attempt + 1, load_before=load, holders_before=holders)
                samples = round_runs(scratch, rep, attempt, env, args, cpus, counts)
                observed.update(load_after=os.getloadavg(), holders_after=watch.holders(), holding_events=watch.events())
            if observed['holders_after'] or observed['holding_events']:
                print(f'discarding round {rep + 1}: {observed}', file=sys.stderr, flush=True)
                receipt['discarded'].append(observed)
            else:
                receipt['rounds'].append(dict(observed, samples=samples))
        shutil.rmtree(scratch)
        dump(args.out / 'receipt.json', receipt)
        attempt += 1


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '_scope':
        worker(Path(sys.argv[2]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=lambda s: Path(s).resolve(), help='new output directory in scratch')
    parser.add_argument('--kova', required=True, type=lambda s: measured(s).resolve())
    parser.add_argument('--gate', type=Path, default=ROOT / 'tools/heavy.sh', help='heavy.sh to observe in timing mode')
    parser.add_argument('--smoke', action='store_true', help='one round, checksum validation only; use the gate test class')
    args = parser.parse_args()
    # subprocess accepts Path argv, but the worker plan crosses a JSON boundary.
    args.kova = str(args.kova)
    run(args)


if __name__ == '__main__':
    main()
