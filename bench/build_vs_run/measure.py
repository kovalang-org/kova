"""Elapsed time and Linux wait4 CPU time, including children the command waited for."""
import json
import math
import os
from pathlib import Path
import resource
import signal
from statistics import geometric_mean, median
import subprocess as sp
import sys
import time

import build_job
from common import memory
from build_vs_run.builds import LANES, build
from build_vs_run.checks import ENV, one_cpu

LIMIT = 120
TITLES = {'kmark': 'Markdown to HTML', 'kjq': 'JSON filtering', 'kvt': 'Terminal emulation'}
LANGUAGE = {'cc': 'C', 'rust': 'Rust', 'go': 'Go', 'zig': 'Zig', 'zig-0.17': 'Zig', 'blood': 'Blood', 'kova': 'Kova',
            'node': 'Kova'}  # Kova compiled to WebAssembly


def compile_time(argv, cwd, env, exe):
    # vfork can charge the parent's memory high-water mark to the child. Start
    # the build from a fresh interpreter that never held the benchmark inputs.
    plan, output = cwd.parent / 'plan.json', cwd.parent / 'build.log'
    plan.write_text(json.dumps(dict(steps=[dict(argv=argv)], cwd=str(cwd), env=env, exe=str(exe), smoke=False)))
    with output.open('w') as log:
        reading = json.loads(sp.check_output([sys.executable, '-B', build_job.__file__, plan], stderr=log))
    if 'error' in reading:
        raise ValueError(build_job.with_tail(reading['error'], build_job.read_log(output)))
    return reading


def cpu(sample):
    return sample['cpu_us'] / 1e6


def once(cmd, case, remaining, memory):
    if isinstance(case.stdin, Path):
        fd = os.open(case.stdin, os.O_RDONLY)
    elif case.stdin:
        fd, writer = os.pipe()
        os.write(writer, case.stdin.encode())
        os.close(writer)
    else:
        fd = os.open(os.devnull, os.O_RDONLY)
    actions = [(os.POSIX_SPAWN_DUP2, fd, 0), (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0),
               (os.POSIX_SPAWN_DUP2, 1, 2)]
    try:
        start = time.monotonic_ns()
        pid = os.posix_spawn(cmd[0], [*cmd, *case.args], ENV, file_actions=actions)
    finally:
        os.close(fd)
    # No shell or limit-setting executable in the measured time, even for tiny filters.
    seconds = math.ceil(remaining)
    resource.prlimit(pid, resource.RLIMIT_CPU, (seconds, seconds + 1))
    resource.prlimit(pid, resource.RLIMIT_DATA, (memory, memory))
    _, status, usage = os.wait4(pid, 0)
    wall = time.monotonic_ns() - start
    user, system = round(usage.ru_utime * 1e6), round(usage.ru_stime * 1e6)
    return dict(user_us=user, sys_us=system, cpu_us=user + system, wall_ns=wall,
                exit=os.waitstatus_to_exitcode(status))


def timed_run(suite, cmd, case, wrong):
    samples = []
    total = 0
    if wrong == 'stopped':
        return dict(seconds=LIMIT, wall_seconds=LIMIT, limited=True, samples=[])
    for _ in range(case.count):
        sample = once(cmd, case, LIMIT - total, (8 if suite == 'kvt' else 16) << 30)
        samples.append(sample)
        total += cpu(sample)
        if total >= LIMIT or sample['exit'] == -signal.SIGXCPU:
            return dict(seconds=LIMIT, wall_seconds=LIMIT, limited=True, samples=samples)
        if not wrong and sample['exit']:
            raise ValueError(f"checked program exited {sample['exit']}: {cmd} {case.args}")
        if suite == 'kmark' and total >= 20:
            break
    scale = case.count / len(samples)
    wall = sum(s['wall_ns'] for s in samples) / 1e9
    return dict(seconds=total * scale, wall_seconds=wall * scale, limited=False, samples=samples)


def host():
    """What else the machine was doing. Kova's heap takes huge pages only while memory has free ones."""
    return dict(load=os.getloadavg(), memory=memory())


def measure(work, suite, programs, cases, checks, repeats):
    """Each program's readings so far and the host's states, after every repeat: a failure loses only its own."""
    rows = {n: dict(check=checks[n], builds=[], runs={k: [] for k in cases}) for n in programs}
    names = list(programs)
    states = [host()]
    for turn in range(repeats):
        for name in names:
            print('build', turn + 1, name, flush=True)
            _, reading = build(work, name, compile_time)
            rows[name]['builds'].append(reading)
        with one_cpu():
            for key, case in cases.items():
                print('run', turn + 1, key, flush=True)
                for name in names:
                    wrong = checks[name]['wrong'].get(key)
                    rows[name]['runs'][key].append(timed_run(suite, programs[name], case, wrong))
                names = names[1:] + names[:1]
        names = names[1:] + names[:1]
        states.append(host())
        yield rows, states


def costs(rows, key, field='seconds'):
    """Wrong answers cannot buy speed; capped tests always count as the limit."""
    times = {n: median(s[field] for s in r['runs'][key]) for n, r in rows.items()}
    right = [times[n] for n, r in rows.items() if key not in r['check']['wrong']]
    if not right:
        raise ValueError(f'no correct answer to {key}')
    return {n: t if key not in rows[n]['check']['wrong'] or t == LIMIT else max(t, max(right))
            for n, t in times.items()}


def figure(x):
    return float(f'{x:.4g}')


def timings(rows, field):
    times = [costs(rows, key, field) for key in next(iter(rows.values()))['runs']]
    return {n: geometric_mean(t[n] for t in times) for n in rows}


def chart(suite, rows):
    # Older receipts have only CPU time for runs. Never combine the two clocks in a point.
    wall = 'wall_seconds' in next(iter(next(iter(rows.values()))['runs'].values()))[0]
    cpu_builds = {n: median(map(cpu, r['builds'])) for n, r in rows.items()}
    cpu_runs = timings(rows, 'seconds')
    if wall:
        builds = {n: median(s['wall_ns'] for s in r['builds']) / 1e9 for n, r in rows.items()}
        runs = timings(rows, 'wall_seconds')
    else:
        builds, runs = cpu_builds, cpu_runs
    chosen = {}
    for n in rows:
        language = LANGUAGE[LANES[n][0]]
        other = chosen.get(language)
        if not other or builds[n] * runs[n] < builds[other] * runs[other]:
            chosen[language] = n
    c = chosen['C']
    points = []
    for language, n in chosen.items():
        limited = any(s['limited'] for samples in rows[n]['runs'].values() for s in samples)
        mb = median(s['max_rss_kib'] for s in rows[n]['builds']) * 1024 / 1e6
        points.append(dict(language=language, program=n, build_s=figure(builds[n]),
                           build_x=figure(builds[c] / builds[n]), run_s=figure(runs[n]),
                           run_x=figure(runs[c] / runs[n]), run_limited=limited, build_memory_mb=round(mb, 1)))
        if wall:
            points[-1].update(build_cpu_s=figure(cpu_builds[n]), run_cpu_s=figure(cpu_runs[n]))
    return dict(title=TITLES[suite], baseline=c, rows=points)
