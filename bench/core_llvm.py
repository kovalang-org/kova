#!/usr/bin/env python3
"""Measure core with L9 and LLVM, including a trace-free LLVM control, against C; with --macos, Kova release
against the LLVM control (and Zig for the front end) on macOS arm64, on the Mac KOVA_REMOTE_HOST names.
Use --scoreboard for paired release CPU across every scoreboard input on either host."""

import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess as sp
import sys
import tempfile

import bench
import build_cost
from common import ROOT, capture, chosen, pair, table, uptime, values
from dev_compiler import KOVA
import frontend_row
from kova_output import build_output_flags
import scoreboard_inputs as inputs
import targets


ROWS = tuple(f'{name}-main' for name in inputs.FROZEN_MAINS) + (frontend_row.ROW,)
RELEASE_LANES = ('native', 'llvm-o2-release')
MAC_LANES = (*RELEASE_LANES, 'zig')


def build_command(kova, source, *, oracle, release):
    make = [str(kova), '--internal-llvm' if oracle else 'build', *build_output_flags(kova)]
    if release:
        make.append('--release')
    return [*make, str(source)]


def core_binary(out, source, name, kova, *, oracle, release=False, extra_env=None):
    out.mkdir()
    env = dict(bench.ENV, XDG_CACHE_HOME=str(out / 'cache'), TMPDIR=str(out), **(extra_env or {}))
    ir = out / 'core.ll'
    if oracle:
        env['KOVA_INTERNAL_LLVM_IR'] = str(ir)
    make = build_command(kova, source, oracle=oracle, release=release)
    inputs.logged(make, out / 'build.log', cwd=out, env=env)
    info = dict(build=make, build_env=env, build_cwd=str(out))
    if oracle:
        # The printer emits a trace frame in each traced body, not in release bodies.
        with ir.open('rb') as body:
            traced = any(line.startswith(b'  %trace = ') for line in body)
        if traced == release:
            expected = 'no' if release else 'development'
            raise ValueError(f'{ir}: expected {expected} call tracing')
        info['ir_sha256'] = inputs.digest(ir)
    exe = out / name
    if sys.platform != 'darwin':
        inputs.require_static(exe)
    return inputs.binary(exe, **info)


def prepare(out, kova, selected):
    out.mkdir(parents=True)
    frozen = [key for key in selected if key != frontend_row.ROW]
    manifest = inputs.open_frozen(out, frozen, references=True) if frozen else None
    rows, packages = {}, {}
    for key in selected:
        name = key.removesuffix('-main')
        work = out / name
        work.mkdir()
        source = ROOT / 'bench' / name / 'kova'
        if key == frontend_row.ROW:
            rows[key] = dict(inputs.action(out, None, key), package=name)
            lanes = {lane: core_binary(work / lane, source, name, kova, oracle=oracle, release=True)
                     for lane, oracle in (('native', False), ('llvm-o2-release', True))}
            lanes['zig'] = inputs.zig_frontend(out, work, source.parent / 'zig')
            packages[name] = dict(lanes=lanes, changed=None, errors={}, excluded={})
            continue
        changed = inputs.require_frozen_source(manifest, key, inputs.file_hashes(source, '*.kova'))
        rows[key] = dict(inputs.action(out, manifest, key), package=name)
        lanes = {
            'llvm-o2-release': core_binary(work / 'llvm-o2-release', source, name, kova, oracle=True, release=True),
            'l9-dev': core_binary(work / 'l9-dev', source, name, kova, oracle=False),
            'llvm-o2': core_binary(work / 'llvm-o2', source, name, kova, oracle=True),
        }
        graph = manifest['graphs'][key]['clang']
        if graph['hash_return_address'] is not None:
            for binary in lanes.values():
                binary.update(seed=manifest['hash_entropy']['bytes'], entropy='getrandom8')
        errors = {}
        inputs.prepare_lanes(out, work, key, manifest, lanes, errors, errors, kova, ('clang', 'matched'))
        if errors:
            raise ValueError(errors)
        packages[name] = dict(lanes=lanes, changed=changed, errors={}, excluded={})
    bench.save(out / 'prepare.json', dict(rows=rows, packages=packages, launcher=inputs.build_launcher(out),
                                         compiler=inputs.compiler_info(kova), tools=inputs.tools(),
                                         frozen=inputs.provenance(out, manifest) if manifest else None,
                                         git=capture('git', '-C', ROOT, 'rev-parse', 'HEAD')))


def measure(out, reps):
    prep = bench.read(out / 'prepare.json')
    conf = dict(smoke=False, full=True, pair=False, reps=reps)
    result = {}
    report = ['# Core SSA runtime comparison']
    for key in prep['rows']:
        print(f'{key} before timing: {uptime()}', flush=True)
        bench.measure(out, key, conf, prep, 0)
        run = bench.read(out / 'runs' / key / 'result.json')
        if run['errors'] or run['excluded']:
            raise ValueError(run['errors'] or run['excluded'])
        row = result[key] = {}
        series = {lane: chosen(run, lane, reps) for lane in prep['packages'][prep['rows'][key]['package']]['lanes']}
        for lane, readings in series.items():
            samples = values(readings, 'cpu_us')
            if len(samples) != reps:
                raise ValueError(f'{key}/{lane}: missing timing samples')
            row[lane] = dict(cpu_ms=statistics.median(samples) / 1000, samples_us=samples,
                             spread=bench.spread(samples))
        if key == frontend_row.ROW:
            pairs = list(zip(series['native'], series['llvm-o2-release'], strict=True))
            ratios = {p: statistics.median(a['phase_ns'][p] / b['phase_ns'][p] for a, b in pairs)
                      for p in frontend_row.PHASES}
            row.update(samples=series, phase_wall_ratios=ratios, load=run['series'])
            report.extend([f'## {key}',
                           f'Load before timing: `{run["series"][0]["load_start"]}`',
                           table('Lane,CPU ms', [(inputs.lane_name(lane), f'{row[lane]["cpu_ms"]:.2f}') for lane in series]),
                           *frontend_row.phase_table({inputs.lane_name(lane): s for lane, s in series.items()}),
                           table('Comparison,Lex,Parse,Format,Whole loop',
                                 [('Native ÷ LLVM', *(f'{r:.3f}×' for r in ratios.values()))])])
            continue
        control = row['llvm-o2-release']['samples_us']
        row['release_cpu_ratios'] = {
            lane: statistics.median(a / b for a, b in zip(control, row[lane]['samples_us'], strict=True))
            for lane in ('matched', 'clang')
        }
        print(key, ' · '.join(f'{inputs.lane_name(lane)} {v["cpu_ms"]:.2f}ms'
                              for lane, v in row.items() if 'cpu_ms' in v), flush=True)
        print('  release CPU ratios:', ' · '.join(f'{inputs.lane_name(lane)} {ratio:.3f}'
                                                  for lane, ratio in row['release_cpu_ratios'].items()), flush=True)
        report.extend([f'## {key}', table('Lane,CPU ms',
                      [(inputs.lane_name(lane), f'{v["cpu_ms"]:.2f}') for lane, v in row.items() if 'cpu_ms' in v])])
    (out / 'REPORT.md').write_text('\n\n'.join(report) + '\n')
    bench.save(out / 'receipt.json', dict(preparation=prep, reps=reps, results=result))


def prepare_scoreboard(out, kova):
    if not kova.is_file():
        raise ValueError(f'{kova}: build Kova first or use --kova')
    jobs = list(inputs.packages())
    if not jobs:
        raise ValueError('no scoreboard programs')
    for _, name, keys in jobs:
        if not keys:
            raise ValueError(f'{name}: no scoreboard inputs')
    out.mkdir(parents=True)
    mac = sys.platform == 'darwin'
    manifest = inputs.open_frozen(out, inputs.oracle_rows(), references=False)
    launcher = None if mac else inputs.build_launcher(out)['exe']
    packages, actions, failures = {}, {}, {}
    for source, name, keys in jobs:
        work = out / 'packages' / name
        work.mkdir(parents=True)
        lanes = {}
        for lane in RELEASE_LANES:
            try:
                lanes[lane] = core_binary(work / lane, source, build_cost.manifest_name(source, name), kova,
                                          oracle=lane != 'native', release=True)
            except (OSError, ValueError, sp.SubprocessError) as e:
                failures.setdefault(name, {})[lane] = str(e)
                print(f'{name} ({lane} build): {e}', file=sys.stderr, flush=True)
        if name in failures:
            continue
        for key in keys:
            actions[key] = inputs.action(out, manifest, key)
        graph = actions[keys[0]]['graph']
        if not mac and graph in manifest['graphs'] and manifest['graphs'][graph]['clang']['hash_return_address'] is not None:
            for binary in lanes.values():
                binary.update(seed=manifest['hash_entropy']['bytes'], entropy='getrandom8')
        packages[name] = dict(lanes=lanes, keys=keys)
        print(f'{name}: built both lanes', file=sys.stderr, flush=True)
    plan = dict(packages=packages, actions=actions, launcher=launcher, build_failures=failures,
                git=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'), kova=inputs.digest(kova))
    bench.save(out / 'prepare.json', plan)


def sample_scoreboard(out, action, lane, binary, launcher, tag, timed):
    if launcher is None:
        return targets.runtime_sample(action, lane, Path(binary['exe']))
    return bench.sample(out, action, lane, binary, launcher, tag, timed, counted=False)


def scoreboard_row(out, action, lanes, launcher, index):
    """One checked warm-up per lane, then adjacent CPU pairs; reverse the second pair near parity."""
    samples = []
    order = pair(RELEASE_LANES, index)
    lane = 'input'
    try:
        out.mkdir(parents=True)
        inputs.warm_fixture(action)
        for lane in order:
            sample_scoreboard(out, action, lane, lanes[lane], launcher, 'check', False)
        ratios = []
        for rep in range(2):
            cpu = {}
            for lane in pair(order, rep):
                s = sample_scoreboard(out, action, lane, lanes[lane], launcher, str(rep), True)
                samples.append(dict(s, round=rep))
                cpu[lane] = s['cpu_us'] / (s['work'] if action.get('benchmark') == 'zoo_batch' else 1)
                if cpu[lane] <= 0:
                    raise ValueError('nonpositive CPU time per unit of work')
            ratios.append(cpu['native'] / cpu['llvm-o2-release'])
            if not .95 <= ratios[0] <= 1.05:
                break
        return dict(ratio=statistics.median(ratios), samples=samples)
    except (OSError, ValueError, sp.SubprocessError, ZeroDivisionError) as e:
        return dict(error=f'{lane}: {e}', samples=samples)


def measure_scoreboard(out):
    plan = bench.read(out / 'prepare.json')
    if plan['launcher'] is None:
        targets.build_launcher(out)
    results, programs = {}, {}
    data = dict(host=targets.host_info(), git=plan['git'], kova=plan['kova'], build_failures=plan['build_failures'],
                inputs=results, programs=programs, load_start=targets.load())
    for name, package in plan['packages'].items():
        keys = package['keys']
        for key in keys:
            row = scoreboard_row(out / 'runs' / key, plan['actions'][key], package['lanes'], plan['launcher'],
                                 len(results))
            results[key] = dict(row, program=name)
            status = row['error'] if 'error' in row else f'{row["ratio"]:.3f}×'
            print(f'{key}: {status}', file=sys.stderr, flush=True)
        if all('error' not in results[key] for key in keys):
            programs[name] = dict(inputs=len(keys), ratio=statistics.geometric_mean(results[k]['ratio'] for k in keys))
    data['load_end'] = targets.load()
    return data


def scoreboard_report(out, data):
    programs = data['programs']
    errors = [f'Excluded {row["program"]} (input {key}): {row["error"]}'
              for key, row in data['inputs'].items() if 'error' in row]
    lines = []
    if programs:
        ratios = {name: p['ratio'] for name, p in programs.items()}
        worst = max(ratios, key=ratios.get)
        count = sum(p['inputs'] for p in programs.values())
        lines.append(f'same graph through Clang -O2: geomean {statistics.geometric_mean(ratios.values()):.3f}× '
                     f'({len(programs)} programs, {count} inputs); worst {worst} {ratios[worst]:.2f}×')
        lines.append(table('Program,Inputs,Native ÷ LLVM CPU',
                           [(name, p['inputs'], f'{p["ratio"]:.3f}×') for name, p in programs.items()]))
    else:
        lines.append('same graph through Clang -O2: no geomean (no paired programs)')
    host = data['host']
    lines.append(f'{host["cpu"]} ({host["target"]}), checkout `{data["git"][:12]}`; '
                 f'1-minute load {data["load_start"][0]:.2f} → {data["load_end"][0]:.2f}.')
    for name, failures in data['build_failures'].items():
        lines.extend(f'Excluded {name} ({lane} build): {error}' for lane, error in failures.items())
    lines.extend(errors)
    text = '\n\n'.join(lines) + '\n'
    (out / 'REPORT.md').write_text(text)
    print(text, end='')
    return int(not programs or bool(errors))


def macos(out, at, reps, max_load, selected, *, scoreboard=False):
    """The rows on macOS through tools/remote_run.py, which builds a development kova at `at` there: the receipt and
    REPORT.md in `out`."""
    host = os.environ.get('KOVA_REMOTE_HOST')
    if not host:
        raise SystemExit('core_llvm: set KOVA_REMOTE_HOST to the Mac\'s ssh destination')
    at = capture('git', '-C', ROOT, 'rev-parse', '--verify', at + '^{commit}')
    out.mkdir(parents=True)
    command = ['python3', '-B', 'bench/core_llvm.py']
    command += ['_macos_scoreboard'] if scoreboard else ['_macos', str(reps), str(max_load), *selected]
    with tempfile.TemporaryFile(mode='w+', encoding='utf-8', dir=out) as receipt:
        code = sp.run([sys.executable, str(targets.REMOTE), '--host', 'macos', '--at', at, '--', *command],
                      cwd=ROOT, stdout=receipt).returncode
        if code:
            raise SystemExit(f'core_llvm: the run on {host} exited {code}; no receipt written')
        receipt.seek(0)
        try:
            data = json.load(receipt)
        except (json.JSONDecodeError, UnicodeDecodeError) as e:
            raise SystemExit(f'core_llvm: invalid receipt from {host}: {e}') from e
    data['git'] = at
    bench.save(out / 'receipt.json', data)
    if scoreboard:
        return scoreboard_report(out, data)
    (out / 'REPORT.md').write_text(macos_report(data))
    print((out / 'REPORT.md').read_text(), end='')


def measure_macos(reps, max_load, selected):
    """On the Mac, in the checkout remote_run made: build each row's lanes with its development kova, wait for the load
    to fall to `max_load`, time `reps` rotating rounds, and print the receipt."""
    work = Path(tempfile.mkdtemp(prefix='kova-core-llvm-'))
    try:
        targets.build_launcher(work)
        clang = sp.run(['clang', '--version'], capture_output=True, text=True).stdout.splitlines()[0]
        receipt = dict(host=targets.host_info(), clang=clang, kova=dict(sha256=inputs.digest(KOVA), build='development'),
                       reps=reps, rows={})
        rows = {}
        for key in selected:
            name = key.split('/')[0].removesuffix('-main')
            package = work / 'packages' / key.replace('/', '-')
            package.mkdir(parents=True)
            source = ROOT / 'bench' / name
            lanes = {'native': targets.build_kova(KOVA, source / 'kova', package / 'native', True),
                     'llvm-o2-release': Path(core_binary(package / 'llvm-o2-release', source / 'kova', name, KOVA,
                                                         oracle=True, release=True)['exe'])}
            if key == frontend_row.ROW:
                lanes['zig'] = Path(inputs.zig_frontend(work, package, source / 'zig')['exe'])
            rows[key] = targets.row_action(key, work), lanes
        hook = Path.home() / targets.QUIET_HOOK
        quiet = hook.is_file() and os.access(hook, os.X_OK)
        try:
            if quiet:
                receipt['quiet'] = dict(stop=targets.quiet_hook('stop', [str(hook), 'stop'], 'this host'))
            receipt['gate'] = targets.gate(max_load, targets.load, 'this host')
            for key, (action, lanes) in rows.items():
                receipt['rows'][key] = targets.measure_row(action, lanes, reps, False)
            receipt['load_end'] = targets.load()
        finally:
            if quiet:
                receipt['quiet']['start'] = targets.quiet_hook('start', [str(hook), 'start'], 'this host')
    finally:
        shutil.rmtree(work, ignore_errors=True)
    json.dump(receipt, sys.stdout, indent=1)
    print()


def macos_report(data):
    host = data['host']
    lines = ['# Core SSA through LLVM on macOS arm64',
             f'{host["cpu"]}, {host["os"]}; {data["clang"]}; {data["kova"]["build"]} kova at `{data["git"][:12]}`; {data["reps"]} '
             f'rotating rounds after one untimed run per lane. Load at the gate {data["gate"]["load"]}, at the end '
             f'{data["load_end"]}. Cycles and instructions are the process\'s own counters (`proc_pid_rusage`, as '
             '`/usr/bin/time -l`); ratios are of medians.']
    for key, result in data['rows'].items():
        series = {lane: s for lane in MAC_LANES if (s := chosen(result, lane, data['reps']))}
        lines.append(f'## {key}')
        if result['errors']:
            lines.append('Failed: ' + '; '.join(f'{lane}: {e}' for lane, e in result['errors'].items()))
        med = {lane: {m: statistics.median(values(s, m)) for m in ('cpu_us', 'cycles', 'instructions')}
               for lane, s in series.items()}
        lines.append(table('Lane,CPU ms,cycles min,cycles median,instructions median,cycles ÷ native', [
            (inputs.lane_name(lane), f'{med[lane]["cpu_us"] / 1000:.1f}', f'{min(values(s, "cycles")) / 1e9:.3f}B',
             f'{med[lane]["cycles"] / 1e9:.3f}B', f'{med[lane]["instructions"] / 1e9:.3f}B',
             f'{med[lane]["cycles"] / med["native"]["cycles"]:.3f}×' if 'native' in med else '—')
            for lane, s in series.items()]))
        if 'zig' in med:
            lines.append(table('Cycles ÷ Zig ReleaseFast,median,min', [
                (inputs.lane_name(lane), f'{med[lane]["cycles"] / med["zig"]["cycles"]:.3f}×',
                 f'{min(values(series[lane], "cycles")) / min(values(series["zig"], "cycles")):.3f}×')
                for lane in series if lane != 'zig']))
        lines.extend(frontend_row.phase_table({inputs.lane_name(lane): s for lane, s in series.items()}))
    return '\n\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='fresh output directory')
    parser.add_argument('--kova', type=Path, default=KOVA)
    parser.add_argument('--reps', type=int, help='rounds per row (default: 7); 1 times one row without a quiet slot')
    parser.add_argument('--scoreboard', action='store_true', help='compare release CPU over all scoreboard inputs')
    parser.add_argument('--only', nargs='+', choices=sorted({*ROWS, *targets.FULL_ROWS}), metavar='ROW',
                        help='select exact rows (any of the scoreboard\'s with --macos)')
    parser.add_argument('--hold-tests', action='store_true', help='also exclude test jobs in the quiet slot')
    parser.add_argument('--macos', action='store_true',
                        help='on macOS arm64 on the Mac KOVA_REMOTE_HOST names; --only defaults to the front end')
    parser.add_argument('--at', default='HEAD', help='with --macos: the commit whose development kova builds the lanes')
    parser.add_argument('--max-load', type=float, default=targets.MAX_LOAD,
                        help='with --macos: time once the 1-minute load is at most this')
    args = parser.parse_args()
    if args.scoreboard:
        if args.only is not None or args.reps is not None or args.hold_tests:
            parser.error('--scoreboard does not take --only, --reps or --hold-tests')
        out = args.out.resolve()
        if args.macos:
            return macos(out, args.at, None, None, (), scoreboard=True)
        if not bench.SHARED_HOST:
            parser.error(bench.TIMING_ONLY)
        script = [sys.executable, '-B', Path(__file__).resolve()]
        sp.run([bench.HEAVY, 'build', '--', *script, '_prepare_scoreboard', out, args.kova.resolve()], check=True)
        env = dict(os.environ, KOVA_BENCH_MODE='1')
        sp.run([bench.HEAVY, 'measure-quiet', '--', *script, '_measure_scoreboard', out], env=env, check=True)
        return scoreboard_report(out, bench.read(out / 'receipt.json'))
    if args.reps is None:
        args.reps = 7
    if args.reps < 1:
        parser.error('--reps must be positive')
    if args.macos:
        return macos(args.out.resolve(), args.at, args.reps, args.max_load, args.only or [frontend_row.ROW])
    if args.only and (other := [key for key in args.only if key not in ROWS]):
        parser.error(f'{", ".join(other)}: only with --macos')
    if not bench.SHARED_HOST:
        parser.error(bench.TIMING_ONLY)
    selected = [key for key in ROWS if args.only is None or key in args.only]
    if args.reps == 1 and (len(selected) != 1 or args.hold_tests):
        parser.error('--reps 1 requires one --only row and no --hold-tests')
    if any(key != frontend_row.ROW for key in selected):
        inputs.frozen_archive()  # the captured rows need it: refuse before building
    timing = ['measure' if args.reps == 1 else 'measure-quiet']
    if args.hold_tests:
        timing.append('--hold-tests')
    # Keep all builds outside the timing slot.
    out = args.out.resolve()
    script = [sys.executable, '-B', Path(__file__).resolve()]
    sp.run([bench.HEAVY, 'build', '--', *script, '_prepare', out, args.kova.resolve(), *selected], check=True)
    sp.run([bench.HEAVY, *timing, '--', *script, '_measure', out, str(args.reps)], check=True)


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # timed programs may crash: a core limit of 1 byte (0 still pipes to systemd-coredump)
    if sys.argv[1:2] == ['_prepare']:
        prepare(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:])
    elif sys.argv[1:2] == ['_measure']:
        measure(Path(sys.argv[2]), int(sys.argv[3]))
    elif sys.argv[1:2] == ['_macos']:
        measure_macos(int(sys.argv[2]), float(sys.argv[3]), sys.argv[4:])
    elif sys.argv[1:2] == ['_prepare_scoreboard']:
        prepare_scoreboard(Path(sys.argv[2]), Path(sys.argv[3]))
    elif sys.argv[1:2] == ['_measure_scoreboard']:
        out = Path(sys.argv[2])
        bench.save(out / 'receipt.json', measure_scoreboard(out))
    elif sys.argv[1:2] == ['_macos_scoreboard']:
        with tempfile.TemporaryDirectory(prefix='kova-scoreboard-') as scratch:
            out = Path(scratch) / 'run'
            prepare_scoreboard(out, KOVA)
            json.dump(measure_scoreboard(out), sys.stdout, indent=1)
            print()
    else:
        sys.exit(main())
