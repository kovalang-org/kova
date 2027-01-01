#!/usr/bin/env python3
"""Time the scoreboard's live lanes on another target, and compare its ratios with x86-64's.

  bench/targets.py remote [--host macos|linux-arm64 ...] [--at REF] OUT [--full] [--only ROW...]
                          [--runtime-only|--build-only] [--reps N] [--max-load L] [--x86 RECEIPT] [--x86-dev PAIR_RECEIPT]
  bench/targets.py measure [--full] [--kova KOVA] [--only ROW...] [--runtime-only|--build-only] [--reps N]
                           [--max-load L]
  bench/targets.py report OUT [--x86 RECEIPT] [--x86-dev PAIR_RECEIPT]

`remote` runs here: for each host in turn (default macOS, then arm64 Linux: one Mac runs both, so one at a time) it
runs `measure` there on one commit (--at, default HEAD, resolved once) through tools/remote_run.py and writes OUT/<target>/receipt.json and REPORT.md.
`measure` runs on the host: it takes the commit's release build of kova (tools/kova_at.py) unless given one, makes the rows' inputs from the in-tree
copy of the frozen reference, builds the lanes, then times the runtime rows' live lanes (Kova release, and dev in
the smoke tier; hand-written C by the host's clang -O2; Go; Rust) and the build rows' cold and edit builds, and
prints the receipt on standard output. `report` re-renders OUT/<target>/REPORT.md.

Each lane gets an untimed run before its rounds: on macOS a freshly built program's first run is cold. The default
tier is a smoke test: a few readings per lane under whatever load the host has. --full is the timed tier, with
bench.py --full's rounds: three, Lox's full inputs two and loc/200000 one (--reps sets every row's), and a row whose
rounds spread more than 3% in a lane timed again; every input with a port; timing starts only once the host's
1-minute load is at most --max-load (on arm64 Linux the Mac's too), and a reading above it plus one (the run
itself) is marked; an executable ~/.config/kova/bench-quiet on the host (for arm64 Linux, on the Mac) runs with `stop`
before the gate and `start` after timing, however it ends. No bench mode, CPU pinning, perf counters or pinned hash seeds; the Kova via C and matched C
lanes need the x86-64 capture. Ratios are compared with the x86-64 receipt (--x86, default
bench/results/latest.json.gz): Kova release, C, Go and Rust from it; Kova dev runtime from a baseline pair receipt of
the same revision (--x86-dev). The receipt keeps the x86-64 medians it used.
"""

import argparse
from datetime import datetime
import gzip
import json
import os
from pathlib import Path
import platform
import shlex
import shutil
import signal
from statistics import median
import subprocess as sp
import sys
import tempfile
import threading
import time

import build_cost
from common import ROOT, measured, spread, table, values
import frontend_row
import kova_at
from kova_output import build_output_flags, executable_path
import results_summary
from results_summary import loaded, round_range, target_host, target_samples
import scoreboard_inputs as inputs

BAR = 1.15  # Kova / reference here may be at most 15% above x86-64's ratio
REMOTE = ROOT / 'tools/remote_run.py'
TARGETS = {'macos': 'macos-arm64', 'linux-arm64': 'linux-arm64'}  # host: results directory, in run order
ENV = {'LC_ALL': 'C', 'TZ': 'UTC', 'GOMAXPROCS': '1'}
RUN_TIMEOUT = 300
LAUNCHER = None  # built by build_launcher
MAX_LOAD = 2  # --full times once the 1-minute load is at most this
GATE_WAIT = 600  # s to wait for it: the build of kova before timing raises the load to ~14; it takes ~5 min to decay
# A host's own executable, run with `stop` before the load gate and `start` after timing (on arm64 Linux, the Mac's,
# around the run): it may pause background work that would load the host while it is timed.
QUIET_HOOK = '.config/kova/bench-quiet'  # under the home directory
HOOK_WAIT = 300  # s
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15']
# Rows with a hand-written C, Go, Rust or Zig port; set and text_walks have none, so no ratio. The smoke tier leaves out
# Lox's full inputs and the larger LOC trees, as x86-64's default run does.
FULL_ROWS = [k for k in inputs.select(None, True) if k != 'set-main' and not k.startswith('text_walks/')]
ROWS = [k for k in inputs.select(None, False) if k in FULL_ROWS]
BUILDS = [name for _, name, _ in inputs.packages()] + list(build_cost.ONLY)
RUNTIME_LANES = ('dev', 'release', 'c', 'go', 'rust', 'zig')
REFERENCES = {'c': 'C', 'go': 'Go', 'rust': 'Rust', 'zig': 'Zig ReleaseFast'}
# Where a user-level Go or Rust install lives when a non-login shell's PATH lacks it.
EXTRA_PATH = ('~/.cargo/bin', '~/go/bin', '/opt/homebrew/bin', '/usr/local/go/bin')
NOT_MEASURED = ('bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning)', 'CPU pinning',
                'perf counters', 'pinned hash seeds', 'Kova via C and matched C lanes (x86-64 capture)')
SMOKE_LEFT_OUT = 'Lox full inputs and the larger LOC trees (left out of the default x86-64 run too)'


class NotTimed(Exception):
    """The host stayed busier than --max-load allows."""


def say(message):
    print('targets: ' + message, file=sys.stderr, flush=True)


# The host's side.

def run(argv, cwd, env):
    """Run argv under LAUNCHER; its exit status, output, CPU (user + system), peak RSS and wall time, and on macOS
    its instructions and cycles."""
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err, \
            tempfile.NamedTemporaryFile(prefix='usage-') as usage:
        p = sp.Popen([str(LAUNCHER), usage.name, *map(str, argv)], cwd=cwd, env=env, stdin=sp.DEVNULL, stdout=out,
                     stderr=err, start_new_session=True)
        try:
            p.wait(RUN_TIMEOUT)
        except BaseException as e:  # the timeout, or a signal ending the run: the program ends too
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            if not isinstance(e, sp.TimeoutExpired):
                raise
        out.seek(0)
        err.seek(0)
        result = dict(status=p.returncode, stdout=out.read(), stderr=err.read().decode(errors='replace'))
        fields = Path(usage.name).read_text().split()
    if p.returncode < 0 or len(fields) not in (4, 6):
        return dict(result, status=p.returncode or 125, stderr=result['stderr'] + f'(no usage: exit {p.returncode})')
    wall, user, system, rss, *counters = map(int, fields)
    return dict(result, user_us=user, sys_us=system, cpu_us=user + system, max_rss_kib=rss, wall_ns=wall,
                **dict(zip(('instructions', 'cycles'), counters)))


def build_launcher(work):
    global LAUNCHER
    LAUNCHER = work / 'rusage_launch'
    sp.run(['cc', '-O2', '-Wall', '-Werror', '-o', str(LAUNCHER), str(Path(__file__).with_name('rusage_launch.c'))],
           check=True, stdout=sys.stderr)


def load():
    return [round(x, 2) for x in os.getloadavg()]


def host_info():
    machine = {'aarch64': 'arm64', 'amd64': 'x86_64'}.get(platform.machine().lower(), platform.machine().lower())
    info = dict(target=f'{"macos" if sys.platform == "darwin" else "linux"}-{machine}',
                kernel=f'{platform.system()} {platform.release()}', cpus=os.cpu_count(),
                page_size=os.sysconf('SC_PAGE_SIZE'))
    if sys.platform == 'darwin':
        info['cpu'] = sp.check_output(['sysctl', '-n', 'machdep.cpu.brand_string'], text=True).strip()
        info['memory_gib'] = int(sp.check_output(['sysctl', '-n', 'hw.memsize'], text=True)) >> 30
        info['os'] = 'macOS ' + platform.mac_ver()[0]
    else:
        lscpu = sp.run(['lscpu'], capture_output=True, text=True, env=dict(os.environ, LC_ALL='C')).stdout
        info['cpu'] = next((line.split(':', 1)[1].strip() for line in lscpu.splitlines()
                            if line.startswith('Model name:') and line.split(':', 1)[1].strip() != '-'), machine)
        info['memory_gib'] = os.sysconf('SC_PHYS_PAGES') * info['page_size'] >> 30
        info['os'] = platform.freedesktop_os_release().get('PRETTY_NAME', 'Linux')
    for tool, flag in [('clang', '--version'), ('go', 'version'), ('rustc', '--version'), ('cargo', '--version'),
                       ('zig', 'version')]:
        if path := shutil.which(tool):
            version = sp.check_output([path, flag], text=True).splitlines()[0]
            where = '~' + path[len(str(Path.home())):] if path.startswith(str(Path.home()) + '/') else path
            info[tool] = f'{"zig " if tool == "zig" else ""}{version} ({where})'
    return info


# The x86-64 C flags less the baseline ISA: each target's default is its baseline.
def c_flags(name):
    return [f for f in inputs.c_flags(name) if not f.startswith('-march=')]


def build_kova(kova, src, dest, release):
    dest.mkdir(parents=True)
    (dest / 'tmp').mkdir()
    env = dict(ENV, PATH=os.environ['PATH'], TMPDIR=str(dest / 'tmp'), XDG_CACHE_HOME=str(dest / 'cache'))
    argv = [str(kova), 'build', *(['--release'] if release else []), *build_output_flags(str(kova)), str(src)]
    p = sp.run(argv, cwd=dest, env=env, capture_output=True, text=True, timeout=600)
    if p.returncode:
        raise ValueError(f'kova build exit {p.returncode}: {first_error(p.stderr + p.stdout)}')
    return executable_path(p.stdout, dest)


def first_error(output):
    """The first line of a failed build's output that names an error, else its last line."""
    lines = [line for line in output.strip().splitlines() if line.strip()] or ['no output']
    return next((line for line in lines if 'error' in line.lower()), lines[-1])[:400]


def build_c(name, src, dest):
    want = inputs.HANDWRITTEN.get(name)
    if not want or inputs.file_hashes(src) != {'main.c': want}:
        raise ValueError('C port source is not qualified for this scoreboard input')
    dest.mkdir(parents=True)
    exe = dest / 'program'
    p = sp.run(['clang', '-o', str(exe), str(src / 'main.c'), *c_flags(name)], capture_output=True, text=True,
               env=dict(os.environ, LC_ALL='C'), timeout=180)
    if p.returncode:
        raise ValueError(f'clang exit {p.returncode}: {first_error(p.stderr)}')
    return exe


def build_lanes(kova, name, wanted, work):
    """Each runtime lane's executable or the reason it has none."""
    lanes, errors = {}, {}
    src = inputs.BENCH / inputs.package_dir(name)
    package = work / 'packages' / name
    package.mkdir(parents=True)
    for lane in wanted:
        try:
            if lane in ('dev', 'release'):
                lanes[lane] = build_kova(kova, src / 'kova', package / lane, lane == 'release')
            elif not (src / ('c' if lane == 'c' else lane)).is_dir():
                continue
            elif lane == 'c':
                lanes[lane] = build_c(name, src / 'c', package / 'c')
            elif lane == 'zig':
                lanes[lane] = Path(inputs.zig_frontend(work, package, src / 'zig')['exe'])
            elif not shutil.which('go' if lane == 'go' else 'cargo'):
                errors[lane] = 'not installed'
            else:
                try:
                    lanes[lane] = Path(inputs.port(package, src / lane, lane)['exe'])
                except sp.CalledProcessError as e:
                    log = (package / lane / 'build.log').read_text(errors='replace').strip()
                    raise ValueError(f'build exit {e.returncode}: {first_error(log)}') from e
        except (OSError, ValueError, sp.SubprocessError) as e:
            errors[lane] = str(e)
    say(f'{name}: lanes {", ".join(lanes)}' + ''.join(f'; {lane}: {e[:200]}' for lane, e in errors.items()))
    return lanes, errors


def row_action(key, work):
    """A runtime row's action, its inputs made under `work` from the in-tree copy of the frozen reference."""
    if key in inputs.STANDALONE_OUTPUTS:
        action = inputs.action(work, None, key)
        if excluded := action.get('excluded'):
            action['excluded'] = {lane: excluded[name] for lane, name in results_summary.TARGET_LANES.items()
                                  if name in excluded}
        return action
    dest = work / 'inputs' / key.replace('/', '-')
    dest.mkdir(parents=True)
    return inputs.action(dest, inputs.open_frozen(dest, [key], False), key)


def runtime_sample(action, lane, exe):
    env = dict(ENV, PATH=os.environ['PATH'], **action.get('env', {}))
    r = run(inputs.runtime_argv(action, str(exe)), exe.parent, env)
    if r['status'] or r['stderr']:
        raise ValueError(f'exit {r["status"]}, stderr {r["stderr"][:200]!r}')
    work = inputs.oracle(action, 'c-handwritten' if lane == 'c' else lane, r['stdout'])
    sample = dict({k: v for k, v in r.items() if k not in ('status', 'stdout', 'stderr')}, lane=lane, work=work,
                  load=load(), time=round(time.time(), 1), variable_work=action.get('benchmark') == 'zoo_batch')
    if action['kind'] == 'frontend':
        sample['phase_ns'] = frontend_row.phase_ns(r['stdout'])
    return sample


def measure_row(action, lanes, reps, repeat):
    """A series: one untimed run per lane, which checks its output and warms it (on macOS a fresh binary's first
    run is cold), then `reps` rounds, the lanes in an order that rotates each round. With `repeat`, a second series
    when a lane's rounds spread more than bench.py --full allows; the reports read the last series."""
    samples, errors, spreads = [], {}, []

    def one(lane):
        try:
            return runtime_sample(action, lane, lanes[lane])
        except ValueError as e:  # NotComparable included
            errors[lane] = str(e)
            return None

    inputs.warm_fixture(action)
    for series in range(2 if repeat else 1):
        for lane in lanes:
            if lane not in errors:
                one(lane)
        for round_ in range(reps):
            order = list(lanes)
            order = order[round_ % len(order):] + order[:round_ % len(order)]
            for lane in order:
                if lane not in errors and (s := one(lane)):
                    samples.append(dict(s, series=series, round=round_))
        spreads.append({lane: spread(values(ss, 'cpu_us')) for lane in lanes
                        if (ss := [s for s in samples if s['lane'] == lane and s['series'] == series])})
        if not any(v > inputs.REPEAT_OVER for v in spreads[-1].values()):
            break
    return dict(samples=samples, errors=errors, reps=reps, spread=spreads)


def gate(limit, read, where):
    """Wait up to GATE_WAIT for the 1-minute load `read` gives to fall to `limit`; NotTimed if it doesn't."""
    start = time.monotonic()
    while (now := read())[0] > limit:
        if time.monotonic() - start >= GATE_WAIT:
            raise NotTimed(f'the 1-minute load on {where} stayed above {limit:g} for {GATE_WAIT // 60} minutes: {now}')
        if time.monotonic() - start < 1:
            say(f'waiting for the 1-minute load on {where} ({now[0]:g}) to fall to {limit:g}')
        time.sleep(15)
    return dict(load=now, waited_s=round(time.monotonic() - start))


def quiet_hook(action, argv, where):
    """Run the bench-quiet hook (argv, which ends with `action`); its exit status, both logged. It runs in a session
    of its own with its output in a file, and is waited for through signals, so that a `start` ending a run cut short
    finishes even if this process or its connection doesn't."""
    say(f'bench-quiet {action} on {where}')
    pending = None
    with tempfile.TemporaryFile() as log:
        p = sp.Popen(argv, stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT, start_new_session=True)
        deadline = time.monotonic() + HOOK_WAIT
        while True:
            try:
                code = p.wait(max(0, deadline - time.monotonic()))
                break
            except sp.TimeoutExpired:
                code = None  # left running: killing a half-done start would be worse
                break
            except (KeyboardInterrupt, SystemExit) as e:
                pending = e
        log.seek(0)
        output = log.read().decode(errors='replace').strip()
    status = f'still running after {HOOK_WAIT} s' if code is None else f'exit {code}'
    say(f'bench-quiet {action} on {where}: {status}' + ''.join(f'\n  {line}' for line in output.splitlines()))
    if code != 0 and action == 'start':
        say(f'bench-quiet start FAILED on {where} ({status}): what `stop` paused may still be stopped')
    if pending:
        raise pending
    return 1 if code is None else code


def clang_plan(name, tier, cache, work):
    """The hand-written C port's compile and link, as build_cost.plan gives the other lanes."""
    src = work / 'input' / name
    if cache == 'cold':
        work.mkdir(parents=True)
        shutil.copytree(inputs.reference_source(name, 'c-handwritten'), src)
    else:
        build_cost.edit(src, ('main.c', None, 'int kova_scoreboard_edit_marker = 1;'))
    exe = work / 'program'
    return dict(steps=[dict(argv=['clang', '-o', str(exe), str(src / 'main.c'), *c_flags(name)])],
                cwd=str(work), env=dict(PATH=os.environ['PATH'], LC_ALL='C', TZ='UTC'), exe=str(exe))


def measure_build(kova, name, work):
    """Cold then edit builds per tier and lane, one reading each, as the x86-64 build rows."""
    root = work / 'build-inputs' / name
    src = inputs.BENCH / inputs.package_dir(name) / 'kova' if name not in build_cost.SIZES else None
    specs = {'kova': build_cost.kova_spec(name, src, root / 'kova')}
    excluded = {}
    for lane in build_cost.PORTS:
        if not shutil.which('go' if lane == 'go' else 'cargo'):
            excluded[lane] = 'not installed'
        elif spec := build_cost.port_spec(name, lane, root / lane):
            specs[lane] = spec
    if name in inputs.HANDWRITTEN:
        specs['clang'] = {}
    result = dict(excluded=excluded, load_start=load())
    conf = dict(kova=str(kova))
    for tier in ('dev', 'release'):
        tiers = result[tier] = {'cold': {}, 'edit': {}}
        for lane, spec in specs.items():
            if lane == 'clang' and tier == 'dev':
                continue
            lane_work = work / 'build-runs' / name / tier / lane
            for cache in ('cold', 'edit'):
                try:
                    info = (clang_plan(name, tier, cache, lane_work) if lane == 'clang' else
                            build_cost.plan('native' if lane == 'kova' else lane, tier, cache, name, spec, conf,
                                            lane_work))
                    [step] = info['steps']
                    r = run(step['argv'], info['cwd'], info['env'])
                    if r['status'] or not Path(info['exe']).is_file():
                        raise ValueError(f'exit {r["status"]}: {first_error(r["stderr"] + r["stdout"].decode())}')
                    tiers[cache][lane] = {k: r[k] for k in ('user_us', 'sys_us', 'cpu_us', 'max_rss_kib', 'wall_ns')}
                except (OSError, ValueError, sp.SubprocessError) as e:
                    tiers[cache][lane] = {'error': str(e)}
                    break
            shutil.rmtree(lane_work, ignore_errors=True)
    result['load_end'] = load()
    say(f'{name} build: ' + ', '.join(f'{lane} {tier} {cache} {r.get("cpu_us", 0) / 1000:.0f} ms' if 'cpu_us' in r
                                     else f'{lane} {tier} {cache} failed'
                                     for tier in ('dev', 'release') for cache in ('cold', 'edit')
                                     for lane, r in result[tier][cache].items()))
    return result


def selected(args):
    """The runtime rows and build rows the tier and --only, --runtime-only and --build-only select."""
    rows = [row for row in (FULL_ROWS if args.full else ROWS) if not args.only or row in args.only
            or row.split('/')[0] in args.only or row.removesuffix('-main') in args.only]
    builds = [name for name in BUILDS if not args.only or name in args.only]
    return ([] if args.build_only else rows), ([] if args.runtime_only else builds)


def measure(args):
    for sig in (signal.SIGTERM, signal.SIGHUP):
        # An exception, so that `bench-quiet start` runs when a run is ended (remote_run ends it so).
        signal.signal(sig, lambda sig, _: sys.exit(128 + sig))
    extra = [str(Path(p).expanduser()) for p in EXTRA_PATH if Path(p).expanduser().is_dir()]
    os.environ['PATH'] = os.pathsep.join([os.environ['PATH'], *extra])
    if platform.machine().lower() not in ('x86_64', 'amd64'):
        inputs.PORT_ENV = {}  # x86-64 baseline ISA flags; elsewhere each toolchain's default is the baseline
    rows, builds = selected(args)
    reps = args.reps or 3
    work = Path(tempfile.mkdtemp(prefix='kova-targets-'))
    try:
        build_launcher(work)
        kova = measured(args.kova).resolve() if args.kova else kova_at.install(kova_at.resolve('HEAD')) / 'bin/kova'
        receipt = dict(schema=2, tier='full' if args.full else 'smoke',
                       date=datetime.now().astimezone().isoformat(timespec='seconds'),
                       git=sp.run(['git', 'rev-parse', 'HEAD'], cwd=ROOT, capture_output=True, text=True).stdout.strip()
                       or None, host=host_info(), reps=reps, kova=dict(sha256=inputs.digest(kova), build=kova_at.MODE),
                       c_flags={n: c_flags(n) for n in inputs.HANDWRITTEN},
                       not_measured=[*NOT_MEASURED, *([] if args.full else [SMOKE_LEFT_OUT])], runtime={}, build={})
        # Prepare everything before timing: the inputs, then each package's lanes (the smoke tier adds Kova dev).
        lanes_wanted = [lane for lane in RUNTIME_LANES if lane != 'dev' or not args.full]
        actions, packages = {}, {}
        for key in rows:
            try:
                actions[key] = row_action(key, work)
            except (OSError, ValueError, sp.SubprocessError) as e:
                receipt['runtime'][key] = dict(errors={'input': str(e)})
                say(f'{key}: no input: {brief(str(e))}')
        for key in actions:
            name = key.split('/')[0].removesuffix('-main')
            if name not in packages:
                packages[name] = build_lanes(kova, name, lanes_wanted, work)
        hook = Path.home() / QUIET_HOOK
        quiet = args.full and hook.is_file() and os.access(hook, os.X_OK)
        try:
            if quiet:
                receipt['quiet'] = {}
                receipt['quiet']['stop'] = quiet_hook('stop', [str(hook), 'stop'], 'this host')
            if args.full:
                receipt['max_load'] = args.max_load
                receipt['gate'] = gate(args.max_load, load, 'this host')
            receipt.update(load_start=load(), uptime_start=sp.check_output(['uptime'], text=True).strip())
            say(f'timing at load {receipt["load_start"]}')
            for key, action in actions.items():
                lanes, errors = packages[key.split('/')[0].removesuffix('-main')]
                excluded = {lane: reason for lane, reason in action.get('excluded', {}).items()
                            if lane in lanes or lane in errors}
                long = args.full and not args.reps and inputs.long_row(key)
                result = measure_row(action, {lane: exe for lane, exe in lanes.items() if lane not in excluded},
                                     long[1] if long else reps, args.full)
                result['excluded'] = excluded
                result['errors'].update({lane: error for lane, error in errors.items() if lane not in excluded})
                receipt['runtime'][key] = result
                last = target_samples(result)
                say(f'{key}' + ' (repeat)' * (len(result['spread']) > 1) + ': '
                    + ', '.join(f'{lane} {cpu(key, dict(cpu_us=median(values(ss, "cpu_us"))))}'
                                for lane, ss in last.items()))
            for name in builds:
                receipt['build'][name] = measure_build(kova, name, work)
            receipt['load_end'] = load()
            receipt['uptime_end'] = sp.check_output(['uptime'], text=True).strip()
        finally:
            if quiet:
                receipt['quiet']['start'] = quiet_hook('start', [str(hook), 'start'], 'this host')
    finally:
        shutil.rmtree(work, ignore_errors=True)
    json.dump(receipt, sys.stdout, indent=1)
    print()
    return 0


# This host's side.

def git(*args):
    return sp.run(['git', *args], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def remote(args):
    """Each host in turn; a host that fails or is refused doesn't stop the next."""
    for sig in (signal.SIGTERM, signal.SIGHUP):
        # An exception, so that the run's children end with this process (subprocess.run kills its child on one).
        signal.signal(sig, lambda sig, _: sys.exit(128 + sig))
    out = Path(args.output).resolve()
    dest = os.environ.get('KOVA_REMOTE_HOST')
    if not dest:
        raise SystemExit('targets: set KOVA_REMOTE_HOST to the Mac\'s ssh destination')
    if selected(args) == ([], []):
        say('nothing selected has a port: no run on other targets')
        return 0
    x86 = x86_reference(args.x86, args.x86_dev)
    # Resolved once: every host runs the same commit, wherever HEAD moves meanwhile.
    try:
        args.at = git('rev-parse', '--verify', args.at + '^{commit}')
    except sp.CalledProcessError:
        raise SystemExit(f'targets: no commit {args.at}') from None
    failed = []
    for host in args.host:
        start = time.monotonic()
        try:
            remote_one(args, host, dest, out / TARGETS[host], x86, start)
        except (NotTimed, RuntimeError) as e:
            say(f'{host}: not timed: {e}' if isinstance(e, NotTimed) else f'{host}: {e}')
            failed.append(host)
        say(f'{host}: {(time.monotonic() - start) / 60:.1f} min')
    return 1 if failed else 0


def remote_one(args, host, dest, out, x86, start):
    """`measure` on one host through tools/remote_run.py; RuntimeError when it gives no receipt, or when the
    bench-quiet hook's start failed (the receipt written first)."""
    # On macOS, `measure` runs the Mac's hook and gates on its load itself. The virtual machine sees neither, so for
    # arm64 Linux they run from here: the Mac's load counts on both hosts.
    vm = args.full and host != 'macos'
    hook = vm and ssh(dest, f'test -f "$HOME/{QUIET_HOOK}" && test -x "$HOME/{QUIET_HOOK}" && echo yes') == 'yes'
    quiet, watch = {}, None
    try:
        if hook:
            quiet['stop'] = quiet_hook('stop', mac_hook(dest, 'stop'), 'the Mac')
        if vm:
            gate(args.max_load, lambda: mac_load(dest), 'the Mac')
        mac_before = mac_load(dest)
        watch = MacLoad(dest) if vm else None
        command = ['python3', 'bench/targets.py', 'measure', *(['--full'] if args.full else []),
                   *(['--reps', str(args.reps)] if args.reps else []), *(['--only', *args.only] if args.only else []),
                   *(['--runtime-only'] if args.runtime_only else []), *(['--build-only'] if args.build_only else []),
                   '--max-load', str(args.max_load)]
        with tempfile.TemporaryFile('w+') as receipt_out:
            code = sp.run([sys.executable, str(REMOTE), '--host', host, '--at', args.at, '--no-build', '--', *command],
                          cwd=ROOT, stdout=receipt_out).returncode
            if code:
                raise RuntimeError(f'the run exited {code}; no receipt')
            receipt_out.seek(0)
            receipt = json.load(receipt_out)
    finally:
        series = watch.stop() if watch else None
        if hook:
            quiet['start'] = quiet_hook('start', mac_hook(dest, 'start'), 'the Mac')
    receipt['git'] = args.at
    receipt['wall_s'] = round(time.monotonic() - start)
    receipt['mac_load'] = dict(start=mac_before, end=mac_load(dest), **({'series': series} if watch else {}))
    if quiet:
        receipt['mac_quiet'] = quiet
    if host != 'macos':
        receipt['host']['vm_on'] = mac_cpu(dest)
    receipt['x86'] = x86
    out.mkdir(parents=True, exist_ok=True)
    write(out, receipt)
    if failed := [where for where, q in (('the host', receipt.get('quiet', {})), ('the Mac', quiet)) if q.get('start')]:
        raise RuntimeError(f'bench-quiet start failed on {" and ".join(failed)}; the receipt is written')


def mac_hook(dest, action):
    """The Mac's bench-quiet hook with `action`, over ssh, in a login shell as `measure` runs there."""
    return [*SSH, dest, 'exec "${SHELL:-/bin/sh}" -l -c ' + shlex.quote(f'exec "$HOME/{QUIET_HOOK}" {action}')]


def ssh(dest, command):
    return sp.run([*SSH, dest, command], capture_output=True, text=True).stdout.strip()


def mac_cpu(dest):
    return ssh(dest, 'sysctl -n machdep.cpu.brand_string') or None


def mac_load(dest):
    """The Mac's load averages (1, 5, 15 min); RuntimeError if it can't be read."""
    text = ssh(dest, 'sysctl -n vm.loadavg')  # '{ 1.07 1.25 1.96 }'
    try:
        return [float(x) for x in text.strip('{} ').split()[:3]]
    except ValueError:
        raise RuntimeError(f'cannot read the Mac\'s load: {text!r}') from None


class MacLoad:
    """The Mac's load averages every 15 s, [unix time, 1, 5, 15 min], over one connection while a run on its
    virtual machine goes on: the guest sees only its own load."""

    def __init__(self, dest):
        self.series = []
        self.p = sp.Popen(['ssh', '-o', 'BatchMode=yes', dest,
                           'while :; do echo "$(date +%s) $(sysctl -n vm.loadavg)"; sleep 15; done'],
                          stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL, text=True)
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def read(self):
        for line in self.p.stdout:
            fields = line.replace('{', ' ').replace('}', ' ').split()
            if len(fields) >= 4:
                self.series.append([int(fields[0]), *map(float, fields[1:4])])

    def stop(self):
        self.p.terminate()
        self.p.wait()
        self.thread.join(5)
        return self.series


def x86_reference(path, pair_path):
    """Medians from the x86-64 receipts: runtime CPU/RSS per row and lane, build CPU/RSS per row, tier and cache."""
    latest = results_summary.read_receipt(Path(path))
    reps = latest['config']['reps']
    ref = dict(source=dict(date=latest['date'], git=latest['prepare']['git'],
                           host=latest['prepare']['tools']['cpu'].split('Model name:')[1].split('\n')[0].strip(),
                           rounds=f'{reps} rounds{inputs.rounds_note(latest["results"], reps)}'),
               runtime=results_summary.x86_runtime(latest), build={})
    if pair_path:
        pair = json.loads(Path(pair_path).read_text())
        new = pair['config']['lanes']['new']
        if new['rev'] != ref['source']['git']:
            raise SystemExit(f'targets: the pair receipt is of {new["rev"][:12]}, the x86-64 receipt of '
                             f'{ref["source"]["git"][:12]}')
        ref['source']['dev'] = dict(date=pair['config']['date'], pairs=pair['config']['pairs'],
                                    bench_mode=pair['config'].get('bench_mode'))
        for row in pair['rows']:
            # The pair times zoo batch per run, not per operation: no ratio to the scoreboard's per-operation lanes.
            if (row['tier'] == 'dev' and row['stat'] in ('runtime CPU', 'runtime RSS') and row['row'] in ref['runtime']
                    and not row['row'].startswith('lox/zoo_batch/')):
                metric = 'cpu_us' if row['stat'] == 'runtime CPU' else 'max_rss_kib'
                ref['runtime'][row['row']].setdefault('dev', {})[metric] = median(p[1] for p in row['pairs'])
    for name, tiers in latest['build_results'].items():
        for tier, widths in tiers.items():
            for cache in ('cold', 'edit'):
                for lane in ('native', 'clang', 'go', 'rust'):
                    samples = build_cost.selected_samples(widths.get('1', []), lane, cache, latest['config']['build_reps'])
                    if samples:
                        ref['build'].setdefault(name, {}).setdefault(tier, {}).setdefault(cache, {})[
                            'kova' if lane == 'native' else lane] = dict(
                            cpu_us=median(s['cpu_us'] for s in samples), max_rss_kib=median(s['max_rss_kib'] for s in samples))
    return ref


# The report.

def runtime_medians(result):
    return {lane: dict(cpu_us=median(values(ss, 'cpu_us')), max_rss_kib=median(values(ss, 'max_rss_kib')), n=len(ss))
            for lane, ss in target_samples(result).items()}


def quotient(a, b, metric='cpu_us'):
    return a[metric] / b[metric] if a and b and metric in a and metric in b and b[metric] else None


def fmt(x, unit='×'):
    return f'{x:.3f}{unit}' if x is not None else '—'


def ms(x):
    return f'{x / 1000:,.1f}' if x is not None else '—'


def cpu(key, lane):
    """A runtime median: ms per run, or µs per operation for the variable-work row."""
    if not lane or 'cpu_us' not in lane:
        return '—'
    return f'{lane["cpu_us"]:.4f} µs/op' if key.startswith('lox/zoo_batch/') else f'{lane["cpu_us"] / 1000:,.1f} ms'


def brief(message):
    """A failure's first line, for a table cell; the receipt keeps it whole."""
    line = message.strip().split('\n')[0]
    return line if len(line) <= 160 else line[:159] + '…'


def mib(x):
    return f'{x / 1024:,.1f}' if x is not None else '—'


def verdicts(receipt):
    """(row, tier, reference, here, x86, verdict) per runtime comparison."""
    out = []
    for key, result in receipt['runtime'].items():
        here, x86 = runtime_medians(result), receipt['x86']['runtime'].get(key, {})
        errors = result.get('errors', {})
        for tier in ('dev', 'release'):
            for ref in REFERENCES:
                if any(lane not in here and lane not in errors and lane not in x86 for lane in (tier, ref)):
                    continue
                a, b = quotient(here.get(tier), here.get(ref)), quotient(x86.get(tier), x86.get(ref))
                missing = errors.get(tier) or errors.get(ref)
                verdict = (f'not measured: {brief(missing)}' if a is None and missing else 'not measured' if a is None else
                           'no x86-64 ratio' if b is None else 'within' if a <= b * BAR else 'outside')
                out.append((key, tier, ref, a, b, verdict))
    return out


def render(receipt):
    host, x86 = receipt['host'], receipt['x86']
    source = x86['source']
    full = receipt.get('tier') == 'full'
    mac = receipt.get('mac_load') if host['target'].startswith('linux') else None
    if full:
        limit = receipt['max_load']
        how = (f'A timed run: medians of {receipt["reps"]} rounds per runtime lane'
               f'{inputs.rounds_note(receipt["runtime"], receipt["reps"])}, each row timed again when its rounds spread '
               f'more than {inputs.REPEAT_OVER:.0%} in a lane (the reports read the last series). Timing started once '
               f'the 1-minute load was at most {limit:g}'
               + (', here and on the Mac hosting the virtual machine' if mac else '')
               + (f' ({receipt["gate"]["waited_s"]} s wait)' if receipt['gate']['waited_s'] else '')
               + f'; ‡ marks a row with a reading taken above {limit + 1:g}, the limit plus the run itself.')
    else:
        how = (f'A smoke test, not a scoreboard run: median of {receipt["reps"]} readings per runtime lane, under '
               'whatever else the host was running.')
    lines = [f'# {host["target"]}: runtime and build {"timed run" if full else "smoke test"}', '',
             f'**Date:** {receipt["date"]} · **Commit:** `{receipt["git"]}` · **Host:** {target_host(host)}.'
             + (f' Wall time of the run, building included: {receipt["wall_s"] / 60:.0f} min.' if 'wall_s' in receipt
                else ''), '',
             'Tools: ' + '; '.join([*(host[t].split(' (')[0] for t in ('clang', 'go', 'rustc', 'zig') if t in host),
                                    *(f'{t}: not installed' for t in ('go', 'rustc') if t not in host)]) + '.', '',
             f'Load average (1, 5, 15 min): {receipt["load_start"]} at the start of timing, {receipt["load_end"]} at '
             'the end' + (f'; the Mac hosting it: {mac["start"]} at the start of the run, {mac["end"]} at the end'
                          + (f', highest 1-minute {max(x[1] for x in mac["series"]):g} during it' if mac.get('series')
                             else '') if mac else '') + '.', '',
             how + ' Each lane gets one untimed run first, which checks its output (on macOS a freshly built program\'s '
             'first run is cold); the lanes run in an order that rotates each round; builds take one cold and one edit '
             'reading each. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured '
             'here: ' + '; '.join(receipt.get('not_measured', NOT_MEASURED)) + '.', '',
             f'Kova is built {receipt.get("kova", {}).get("build", "ReleaseFast")} from the commit. Hand-written C is the host\'s clang -O2 with the x86-64 flags less '
             '`-march=x86-64`; Go and Rust use their default target (the target\'s baseline). Ratios are Kova divided by '
             'the reference; lower is better, with the range over the rounds in brackets.', '',
             f'x86-64 ratios: the `bench.py --full` receipt of {source["date"][:10]} (`{source["git"][:12]}`, {source["host"]}, bench '
             f'mode, {source.get("rounds", "5 rounds")}) for Kova release, C, Go and Rust'
             + (f'; Kova dev runtime from the interleaved baseline pair of the same revision ({source["dev"]["date"]}, '
                f'{source["dev"]["pairs"]} pairs, bench mode), the new lane\'s median.' if 'dev' in source else
                '; no x86-64 Kova dev runtime.'), '',
             f'Bar: Kova / reference here ≤ {BAR:.2f} × the same ratio on x86-64, per row, tier and reference.', '']
    found = verdicts(receipt)
    counts = [(tier, REFERENCES[ref], *(sum(v[1:3] == (tier, ref) and test(v[5]) for v in found) for test in (
                  lambda verdict: verdict == 'within', lambda verdict: verdict == 'outside',
                  lambda verdict: verdict not in ('within', 'outside'))))
              for tier in ('dev', 'release') for ref in REFERENCES]
    lines += ['## Runtime CPU', '',
              table('Tier,Reference,Within the bar,Outside,No verdict', [c for c in counts if any(c[2:])]), '']
    rows = []
    for key, tier, ref, a, b, verdict in found:
        here = runtime_medians(receipt['runtime'][key])
        last = target_samples(receipt['runtime'][key])
        span = round_range(last[tier], last[ref]) if tier in last and ref in last else ''
        rows.append((f'`{key}`' + ' ‡' * loaded(receipt, key), tier, REFERENCES[ref], cpu(key, here.get(tier)),
                     cpu(key, here.get(ref)), fmt(a) + span, fmt(b), verdict))
    lines += [table('Row,Tier,Reference,Kova CPU,Reference CPU,Kova / reference,x86-64,Bar', rows), '',
              'CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.', '']
    if result := receipt['runtime'].get(frontend_row.ROW):
        lines += [*frontend_row.phase_table(target_samples(result)), '']
    refs = REFERENCES if frontend_row.ROW in receipt['runtime'] else {k: v for k, v in REFERENCES.items() if k != 'zig'}
    rows = []
    for key, result in receipt['runtime'].items():
        here, ref = runtime_medians(result), receipt['x86']['runtime'].get(key, {})
        for tier in ('dev', 'release'):
            if tier in here or tier in ref:
                rows.append((f'`{key}`', tier, mib(here.get(tier, {}).get('max_rss_kib')),
                             *(fmt(quotient(d.get(tier), d.get(r), 'max_rss_kib')) for r in refs for d in (here, ref))))
    lines += ['## Runtime peak RSS', '',
              table('Row,Tier,Kova MiB' + ''.join(f',RSS / {lane},x86-64' for lane in refs.values()), rows), '']
    rows = []
    for name, result in receipt['build'].items():
        ref = receipt['x86']['build'].get(name, {})
        for tier in ('dev', 'release'):
            for cache in ('cold', 'edit'):
                here, there = result.get(tier, {}).get(cache, {}), ref.get(tier, {}).get(cache, {})
                kova = here.get('kova', {})
                rows.append((f'`{name}`', tier, cache, ms(kova.get('cpu_us')) if 'error' not in kova else 'failed',
                             mib(kova.get('max_rss_kib')),
                             *(fmt(quotient(kova, here.get(r))) for r in ('clang', 'go', 'rust')),
                             ms(there.get('kova', {}).get('cpu_us')), mib(there.get('kova', {}).get('max_rss_kib')),
                             *(fmt(quotient(there.get('kova'), there.get(r))) for r in ('clang', 'go', 'rust'))))
    lines += ['## Build cost', '',
              'One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per '
              'tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with '
              '`go build` and `cargo build --release`. Here, C is the hand-written C port\'s Clang `-O2` compile and '
              'link; on x86-64 the reference is Kova via C, a replay of the captured Clang build of the C that '
              'Kova\'s earlier back end emitted: a different program. RSS is the largest process\'s peak.', '',
              table('Workload,Tier,Cache,Kova CPU ms,Kova RSS MiB,CPU / C,CPU / Go,CPU / Rust,'
                    'x86-64 Kova CPU ms,x86-64 Kova RSS MiB,x86-64 / Kova via C,x86-64 / Go,x86-64 / Rust', rows), '']
    failures = [(f'`{key}`', lane, msg) for key, result in receipt['runtime'].items()
                for lane, msg in result.get('errors', {}).items()]
    failures += [(f'`{key}`', lane, why) for key, result in receipt['runtime'].items()
                 for lane, why in result.get('excluded', {}).items()]
    failures += [(f'`{name}` build', f'{lane} {tier} {cache}', r['error']) for name, result in receipt['build'].items()
                 for tier in ('dev', 'release') for cache in ('cold', 'edit')
                 for lane, r in result.get(tier, {}).get(cache, {}).items() if 'error' in r]
    failures += [(f'`{name}` build', lane, why) for name, result in receipt['build'].items()
                 for lane, why in result.get('excluded', {}).items()]
    if failures:
        lines += ['## Not run or failed', '', table('Row,Lane,Reason', [(*f[:2], brief(f[2])) for f in failures]), '']
    return '\n'.join(lines)


def write(out, receipt):
    (out / 'receipt.json').write_text(json.dumps(receipt, indent=1) + '\n')
    (out / 'REPORT.md').write_text(render(receipt))


def report(args):
    """Re-render each target's REPORT.md under OUT, against --x86 when given."""
    found = [d for d in (Path(args.output) / name for name in TARGETS.values()) if (d / 'receipt.json').is_file()]
    if not found:
        raise SystemExit(f'targets: no {" or ".join(TARGETS.values())} receipt under {args.output}')
    x86 = x86_reference(args.x86, args.x86_dev) if args.x86 != results_summary.LATEST or args.x86_dev else None
    for out in found:
        receipt = json.loads((out / 'receipt.json').read_text())
        receipt['x86'] = x86 or receipt['x86']
        write(out, receipt)
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    for name in ('remote', 'measure'):
        s = sub.add_parser(name)
        s.add_argument('--full', action='store_true', help='the timed tier: every input with a port, bench.py '
                       '--full\'s rounds, a load gate')
        s.add_argument('--only', nargs='+', metavar='ROW', help='runtime rows, packages or build rows')
        s.add_argument('--reps', type=int, choices=range(1, 10), metavar='N',
                       help='runtime rounds per lane, 1–9 (default 3; with --full, sets every row\'s)')
        s.add_argument('--max-load', type=float, default=MAX_LOAD,
                       help=f'with --full, the highest 1-minute load to start timing at (default {MAX_LOAD})')
        columns = s.add_mutually_exclusive_group()
        columns.add_argument('--runtime-only', action='store_true')
        columns.add_argument('--build-only', action='store_true')
    remote_ = sub.choices['remote']
    remote_.add_argument('--host', nargs='+', choices=TARGETS, default=list(TARGETS),
                         help='hosts in the order given (default: macos linux-arm64)')
    remote_.add_argument('--at', default='HEAD', metavar='REF', help='the commit every host runs (default HEAD)')
    remote_.add_argument('output', help='results directory, such as bench/results: each host writes its own under it')
    measure_ = sub.choices['measure']
    measure_.add_argument('--kova', help='an installed kova, else the release build of HEAD')
    report_ = sub.add_parser('report')
    report_.add_argument('output', help='the directory `remote` wrote, such as bench/results')
    for s in (remote_, report_):
        s.add_argument('--x86', type=Path, default=results_summary.LATEST, metavar='RECEIPT',
                       help='the x86-64 bench.py --full receipt to compare with (default bench/results/latest.json.gz)')
        s.add_argument('--x86-dev', metavar='PAIR_RECEIPT', help='baseline_pair.py receipt of the x86-64 revision')
    args = p.parse_args()
    try:
        return {'remote': remote, 'measure': measure, 'report': report}[args.command](args)
    except NotTimed as e:
        say(f'not timed: {e}')
        return 75


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # timed programs may crash: a core limit of 1 byte (0 still pipes to systemd-coredump)
    sys.exit(main())
