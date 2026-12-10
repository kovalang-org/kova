#!/usr/bin/env python3
"""Smoke-test the scoreboard's live lanes on another target, and compare its ratios with x86-64's.

  bench/targets.py remote --host linux-arm64|macos OUT [--only ROW...] [--reps N] [--x86-dev PAIR_RECEIPT]
  bench/targets.py measure [--inputs DIR] [--kova KOVA] [--only ROW...] [--reps N]
  bench/targets.py report OUT [--x86-dev PAIR_RECEIPT]

`remote` runs here: it extracts the frozen inputs the selected rows read, pushes them with HEAD through
tools/remote_run.py (an unreferenced commit, in a temporary object store), runs `measure` on the host, and writes
OUT/receipt.json and OUT/REPORT.md. `measure` runs on the host: it builds kova (ReleaseFast) unless given one,
times the runtime rows' live lanes (Kova dev and release, hand-written C by the host's clang -O2, Go, Rust) and the
build rows' cold and edit builds, and prints the receipt on standard output. `report` re-renders OUT/REPORT.md.

Timing is a smoke test: a few readings per lane under whatever load the host has, with the load recorded. No
bench mode, CPU pinning, resctrl, perf counters or pinned hash seeds; the Kova via C and matched C lanes need the
x86-64 capture. Ratios are compared with the x86-64 receipt (bench/results/latest.json.gz): Kova release, C, Go and
Rust from it; Kova dev runtime from a baseline pair receipt of the same revision (--x86-dev), whose numbers the
receipt keeps.
"""

import argparse
from datetime import datetime
import gzip
import json
import os
from pathlib import Path
import platform
import shutil
import signal
from statistics import median
import subprocess as sp
import sys
import tempfile
import time

import build_cost
from common import ROOT, chosen, table, values
from kova_output import build_output_flags, executable_path
import results_summary
import scoreboard_inputs as inputs

BAR = 1.15  # Kova / reference here may be at most 15% above x86-64's ratio
REMOTE = ROOT / 'tools/remote_run.py'
TARGETS = {'linux-arm64': 'linux-arm64', 'macos': 'macos-arm64'}
INPUTS = 'target-inputs'  # where `remote` puts the frozen inputs in the commit it pushes
ENV = {'LC_ALL': 'C', 'TZ': 'UTC', 'GOMAXPROCS': '1'}
RUN_TIMEOUT = 300
LAUNCHER = None  # built by build_launcher
# Rows with a hand-written C, Go or Rust port; set and text_walks have none, so no ratio.
ROWS = [*(f'{name}-main' for name in inputs.CHECKSUM_MAINS if name != 'set'),
        *(row for row in inputs.LOX_ROWS if row.endswith('/smoke')), 'loc/5000']
BUILDS = [*inputs.CHECKSUM_MAINS, 'lox', 'loc', 'text_walks', *build_cost.SIZES, 'llm_server', 'http_tls']
RUNTIME_LANES = ('dev', 'release', 'c', 'go', 'rust')
REFERENCES = {'c': 'C', 'go': 'Go', 'rust': 'Rust'}
# Where a user-level Go or Rust install lives when a non-login shell's PATH lacks it.
EXTRA_PATH = ('~/.cargo/bin', '~/go/bin', '/opt/homebrew/bin', '/usr/local/go/bin')
NOT_MEASURED = ('bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning)', 'CPU pinning',
                'perf counters', 'pinned hash seeds', 'Kova via C and matched C lanes (x86-64 capture)',
                'Lox full inputs and the larger LOC trees (left out of the default x86-64 run too)')


def say(message):
    print('targets: ' + message, file=sys.stderr, flush=True)


# The host's side.

def run(argv, cwd, env):
    """Run argv under LAUNCHER; its exit status, output, CPU (user + system), peak RSS and wall time."""
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err, \
            tempfile.NamedTemporaryFile(prefix='usage-') as usage:
        p = sp.Popen([str(LAUNCHER), usage.name, *map(str, argv)], cwd=cwd, env=env, stdin=sp.DEVNULL, stdout=out,
                     stderr=err, start_new_session=True)
        try:
            p.wait(RUN_TIMEOUT)
        except sp.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
        out.seek(0)
        err.seek(0)
        result = dict(status=p.returncode, stdout=out.read(), stderr=err.read().decode(errors='replace'))
        fields = Path(usage.name).read_text().split()
    if p.returncode < 0 or len(fields) != 4:
        return dict(result, status=p.returncode or 125, stderr=result['stderr'] + f'(no usage: exit {p.returncode})')
    wall, user, system, rss = map(int, fields)
    return dict(result, user_us=user, sys_us=system, cpu_us=user + system, max_rss_kib=rss, wall_ns=wall)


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


def c_flags(name):
    """The x86-64 C flags less the baseline ISA: each target's default is its baseline."""
    return [f for f in inputs.handwritten_flags(name) if not f.startswith('-march=')]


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


def build_lanes(kova, name, keys, work):
    """Each runtime lane's executable or the reason it has none."""
    lanes, errors = {}, {}
    src = inputs.BENCH / name
    package = work / 'packages' / name
    package.mkdir(parents=True)
    for lane in RUNTIME_LANES:
        try:
            if lane in ('dev', 'release'):
                lanes[lane] = build_kova(kova, src / 'kova', package / lane, lane == 'release')
            elif not (src / ('c' if lane == 'c' else lane)).is_dir():
                continue
            elif lane == 'c':
                lanes[lane] = build_c(name, src / 'c', package / 'c')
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


def measure_row(action, lanes, reps):
    samples, errors = [], {}
    env = dict(ENV, PATH=os.environ['PATH'], **action.get('env', {}))
    for round_ in range(reps):
        order = list(lanes)
        order = order[round_ % len(order):] + order[:round_ % len(order)]
        for lane in order:
            if lane in errors:
                continue
            r = run([str(lanes[lane]), *action['argv']], lanes[lane].parent, env)
            try:
                if r['status'] or r['stderr']:
                    raise ValueError(f'exit {r["status"]}, stderr {r["stderr"][:200]!r}')
                work = inputs.oracle(action, 'c-handwritten' if lane == 'c' else lane, r['stdout'])
            except ValueError as e:  # NotComparable included
                errors[lane] = str(e)
                continue
            samples.append(dict({k: v for k, v in r.items() if k not in ('status', 'stdout', 'stderr')},
                                lane=lane, round=round_, work=work, load=load(),
                                variable_work=action.get('benchmark') == 'zoo_batch'))
    return samples, errors


def clang_plan(name, tier, cache, work):
    """The hand-written C port's compile and link, as build_cost.plan gives the other lanes."""
    src = work / 'input' / name
    if cache == 'cold':
        work.mkdir(parents=True)
        shutil.copytree(inputs.BENCH / name / 'c', src)
    else:
        build_cost.edit(src, ('main.c', None, 'int kova_scoreboard_edit_marker = 1;'))
    exe = work / 'program'
    return dict(steps=[dict(argv=['clang', '-o', str(exe), str(src / 'main.c'), *c_flags(name)])],
                cwd=str(work), env=dict(PATH=os.environ['PATH'], LC_ALL='C', TZ='UTC'), exe=str(exe))


def measure_build(kova, name, work):
    """Cold then edit builds per tier and lane, one reading each, as the x86-64 build rows."""
    root = work / 'build-inputs' / name
    src = inputs.BENCH / name / 'kova' if name not in build_cost.SIZES else None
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


def install_kova(prefix):
    say(f'building kova (ReleaseFast) into {prefix}')
    sp.run(['zig', 'build', '-Doptimize=ReleaseFast', '-p', str(prefix)], cwd=ROOT, check=True, stdout=sys.stderr)
    return prefix / 'bin/kova'


def measure(args):
    extra = [str(Path(p).expanduser()) for p in EXTRA_PATH if Path(p).expanduser().is_dir()]
    os.environ['PATH'] = os.pathsep.join([os.environ['PATH'], *extra])
    if platform.machine().lower() not in ('x86_64', 'amd64'):
        inputs.PORT_ENV = {}  # x86-64 baseline ISA flags; elsewhere each toolchain's default is the baseline
    actions = json.loads((Path(args.inputs) / 'actions.json').read_text()) if args.inputs else {}
    rows = [row for row in ROWS if not args.only or row in args.only or row.split('/')[0] in args.only
            or row.removesuffix('-main') in args.only]
    builds = [name for name in BUILDS if not args.only or name in args.only] if not args.runtime_only else []
    work = Path(tempfile.mkdtemp(prefix='kova-targets-'))
    try:
        build_launcher(work)
        kova = Path(args.kova).resolve() if args.kova else install_kova(work / 'kova')
        receipt = dict(schema=1, date=datetime.now().astimezone().isoformat(timespec='seconds'),
                       git=sp.run(['git', 'rev-parse', 'HEAD'], cwd=ROOT, capture_output=True, text=True).stdout.strip()
                       or None, host=host_info(), reps=args.reps, kova=dict(sha256=inputs.digest(kova)),
                       load_start=load(), uptime_start=sp.check_output(['uptime'], text=True).strip(),
                       c_flags={n: c_flags(n) for n in inputs.HANDWRITTEN},
                       runtime={}, build={})
        say(f'load {receipt["load_start"]}')
        packages = {}
        for row in rows:
            name = row.split('/')[0].removesuffix('-main')
            packages.setdefault(name, []).append(row)
        for name, keys in packages.items():
            lanes, errors = build_lanes(kova, name, keys, work)
            for key in keys:
                if key in inputs.STANDALONE_OUTPUTS:
                    action = inputs.action(work, None, key)
                elif key in actions:
                    action = dict(actions[key], argv=[str(Path(args.inputs).resolve() / a) for a in actions[key]['argv']])
                else:
                    receipt['runtime'][key] = dict(errors={'input': 'no frozen input (run through `remote`)'})
                    continue
                samples, failed = measure_row(action, lanes, args.reps)
                receipt['runtime'][key] = dict(samples=samples, errors={**errors, **failed})
                say(f'{key}: ' + ', '.join(f'{lane} {median(s["cpu_us"] for s in samples if s["lane"] == lane) / 1000:.1f} ms'
                                           for lane in lanes if lane not in failed))
        for name in builds:
            receipt['build'][name] = measure_build(kova, name, work)
        receipt['load_end'] = load()
        receipt['uptime_end'] = sp.check_output(['uptime'], text=True).strip()
    finally:
        shutil.rmtree(work, ignore_errors=True)
    json.dump(receipt, sys.stdout, indent=1)
    print()
    return 0


# This host's side.

def pack(rows, stage):
    """The frozen inputs and actions of the rows that read them, under stage/INPUTS."""
    keys = [k for k in rows if k not in inputs.STANDALONE_OUTPUTS]
    dest = stage / INPUTS
    dest.mkdir(parents=True)
    if not keys:
        (dest / 'actions.json').write_text('{}\n')
        return
    m = inputs.open_frozen(dest, keys, False)
    (dest / 'frozen-manifest.json').unlink()
    actions = {}
    for key in keys:
        a = inputs.action(dest, m, key)
        a['argv'] = [os.path.relpath(p, dest) if p.startswith(str(dest)) else p for p in a['argv']]
        actions[key] = a
    (dest / 'actions.json').write_text(json.dumps(actions, indent=1) + '\n')


def git(*args, env=None):
    return sp.run(['git', *args], cwd=ROOT, env=env, check=True, capture_output=True, text=True).stdout.strip()


def remote(args):
    out = Path(args.output).resolve()
    out.mkdir(parents=True, exist_ok=True)
    dest = os.environ.get('KOVA_REMOTE_HOST')
    if not dest:
        raise SystemExit('targets: set KOVA_REMOTE_HOST to the Mac\'s ssh destination')
    rows = [row for row in ROWS if not args.only or row in args.only or row.split('/')[0] in args.only
            or row.removesuffix('-main') in args.only]
    with tempfile.TemporaryDirectory(prefix='kova-targets-') as scratch:
        scratch = Path(scratch)
        stage = scratch / 'stage'
        pack(rows, stage)
        # A commit of HEAD plus the inputs, in an object store of its own: the repository keeps none of it.
        env = dict(os.environ, GIT_OBJECT_DIRECTORY=str(scratch / 'objects'), GIT_INDEX_FILE=str(scratch / 'index'),
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=git('rev-parse', '--path-format=absolute', '--git-path', 'objects'))
        (scratch / 'objects').mkdir()
        git('read-tree', 'HEAD', env=env)
        sp.run(['git', '--git-dir', git('rev-parse', '--absolute-git-dir'), '--work-tree', str(stage), 'add', '-f', INPUTS],
               cwd=stage, env=env, check=True)
        commit = git('commit-tree', git('write-tree', env=env), '-p', 'HEAD', '-m', 'benchmark inputs', env=env)
        mac_before = mac_uptime(dest)
        command = ['python3', 'bench/targets.py', 'measure', '--inputs', INPUTS, '--reps', str(args.reps),
                   *(['--only', *args.only] if args.only else []), *(['--runtime-only'] if args.runtime_only else [])]
        with (scratch / 'receipt.json').open('w') as receipt_out:
            code = sp.run([sys.executable, str(REMOTE), '--host', args.host, '--at', commit, '--no-build', '--', *command],
                          env=env, stdout=receipt_out).returncode
        if code:
            raise SystemExit(f'targets: the run on {args.host} exited {code}; no receipt')
        receipt = json.loads((scratch / 'receipt.json').read_text())
    receipt['git'] = git('rev-parse', 'HEAD')
    receipt['mac_load'] = dict(start=mac_before, end=mac_uptime(dest))
    if args.host != 'macos':
        receipt['host']['vm_on'] = mac_cpu(dest)
    receipt['x86'] = x86_reference(args.x86_dev)
    write(out, receipt)
    return 0


def mac_cpu(dest):
    p = sp.run(['ssh', '-o', 'BatchMode=yes', dest, 'sysctl -n machdep.cpu.brand_string'], capture_output=True, text=True)
    return p.stdout.strip() or None


def mac_uptime(dest):
    p = sp.run(['ssh', '-o', 'BatchMode=yes', dest, 'uptime'], capture_output=True, text=True)
    return p.stdout.strip() or None


def x86_reference(pair_path):
    """Medians from the x86-64 receipts: runtime CPU/RSS per row and lane, build CPU/RSS per row, tier and cache."""
    latest = results_summary.read_receipt(results_summary.LATEST)
    reps = latest['config']['reps']
    ref = dict(source=dict(receipt='bench/results/latest.json.gz', date=latest['date'], git=latest['prepare']['git'],
                           host=latest['prepare']['tools']['cpu'].split('Model name:')[1].split('\n')[0].strip()),
               runtime={}, build={})
    names = {'native': 'release', 'c-handwritten': 'c', 'go': 'go', 'rust': 'rust'}
    for key, result in latest['results'].items():
        lanes = ref['runtime'][key] = {}
        for lane, name in names.items():
            if samples := chosen(result, lane, reps):
                lanes[name] = dict(cpu_us=median(values(samples, 'cpu_us')),
                                   max_rss_kib=median(values(samples, 'max_rss_kib')))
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
    by_lane = {}
    for s in result.get('samples', []):
        by_lane.setdefault(s['lane'], []).append(s)
    return {lane: dict(cpu_us=median(values(ss, 'cpu_us')), max_rss_kib=median(values(ss, 'max_rss_kib')), n=len(ss))
            for lane, ss in by_lane.items()}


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
    lines = [f'# {host["target"]}: runtime and build smoke test', '',
             f'**Date:** {receipt["date"]} · **Commit:** `{receipt["git"]}` · **Host:** '
             + (f'a virtual machine (Lima, Apple Virtualization) on {host["vm_on"]}, ' if host.get('vm_on') else '')
             + f'{host["cpu"]}, {host["cpus"]} CPUs, '
             f'{host["memory_gib"]} GiB, {host["os"]} ({host["kernel"]}), {host["page_size"] // 1024} KiB pages.', '',
             'Tools: ' + '; '.join([*(host[t].split(' (')[0] for t in ('clang', 'go', 'rustc', 'zig') if t in host),
                                    *(f'{t}: not installed' for t in ('go', 'rustc') if t not in host)]) + '.', '',
             f'Load average (1, 5, 15 min): {receipt["load_start"]} at start, {receipt["load_end"]} at end.'
             + (f' The Mac hosting it: `{receipt["mac_load"]["start"]}` at start, `{receipt["mac_load"]["end"]}` at end.'
                if receipt['host']['target'].startswith('linux') and receipt.get('mac_load') else ''), '',
             f'A smoke test, not a scoreboard run: median of {receipt["reps"]} readings per runtime lane, lanes rotated per '
             'round, one cold and one edit reading per build, under whatever else the host was running. CPU is user plus '
             'system time and RSS the peak resident set, both from `wait4`. Not measured here: '
             + '; '.join(NOT_MEASURED) + '.', '',
             'Kova is built ReleaseFast from the commit. Hand-written C is the host\'s clang -O2 with the x86-64 flags less '
             '`-march=x86-64`; Go and Rust use their default target (the target\'s baseline). Ratios are Kova divided by '
             'the reference; lower is better.', '',
             f'x86-64 ratios: `{source["receipt"]}` ({source["date"][:10]}, `{source["git"][:12]}`, {source["host"]}, bench '
             'mode, 5 rounds) for Kova release, C, Go and Rust'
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
        rows.append((f'`{key}`', tier, REFERENCES[ref], cpu(key, here.get(tier)), cpu(key, here.get(ref)),
                     fmt(a), fmt(b), verdict))
    lines += [table('Row,Tier,Reference,Kova CPU,Reference CPU,Kova / reference,x86-64,Bar', rows), '',
              'CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.', '']
    rows = []
    for key, result in receipt['runtime'].items():
        here, ref = runtime_medians(result), receipt['x86']['runtime'].get(key, {})
        for tier in ('dev', 'release'):
            if tier in here or tier in ref:
                rows.append((f'`{key}`', tier, mib(here.get(tier, {}).get('max_rss_kib')),
                             *(fmt(quotient(d.get(tier), d.get(r), 'max_rss_kib')) for r in REFERENCES for d in (here, ref))))
    lines += ['## Runtime peak RSS', '',
              table('Row,Tier,Kova MiB,RSS / C,x86-64,RSS / Go,x86-64,RSS / Rust,x86-64', rows), '']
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
    out = Path(args.output)
    receipt = json.loads((out / 'receipt.json').read_text())
    if args.x86_dev:
        receipt['x86'] = x86_reference(args.x86_dev)
    write(out, receipt)
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    for name in ('remote', 'measure'):
        s = sub.add_parser(name)
        s.add_argument('--only', nargs='+', metavar='ROW', help='runtime rows, packages or build rows')
        s.add_argument('--reps', type=int, default=3, choices=range(1, 4), help='runtime readings per lane (1–3)')
        s.add_argument('--runtime-only', action='store_true')
    remote_ = sub.choices['remote']
    remote_.add_argument('--host', choices=TARGETS, default='linux-arm64')
    remote_.add_argument('output', help='results directory, such as bench/results/linux-arm64')
    measure_ = sub.choices['measure']
    measure_.add_argument('--inputs', help='the frozen inputs `remote` packed')
    measure_.add_argument('--kova', help='an installed kova, else one is built')
    report_ = sub.add_parser('report')
    report_.add_argument('output')
    for s in (remote_, report_):
        s.add_argument('--x86-dev', metavar='PAIR_RECEIPT', help='baseline_pair.py receipt of the x86-64 revision')
    args = p.parse_args()
    return {'remote': remote, 'measure': measure, 'report': report}[args.command](args)


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # timed programs may crash: a core limit of 1 byte (0 still pipes to systemd-coredump)
    sys.exit(main())
