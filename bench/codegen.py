#!/usr/bin/env python3
"""Paired code generation experiment on Linux x86-64. Run from a fixed source checkout.

    python3 bench/codegen.py OUT BASE_PREFIX NEW_PREFIX --inputs DIR

Prepare DIR with python3 bench/codegen_inputs.py DIR.
Pass --llvm-self PREFIX for a generated LLVM compiler instead of the second native self,
or --new-profile PATH to change the profile used to generate only the second native self.
"""
import argparse
import ctypes
import hashlib
import math
import os
from pathlib import Path
import re
import shutil
import signal
import statistics
import subprocess as sp
import sys
import tempfile
import zlib

import bench
import core_llvm
import paired_runs
from common import ROOT, measured
import scoreboard_inputs as inputs
from executable import copy_executable
import cread
sys.path.insert(0, str(ROOT / 'tools/gate'))
import verify_switch

PROGRAMS = {
    'self': ('self/dev', 'self/check'), 'kmark': ('kmark/progit',),
    'kvt': ('kvt/cursor_motion', 'kvt/dense_cells', 'kvt/scrolling'),
    'kjq': ('kjq/group', 'kjq/select', 'kjq/regex'),
    'sort': ('sort-main',), 'raytrace': ('raytrace-main',),
    'shortest_paths': tuple(inputs.STANDALONE_PACKAGES['shortest_paths']),
    'alignment': tuple(inputs.STANDALONE_PACKAGES['alignment']),
    'index_loops': ('index_loops/bfs', 'index_loops/edit'), 'compression': ('compression/dickens',),
}
APPS = {  # v0.2.0
    'kjq': 'b1b6c7a372fe1db983377f1563d92520aab245d1',
    'kmark': '105db2ba554359de6d6745a85f469433123b7209',
    'kvt': '1977ec4358d210a1f0241211a3a98cef202bb196',
}
FIXTURES = {
    'cursor_motion.bin': '3a5bc3b9b1759b338fa1dd9b9ee98787d1ce5fae4d62a688fb21d2d16f3b7fc3',
    'dense_cells.bin': '4674fc616e795f8d7477c5f70a7999a09b574a4d532407fdc1cb6a2c5bb993c6',
    'dickens.deflate': 'f498ac2b4e766ae55182a51640b3f7dd83729e3b024b18b0db78c0ea200cab2d',
    'group.jq': 'e58dab5a74e80453428bf6035a04c632e6b48b798d7278b43ec873fc69900bb2',
    'regex.jq': '746e8cfb710ee28d05be755801285862e277af014ff165c63fd2471118315b9a',
    'select.jq': 'b2fd80b5fb7b189bb4529d146b0438c717c200e456b808d465c202e724e22450',
    'events.ndjson': '472b030e957bccc9f322e1191f0e877636fb2cf22decce39bfd9ee30b89e080f',
    'progit.md': '8dc1cbfdefa64a971da544cad03b510a507673faa0b12792fcad95057fd12635',
    'scrolling.bin': '7a7b91354ec35d8ce85967ff85b92c109dbd13277f0cd826e6f6d0c5db6bcfe7',
}
SOURCES = ('src', 'cmd', 'kova.toml', 'c.h')


def copy_package(src, dst):
    dst.mkdir(parents=True)
    for name in SOURCES:
        source = src / name
        if source.is_dir():
            shutil.copytree(source, dst / name)
        elif source.is_file():
            shutil.copyfile(source, dst / name)
    return dst


def compiler_env(source):
    return dict(XDG_CACHE_HOME=str(source.parent / 'cache'), **cread.release_env(source.parent, 'linux-x86_64'),
                KOVA_CACHE='0', ZERO_AR_DATE='1')


def bind(compiler, runtime):
    assets = compiler.with_name('kova-runtime')
    shutil.copytree(runtime, assets)
    snapshot = assets / 'snapshot'
    (snapshot / 'driver').unlink()
    verify_switch.bind_driver(compiler, assets)
    (snapshot / 'seal').write_text(verify_switch.seal(assets, snapshot, distribution=True))


def generated(work, producer, runtime, source, settings, profile):
    """Always build the copied sources with the producer's own installation."""
    log = work / 'self.log'
    env = dict(bench.ENV, **compiler_env(source), **settings, KOVA_INTERNAL_LAYOUT_PROFILE=str(profile))
    inputs.logged([producer, 'build', '--release', '--no-cache', f'--out-dir={work}', 'cmd/kova'],
                  log, cwd=source, env=env)
    match = re.search(r'^note: layout profile: (\d+) of (\d+) functions', log.read_text(), re.M)
    if not match or not 0 < int(match[1]) <= int(match[2]):
        raise ValueError(f'{profile}: profile unreadable or no functions matched; see {log}')
    compiler = work / 'kova'
    bind(compiler, runtime)
    return inputs.binary(compiler, profile=f'{match[1]}/{match[2]}')


def verify(fixtures):
    for name, expected in FIXTURES.items():
        inputs.verify(fixtures / name, expected)


def prepare(args):
    out, fixtures = args.out, args.out / 'fixtures'
    out.mkdir(parents=True)
    fixtures.mkdir()
    for name in FIXTURES:
        shutil.copyfile(args.inputs / 'fixtures' / name, fixtures / name)
    verify(fixtures)
    source = copy_package(ROOT, out / 'compiler')
    vendor = Path('vendor/cread/linux-x86_64')
    shutil.copytree(ROOT / vendor, out / vendor)
    producers = {'before': measured(args.base / 'bin/kova'), 'after': measured(args.new / 'bin/kova')}
    runtime = args.base / 'bin/kova-runtime'
    apps = {}
    for name, rev in APPS.items():
        # Export only the pinned tree, never the (possibly dirty) checkout.
        apps[name] = out / name
        apps[name].mkdir()
        archive = sp.check_output(['git', 'archive', rev, 'src', 'cmd', 'kova.toml'], cwd=args.inputs / 'apps' / name)
        sp.run(['tar', '-xf', '-'], cwd=apps[name], input=archive, check=True)
    scores = [key for _, name, _ in inputs.packages() for key in PROGRAMS.get(name, ())]
    actions, launcher = paired_runs.plan_actions(out, scores)
    rows = {key: dict(package=name, **actions.get(key, {}).get('action', {}))
            for name, keys in PROGRAMS.items() for key in keys}
    products = out / 'products'
    products.mkdir()

    def compare(key, argv, **extra):
        rows[key].update(kind='compare', argv=list(map(str, argv)), **extra)

    build = ['build', '--no-cache', f'--out-dir={products}']
    compare('self/dev', [*build, 'cmd/kova'], cwd=str(source), env=compiler_env(source), product=str(products / 'kova'))
    compare('self/check', ['check', '.'], cwd=str(source), env=compiler_env(source))
    compare('kmark/progit', [fixtures / 'progit.md'])
    for key in PROGRAMS['kvt']:
        compare(key, ['80', '24', fixtures / (key.split('/')[1] + '.bin'), '-s'])
    for key in PROGRAMS['kjq']:
        name = key.split('/')[1]
        flag = '-s' if name == 'group' else '-r'
        compare(key, [flag, '-f', fixtures / (name + '.jq'), fixtures / 'events.ndjson'])
    raw = fixtures / 'dickens.deflate'
    compare('compression/dickens', ['decode-raw', 'fresh', '0', '8', products, raw], product=str(products / '0'),
            expected_product=hashlib.sha256(zlib.decompress(raw.read_bytes(), -15)).hexdigest())
    sources = {**{name: path / 'cmd' / name for name, path in apps.items()},
               **{name: src for src, name, _ in paired_runs.packages(out, scores)},
               'compression': ROOT / 'bench/compression/kova'}
    default = out / 'layout.profile'
    shutil.copyfile(ROOT / 'tools/bootstrap/layout.profile', default)
    profile = default
    profile_hash = None
    if args.new_profile:
        profile = out / 'new.profile'
        shutil.copyfile(args.new_profile, profile)
        profile_hash = inputs.digest(profile)
        print(f'Candidate generated self profile SHA-256: {profile_hash}', flush=True)
    layouts = []
    for seed in range(1 if args.smoke else args.layouts):
        packages = {name: dict(lanes={}, errors={}, excluded={}) for name in PROGRAMS
                    if name != 'self' or seed < SELF_LAYOUTS}
        for lane, producer in producers.items():
            oracle = bool(args.llvm_self and lane == 'after')
            settings = {'KOVA_INTERNAL_LAYOUT_SEED': str(seed)} if seed else {}
            work = out / str(seed) / lane
            work.mkdir(parents=True)
            selected = profile if lane == 'after' else default
            if 'self' in packages:
                packages['self']['lanes'][lane] = (inputs.binary(args.llvm_self / 'bin/kova') if oracle else
                                                   generated(work, producer, runtime, source, settings, selected))
            for name, src in sources.items():
                binary = core_llvm.core_binary(work / name, src, name, producer, oracle=oracle,
                                               release=True, extra_env=settings)
                packages[name]['lanes'][lane] = binary
        layouts.append(packages)
    if not args.llvm_self:
        layouts[0]['cost'] = dict(lanes={lane: inputs.binary(p) for lane, p in producers.items()}, errors={}, excluded={})
        for name, src in [('kova', source), ('kmark', apps['kmark'])]:
            key = 'cost/' + name
            rows[key] = dict(package='cost')
            compare(key, [*build, '--release', 'cmd/' + name], cwd=str(src), env=compiler_env(source),
                    product=str(products / name), keep_product=True)
    controls(out, layouts)
    bench.save(out / 'plan.json', dict(rows=rows, layouts=layouts, launcher=inputs.binary(launcher),
                                      fixtures=str(fixtures), hashes=FIXTURES, apps=APPS, reps=args.reps,
                                      new_profile_sha256=profile_hash))


def controls(out, layouts):
    # Different inodes and equal-length paths. Keep the runtime beside each driver.
    for seed, programs in enumerate(layouts):
        for name, package in programs.items():
            lanes = package['lanes']
            lanes['change'] = lanes.pop('after')
            lanes['shadow'] = lanes['before']
            for label, item in lanes.items():
                source = Path(item['exe'])
                dest = out / str(seed) / 'run' / label / name / source.name
                dest.parent.mkdir(parents=True)
                copy_executable(source, dest)
                if name in ('self', 'cost'):
                    shutil.copytree(source.with_name('kova-runtime'), dest.with_name('kova-runtime'))
                lanes[label] = dict(item, exe=str(dest), bytes=dest.stat().st_size)


def disable_thp():
    # Inherited across fork and exec. Only this Linux measurement subprocess
    # and its descendants, not preparation, normal scoreboard runs or the host.
    pr_set_thp_disable = 41
    if ctypes.CDLL(None, use_errno=True).prctl(pr_set_thp_disable, 1, 0, 0, 0):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    print('Transparent huge pages disabled for this timing process and descendants.', flush=True)


def page_usage(key, seed, samples):
    def span(lane, metric, scale=1):
        values = [s[metric] / scale for s in samples if s['lane'] == lane]
        return f'{min(values):g}..{max(values):g}'

    print(f'{key} layout {seed}, tree min..max minor/major faults and system ms:', flush=True)
    for lane in ('before', 'change', 'shadow'):
        print(f"  {lane} {span(lane, 'minflt')}/{span(lane, 'majflt')} {span(lane, 'sys_us', 1000)}", flush=True)


LANES = ('before', 'change', 'shadow')
# The compiler runs far more code than a program, so placement averages out inside it;
# each further layout is two more compilers to generate.
SELF_LAYOUTS = 3


def layout_count(key, layouts):
    return 1 if key.startswith('cost/') else min(layouts, SELF_LAYOUTS) if key.startswith('self/') else layouts


def batches(key):
    # Split dev at the half rotation; check fits all six triples in a single job.
    # Programs take three jobs per layout, `apps` as a whole: one triple of a row can be 15% out.
    if key.startswith('cost'):
        return 1, 1
    return {'self/dev': (2, 3), 'self/check': (1, 6), 'kmark/progit': (3, 25)}.get(key, (3, 1))


def validate(key, result, series, reps, smoke=False):
    samples = list(result['checks'].values()) if smoke else result['samples']
    expected = [(i, j, lane) for i in range(series) for j in range(reps) for lane in LANES]
    actual = [(s.get('series', 0), s.get('round', 0), s['lane']) for s in samples]
    if result['errors'] or result['excluded'] or sorted(actual) != sorted(expected):
        raise ValueError(f"{key}: incomplete or failed lanes: {result['errors']} {result['excluded']}")
    return sorted(samples, key=lambda s: (s.get('series', 0), s.get('round', 0)))


def check_outputs(key, samples):
    # Different producers need not emit the same release binary. The two copies must.
    groups = (('before', 'shadow'), ('change',)) if key.startswith('cost/') else (LANES,)
    for group in groups:
        outputs = {(s['stdout_sha256'], s['stderr_sha256'], s['product_sha256'])
                   for s in samples if s['lane'] in group}
        if len(outputs) != 1:
            raise ValueError(f'{key}: output differs across lanes, rounds or layouts')


def run(args):
    out = args.out
    prep = bench.read(out / 'plan.json')
    if not args.smoke:
        disable_thp()
        if not bench.SHARED_HOST:
            os.sched_setaffinity(0, {bench.timing_cpu()})
    bench.EVENTS = (*bench.EVENTS, 'cache-misses:u')
    if args.step == 'apps' or args.smoke:
        verify(Path(prep['fixtures']))
    seed = args.seed
    here = out / str(seed)
    for key, action in prep['rows'].items():
        part = {'self': key, 'cost': 'cost'}.get(action['package'], 'apps')
        if not args.smoke and part != args.step:
            continue
        action['process_log'] = True
        package = prep['layouts'][seed][action['package']]
        lanes = dict(bench.pair(list(package['lanes'].items()), seed))
        rotated = {action['package']: dict(package, lanes=lanes)}
        reps = 1 if args.smoke else batches(key)[1]
        conf = dict(full=False, pair=False, smoke=args.smoke, reps=reps, counterbalance=True)
        bench.measure(here, key, conf, dict(prep, packages=rotated), args.series)
        result = bench.read(here / 'runs' / key / 'result.json')
        samples = validate(key, result, args.series + 1, reps, args.smoke)
        if action['kind'] == 'compare':
            check_outputs(key, samples)
        if not args.smoke:
            page_usage(key, seed, samples[-3 * reps:])


def check_products(out, readings):
    """Run both release products outside the timed jobs, not just their producers."""
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        work = Path(tmp)
        for name in ('kova', 'kmark'):
            product = out / 'products' / (name + '.candidate')
            candidate = next(s for s in readings['cost/' + name][0] if s['lane'] == 'change')
            inputs.verify(product, candidate['product_sha256'])
        driver = work / 'kova'
        copy_executable(out / 'products/kova.candidate', driver)
        bind(driver, out / '0/run/change/cost/kova-runtime')
        inputs.logged([driver, 'build', '--release', '--no-cache', f'--out-dir={work}', 'cmd/kmark'],
                      out / 'product.log', cwd=out / 'kmark', env=bench.ENV)
        expected = readings['kmark/progit'][0][0]['stdout_sha256']
        for program in (out / 'products/kmark.candidate', work / 'kmark'):
            result = inputs.session([program, out / 'fixtures/progit.md'], env=bench.ENV,
                                    stdout=sp.PIPE, stderr=sp.PIPE, timeout=60)
            if result.returncode or result.stderr or hashlib.sha256(result.stdout).hexdigest() != expected:
                raise ValueError(f'{program}: candidate product failed Pro Git')


def summarize(out, smoke=False):
    prep = bench.read(out / 'plan.json')
    if prep.get('new_profile_sha256'):
        print(f"Candidate generated self profile SHA-256: {prep['new_profile_sha256']}")
    for seed, layout in enumerate(prep['layouts'][:SELF_LAYOUTS]):
        lanes = layout['self']['lanes']
        print(f"Layout {seed} profile matched/total: base {lanes['before']['profile']}, "
              f"candidate {lanes['change'].get('profile', 'n/a')}")
    readings = {}
    for key, action in prep['rows'].items():
        count = layout_count(key, len(prep['layouts']))
        readings[key] = []
        jobs, reps = batches(key)
        for seed in range(count):
            result = bench.read(out / str(seed) / 'runs' / key / 'result.json')
            samples = validate(key, result, 1 if smoke else jobs * prep['reps'], 1 if smoke else reps, smoke)
            readings[key].append(samples)
        if action['kind'] == 'compare':
            check_outputs(key, [s for layout in readings[key] for s in layout])
    if 'cost/kova' in readings:
        check_products(out, readings)
    if not smoke:
        report(readings, prep['layouts'][0])


def interval(ratios, controls):
    """Central sign-test order statistics, widened to cover typical A/A disagreement.

    At six independent fair signs the chance of all six agreeing is 2/64.
    Placements and neighbouring rounds need not be independent: this is a
    screening envelope, not a confidence level for the experiment.
    """
    n = len(ratios)
    # Drop an extreme only while each tail still carries at most 2.5%.
    tail = rank = 0
    while 40 * (tail + math.comb(n, rank)) <= 2 ** n:
        tail += math.comb(n, rank)
        rank += 1
    if not rank:
        return None
    ordered = sorted(ratios)
    center = statistics.median(ordered)
    noise = statistics.median(max(c, 1 / c) for c in controls)
    return min(ordered[rank - 1], center / noise), max(ordered[-rank], center * noise)


def placement(key, samples):
    metrics = ('process_us' if key.startswith(('self/', 'cost/')) else 'cpu_us', 'cycles:u', 'instructions:u')
    groups = [[s for s in samples if s['lane'] == lane] for lane in LANES]
    triples = list(zip(*groups, strict=True))
    point, bounds = [], []
    for metric in metrics:
        ratios = [b[metric] / (a[metric] * c[metric]) ** .5 for a, b, c in triples]
        point.append(statistics.median(ratios))
        if metric != 'instructions:u':
            bounds.append(interval(ratios, [c[metric] / a[metric] for a, _, c in triples]))
    return point, bounds


def geo(values):
    return [statistics.geometric_mean(v) for v in zip(*values, strict=True)]


def report(readings, packages):
    rows, layouts, limits = {}, {}, {}
    for key, samples in readings.items():
        points, bounds = zip(*(placement(key, s) for s in samples))
        layouts[key] = points
        # The mean over placements; the shipped one has a column of its own.
        rows[key] = geo(points)
        # Carry the whole envelope through aggregation, not signed control errors.
        if all(all(pair) for pair in bounds):
            limits[key] = [v for axis in zip(*bounds) for v in (min(a for a, _ in axis), max(b for _, b in axis))]

    def describe(keys):
        point = geo([rows[k] for k in keys])
        positions = [geo(group) for group in zip(*(layouts[k] for k in keys), strict=True)]
        band = geo([limits[k] for k in keys]) if all(k in limits for k in keys) else None
        return point, positions, band

    def show(name, point, positions, band, size=None):
        def pct(x):
            return f'{100 * (x - 1):+7.2f}'

        fields = []
        for i in (0, 1):
            values = [position[i] for position in positions]
            span = f'{pct(band[2*i])}..{pct(band[2*i+1])}' if band else '       —        '
            fields.append(f'{pct(point[i])} [{pct(min(values))},{pct(max(values))}] {span}')
        verdict = ''
        if band:
            if max(band[1::2]) < 1:
                verdict = 'clear gain'
            elif min(band[::2]) > 1:
                verdict = 'clear loss'
        print(f'{name:30}', pct(positions[0][1]), *fields, pct(point[2]), pct(size) if size else '       ', verdict)

    print('Compiler rows: driver CPU time; whole-tree counters. No verdict without six triples per layout and input.')
    print('change / controls, %          shipped  mean of layouts\n'
          '                               cycles     CPU [layout range] paired envelope        '
          'cycles [layout range] paired envelope     instr   bytes')
    votes = {}
    for program, keys in PROGRAMS.items():
        lanes = packages[program]['lanes']
        votes[program] = describe(keys)
        show(program, *votes[program], lanes['change']['bytes'] / lanes['before']['bytes'])
        if len(keys) > 1:
            for key in keys:
                show('  ' + key, *describe([key]))
    points, positions, bands = zip(*votes.values())
    show('equal programs', geo(points), [geo(group) for group in zip(*positions)],  # the layouts every program has
         geo(bands) if all(bands) else None)
    for key in rows:
        if key.startswith('cost/'):
            show(key, *describe([key]))
    worst = max((k for k in rows if not k.startswith('cost/')), key=lambda k: rows[k][0])
    show('worst CPU: ' + worst, *describe([worst]))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('out', 'base', 'new'):
        parser.add_argument(name, type=lambda p: Path(p).resolve())
    parser.add_argument('--inputs', type=lambda p: Path(p).resolve(), required=True)
    alternative = parser.add_mutually_exclusive_group()
    for name in ('llvm-self', 'new-profile'):
        alternative.add_argument('--' + name, type=lambda p: Path(p).resolve())
    parser.add_argument('--smoke', action='store_true')
    parser.add_argument('--reps', type=int, default=1)
    parser.add_argument('--layouts', type=int, default=8)
    parser.add_argument('--step', choices=['prepare', *PROGRAMS['self'], 'apps', 'cost', 'report', 'smoke'])
    parser.add_argument('--seed', type=int, default=0)
    parser.add_argument('--series', type=int, default=0)
    args = parser.parse_args()
    if min(args.reps, args.layouts) < 1:
        parser.error('positive layout and repetition counts required')
    if args.step:
        if args.step in ('prepare', 'report'):
            os.sched_setaffinity(0, sorted(os.sched_getaffinity(0))[:4])

        def stop(sig, frame):
            raise SystemExit(128 + sig)

        for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM, signal.SIGALRM):
            signal.signal(sig, stop)
        if args.step == 'prepare':
            prepare(args)
        elif args.step == 'report':
            summarize(args.out, args.smoke)
        else:
            if not args.smoke and bench.SHARED_HOST:
                signal.alarm(175)  # Leave time to kill the session before three minutes.
            run(args)
    else:
        def dispatch(step, token='measure', seed=0, series=0):
            command = [*bench.queued(token)]
            if token == 'measure':
                command += ['setarch', '-R']
            print(step, seed, series, flush=True)
            code = bench.wait_for([*command, sys.executable, *sys.argv, '--step', step,
                                   '--seed', str(seed), '--series', str(series)])
            if code:
                raise SystemExit(code)

        dispatch('prepare', 'build' if args.llvm_self else 'candidate')
        if args.smoke:
            dispatch('smoke', 'test')
        else:
            for seed in range(args.layouts):
                for step in (*PROGRAMS['self'], 'apps'):
                    if step != 'apps' and seed >= SELF_LAYOUTS:
                        continue
                    for series in range(args.reps * batches(step)[0]):
                        dispatch(step, 'measure', seed, series)
            if not args.llvm_self:
                for series in range(args.reps):
                    dispatch('cost', 'measure', 0, series)
        dispatch('report', 'candidate')
