"""Render the public summary from the checked-in full measurement receipt."""

import gzip
import json
from statistics import median

import build_cost
from common import ROOT, chosen, ratio, table, values
from references import cpu_model
from scoreboard_inputs import STANDALONE_OUTPUTS, marked

BENCH = ROOT / 'bench'
LATEST = BENCH / 'results/latest.json.gz'


def read_receipt(path):
    with (gzip.open(path, 'rt') if path.suffix == '.gz' else path.open()) as f:
        return json.load(f)


def amount(value, unit):
    return '—' if value is None else f'{value / unit:,.2f}'


def comparisons(measures):
    return [ratio(measures['native'], measures[lane]) for lane in ('clang', 'go', 'rust')]


def render(data):
    if data.get('schema') != 3 or data.get('mode') != 'full':
        raise ValueError('the latest receipt must be a timed --full run')
    prep, conf = data['prepare'], data['config']
    rows, builds = data['results'], data['build_results']
    if (conf.get('build_only') or conf.get('runtime_only') or not rows or not builds or
            set(rows) != set(prep['rows']) or set(builds) != set(prep['build_rows'])):
        raise ValueError('the latest receipt must include both runtime and build costs')
    tools = prep['tools']
    runtime, memory, compilation = [], [], []
    lanes = ('native', 'clang', 'go', 'rust')
    show_c = any(key in STANDALONE_OUTPUTS for key in rows)
    runtime_lanes = (*lanes, 'c-handwritten') if show_c else lanes
    for key, result in rows.items():
        package = prep['packages'][prep['rows'][key]['package']]
        label = marked(f'`{key}`', package.get('source_changed'))
        samples = {lane: chosen(result, lane, conf['reps']) for lane in runtime_lanes}
        if not samples['native'] or result['errors'] or package['errors']:
            raise ValueError(f'{key}: incomplete runtime measurement')
        cpu, rss = ({lane: median(values(s, metric)) if s else None for lane, s in samples.items()}
                    for metric in ('cpu_us', 'max_rss_kib'))
        per_op = samples['native'][0].get('variable_work')
        cpu_text = f'{cpu["native"]:.4g} µs/op' if per_op else f'{amount(cpu["native"], 1000)} ms'
        c_ratio = (ratio(cpu['native'], cpu['c-handwritten']),) if show_c else ()
        runtime.append((label, cpu_text, *comparisons(cpu), *c_ratio))
        delta = f'{(rss["native"] - rss["clang"]) / 1024:+.2f}' if rss['clang'] is not None else '—'
        memory.append((label, amount(rss['native'], 1024), amount(rss['clang'], 1024), delta, *comparisons(rss)))
    for name, tiers in builds.items():
        row = prep['build_rows'][name]
        label = marked(f'`{name}`', row.get('source_changed'))
        for tier, widths in tiers.items():
            for width, rounds in widths.items():
                for cache in ('cold', 'edit'):
                    samples = {lane: build_cost.selected_samples(rounds, lane, cache, conf['build_reps'])
                               for lane in lanes}
                    cpu = {lane: build_cost.median_metric(s, 'cpu_us') for lane, s in samples.items()}
                    peak = build_cost.median_metric(samples['native'], 'peak_kib')
                    if cpu['native'] is None or peak is None or row['errors']:
                        raise ValueError(f'{name}: incomplete {tier} {cache} K={width} build measurement')
                    compilation.append((label, tier, cache, width, amount(cpu['native'], 1000),
                                        amount(peak, 1024), *comparisons(cpu)))
    return '\n\n'.join([
        '# Latest benchmark results',
        f'**Date:** {data["date"][:10]} · **Commit:** `{prep["git"]}` · **Host:** {cpu_model(tools)} '
        f'({tools["kernel"].split()[0]} {tools["kernel"].split()[1]}, {tools["kernel"].split()[-2]}).',
        '[Full measurement receipt](results/latest.json.gz) · [How to run](README.md)',
        f'Medians of {conf["reps"]} runtime and {conf["build_reps"]} build rounds. Ratios are '
        'Kova divided by the indicated lane; lower is better. A dash means no measurement. '
        'Rows marked “source changed since capture” compare the current Kova source with the captured C source.',
        '## Runtime CPU time',
        'CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.',
        table('Workload / input,Kova CPU,Clang -O2,Go,Rust' + (',Hand-written C (Clang -O2)' if show_c else ''),
              runtime),
        '## Build cost',
        'Cold builds start with an empty per-build cache. Edit builds rebuild after a one-line change. '
        'Clang replays the captured compile and link steps; it does not run a C emitter. '
        'Group peak includes charged page cache; K is the number of concurrent builds.',
        table('Workload,Tier,Cache,K,Kova CPU (ms),Kova group peak (MiB),CPU / Clang -O2,CPU / Go,CPU / Rust', compilation),
        '## Runtime peak memory',
        'Peak RSS is per run, not per operation.',
        table('Workload / input,Kova (MiB),Clang -O2 (MiB),Δ vs Clang (MiB),RSS / Clang -O2,RSS / Go,RSS / Rust', memory),
    ]) + '\n'
