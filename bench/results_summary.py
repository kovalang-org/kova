"""Render the public summary from the checked-in full measurement receipt and the other targets' timed receipts."""

import gzip
import json
import math
import re
from statistics import median

import build_cost
from common import ROOT, chosen, ratio, table, values
import frontend_row
from references import cpu_model
from scoreboard_inputs import REPEAT_OVER, STANDALONE_OUTPUTS, UNCHECKED_LANE, port_summary, rounds_note

BENCH = ROOT / 'bench'
LATEST = BENCH / 'results/latest.json.gz'
# bench/targets.py's results directories under results/, in the order RESULTS.md shows them, and their titles.
TARGETS = {'macos-arm64': 'macOS (arm64)', 'linux-arm64': 'Linux (arm64)'}
# A target's runtime lanes: Kova release and the ports, by their names in the x86-64 receipt.
TARGET_LANES = {'release': 'native', 'c': 'c-handwritten', 'go': 'go', 'rust': 'rust', 'zig': 'zig'}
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


def published():
    """RESULTS.md: the latest x86-64 receipt, and a section per other target whose stored receipt is timed."""
    found = {}
    for name in TARGETS:
        path = BENCH / 'results' / name / 'receipt.json'
        if path.is_file() and (receipt := read_receipt(path)).get('tier') == 'full':
            found[name] = receipt
    return render(read_receipt(LATEST), found)


def x86_runtime(data):
    """Medians per runtime row and target lane (TARGET_LANES) of a full x86-64 receipt."""
    out = {}
    for key, result in data['results'].items():
        lanes = out[key] = {}
        for name, lane in TARGET_LANES.items():
            if samples := chosen(result, lane, data['config']['reps']):
                lanes[name] = dict(cpu_us=median(values(samples, 'cpu_us')),
                                   max_rss_kib=median(values(samples, 'max_rss_kib')))
    return out


def target_samples(result):
    """A target row's samples per lane, of its last series: a timed run times a row again when it spread."""
    samples = result.get('samples', [])
    last = max((s.get('series', 0) for s in samples), default=0)
    by_lane = {}
    for s in samples:
        if s.get('series', 0) == last:
            by_lane.setdefault(s['lane'], []).append(s)
    return by_lane


def round_range(kova, reference):
    """' (lowest–highest)': Kova / reference CPU over the rounds both lanes have, rounded outwards; '' under two."""
    a, b = ({s['round']: v for s, v in zip(ss, values(ss, 'cpu_us'))} for ss in (kova, reference))
    found = [a[r] / b[r] for r in a if b.get(r)]
    if len(found) < 2:
        return ''
    return f' ({math.floor(round(min(found) * 100, 6)) / 100:.2f}–{math.ceil(round(max(found) * 100, 6)) / 100:.2f})'


def loaded(receipt, key):
    """Whether a timed target row has a reading taken above its run's load limit plus the run itself (1-minute
    load), on the host or, for a virtual machine, on the Mac hosting it (sampled beside the run)."""
    limit = receipt.get('max_load')
    samples = receipt['runtime'][key].get('samples', [])
    if limit is None or not samples:
        return False
    if any(s['load'][0] > limit + 1 for s in samples):
        return True
    start, end = min(s['time'] for s in samples), max(s['time'] for s in samples)
    return any(start - 30 <= t <= end + 30 and load > limit + 1
               for t, load, *_ in receipt.get('mac_load', {}).get('series', []))


def target_host(host):
    return ((f'a virtual machine (Lima, Apple Virtualization) on {host["vm_on"]}: ' if host.get('vm_on') else '')
            + f'{host["cpu"]}, {host["cpus"]} CPUs, {host["memory_gib"]} GiB, {host["os"]} ({host["kernel"]}), '
            f'{host["page_size"] // 1024} KiB pages')


def target_section(name, receipt, x86, x86_commit=None):
    """A timed target's runtime CPU ratios beside x86-64's (`x86`, of `x86_commit`), for RESULTS.md."""
    rows, marked = [], False
    lanes = {'c': 'C', 'go': 'Go', 'rust': 'Rust'}
    if frontend_row.ROW in receipt['runtime']:
        lanes['zig'] = 'Zig'
    for key, result in receipt['runtime'].items():
        here, there = target_samples(result), x86.get(key, {})
        kova = here.get('release')
        if not kova:
            continue
        cells = []
        for lane in lanes:
            if lane not in here:
                cells += ['—', ratio(there.get('release', {}).get('cpu_us'), there.get(lane, {}).get('cpu_us'))]
                continue
            text = ratio(median(values(kova, 'cpu_us')), median(values(here[lane], 'cpu_us'))) + round_range(kova, here[lane])
            cells += [text, ratio(there.get('release', {}).get('cpu_us'), there.get(lane, {}).get('cpu_us'))]
        mark = loaded(receipt, key)
        marked |= mark
        per_op = kova[0].get('variable_work')
        cpu = median(values(kova, 'cpu_us'))
        rows.append((f'`{key}`' + (' ‡' if mark else ''),
                     f'{cpu:.4g} µs/op' if per_op else f'{amount(cpu, 1000)} ms', *cells))
    host, limit, gate = receipt['host'], receipt['max_load'], receipt['gate']
    highest = max((s['load'][0] for r in receipt['runtime'].values() for s in r.get('samples', [])), default=None)
    mac = [load for _, load, *_ in receipt.get('mac_load', {}).get('series', [])]
    return '\n\n'.join([
        f'## Runtime CPU time on {TARGETS[name]}',
        f'**Date:** {receipt["date"][:10]} · **Commit:** `{receipt["git"]}`'
        + (' (not the x86-64 receipt\'s)' if x86_commit and receipt['git'] != x86_commit else '')
        + f' · **Host:** {target_host(host)}.',
        f'[Report with build cost and memory](results/{name}/REPORT.md) · [How to run](README.md#other-targets)',
        f'Medians of {receipt["reps"]} runtime round{"s" * (receipt["reps"] != 1)}{rounds_note(receipt["runtime"], receipt["reps"])}, after one '
        f'untimed run per lane, with the lanes in an order that rotates each round; a row whose rounds spread more '
        f'than {REPEAT_OVER:.0%} in a lane is timed again. Kova is built {receipt.get("kova", {}).get("build", "ReleaseFast")} from the commit, its programs '
        'with `kova build --release`; hand-written C is the host\'s Clang `-O2` with the x86-64 flags less '
        '`-march=x86-64`, and Go and Rust build for their default target. Each ratio is Kova divided by the lane, '
        'lower is better, with its range over the rounds in brackets; beside it, the same ratio on x86-64 from the '
        'receipt above (hand-written C, not Kova via C). Nothing isolates the timed programs: no bench mode or CPU '
        'pinning.',
        f'Timing starts once the 1-minute load average is at most {limit:g} ({gate["load"][0]:g} at the start)'
        + (f'; its highest during timing was {highest:g}' if highest is not None else '')
        + (f', and on the Mac hosting the virtual machine {max(mac):g}' if mac else '')
        + (f'. ‡ marks a row with a reading taken above {limit + 1:g}, the limit plus the run itself.' if marked
           else '.'),
        table('Workload / input,Kova CPU' + ''.join(f',Kova / {lane},x86-64' for lane in lanes.values()), rows),
    ])


def render(data, targets=None):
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

    show_c = any(key != frontend_row.ROW and key in STANDALONE_OUTPUTS for key in rows)
    show_zig = frontend_row.ROW in rows
    show_unchecked = any(UNCHECKED_LANE in package['lanes'] for package in prep['packages'].values())
    runtime_lanes = (*lanes, *(['c-handwritten'] if show_c else []), *(['zig'] if show_zig else []),
                     *([UNCHECKED_LANE] if show_unchecked else []))
    phases = []
    for key, result in rows.items():
        workload = prep['rows'][key]['package']
        package = prep['packages'][workload]
        changed = package.get('source_changed')
        samples = {lane: chosen(result, lane, conf['reps']) for lane in runtime_lanes}
        # A package can have a port for only some inputs. Only planned exclusions may render as a dash.
        excluded = prep['rows'][key].get('excluded', {})
        required = package['lanes'].keys() - excluded.keys()
        if (result['excluded'] != excluded or any(not samples[lane] for lane in required & samples.keys())
                or result['errors'] or package['errors'] or package['excluded'] or package['cached']):
            raise ValueError(f'{key}: incomplete runtime measurement')
        cpu, rss = ({lane: median(values(s, metric)) if s else None for lane, s in samples.items()}
                    for metric in ('cpu_us', 'max_rss_kib'))
        per_op = samples['native'][0].get('variable_work')
        cpu_text = f'{cpu["native"]:.4g} µs/op' if per_op else f'{amount(cpu["native"], 1000)} ms'
        unchecked = (ratio(cpu['native'], cpu[UNCHECKED_LANE]),) if show_unchecked else ()
        c_ratio = (ratio(cpu['native'], cpu['c-handwritten']),) if show_c else ()
        zig_cpu = (ratio(cpu['native'], cpu['zig']),) if show_zig else ()
        zig_rss = (ratio(rss['native'], rss['zig']),) if show_zig else ()
        runtime.append((label(key, workload, changed, cpu['clang']), cpu_text, *unchecked, *comparisons(cpu), *c_ratio,
                        *zig_cpu))
        if key == frontend_row.ROW:
            phases = frontend_row.phase_table({'Kova': samples['native'], 'Zig ReleaseFast': samples['zig']})
        delta = f'{(rss["native"] - rss["clang"]) / 1024:+.2f}' if rss['clang'] is not None else '—'
        memory.append((label(key, workload, changed, rss['clang']), amount(rss['native'], 1024),
                       amount(rss['clang'], 1024), delta, *comparisons(rss), *zig_rss))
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
        '**Hand-written C** (Clang `-O2`), **Go** and **Rust** are ports of the same programs to those languages.'
        + (' **Kova checks off** is the same Kova program built with `checks = false`. The ratio shows the CPU '
           'time effect of disabling compiler-inserted checks, including overflow and bounds checks.'
           if show_unchecked else ''),
        *(['† marks a workload whose Kova source was edited after its Kova via C capture: there the Kova via C figures '
           'come from the earlier source, and both pass the same output check. The edits are listed under '
           '[Edits since the C capture](#edits-since-the-c-capture).'] if edits else []),
        '## Runtime CPU time',
        *port_summary(data),
        'CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.',
        table('Workload / input,Kova CPU' + (',Kova checks off' if show_unchecked else '') + ',Kova via C,Go,Rust'
              + (',Hand-written C (Clang -O2)' if show_c else '')
              + (',Zig ReleaseFast' if show_zig else ''), runtime),
        *phases,
        '## Build cost',
        'Cold builds start with an empty per-build cache; for Go this includes compiling the standard library '
        'packages the program uses. Edit builds rebuild after a one-line change. The dev tier is `kova build`, '
        '`go build -gcflags=\'-N -l\'` and `cargo build`; release is `kova build --release`, `go build` and '
        '`cargo build --release`. Kova via C builds in release only and replays the captured Clang compile and link '
        'steps; the time the earlier back end took to emit the C is not counted. For each serial release build row '
        f'with a Kova via C measurement, Kova CPU must be at most {build_cost.RELEASE_COMPILE_CAP_PERCENT}% of that '
        'lane\'s CPU before rounding. Group peak is the peak memory of the build\'s whole process group, page cache '
        'charged to it included; K is the number of concurrent builds. Rows with no runtime figures are built only'
        + (f'; {", ".join(generated)} are generated Kova packages of that many lines' if generated else '') + '.',
        table('Workload,Tier,Cache,K,Kova CPU (ms),Kova group peak (MiB),CPU / Kova via C,CPU / Go,CPU / Rust',
              compilation),
        '## Runtime peak memory',
        'Peak RSS is per run, not per operation.',
        table('Workload / input,Kova (MiB),Kova via C (MiB),Δ vs Kova via C (MiB),RSS / Kova via C,RSS / Go,RSS / Rust'
              + (',RSS / Zig' if show_zig else ''), memory),
    ]
    x86 = x86_runtime(data) if targets else {}
    sections += [target_section(name, receipt, x86, prep['git']) for name, receipt in (targets or {}).items()]
    if edits:
        sections += ['## Edits since the C capture',
                     'The Kova source of each workload below differs from the source its Kova via C lane was built '
                     'from. The benchmark accepts only these edits, each pinned by file hash and recorded with the '
                     'description below; a source with any other difference is not measured.',
                     table('Workload,Edits', [(f'`{name}`', reason) for name, reason in edits.items()])]
    return '\n\n'.join(sections) + '\n'
