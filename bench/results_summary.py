"""Render the public summary from the checked-in full measurement receipt."""

import gzip
import json
import re
from statistics import median

import build_cost
from common import ROOT, chosen, ratio, table, values
from references import cpu_model
from scoreboard_inputs import STANDALONE_OUTPUTS, rounds_note

BENCH = ROOT / 'bench'
LATEST = BENCH / 'results/latest.json.gz'
# require_frozen_source's label for a Kova source accepted with edits since the frozen capture.
EDITED = re.compile(r'source changed since capture: [^()]+ \((.+)\)')


def read_receipt(path):
    with (gzip.open(path, 'rt') if path.suffix == '.gz' else path.open()) as f:
        return json.load(f)


def amount(value, unit):
    return '—' if value is None else f'{value / unit:,.2f}'


def comparisons(measures):
    return [ratio(measures['native'], measures[lane]) for lane in ('clang', 'go', 'rust')]


def edit_reason(label):
    match = EDITED.fullmatch(label)
    if not match:
        raise ValueError(f'unreadable source change label: {label}')
    return match[1]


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
    edits = {}

    def label(name, workload, changed, via_c):
        # An edit matters only where a Kova via C figure, built from the captured source, is shown.
        if not changed or via_c is None:
            return f'`{name}`'
        edits[workload] = edit_reason(changed)
        return f'`{name}` †'

    show_c = any(key in STANDALONE_OUTPUTS for key in rows)
    runtime_lanes = (*lanes, 'c-handwritten') if show_c else lanes
    for key, result in rows.items():
        workload = prep['rows'][key]['package']
        package = prep['packages'][workload]
        changed = package.get('source_changed')
        samples = {lane: chosen(result, lane, conf['reps']) for lane in runtime_lanes}
        # A dash must mean the lane has no program for the row, never a failed, excluded, cached or missing run.
        if (any(lane in package['lanes'] and not s for lane, s in samples.items()) or result['errors']
                or result['excluded'] or package['errors'] or package['excluded'] or package['cached']):
            raise ValueError(f'{key}: incomplete runtime measurement')
        cpu, rss = ({lane: median(values(s, metric)) if s else None for lane, s in samples.items()}
                    for metric in ('cpu_us', 'max_rss_kib'))
        per_op = samples['native'][0].get('variable_work')
        cpu_text = f'{cpu["native"]:.4g} µs/op' if per_op else f'{amount(cpu["native"], 1000)} ms'
        c_ratio = (ratio(cpu['native'], cpu['c-handwritten']),) if show_c else ()
        runtime.append((label(key, workload, changed, cpu['clang']), cpu_text, *comparisons(cpu), *c_ratio))
        delta = f'{(rss["native"] - rss["clang"]) / 1024:+.2f}' if rss['clang'] is not None else '—'
        memory.append((label(key, workload, changed, rss['clang']), amount(rss['native'], 1024),
                       amount(rss['clang'], 1024), delta, *comparisons(rss)))
    for name, tiers in builds.items():
        row = prep['build_rows'][name]
        changed = row.get('source_changed')
        for tier, widths in tiers.items():
            for width, rounds in widths.items():
                for cache in ('cold', 'edit'):
                    samples = {lane: build_cost.selected_samples(rounds, lane, cache, conf['build_reps'])
                               for lane in lanes}
                    cpu = {lane: build_cost.median_metric(s, 'cpu_us') for lane, s in samples.items()}
                    peak = build_cost.median_metric(samples['native'], 'peak_kib')
                    built = build_cost.lanes(row, tier, int(width))
                    if (any(cpu[lane] is None for lane in built if lane in cpu) or peak is None or row['errors']
                            or row['cached']):
                        raise ValueError(f'{name}: incomplete {tier} {cache} K={width} build measurement')
                    compilation.append((label(name, name, changed, cpu['clang']), tier, cache, width,
                                        amount(cpu['native'], 1000), amount(peak, 1024), *comparisons(cpu)))
    generated = [f'`{name}`' for name, row in prep['build_rows'].items() if 'physical_lines' in row]
    sections = [
        '# Latest benchmark results',
        f'**Date:** {data["date"][:10]} · **Commit:** `{prep["git"]}` · **Host:** {cpu_model(tools)} '
        f'({tools["kernel"].split()[0]} {tools["kernel"].split()[1]}, {tools["kernel"].split()[-2]}).',
        '[Full measurement receipt](results/latest.json.gz) · [How to run](README.md)',
        f'Medians of {conf["reps"]} runtime{rounds_note(rows, conf["reps"])} and {conf["build_reps"]} build '
        f'round{"s" * (conf["build_reps"] != 1)}. Ratios are '
        'Kova divided by the indicated lane; lower is better. A dash means the lane has no program for that row or tier.',
        'Lanes: **Kova** is the compiler at the commit above; its runtime rows run programs built with '
        '`kova build --release`. '
        '**Kova via C** is the same Kova programs compiled to C by Kova\'s earlier back end and then by Clang `-O2`, '
        'captured once ([frozen C reference](README.md#frozen-c-reference), not published, so its figures reproduce only '
        'where it is present): runtime rows run the captured executables, and build rows replay the captured Clang steps. '
        '**Hand-written C** (Clang `-O2`), **Go** and **Rust** are ports of the same programs to those languages.',
        *(['† marks a workload whose Kova source was edited after its Kova via C capture: there the Kova via C figures '
           'come from the earlier source, and both pass the same output check. The edits are listed under '
           '[Edits since the C capture](#edits-since-the-c-capture).'] if edits else []),
        '## Runtime CPU time',
        'CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.',
        table('Workload / input,Kova CPU,Kova via C,Go,Rust' + (',Hand-written C (Clang -O2)' if show_c else ''),
              runtime),
        '## Build cost',
        'Cold builds start with an empty per-build cache; for Go this includes compiling the standard library '
        'packages the program uses. Edit builds rebuild after a one-line change. The dev tier is `kova build`, '
        '`go build -gcflags=\'-N -l\'` and `cargo build`; release is `kova build --release`, `go build` and '
        '`cargo build --release`. Kova via C builds in release only and replays the captured Clang compile and link '
        'steps; the time the earlier back end took to emit the C is not counted. Group peak is the peak memory of the '
        'build\'s whole process group, page cache charged to it included; K is the number of concurrent builds. Rows with no runtime figures are built only'
        + (f'; {", ".join(generated)} are generated Kova packages of that many lines' if generated else '') + '.',
        table('Workload,Tier,Cache,K,Kova CPU (ms),Kova group peak (MiB),CPU / Kova via C,CPU / Go,CPU / Rust',
              compilation),
        '## Runtime peak memory',
        'Peak RSS is per run, not per operation.',
        table('Workload / input,Kova (MiB),Kova via C (MiB),Δ vs Kova via C (MiB),RSS / Kova via C,RSS / Go,RSS / Rust',
              memory),
    ]
    if edits:
        sections += ['## Edits since the C capture',
                     'The Kova source of each workload below differs from the source its Kova via C lane was built '
                     'from. The benchmark accepts only these edits, each pinned by file hash and recorded with the '
                     'description below; a source with any other difference is not measured.',
                     table('Workload,Edits', [(f'`{name}`', reason) for name, reason in edits.items()])]
    return '\n\n'.join(sections) + '\n'
