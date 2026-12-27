#!/usr/bin/env python3
"""Paired code generation experiment on Linux x86-64. Run from a fixed source checkout.

    python3 bench/codegen.py OUT BASE_PREFIX NEW_PREFIX --apps DIR --fixtures DIR

DIR for --apps contains kmark, kjq and kvt packages. --fixtures holds progit.md,
{nvim,scrolling,dense_cells}.bin, events.ndjson, openapi.json and dickens.deflate.
Pass --llvm-self PREFIX for a generated LLVM compiler instead of the second native self,
or --new-profile PATH to change the profile used to generate only the second native self.
"""
import argparse
import ctypes
import hashlib
import os
from pathlib import Path
import shutil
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
import cread
sys.path.insert(0, str(ROOT / 'tools/gate'))
import verify_switch

PROGRAMS = {
    'self': ('self/dev', 'self/check'), 'kmark': ('kmark/progit',),
    'kvt': ('kvt/nvim', 'kvt/dense_cells', 'kvt/scrolling'),
    'kjq': ('kjq/group', 'kjq/select', 'kjq/regex'),
    'sort': ('sort-main',), 'raytrace': ('raytrace-main',),
    'index_loops': ('index_loops/bfs', 'index_loops/edit'), 'compression': ('compression/dickens',),
}
FIXTURES = {
    'dense_cells.bin': '4674fc616e795f8d7477c5f70a7999a09b574a4d532407fdc1cb6a2c5bb993c6',
    'dickens.deflate': '1d3dd4e7fe9a1b06d39d5dd893ed1df0de16325b48d18f2cfcbc1a8075770138',
    'events.ndjson': '472b030e957bccc9f322e1191f0e877636fb2cf22decce39bfd9ee30b89e080f',
    'nvim.bin': 'c171140e9fd08b9d2fb484c81c2aff8faf6113fc7e52f18e2423713b023d699e',
    'openapi.json': '1114dd55015af36db136e57fccb0fdf57d1969872ed419fd37200a7a0b3d3cb0',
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
    return dict(XDG_CACHE_HOME=str(source.parent / 'cache'), **cread.release_env(ROOT, 'linux-x86_64'),
                KOVA_CACHE='0', ZERO_AR_DATE='1')


def generated(producer, runtime, source, settings, profile=None):
    """Build identical compiler sources with each producer; bind both to the same runtime."""
    tree = sp.check_output(['git', 'ls-tree', 'HEAD', '--', *SOURCES, 'tools/bootstrap/layout.profile'], cwd=ROOT)
    profile_hash = inputs.digest(profile) if profile else ''  # Default profile is already in tree.
    key = hashlib.sha256(tree + inputs.digest(producer).encode() + repr(settings).encode()
                         + (runtime / 'snapshot/seal').read_bytes() + profile_hash.encode()).hexdigest()
    cache = producer.parents[2] / 'codegen-self'
    cache.mkdir(exist_ok=True)
    dest = cache / key
    if not dest.exists():
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            stage = Path(tmp) / 'bin'
            stage.mkdir()
            env = dict(bench.ENV, **compiler_env(source), **settings,
                       KOVA_INTERNAL_LAYOUT_PROFILE=str(profile or ROOT / 'tools/bootstrap/layout.profile'))
            inputs.logged([producer, 'build', '--release', '--no-cache', f'--out-dir={stage}', 'cmd/kova'],
                          source / 'self.log', cwd=source, env=env)
            assets = stage / 'kova-runtime'
            shutil.copytree(runtime, assets)
            snapshot = assets / 'snapshot'
            (snapshot / 'driver').unlink()
            verify_switch.bind_driver(stage / 'kova', assets)
            (snapshot / 'seal').write_text(verify_switch.seal(assets, snapshot, distribution=True))
            stage.rename(dest)
    return dest / 'kova'


def verify(fixtures):
    for name, expected in FIXTURES.items():
        inputs.verify(fixtures / name, expected)


def prepare(args):
    out, fixtures = args.out, args.fixtures
    os.sched_setaffinity(0, sorted(os.sched_getaffinity(0))[:4])
    verify(fixtures)
    out.mkdir(parents=True)
    sp.run(['git', 'diff', '--quiet', 'HEAD', '--', *SOURCES, 'tools/bootstrap/layout.profile'], cwd=ROOT, check=True)
    source = copy_package(ROOT, out / 'compiler')
    producers = {'before': measured(args.base / 'bin/kova'), 'after': measured(args.new / 'bin/kova')}
    runtime = args.base / 'bin/kova-runtime'
    apps = {name: copy_package(args.apps / name, out / name) for name in ('kmark', 'kjq', 'kvt')}
    scores = [*PROGRAMS['sort'], *PROGRAMS['raytrace'], *PROGRAMS['index_loops']]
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
        compare(key, [flag, '-f', args.apps / 'kjq/tools/filters' / (name + '.jq'), fixtures / 'events.ndjson'])
    raw = fixtures / 'dickens.deflate'
    compare('compression/dickens', ['decode-raw', 'fresh', '0', '8', products, raw], product=str(products / '0'),
            expected_product=hashlib.sha256(zlib.decompress(raw.read_bytes(), -15)).hexdigest())
    sources = {**{name: path / 'cmd' / name for name, path in apps.items()},
               **{name: src for src, name, _ in paired_runs.packages(out, scores)},
               'compression': ROOT / 'bench/compression/kova'}
    profile = None
    profile_hash = None
    if args.new_profile:
        profile = out / 'new.profile'
        shutil.copyfile(args.new_profile, profile)
        profile_hash = inputs.digest(profile)
        print(f'Candidate generated self profile SHA-256: {profile_hash}', flush=True)
    layouts = []
    for seed in range(1 if args.smoke else args.layouts):
        packages = {name: dict(lanes={}, errors={}, excluded={}) for name in PROGRAMS}
        for lane, producer in producers.items():
            oracle = bool(args.llvm_self and lane == 'after')
            settings = {'KOVA_INTERNAL_LAYOUT_SEED': str(seed)} if seed else {}
            compiler = (args.llvm_self / 'bin/kova' if oracle else
                        generated(producer, runtime, source, settings, profile if lane == 'after' else None))
            packages['self']['lanes'][lane] = inputs.binary(compiler)
            work = out / str(seed) / lane
            work.mkdir(parents=True)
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
                    product=str(products / name), per_lane=True)
    controls(out, layouts)
    bench.save(out / 'plan.json', dict(rows=rows, layouts=layouts, launcher=inputs.binary(launcher),
                                      fixtures=str(fixtures), hashes=FIXTURES, new_profile_sha256=profile_hash))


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
                shutil.copy2(source, dest)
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


def run(args):
    out = args.out
    prep = bench.read(out / 'plan.json')
    verify(Path(prep['fixtures']))
    if not args.smoke:
        disable_thp()
    bench.EVENTS = (*bench.EVENTS, 'cache-misses:u')
    for key, action in prep['rows'].items():
        part = action['package'] if action['package'] in ('self', 'cost') else 'apps'
        if args.step not in ('run', part):
            continue
        action['process_log'] = True
        for seed, packages in enumerate(prep['layouts']):
            if seed and part == 'cost':
                break
            if args.step == 'self' and seed != args.seed:
                continue
            here = out / str(seed)
            # Latin square: each of the three lanes leads once across three layouts.
            package = packages[action['package']]
            lanes = dict(bench.pair(list(package['lanes'].items()), seed))
            rotated = {action['package']: dict(package, lanes=lanes)}
            repeats = 6 if part == 'self' else 25 if key == 'kmark/progit' else 1
            conf = dict(full=False, pair=False, smoke=args.smoke, reps=args.reps * repeats)
            bench.measure(here, key, conf, dict(prep, packages=rotated), 0)
            result = bench.read(here / 'runs' / key / 'result.json')
            if result['errors'] or result['excluded']:
                raise SystemExit(f"{key}: {result['errors']} {result['excluded']}")
            if not args.smoke:
                page_usage(key, seed, result['samples'])


def summarize(out):
    prep = bench.read(out / 'plan.json')
    if prep.get('new_profile_sha256'):
        print(f"Candidate generated self profile SHA-256: {prep['new_profile_sha256']}")
    readings = {}
    for key in prep['rows']:
        count = 1 if key.startswith('cost/') else len(prep['layouts'])
        readings[key] = []
        outputs = set()
        for seed in range(count):
            result = bench.read(out / str(seed) / 'runs' / key / 'result.json')
            if len(result['samples']) != 3 * result['reps']:
                raise SystemExit(f'incomplete samples: layout {seed}, {key}')
            readings[key].append(result['samples'])
            if prep['rows'][key]['package'] == 'self':
                outputs.update((s['stdout_sha256'], s['stderr_sha256'], s['product_sha256']) for s in result['samples'])
        if len(outputs) > 1:
            raise SystemExit(f'output differs across layouts: {key}')
    report(readings, prep['layouts'][0])


def report(readings, packages):
    def geo(values):
        return [statistics.geometric_mean(v) for v in zip(*values, strict=True)]

    def ratios(key, samples):
        # The two identical controls bracket the comparison in the unrotated order.
        metrics = ('process_us' if key.startswith(('self/', 'cost/')) else 'cpu_us', 'cycles:u', 'instructions:u')
        groups = [[s for s in samples if s['lane'] == lane] for lane in ('before', 'change', 'shadow')]
        pairs = [[b[m] / (a[m] * c[m]) ** .5 for m in metrics] + [c[m] / a[m] for m in metrics[:2]]
                 for a, b, c in zip(*groups, strict=True)]
        return list(map(statistics.median, zip(*pairs)))

    def show(name, values, placements, size=None):
        bands, signs = [], []
        for i in (0, 1):
            delta = 100 * (values[i] - 1)
            shifts = [100 * (p[i] - 1) for p in placements]
            noise = 100 * (max(max(p[3 + i], 1 / p[3 + i]) for p in placements) - 1)
            # How far could this result move back toward zero on the least favourable layout?
            movement = max(shifts) - delta if delta < 0 else delta - min(shifts)
            floor = noise + max(movement, 0)
            bands.append(f'{delta:+7.2f} [{min(shifts):+6.2f},{max(shifts):+6.2f}] ±{noise:5.2f} {floor:6.2f}')
            signs.append(1 if delta > floor else -1 if delta < -floor else 0)
        verdict = 'clear gain' if signs == [-1, -1] else 'clear loss' if signs == [1, 1] else 'no result'
        print(f'{name:30} {bands[0]} {bands[1]} {100 * (values[2] - 1):+8.2f}',
              '        ' if size is None else f'{100 * (size - 1):+8.2f}', verdict)

    print('change / controls, %              CPU [layout range] ±A/A  floor      cycles [layout range] ±A/A  floor   instr    bytes')
    by_seed = {k: [ratios(k, s) for s in samples] for k, samples in readings.items()}
    rows = {k: list(map(statistics.median, zip(*v))) for k, v in by_seed.items()}
    votes, bands = [], []
    for program, keys in PROGRAMS.items():
        lanes = packages[program]['lanes']
        vote = geo([rows[k] for k in keys])
        placements = [geo(group) for group in zip(*(by_seed[k] for k in keys), strict=True)]
        show(program, vote, placements, lanes['change']['bytes'] / lanes['before']['bytes'])
        votes.append(vote)
        bands.append(placements)
        if len(keys) > 1:
            for key in keys:
                show('  ' + key, rows[key], by_seed[key])
    show('equal programs', geo(votes), [geo(group) for group in zip(*bands, strict=True)])
    for key in rows:
        if key.startswith('cost/'):
            show(key, rows[key], by_seed[key])
    worst = max((k for k in rows if not k.startswith('cost/')), key=lambda k: rows[k][0])
    show('worst CPU: ' + worst, rows[worst], by_seed[worst])
    if votes[0][0] > 1:
        print('Self slower: do not accept without resolving this.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('out', 'base', 'new'):
        parser.add_argument(name, type=lambda p: Path(p).resolve())
    for name in ('apps', 'fixtures'):
        parser.add_argument('--' + name, type=lambda p: Path(p).resolve(), required=True)
    alternative = parser.add_mutually_exclusive_group()
    for name in ('llvm-self', 'new-profile'):
        alternative.add_argument('--' + name, type=lambda p: Path(p).resolve())
    parser.add_argument('--smoke', action='store_true')
    parser.add_argument('--reps', type=int, default=1)
    parser.add_argument('--layouts', type=int, default=3)
    parser.add_argument('--step', choices=['prepare', 'run', 'self', 'apps', 'cost', 'report'])
    parser.add_argument('--seed', type=int)
    args = parser.parse_args()
    if min(args.reps, args.layouts) < 1:
        parser.error('positive layout and repetition counts required')
    if args.step == 'self' and args.seed not in range(args.layouts):
        parser.error('self step requires --seed in range')
    if args.step == 'prepare':
        prepare(args)
    elif args.step == 'report':
        summarize(args.out)
    elif args.step:
        run(args)
        if args.step == 'run' and not args.smoke:
            summarize(args.out)
    else:
        def dispatch(step, token='measure', *extra):
            command = [sys.executable, *sys.argv, '--step', step, *extra]
            if token.startswith('measure'):
                command = ['setarch', '-R', *command]
            if bench.SHARED_HOST:
                print(step, *extra, f': heavy.sh {token}', flush=True)
                command = [bench.HEAVY, token, '--', *command]
            sp.run(command, check=True)

        dispatch('prepare', 'build' if args.llvm_self else 'candidate')
        if args.smoke:
            dispatch('run', 'test')
        else:
            for seed in range(args.layouts):
                dispatch('self', 'measure', '--seed', str(seed))
            dispatch('apps')
            if not args.llvm_self:
                dispatch('cost')
            summarize(args.out)
