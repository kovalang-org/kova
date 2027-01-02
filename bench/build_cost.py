"""Scoreboard build lanes: stage inputs, then measure each cold/edit in a fresh scope."""

from concurrent.futures import ThreadPoolExecutor
import ctypes
import errno
import json
import os
from pathlib import Path
import re
import shutil
from statistics import median
import subprocess as sp
import sys
import tempfile
import time
import tomllib

from build_job import job, read_log, with_tail
from common import cell, counts, memory, pair, perf, ratio, table, uptime
from kova_output import build_output_flags
import scoreboard_inputs as inputs

HERE = Path(__file__).resolve().parent
from frozen.replay import replay_steps, sandbox
from frozen.reference import environment, toolchain
from build_scale.gen import write_package
from shared_host import SHARED_HOST

SIZES = {'10k': 10_000, '30k': 30_000, '100k': 100_000}
RELEASE_COMPILE_CAP_PERCENT = 15
ONLY = (*SIZES, 'llm_server', 'http_tls')
METRICS = ('cpu_us', 'peak_kib', 'max_rss_kib', 'wall_ns')
WIDTHS = (1, 4, 8, 12)
MEMORY_GIB = 20
BUILD_SECONDS = 180
BENCH_SCOPE = re.compile(r'/kova-bench-[a-f0-9]{32}\.scope')
CGROUP_FS = Path('/sys/fs/cgroup')
SCOPE = ['systemd-run', '--user', '--scope', '--quiet', '--collect', '--expand-environment=no',
         '-p', 'MemoryAccounting=yes', '-p', f'MemoryMax={MEMORY_GIB}G',
         '-p', f'RuntimeMaxSec={BUILD_SECONDS}s', '-p', 'TimeoutStopSec=3s']
METHOD = dict(version=2, scope=SCOPE)
KOVA_EDITS = {
    'sort': ('src/main.kova', '10_000_000', '10_000_001'),
    'map': ('src/main.kova', 'let key_count: usize = 2_000_000', 'let key_count: usize = 2_000_001'),
    'lru': ('src/main.kova', 'let ops: u64 = 10_000_000', 'let ops: u64 = 10_000_001'),
    'trees': ('src/main.kova', 'let max_depth: u32 = 18', 'let max_depth: u32 = 17'),
    'json': ('src/main.kova', 'random->users(45_000)', 'random->users(45_001)'),
    'sieve': ('src/main.kova', 'let rounds: u32 = 4', 'let rounds: u32 = 5'),
    'set': ('src/main.kova', 'let n: u64 = 2_000_000', 'let n: u64 = 2_000_001'),
    'raytrace': ('src/main.kova', 'Camera.new(200, 112, 4, 50)', 'Camera.new(200, 112, 5, 50)'),
    'nbody': ('src/main.kova', 'const STEPS: usize = 5_000_000', 'const STEPS: usize = 5_000_001'),
    'spectralnorm': ('src/main.kova', 'const SIZE: usize = 3200', 'const SIZE: usize = 3201'),
    'mandelbrot': ('src/main.kova', 'const SIZE: usize = 3001', 'const SIZE: usize = 3002'),
    'regex_logs': ('src/main.kova', 'workers > 65536', 'workers > 65535'),
    'byte_hash': ('src/main.kova', 'const PASSES: u64 = 50', 'const PASSES: u64 = 51'),
    'num_text': ('src/main.kova', 'const PRICE_LINES: usize = 4_000_000', 'const PRICE_LINES: usize = 4_000_001'),
    'int_loops': ('src/main.kova', 'const SUM_PASSES: usize = 20_000', 'const SUM_PASSES: usize = 20_001'),
    'index_loops': ('src/main.kova', 'const PAIRS: usize = 10', 'const PAIRS: usize = 11'),
    'shortest_paths': ('src/main.kova', 'const SOURCES: usize = 16', 'const SOURCES: usize = 17'),
    'alignment': ('src/main.kova', 'const PAIRS: usize = 10', 'const PAIRS: usize = 11'),
    'string_keys': ('src/main.kova', 'const SORT_PASSES: usize = 8', 'const SORT_PASSES: usize = 10'),
    'output_volume': ('src/main.kova', 'const PRINT_LINES: usize = 1_000_000', 'const PRINT_LINES: usize = 1_000_001'),
    'ownership_churn': ('src/main.kova', 'const PASSES: usize = 100', 'const PASSES: usize = 101'),
    'concurrency': ('src/main.kova', 'const ROUNDS: usize = 1_000_000', 'const ROUNDS: usize = 1_000_001'),
    'wide_ints': ('src/main.kova', 'const DIGITS: usize = 5000', 'const DIGITS: usize = 5001'),
    'unicode_text': ('src/main.kova', 'const COLUMNS: usize = 40', 'const COLUMNS: usize = 41'),
    'math_fns': ('src/main.kova', 'const TRIG_PASSES: usize = 2800', 'const TRIG_PASSES: usize = 2801'),
    'startup_hello': ('src/main.kova', 'hello, world', 'hello, reader'),
    'startup_cli': ('src/main.kova', 'const FILE_LIMIT: usize = 16', 'const FILE_LIMIT: usize = 32'),
    'frontend': ('src/main.kova', 'usize(u32.MAX)', 'usize(u32.MAX - 1)'),
    'lox': ('src/interpreter.kova', 'Io) Value!Fault {\n    if id == 0 {', 'Io) Value!Fault {\n    if id < 1 {'),
    'loc': ('src/main.kova', 'name == "zig-out"', 'name == "zig-result"'),
    'text_walks': ('src/main.kova', 'const WALKS: u64 = 6', 'const WALKS: u64 = 7'),
    'http_tls': ('src/main.kova', '127.0.0.1:8443', '127.0.0.1:8444'),
    'llm_server': ('src/main.kova', '127.0.0.1:8080', '127.0.0.1:8081'),
}
SCALE_EDIT = ('src/main.kova', 'var score: u64 = 1', 'var score: u64 = 2')
# Port lanes: the file a one-line edit appends to, that line, and the files staged.
PORTS = {
    'go': ('main.go', 'const kovaScoreboardEditMarker = 1', ('**/*.go', 'go.mod', 'go.sum')),
    'rust': ('src/main.rs', 'const _KOVA_SCOREBOARD_EDIT_MARKER: u32 = 1;', ('**/*.rs', 'Cargo.*')),
}


def edit(source, spec):
    name, before, after = spec
    path = source / name
    text = path.read_text()
    if before is None:  # Add a declaration to the application TU, not to a fixture or dependency.
        if not text.endswith('\n') or after in text:
            raise ValueError(f'{path}: cannot append one source line')
        path.write_text(text + after + '\n')
    else:
        if text.count(before) != 1:
            raise ValueError(f'{path}: expected exactly one edit anchor {before!r}')
        path.write_text(text.replace(before, after, 1))


def stage(src, dest, patterns):
    dest.mkdir(parents=True)
    for pattern in patterns:
        for path in src.glob(pattern):
            target = dest / path.relative_to(src)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, target)


def prepare(out, conf, sources, manifest):
    rows = {}
    clang_error = None
    if manifest and not inputs.in_tree(manifest) and not conf['pair']:
        try:
            clang = manifest['toolchains']['clang']
            for path, want in manifest['host_inputs'].items():
                inputs.verify(path, want)
            env = environment(out)
            if (toolchain(clang['tools']['cc'], env) != clang['toolchain'] or
                    sp.check_output([clang['tools']['objcopy'], '--version'], env=env, text=True)
                    != clang['objcopy_version']):
                raise ValueError('the captured Clang or objcopy toolchain differs')
        except (OSError, ValueError, sp.SubprocessError) as e:
            clang_error = str(e)
    for name, (src, graph, actions, source_error, changed) in sources.items():
        row = rows[name] = dict(actions=actions, lanes={}, errors={}, excluded={}, source_changed=changed)
        root = out / 'build-inputs' / name
        kova = kova_spec(name, src, root / 'kova')
        if name in SIZES:
            row['physical_lines'] = SIZES[name]
        for lane in ('native', 'base') if conf['pair'] else ('native',):
            if source_error:
                row['errors'][lane] = source_error
            else:
                row['lanes'][lane] = kova
        if conf['pair']:
            continue
        if graph and inputs.in_tree(manifest):
            row['excluded']['clang'] = inputs.NEEDS_ARCHIVE
        elif graph:
            if clang_error:
                row['errors']['clang'] = clang_error
            else:
                frozen = manifest['graphs'][graph]['clang']
                steps = [{k: v for k, v in step.items() if k != 'deps'} for step in frozen['steps']]
                variant = dict(root=frozen['root'], steps=steps, tools=clang['tools'])
                tree = Path('graphs') / graph / 'clang/tree'
                prefix = tree.as_posix() + '/'
                [main] = [i for i, s in enumerate(steps) if s.get('kind') == 'compile' and 'main.c' in s['argv']]
                row['lanes']['clang'] = dict(source=str(out / 'final' / tree), variant=variant, edit_from=main,
                    edit=(str(Path(steps[main]['cwd']) / 'main.c'), None, 'int kova_scoreboard_edit_marker = 1;'),
                    hashes={p.removeprefix(prefix): h for p, h in manifest['files'].items() if p.startswith(prefix)},
                    binary=frozen['binary'], cold_sha=manifest['files'][f'graphs/{graph}/clang/stored'])
        else:
            row['excluded']['clang'] = 'no frozen build graph'
        for lane in PORTS:
            spec = port_spec(name, lane, root / lane)
            if spec:
                row['lanes'][lane] = spec
            else:
                row['excluded'][lane] = 'no port'
    return rows


def kova_spec(name, src, dest):
    """Stage a build row's Kova package at dest, generated for the build-scale sizes; its lane spec."""
    if name in SIZES:
        dest.parent.mkdir(parents=True)
        write_package(dest, SIZES[name], seed=964)
    else:
        stage(src, dest, ('**/*.kova', 'kova.toml'))
    return dict(source=str(dest), hashes=inputs.file_hashes(dest),
                edit=KOVA_EDITS.get(name, SCALE_EDIT), binary=manifest_name(dest, name))


def port_spec(name, lane, dest):
    """Stage a package's Go or Rust port at dest; its lane spec, or None without a port."""
    file, line, patterns = PORTS[lane]
    src = inputs.reference_source(name, lane)
    if src is None:
        return None
    stage(src, dest, patterns)
    binary = 'program' if lane == 'go' else tomllib.loads((dest / 'Cargo.toml').read_text())['package']['name']
    return dict(source=str(dest), hashes=inputs.file_hashes(dest), edit=(file, None, line), binary=binary)


def manifest_name(dest, bare):
    package = dest / 'kova.toml'
    return tomllib.loads(package.read_text())['name'] if package.exists() else bare


def plan(lane, tier, cache, name, spec, conf, work):
    src = work / 'input' / name
    if cache == 'cold':
        work.mkdir(parents=True)  # Refuse a reused work directory, even if its source was removed.
        shutil.copytree(spec['source'], src, symlinks=True)
    else:
        edit(src, spec['edit'])
    tmp = work / 'tmp'
    tmp.mkdir(exist_ok=True)
    env = dict(PATH=os.environ['PATH'], LC_ALL='C', TZ='UTC', TMPDIR=str(tmp))
    cwd = work
    release = tier == 'release'
    exe = work / spec['binary']
    if lane == 'clang':
        variant = spec['variant']
        steps = variant['steps'][spec['edit_from'] if cache == 'edit' else 0:]
        root = Path(variant['root'])
        prefix = sandbox(src, root)
        stage_steps = list(replay_steps(variant, src, steps))
        env = environment(root / 'tmp')
        replay = src / 'tmp/score-build-plan.json'
        replay.write_text(json.dumps(dict(steps=stage_steps, env=env, exe=str(root / spec['binary']),
                                          smoke=conf.get('smoke', False))) + '\n')
        inner = '/score-build-job.py'
        argv = [*prefix, '--ro-bind', HERE / 'build_job.py', inner, '--chdir', root, '--',
                '/usr/bin/python3', '-IB', inner, root / 'tmp' / replay.name]
        return dict(steps=stage_steps, sandbox=list(map(str, argv)), cwd=str(cwd), env=environment(tmp))
    if lane in ('native', 'base'):
        kova = conf['kova' if lane == 'native' else 'pair']
        argv = [kova, 'build', *(['--release'] if release else []), *build_output_flags(kova), str(src)]
        env.update(XDG_CACHE_HOME=str(work / 'cache'))
        if not release:
            # Compare development compile costs independently of body reuse and compiler defaults.
            env['KOVA_CACHE'] = '0'
        if lane == 'base':
            # A build-only comparison can use a compiler from before automatic I/O was the default.
            env['KOVA_INTERNAL_IO_SELECT'] = 'auto'
        elif release:
            env.update(spec.get('release_env', {}))
    else:
        cwd = src
        env.update(HOME=str(Path.home()))
        if lane == 'go':
            env.update(inputs.go_offline_env(), XDG_CONFIG_HOME=str(work / 'config'), GOCACHE=str(work / 'cache'))
            if cache == 'cold':
                mode = work / 'config/go/telemetry/mode'
                mode.parent.mkdir(parents=True)
                mode.write_text('off\n')
            flags = [] if release else ['-gcflags=-N -l']  # application only
            argv = ['go', 'build', '-p', '2', '-trimpath', *flags, '-o', str(exe), '.']
        else:
            env.update({k: os.environ[k] for k in ('RUSTUP_HOME', 'CARGO_HOME') if k in os.environ})
            env.update(CARGO_TARGET_DIR=str(work / 'target'), CARGO_BUILD_BUILD_DIR=str(work / 'target/build-dir'),
                       RUSTC_WRAPPER='', RUSTC_WORKSPACE_WRAPPER='')
            exe = work / 'target' / ('release' if release else 'debug') / spec['binary']
            argv = ['cargo', 'build', '--locked', '--offline', '-j2', *(['--release'] if release else [])]
        env.update(inputs.PORT_ENV.get(name, {}).get(lane, {}))
    return dict(steps=[dict(argv=argv)], cwd=str(cwd), env=env, exe=str(exe))


def run_job(info, output, smoke):
    if 'sandbox' not in info:
        return job(info, output, smoke)
    # Namespace entry and the replay worker's startup are not Clang build costs.
    with output.open('w') as log:
        proc = sp.run(info['sandbox'], cwd=info['cwd'], env=info['env'], stdout=sp.PIPE, stderr=log, text=True)
    if proc.returncode:
        return {'error': with_tail(f'frozen build worker exited {proc.returncode}; see {output}', read_log(output))}
    result = json.loads(proc.stdout)
    if 'error' in result:
        # The worker's build printed to this log; its error names the command only.
        result['error'] = with_tail(f'{result["error"]}; see {output}', read_log(output))
    return result


def cgroup():
    return next(line[3:] for line in Path('/proc/self/cgroup').read_text().splitlines() if line.startswith('0::'))


def group_costs(group):
    """The scope's own CPU time, which has the worker's and any process nothing waited for beside the build's, and the
    most it had swapped out, which `memory.peak` leaves out (None where the kernel doesn't count it)."""
    cpu = dict(line.split() for line in (group / 'cpu.stat').read_text().splitlines())
    swap = group / 'memory.swap.peak'
    return dict(group_cpu_us=int(cpu['usage_usec']),
                swap_peak_kib=int(swap.read_text()) // 1024 if swap.exists() else None)


def worker(path):
    config = json.loads(path.read_text())
    # Reparent orphaned descendants here. wait4 only propagates usage through
    # a chain of waits; refuse an incomplete tree rather than undercount it.
    set_child_subreaper = 36  # linux/prctl.h
    if ctypes.CDLL(None).prctl(set_child_subreaper, 1, 0, 0, 0):
        raise ValueError('cannot set build scope as child subreaper')
    proc_group = cgroup()
    group = Path(proc_group)
    peak = CGROUP_FS / proc_group.lstrip('/') / 'memory.peak'
    if not (group.name.endswith('.scope') or
            BENCH_SCOPE.fullmatch(str(group.parent)) and group.name.startswith('build-')):
        raise ValueError(f'expected a fresh build cgroup, got {proc_group}')
    k = len(config['jobs'])
    start = time.monotonic_ns()
    with ThreadPoolExecutor(max_workers=k) as pool:
        jobs = list(pool.map(lambda i: run_job(config['jobs'][i], path.parent / f'{i}.log', config['smoke']), range(k)))
    wall = time.monotonic_ns() - start
    result = dict(jobs=jobs, cpus=sorted(os.sched_getaffinity(0)), cgroup=proc_group)
    memory = int(peak.read_text()) // 1024  # includes charged page cache and the small scope worker
    if memory <= 0:
        raise ValueError(f'invalid memory.peak: {peak}')
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        result['error'] = 'build left an unwaited descendant; incomplete process-tree usage'
        print(json.dumps(result))
        return
    if failed := [j['error'] for j in jobs if 'error' in j]:
        result['error'] = f'{len(failed)}/{k} builds failed: {failed[0]}'
    elif not config['smoke']:
        result.update(user_us=sum(j['user_us'] for j in jobs), sys_us=sum(j['sys_us'] for j in jobs),
                      cpu_us=sum(j['cpu_us'] for j in jobs), peak_kib=memory, **group_costs(peak.parent),
                      max_rss_kib=max(j['max_rss_kib'] for j in jobs), wall_ns=jobs[0]['wall_ns'] if k == 1 else wall)
    print(json.dumps(result))


def delegated_build(scope, argv, seconds, **kwargs):
    # A user scope would leave the timing cpuset. Keep fresh memory accounting
    # and the per-sample caps in a sibling of the runner within the bench scope.
    parent = CGROUP_FS / scope.lstrip('/')
    group = Path(tempfile.mkdtemp(prefix='build-', dir=parent))
    try:
        (group / 'memory.max').write_text(f'{MEMORY_GIB << 30}\n')
        move = 'printf "0\\n" > "$1" || exit; shift; exec "$@"'
        command = ['bash', '-c', move, 'build-scope', group / 'cgroup.procs', *argv]
        with sp.Popen(command, **kwargs) as proc:
            try:
                output, _ = proc.communicate(timeout=seconds)
            except sp.TimeoutExpired:
                # Kill descendants too, before waiting on the stdout they inherit.
                proc.kill()
                (group / 'cgroup.kill').write_text('1\n')
                return sp.CompletedProcess(command, 124)
            return sp.CompletedProcess(command, proc.returncode, output)
    finally:
        try:
            group.rmdir()
        except OSError as e:
            if e.errno != errno.EBUSY:
                raise
            # A timed-out build can leave children. The timing scope retires
            # the empty cgroup at teardown; kill its tasks before returning.
            (group / 'cgroup.kill').write_text('1\n')


def scope(script, raw, jobs, smoke, seconds=BUILD_SECONDS):
    path = raw / 'plan.json'
    path.write_text(json.dumps(dict(jobs=jobs, smoke=smoke), indent=2) + '\n')
    parent = ['--slice=kova-heavy.slice'] if smoke and SHARED_HOST else []
    uid = os.getuid()
    env = dict(os.environ)
    env.setdefault('XDG_RUNTIME_DIR', f'/run/user/{uid}')
    env.setdefault('DBUS_SESSION_BUS_ADDRESS', 'unix:path=' + env['XDG_RUNTIME_DIR'] + '/bus')
    with (raw / 'scope.log').open('w') as err:
        argv = [*script, '_build_scope', path]
        opts = dict(env=env, stdout=sp.PIPE, stderr=err, text=True)
        parent_group, _, leaf = cgroup().rpartition('/')
        if leaf == 'runner' and BENCH_SCOPE.fullmatch(parent_group):
            proc = delegated_build(parent_group, argv, seconds, **opts)
        else:
            limit = ['-p', f'RuntimeMaxSec={seconds}s']  # systemd keeps the last value given
            proc = sp.run([*SCOPE, *limit, *parent, '--', *argv], **opts)
    if proc.returncode:
        log = raw / 'scope.log'
        return {'error': with_tail(f'build scope exited {proc.returncode}; see {log}', read_log(log))}
    return json.loads(proc.stdout)


def lanes(row, tier, k):
    return [lane for lane in row['lanes'] if (lane != 'clang' or tier == 'release')
            and (k == 1 or lane in ('native', 'base'))]


def measure(script, out, conf, row, name, tier, k, rep):
    """One round of a package tier, interleaving lanes without breaking a cold/edit pair."""
    selected = lanes(row, tier, k)
    result = dict(load_start=uptime(), memory_start=memory(), samples=[], compile={})
    root = out / 'build-runs' / name / tier / f'k{k}' / str(rep)
    for lane in pair(selected, rep) if selected else ():
        spec = row['lanes'][lane]
        # Do not retain dozens of independent caches and object trees in the receipt.
        work = root / lane / 'work'
        for cache in ('cold', 'edit'):
            raw = root / lane / cache
            raw.mkdir(parents=True)
            try:
                jobs = [plan(lane, tier, cache, name, spec, conf, work / str(i)) for i in range(k)]
                sample = scope(script, raw, jobs, conf['smoke'])
                if 'error' not in sample and cache == 'cold' and 'cold_sha' in spec:
                    inputs.verify(work / '0' / 'input' / name / spec['binary'], spec['cold_sha'])
            except (OSError, ValueError, sp.SubprocessError) as e:
                sample = {'error': str(e)}
            result['samples'].append(dict(sample, lane=lane, cache=cache, raw=str(raw), round=rep))
            if 'error' in sample:
                break
        if (conf.get('instrument', True) and not conf['smoke'] and tier == 'release' and k == 1 and rep == 0
                and lane in ('native', 'base') and 'error' not in sample):
            raw = root / lane / 'instrument'
            raw.mkdir()
            instrument = raw / 'compile.perf'
            try:
                info = plan(lane, tier, 'cold', name, spec, conf, work / 'instrument')
                cmd = perf(instrument, ('instructions:u',), info['steps'][0]['argv'])
                inputs.logged(cmd, raw / 'compile.log', cwd=info['cwd'], env=info['env'])
                result['compile'][lane] = dict(counts(instrument, ('instructions:u',)), argv=list(map(str, cmd)),
                                               env=info['env'], cwd=info['cwd'])
            except (OSError, ValueError, sp.SubprocessError) as e:
                error = str(e)  # a failed build names its log already
                result['compile'][lane] = {'error': error if str(raw) in error else f'{error}; see {raw}'}
        if work.exists():
            shutil.rmtree(work)
    result['load_end'] = uptime()
    result['memory_end'] = memory()
    return result


def errors(result):
    """A build round's failures: the round's own, each sample's and each compile instrument's."""
    return [*([result['error']] if 'error' in result else []),
            *(f'{s["lane"]} {s["cache"]}: {s["error"]}' for s in result['samples'] if 'error' in s),
            *(f'{lane} compile instructions: {obs["error"]}' for lane, obs in result.get('compile', {}).items()
              if 'error' in obs)]


def selected_samples(rounds, lane, cache, reps):
    if len(rounds) != reps or any('error' in r for r in rounds):
        return []
    samples = [s for r in rounds for s in r['samples'] if (s['lane'], s['cache']) == (lane, cache)]
    if (any('error' in s for s in samples) or sorted(s['round'] for s in samples) != list(range(reps))):
        return []
    return samples


def median_metric(samples, metric):
    return median(s[metric] for s in samples) if samples and all(metric in s for s in samples) else None


def comparable(data, name, lane):
    prep = data['prepare']
    tools = prep['tools']
    spec = prep['build_rows'][name]['lanes'][lane]
    return (data['mode'], data['build_method'], inputs.cpu_config(tools.get('cpu', '')), tools.get('cpu_policy'),
            tools.get('measurement_cpu'), tools.get('kernel'), spec['hashes'], spec['edit'],
            spec.get('cold_sha'), spec.get('variant'), tools.get({'go': 'go', 'rust': 'rustc', 'clang': 'clang'}.get(lane)),
            tools.get('cargo') if lane == 'rust' else None)


def build_diff(previous, data, name, tier, width, lane, cache, samples):
    old = previous.get('build_results', {}).get(name, {}).get(tier, {}).get(width)
    if old is None or lane not in previous['prepare']['build_rows'][name]['lanes']:
        return ('no previous series', '—', '—', '—')
    if comparable(previous, name, lane) != comparable(data, name, lane):
        return ('not comparable', '—', '—', '—')
    before = selected_samples(old, lane, cache, previous['config']['build_reps'])
    return tuple(f'{v / p - 1:+.2%}' if (p := median_metric(before, m)) and
                 (v := median_metric(samples, m)) is not None else '—' for m in METRICS)


def report(data, previous):
    results = data.get('build_results', {})
    if not results:
        return {}, []
    prep = data['prepare']['build_rows']
    smoke = data['config']['smoke']
    reps = data['config']['build_reps']
    sections, failures, comparisons, scale, budget, compile_ = {}, [], [], {}, [], []
    for name, tiers in results.items():
        row = prep[name]
        rows = []
        failures.extend((name, inputs.lane_name(lane), msg) for lane, msg in row['errors'].items())
        for tier, widths in tiers.items():
            for width, rounds in widths.items():
                k = int(width)
                for r in rounds:
                    if 'error' in r:
                        failures.append((name, f'{tier} K={k}', r['error']))
                    for lane, obs in r.get('compile', {}).items():
                        if 'error' in obs:
                            failures.append((name, f'{inputs.lane_name(lane)} compile instructions', obs['error']))
                        else:
                            compile_.append((name, inputs.lane_name(lane), obs['instructions:u']))
                    failures.extend((name, f'{inputs.lane_name(s["lane"])} {tier} {s["cache"]} K={k} round {s["round"]}',
                                     s['error']) for s in r['samples'] if 'error' in s)
                cached = {lane: entry for lane, entry in row.get('cached', {}).items()
                          if k == 1 and tier in entry['results']}
                for cache in ('cold', 'edit'):
                    def samples(lane):
                        if lane in cached:
                            return cached[lane]['results'][tier][cache]
                        return selected_samples(rounds, lane, cache, reps)
                    for lane in [*lanes(row, tier, k), *cached]:
                        series = samples(lane)
                        stats = [cell([s[m] for s in series if m in s], unit) for m, unit in
                                 zip(METRICS, (1000, 1024, 1024, 1e9), strict=True)]
                        ratios = [ratio(median_metric(samples('native'), m), median_metric(series, m))
                                  if lane != 'native' else '—' for m in METRICS[:2]]
                        label = inputs.lane_name(lane) + (f' (cached {cached[lane]["date"][:10]})'
                                                          if lane in cached else '')
                        rows.append((label, tier, cache, k, len(series),
                                     stats[0], ratios[0], stats[1], ratios[1], *stats[2:]))
                        if previous and lane not in cached:
                            comparisons.append((name, inputs.lane_name(lane), tier, cache, k,
                                                *build_diff(previous, data, name, tier, width, lane, cache, series)))
                    if tier != 'release' or k != 1 or smoke:
                        continue
                    cpu = median_metric(samples('native'), 'cpu_us')
                    clang = median_metric(samples('clang'), 'cpu_us')
                    if 'physical_lines' in row:
                        scale[cache, name] = cpu
                    if {'clang'} & (row['lanes'].keys() | row['errors'].keys() | cached.keys()):
                        verdict = 'not measured'
                        if cpu is not None and clang:
                            verdict = 'pass' if 100 * cpu <= RELEASE_COMPILE_CAP_PERCENT * clang else 'over budget'
                        budget.append((inputs.marked(name, row.get('source_changed')), cache, ratio(cpu, clang), verdict))
        alias = ', '.join(f'`{key}`' for key in row['actions'])
        omitted = '; '.join(f'{inputs.lane_name(lane)}: {reason}' for lane, reason in row['excluded'].items())
        sections[name] = [f'### {name} build', *([f'Shared by {alias}.'] if alias else []),
                         *filter(None, [row.get('source_changed')]),
                         table('Lane,Tier,Cache,K,n,CPU ms,CPU ratio,Group peak MiB,Peak ratio,Max process RSS MiB,Wall s', rows),
                         *([omitted + '.'] if omitted else [])]
    linear = []
    for cache in ('cold', 'edit'):
        a, b, c = (scale.get((cache, n)) for n in SIZES)
        if a and b and c:
            linear.append((cache, ratio(c, a), ratio(c, b), 'pass' if c <= 10 * a and 3 * c <= 10 * b else 'above linear'))
        elif any((cache, n) in scale for n in SIZES):
            linear.append((cache, '—', '—', 'not measured (requires all three sizes)'))
    return sections, [
            *(['## Release compile instrument', 'Separate cold builds, without spill recording; not on the build-cost clock.',
               table('Workload,Lane,Compile instructions:u', compile_)] if compile_ else []),
            *(['## Release compile budget',
               f'Pass means native CPU ≤ {RELEASE_COMPILE_CAP_PERCENT}% of Kova via C\'s, before rounding: '
               'its captured Clang `-O2` compile and link steps, replayed. The edit rebuilds the app translation unit '
               'and relinks; the earlier back end\'s C emission is not on its clock.',
               table(f'Workload,Cache,Kova / Kova via C CPU,Verdict (≤ {RELEASE_COMPILE_CAP_PERCENT}%)', budget)]
              if budget else []),
            *(['## Build scaling', 'Serial release CPU at 100k must not exceed either linear projection '
               '(10× 10k and 3⅓× 30k). This tests the generated series, not arbitrary source.',
               table('Cache,100k / 10k,100k / 30k,Verdict', linear)] if linear else []),
            *(['## Build failures', table('Workload,Lane or round,Reason', dict.fromkeys(failures))] if failures else []),
            *(['## Build change from previous receipt',
               table('Workload,Lane,Tier,Cache,K,CPU change,Group peak change,Max RSS change,Wall change', comparisons)]
              if comparisons else [])]
