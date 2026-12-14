#!/usr/bin/env python3
"""Measure core with L9 and LLVM, including a trace-free LLVM control, against C."""

import argparse
from pathlib import Path
import statistics
import subprocess as sp
import sys

import bench
from common import ROOT, capture, chosen, table, uptime, values
import frontend_row
from kova_output import build_output_flags
import scoreboard_inputs as inputs


ROWS = tuple(f'{name}-main' for name in inputs.FROZEN_MAINS) + (frontend_row.ROW,)


def core_binary(out, source, name, kova, *, oracle, release=False):
    out.mkdir()
    env = dict(bench.ENV, XDG_CACHE_HOME=str(out / 'cache'))
    ir = out / 'core.ll'
    if oracle:
        env['KOVA_INTERNAL_LLVM_IR'] = str(ir)
    make = [str(kova), '--internal-llvm' if oracle else 'build', *build_output_flags(kova)]
    if release:
        make.append('--release')
    make.append(str(source))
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='fresh output directory')
    parser.add_argument('--kova', type=Path, default=ROOT / 'zig-out/bin/kova')
    parser.add_argument('--reps', type=int, default=7, help='rounds per row; 1 times one row without a quiet slot')
    parser.add_argument('--only', nargs='+', choices=ROWS, help='select exact rows')
    parser.add_argument('--hold-tests', action='store_true', help='also exclude test jobs in the quiet slot')
    args = parser.parse_args()
    if not bench.SHARED_HOST:
        parser.error(bench.TIMING_ONLY)
    if args.reps < 1:
        parser.error('--reps must be positive')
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
    else:
        main()
