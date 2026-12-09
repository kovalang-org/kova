"""The headline run: the runtime figures the project README quotes, measured live, rendered for a reader with no
context. `bench.py --headline` measures; `render()` turns its receipt into HEADLINE.md."""

from math import ceil, floor
import os
from pathlib import Path
from statistics import median

from common import chosen, memory, stalls, uptime
from references import cpu_model
import scoreboard_inputs as inputs

# Every workload with a qualified hand-written C port: the figures compare Kova with C on exactly these.
ROWS = tuple(f'{name}-main' for name in inputs.CHECKSUM_MAINS if name in inputs.HANDWRITTEN)
LANES = ('native', 'c-handwritten', 'rust', 'go')
NAMES = {'native': 'Kova', 'c-handwritten': 'C', 'rust': 'Rust', 'go': 'Go'}
REPS = 3  # median of three rejects one outlier; the full run's per-row spread is mostly 1-4%
# Free 2 MiB blocks below this read as fragmented: the bench-mode helper's compaction target (1 GiB). Read at the
# start of timing, after the helper compacted memory, so it warns only when compaction could not free them.
LOW_FREE_2M = 512
FIX = 'sync; echo 3 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory'
# A system share this many points over the full run's highest round reads as inflated: the size of the gaps the
# figures state. Against the highest round, because one full run's Kova share moves by up to 19 points on map-main.
SYSTEM_SHARE_POINTS = .02


def host_state():
    """Load, free huge-page blocks, and whether timing runs in a bench-mode scope, now."""
    try:
        cgroup = Path('/proc/self/cgroup').read_text()
    except OSError:
        cgroup = ''
    return dict(load=load(uptime()), memory=memory(), affinity=sorted(os.sched_getaffinity(0)),
                isolated='kova-bench-' in cgroup)


def load(text):
    return text[text.index('load average'):] if 'load average' in text else text


def free_2m(state):
    snapshot = (state or {}).get('memory')
    return sum(snapshot['free_2m'].values()) if snapshot else None


def memory_warning(state):
    """The warning for a host with too few free 2 MiB blocks at the start of timing, or None."""
    free = free_2m(state)
    if free is None or free >= LOW_FREE_2M:
        return None
    text = (f'host memory is fragmented: {free:,} free 2 MiB blocks (order 9 and up in /proc/buddyinfo) at the '
            f'start of timing, fewer than {LOW_FREE_2M:,}. Kova\'s heap asks for transparent huge pages, so its '
            'programs pay direct compaction as system time; on one fragmented host that added 12–105% CPU to Kova '
            'rows. ')
    if state.get('isolated'):
        return text + ('Bench mode had already compacted memory and dropped clean page cache: free memory on the '
                       'host and run again.')
    return text + f'As root, before timing: {FIX}'



def system_reference(receipt):
    """Each headline row and lane's lowest and highest per-round system share of CPU in a full receipt, and the
    host it ran on, to flag an inflated share on the same host."""
    shares = {}
    for key in ROWS:
        result = receipt['results'].get(key)
        for lane in LANES if result else ():
            samples = chosen(result, lane, receipt['config']['reps'])
            if samples and all('sys_us' in s for s in samples):
                rounds = [s['sys_us'] / s['cpu_us'] for s in samples]
                shares.setdefault(key, {})[lane] = [min(rounds), max(rounds)]
    return dict(date=receipt['date'], git=receipt['prepare']['git'], host=cpu_model(receipt['prepare']['tools']),
                shares=shares)


def share(samples):
    return median(s['sys_us'] for s in samples) / median(s['cpu_us'] for s in samples)


def provenance(kova):
    """The compiler's stamped revision and mode, if it is a shared optimised install."""
    stamp = Path(kova).parent.parent / 'REVISION'
    try:
        return stamp.read_text().split('\n')[:2]
    except OSError:
        return None


def comparison(data, lane):
    """Per row: medians, ratio, per-round ratio range; the figure over complete rows with its per-round range."""
    reps = data['config']['reps']
    rows, missing = [], []
    for key in data['prepare']['rows']:
        result = data['results'].get(key, dict(samples=[], errors={}))
        kova, other = (chosen(result, x, reps) for x in ('native', lane))
        if not (kova and other):
            missing.append(key)
            continue
        cpu = [median(s['cpu_us'] for s in samples) for samples in (kova, other)]
        rounds = [a['cpu_us'] / b['cpu_us'] for a, b in zip(kova, other, strict=True)]
        rows.append(dict(key=key, kova=cpu[0], other=cpu[1], ratio=cpu[0] / cpu[1], rounds=rounds))
    if not rows:
        return dict(rows=rows, missing=missing)
    per_round = [median(r['rounds'][i] for r in rows) for i in range(reps)]
    return dict(rows=rows, missing=missing, median=median(r['ratio'] for r in rows),
                spread=(min(per_round), max(per_round)))


def verdict(low, high):
    return 'too close to call' if low <= 1 <= high else 'faster' if high < 1 else 'slower'


def x(value):
    # Two decimals: rounds of one row differ by 1-4%, so a third digit is noise.
    return f'{value:.2f}×'


def span(low, high):
    """A range at two decimals, rounded outwards so that it still contains what was measured."""
    return f'{floor(round(low * 100, 6)) / 100:.2f}–{ceil(round(high * 100, 6)) / 100:.2f}×'


def row_table(c, other):
    lines = [f'| Workload | Kova CPU (ms) | {other} CPU (ms) | Kova / {other} | Rounds | Verdict |',
             '| --- | --- | --- | --- | --- | --- |']
    for r in c['rows']:
        low, high = min(r['rounds']), max(r['rounds'])
        lines.append(f"| `{r['key']}` | {r['kova'] / 1000:,.1f} | {r['other'] / 1000:,.1f} | {x(r['ratio'])} | "
                     f"{span(low, high)} | {verdict(low, high)} |")
    return '\n'.join(lines)


def figure(c, other):
    """The figure's sentence; it says too close to call where the per-round range straddles 1.0×."""
    if 'median' not in c:
        return f'No figure: no workload has complete Kova and {other} measurements.'
    low, high = c['spread']
    n = len(c['rows'])
    if verdict(low, high) == 'too close to call':
        text = f'**Too close to call: the median workload takes {x(c["median"])} {other}\'s time**'
    else:
        text = f'**The median workload takes {x(c["median"])} {other}\'s time**'
    text += f' (rounds {span(low, high)}) across {n} workload{"s" * (n != 1)}'
    if other == 'C':
        ratios = [r['ratio'] for r in c['rows']]
        text += f'; the range is {span(min(ratios), max(ratios))}'
    if other == 'Go':
        counts = {v: sum(verdict(min(r['rounds']), max(r['rounds'])) == v for r in c['rows'])
                  for v in ('faster', 'slower', 'too close to call')}
        text = (f'**Faster than Go on {counts["faster"]} of {n} workloads**; slower on {counts["slower"]}, too close '
                f'to call on {counts["too close to call"]}. ' + text)
    return text + '.'


def builds(prep):
    """How each lane was built, grouped by command, with the rows each command built."""
    out = {}
    for key, row in prep['rows'].items():
        lanes = prep['packages'][row['package']]['lanes']
        for lane in LANES:
            b = lanes.get(lane)
            if not b:
                continue
            env = b.get('build_env', {})
            if lane == 'native':
                text = '`kova build --release`'
            elif lane == 'c-handwritten':
                text = '`clang ' + ' '.join(b['build'][4:]) + '`'
            elif lane == 'rust':
                text = '`cargo build --release`' + (f' with `RUSTFLAGS={env["RUSTFLAGS"]}`' if 'RUSTFLAGS' in env else '')
            else:
                text = '`go build -trimpath`' + (f' with `GOAMD64={env["GOAMD64"]}`' if 'GOAMD64' in env else '')
            out.setdefault(lane, {}).setdefault(text, []).append(key)
    return out


def rows_text(keys, every):
    return 'every row' if keys == every else ', '.join(f'`{k}`' for k in keys)


def system_table(data):
    """User and system CPU per row and lane, against the full run's system share; flagged rows."""
    reps, reference = data['config']['reps'], data['prepare'].get('system_reference') or {}
    # Another CPU model's system shares say nothing about this host's memory.
    same_host = reference.get('host') == cpu_model(data['prepare']['tools'])
    shares, lines, flagged = reference.get('shares', {}) if same_host else {}, [], []
    for key in data['prepare']['rows']:
        result = data['results'].get(key, dict(samples=[], errors={}))
        for lane in LANES:
            samples = chosen(result, lane, reps)
            if not samples:
                continue
            now, before = share(samples), shares.get(key, {}).get(lane)
            high = before is not None and now - before[1] > SYSTEM_SHARE_POINTS
            if high:
                flagged.append(f'`{key}` {NAMES[lane]}')
            cells = (f'{median(s["user_us"] for s in samples) / 1000:,.1f}',
                     f'{median(s["sys_us"] for s in samples) / 1000:,.1f}',
                     f'**{now:.1%}**' if high else f'{now:.1%}',
                     '—' if before is None else f'{before[0]:.1%}–{before[1]:.1%}')
            lines.append(f'| `{key}` | {NAMES[lane]} | ' + ' | '.join(cells) + ' |')
    if not lines:
        return [], flagged
    if not reference:
        against = 'No full run was available to compare system shares with.'
    else:
        run = f'the project\'s full benchmark run of {reference["date"][:10]} (commit `{reference["git"][:9]}`)'
        against = (f'"Full run" is the lowest and highest system share of one round in {run}; a share more than '
                   f'{SYSTEM_SHARE_POINTS * 100:g} percentage points above its highest is bold: read that row as '
                   'inflated.' if same_host else
                   f'{run.capitalize()} ran on another CPU ({reference.get("host", "unknown")}), so its system '
                   'shares are not compared.')
    return ['## User and system time',
            f'Medians of the {reps} rounds. Kova\'s heap asks for transparent huge pages; on a host short of free '
            '2 MiB blocks, Kova rows pay direct compaction as system time. ' + against,
            '| Workload | Lane | User (ms) | System (ms) | System share | Full run |\n| --- | --- | --- | --- | --- | --- |\n'
            + '\n'.join(lines)], flagged


def render(data):
    """HEADLINE.md for a headline receipt: the three figures with their rows, then how it was built and run."""
    if data.get('schema') != 3 or not data['config'].get('headline'):
        raise ValueError('not a --headline receipt')
    conf, prep = data['config'], data['prepare']
    tools, smoke = prep['tools'], conf['smoke']
    every = list(prep['rows'])
    kernel = tools['kernel'].split()
    stamp = prep.get('kova_revision')
    compiler = f'`{stamp[0][:9]}` ({stamp[1]})' if stamp else 'unstamped build'
    parts = ['# Kova runtime headline',
             f'**Date:** {data["date"][:10]} · **Benchmark checkout:** `{prep["git"]}` · **Compiler:** {compiler} · '
             f'**Host:** {cpu_model(tools)} ({kernel[0]} {kernel[1]}).',
             f'CPU time (user plus system, not wall time) of the same programs in Kova and in hand-written C, Rust '
             f'and Go, on the {len(every)} workloads written in all four languages: {rows_text(every, None)}. These '
             'are all the workloads with a hand-written C port; the set follows from which ports exist, not from '
             'any result, and all three figures use it. The full results (`bench/RESULTS.md`) also compare Kova '
             'with Rust and Go on workloads that have no C port.',
             'Every program was built '
             + ('and its output checked once in this session, without timing.' if smoke else
                'and timed in this session, on one CPU. Each workload ran one untimed output check per program, then '
                f'{conf["reps"]} rounds back to back; a round runs the four programs once, in an order that rotates '
                'from round to round, and checks each output. A ratio is Kova\'s median CPU time divided by the '
                'other language\'s; lower is faster. "Rounds" is the range of the ratio computed from each round '
                'alone; where it spans 1.0×, the result is too close to call. Ranges are rounded outwards.')]
    host = data.get('host') or {}
    chunks = [c for r in data['results'].values() for c in r.get('series', [])]
    fragmented = sum(bool((s := stalls(c)) and s['fragmented']) for c in chunks)
    warnings = [w for w in (memory_warning(host),) if w]
    if fragmented and not smoke:
        warnings.append(f'{fragmented} of {len(chunks)} rows ran while the kernel was stalling in memory compaction: '
                        'read their Kova CPU time as inflated and rerun.')
    system, flagged = system_table(data)
    if flagged:
        warnings.append(f'System time above the full run\'s highest round on {", ".join(flagged)}.')
    parts += [f'**Warning:** {w}' for w in warnings]
    if smoke:
        lines = ['| Workload | ' + ' | '.join(NAMES[lane] for lane in LANES) + ' |', '| --- |' + ' --- |' * len(LANES)]
        for key in every:
            result = data['results'].get(key, dict(checks={}))
            pkg = prep['packages'][prep['rows'][key]['package']]
            lines.append(f'| `{key}` | ' + ' | '.join(
                'pass' if lane in result['checks'] else 'failed' if lane in {**pkg['errors'], **result.get('errors', {})}
                else 'not comparable' if lane in {**pkg['excluded'], **result.get('excluded', {})} else '—'
                for lane in LANES) + ' |')
        parts += ['**Untimed check (`--smoke`): no figures.** Output checks per lane:', '\n'.join(lines)]
    else:
        titles = {'c-handwritten': ('Against hand-written C', 'C', 'hand-written C compiled by Clang `-O2`'),
                  'rust': ('Against Rust', 'Rust', 'Rust, `cargo build --release`'),
                  'go': ('Against Go', 'Go', 'Go, `go build`')}
        for lane, (title, other, what) in titles.items():
            c = comparison(data, lane)
            parts += [f'## {title}', f'Kova against {what}. ' + figure(c, other), row_table(c, other)]
            if c['missing']:
                parts.append(f'Not in this figure (a lane failed or was not comparable): {rows_text(c["missing"], None)}.')
    lines = []
    for lane, commands in builds(prep).items():
        lines += [f'- {NAMES[lane]}: {command}' + ('' if keys == every else f' ({rows_text(keys, every)})')
                  for command, keys in commands.items()]
    toolchain = ', '.join(('zig ' if k == 'zig' else '') + tools[k] for k in ('clang', 'rustc', 'go', 'zig', 'ldd')
                          if k in tools)
    isolation = ('bench mode (isolated CPU, cache and memory bandwidth)' if host.get('isolated') else
                 'CPU affinity only, no bench mode') if host else '—'
    policy = tools.get('cpu_policy', {})
    start = host.get('load', '—')
    end = chunks[-1].get('load_end', '—') if chunks else '—'
    free = [free_2m(host), free_2m(dict(memory=chunks[-1].get('memory_end'))) if chunks else None]
    parts += ['## How it was built and run',
              'Kova programs are optimised release builds with runtime safety checks on: each package manifest leaves '
              'the release settings at their defaults (`checks = true`, `optimize = "speed"`, `min_cpu` the '
              'baseline). C, Rust and Go are idiomatic ports of the same algorithm and data layout, checked against '
              'the same output.',
              '\n'.join([*lines,
              '- What each language checks at run time: Kova checks integer overflow, bounds, handles to removed '
              'entries, narrowing conversions, shift amounts and division by zero. Rust checks bounds and division by '
              'zero; integer overflow wraps, because Cargo\'s release profile turns overflow checks off (the ports set '
              'no profile and use no `unsafe`). Go checks bounds, nil pointers and division by zero; integer overflow '
              'wraps. C checks nothing.',
              '- Target CPU: every lane builds for the baseline x86-64 instruction set (SSE2, no AVX): Kova by its '
              'release default; C, Rust and Go by their toolchains\' defaults (Clang `-march=x86-64`, Rust '
              '`-Ctarget-cpu=x86-64`, Go `GOAMD64=v1`), which some of the commands above also state.',
              '- Go runs with `GOMAXPROCS=1`, what Go itself picks on the one CPU the programs run on; its garbage '
              'collector\'s work still counts, as CPU time includes every thread.',
              f'- Toolchains: {toolchain}.',
              f'- Host: {cpu_model(tools)}; {tools["kernel"].split(" #")[0]}; timing CPU {tools.get("measurement_cpu", "—")}'
              + (f', governor {policy["scaling_governor"]}' if 'scaling_governor' in policy else '')
              + f'; {isolation}' + ('; test jobs held' if conf.get('hold_tests') else '') + '.',
              f'- Load at the start of timing: {start}; at the end: {load(end)}.',
              '- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing'
              + (', after bench mode compacted memory: ' if host.get('isolated') else ': ')
              + '; at the end: '.join('—' if n is None else f'{n:,}' for n in free)
              + f'. Fewer than {LOW_FREE_2M:,} reads as fragmented.']),
              *system]
    return '\n\n'.join(parts) + '\n'
