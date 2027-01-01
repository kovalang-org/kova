"""The headline run: the runtime figures the project README quotes, measured live, rendered for a reader with no
context. `bench.py --headline` measures; `render()` turns its receipt into HEADLINE.md."""

from math import ceil, floor, log10
import os
from pathlib import Path
from statistics import geometric_mean, median

from common import chosen, memory, stalls, uptime
from references import cpu_model
import scoreboard_inputs as inputs

# One row per workload: the single-input `*-main` programs with a qualified hand-written C port.
ROWS = tuple(keys[0] for _, name, keys in inputs.packages()
             if keys == [f'{name}-main'] and name in inputs.HANDWRITTEN)
LANES = ('native', 'c-handwritten', 'cpp', 'rust', 'zig-port', 'go', 'blood')
NAMES = {'native': 'Kova', 'c-handwritten': 'C', 'cpp': 'C++', 'rust': 'Rust', 'zig-port': 'Zig', 'go': 'Go',
         'blood': 'Blood'}
# The lanes of a receipt that doesn't list its own (config `lanes`): one from before C++ and Zig joined.
FIRST_LANES = ('native', 'c-handwritten', 'rust', 'go')
WORDS = {2: 'two', 3: 'three', 4: 'four', 5: 'five', 6: 'six', 7: 'seven'}
# What each lane checks at run time, in the order the page lists them.
CHECKS = {
    'native': 'Kova checks integer overflow, bounds, handles to removed entries, narrowing conversions, shift amounts '
              'and division by zero.',
    'rust': 'Rust checks bounds and division by zero; integer overflow wraps, because Cargo\'s release profile turns '
            'overflow checks off (the ports set no profile and use no `unsafe`).',
    'zig-port': 'Zig, built ReleaseSafe, checks integer overflow, bounds, unwrapped nulls, narrowing conversions, '
                'access to an inactive union field and division by zero.',
    'go': 'Go checks bounds, nil pointers and division by zero; integer overflow wraps.',
    'blood': 'Blood checks bounds, integer overflow, shift amounts and division by zero; narrowing integer '
             'conversions wrap.',
    'c-handwritten': 'C checks nothing.',
    'cpp': 'C++ checks nothing either: libstdc++\'s assertions (`_GLIBCXX_ASSERTIONS`) are off, as in an ordinary '
           'release build.',
}
# The lanes whose toolchains target the baseline x86-64 instruction set by default, with the flag that says so; C and
# C++ share Clang's. Zig targets the building machine's CPU unless told otherwise.
TARGET = {'c-handwritten': 'Clang `-march=x86-64`', 'cpp': 'Clang `-march=x86-64`',
          'rust': 'Rust `-Ctarget-cpu=x86-64`', 'go': 'Go `GOAMD64=v1`'}
REPS = 3  # median of three rejects one outlier; the full run's per-row spread is mostly 1-4%
# Free 2 MiB blocks below this read as fragmented: the bench-mode helper's compaction target (1 GiB). Read at the
# start of timing, after the helper compacted memory, so it warns only when compaction could not free them.
LOW_FREE_2M = 512
FIX = 'sync; echo 3 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory'
# A system share this many points over the full run's highest round reads as inflated: the size of the gaps the
# figures state. Against the highest round, because one full run's Kova share moves by up to 19 points on map-main.
SYSTEM_SHARE_POINTS = .02
# A workload whose programs all peak below this holds almost no data: its peak is each process's own baseline
# (loader, C library, stack), so such workloads share one row of the memory table.
SMALL_RSS_KIB = 4 * 1024
# What a headline run calls, with what provides it: it refuses to start without one, rather than publish a page short a
# lane.
TOOLS = {'clang': 'Clang', 'clang++': 'Clang', 'cargo': 'Rust with Cargo', 'rustc': 'Rust with Cargo', 'go': 'Go',
         'zig': 'Zig', 'blood': 'Blood', 'cc': 'a C compiler as cc', 'readelf': 'GNU binutils', 'nm': 'GNU binutils',
         'lscpu': 'util-linux', 'uptime': 'procps'}
# A plain machine keeps no CPU free for timing: other work on more than this share of its CPUs (the 1-minute load
# average, less the run itself) competes for caches, memory bandwidth and the timing CPU, so the page warns.
BUSY_SHARE = .5


def receipt_lanes(data):
    """The lanes a headline receipt measured, Kova's first."""
    return tuple(data['config'].get('lanes', FIRST_LANES))


def listed(words):
    """'A, B and C'."""
    *rest, last = words
    return f'{", ".join(rest)} and {last}' if rest else last


def host_state():
    """Load, free huge-page blocks, and whether timing runs in a bench-mode scope, now."""
    try:
        cgroup = Path('/proc/self/cgroup').read_text()
    except OSError:
        cgroup = ''
    return dict(load=load(uptime()), memory=memory(), affinity=sorted(os.sched_getaffinity(0)),
                isolated='kova-bench-' in cgroup, cpus=os.cpu_count())


def load(text):
    return text[text.index('load average'):] if 'load average' in text else text


def load_1m(text):
    """The 1-minute load average in an `uptime` line, or None."""
    try:
        return float(load(text).split(':')[1].split(',')[0])
    except (IndexError, ValueError):
        return None


def peak_load(data):
    """The highest 1-minute load average read from the start of timing to its end, or None."""
    readings = [data.get('host', {}).get('load', '')] + [
        c.get(k, '') for r in data['results'].values() for c in r.get('series', []) for k in ('load_start', 'load_end')]
    return max(filter(None, map(load_1m, readings)), default=None)


def busy_warning(data):
    """The warning for a timed plain-machine run whose load shows other work on many CPUs, or None."""
    cpus, peak = (data.get('host') or {}).get('cpus'), peak_load(data)
    if data['config'].get('machine') != 'plain' or data['config']['smoke'] or not cpus or peak is None:
        return None
    if peak - 1 <= BUSY_SHARE * cpus:
        return None
    return (f'the machine was busy: the 1-minute load average reached {peak:.2f} during timing, on {cpus} CPUs (the '
            'run itself adds about 1). Other work shared caches and memory bandwidth with the timed programs and could '
            'run on the timing CPU, which a plain machine does not keep free. Each round runs every language, so drift '
            'reaches all of them, but rerun on an idle machine before comparing these figures with others.')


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
    """Per row: the lane's time against Kova's (median and per round). Over complete rows: the geometric mean of the
    rows' ratios, the figure (the wall time table's last row), and its range, the same mean of the rows' lowest and of their
    highest round. A row's ratio of medians lies within its rounds' range, and a geometric mean never falls as its
    inputs rise, so the figure always lies within its range; the mean of each round alone need not contain it."""
    reps = data['config']['reps']
    rows, missing = [], []
    for key in data['prepare']['rows']:
        result = data['results'].get(key, dict(samples=[], errors={}))
        kova, other = (chosen(result, x, reps) for x in ('native', lane))
        if not (kova and other):
            missing.append(key)
            continue
        wall = [median(s['wall_ns'] for s in samples) for samples in (kova, other)]
        rounds = [b['wall_ns'] / a['wall_ns'] for a, b in zip(kova, other, strict=True)]
        rows.append(dict(key=key, ratio=wall[1] / wall[0], rounds=rounds))
    if not rows:
        return dict(rows=rows, missing=missing)
    return dict(rows=rows, missing=missing, mean=geometric_mean(r['ratio'] for r in rows),
                spread=(geometric_mean(min(r['rounds']) for r in rows),
                        geometric_mean(max(r['rounds']) for r in rows)))


def verdict(low, high):
    """Kova's side of a range of other / Kova ratios."""
    return 'too close to call' if low <= 1 <= high else 'Kova faster' if low > 1 else 'Kova slower'


def x(value):
    # Two decimals: rounds of one row differ by 1-4%, so a third digit is noise. From 10× on, whole numbers.
    return f'{value:.2f}×' if value < 10 else f'{value:,.0f}×'


def span(low, high):
    """A range at two decimals, rounded outwards so that it still contains what was measured."""
    return f'{floor(round(low * 100, 6)) / 100:.2f}–{ceil(round(high * 100, 6)) / 100:.2f}×'


def name(key):
    return f'`{key.removesuffix("-main")}`'


def sig(value, n=3):
    """value to n significant figures, with thousands separators."""
    digits = n - 1 - floor(log10(abs(value))) if value else 0
    return f'{round(value, digits):,.{max(digits, 0)}f}'


def medians(data, field):
    """row -> lane -> the median of the field over the rounds, for each lane that completed the row."""
    reps, out = data['config']['reps'], {}
    for key in data['prepare']['rows']:
        result = data['results'].get(key, dict(samples=[], errors={}))
        for lane in receipt_lanes(data):
            if samples := chosen(result, lane, reps):
                out.setdefault(key, {})[lane] = median(s[field] for s in samples)
    return out


def row_cells(values, fmt, lanes, base='native'):
    """A cell per lane: the value and, in brackets, its ratio to Kova's (lane `base`); the lowest value bold."""
    kova = values.get(base)
    shown = {lane: fmt(v) for lane, v in values.items()}
    best = shown[min(values, key=values.get)] if values else None
    return ['—' if lane not in values else
            (f'**{shown[lane]}**' if shown[lane] == best else shown[lane])
            + ('' if kova is None else '<br>(1×)' if lane == base else f'<br>({x(values[lane] / kova)})')
            for lane in lanes]


def mean_cells(table, lanes):
    """The summary row: each lane's geometric mean ratio to Kova over the rows with both; the lowest bold."""
    ratios = {lane: geometric_mean(v[lane] / v['native'] for v in table.values() if lane in v and 'native' in v)
              for lane in lanes if any(lane in v and 'native' in v for v in table.values())}
    best = min(ratios.values(), default=None)
    return ['—' if r is None else (f'**{text}**' if x(r) == x(best) else text)
            for r, text in ((ratios.get(lane), '1×' if lane == 'native' else x(ratios.get(lane, 1))) for lane in lanes)]


def head(lanes, first='Workload'):
    """A table's header row and rule; an empty `first` leaves the top-left cell blank."""
    return (f'| {first} |' if first else '| |') + ''.join(f' {NAMES[lane]} |' for lane in lanes) + \
        '\n| --- |' + ' --- |' * len(lanes)


def time_table(data, field, per_ms):
    """Time per workload and lane, ratios to Kova, and the geometric mean row."""
    lanes, table = receipt_lanes(data), medians(data, field)
    lines = [f'| {name(key)} | ' + ' | '.join(row_cells(v, lambda t: f'{t / per_ms:,.0f} ms', lanes)) + ' |'
             for key, v in table.items()]
    return '\n'.join([head(lanes), *lines, '| Geometric mean | ' + ' | '.join(mean_cells(table, lanes)) + ' |'])


def readme_summary(data):
    """Geometric mean wall time and peak memory ratios to Kova across all workloads: the table the project README
    quotes."""
    lanes = receipt_lanes(data)
    wall = mean_cells(medians(data, 'wall_ns'), lanes)
    mem = mean_cells(medians(data, 'max_rss_kib'), lanes)
    return '\n'.join([
        head(lanes, ''),
        '| Wall time | ' + ' | '.join(wall) + ' |',
        '| Peak memory | ' + ' | '.join(mem) + ' |',
    ]).replace('×', 'x')  # as the README and the website write it


def mib(kib):
    return f'{sig(kib / 1024)} MiB'


def memory_table(data):
    """Peak memory (max RSS) per workload and lane, like cpu_table; the rows where every lane stays under
    SMALL_RSS_KIB share one row of ranges. The geometric mean row counts each workload."""
    lanes, table = receipt_lanes(data), medians(data, 'max_rss_kib')
    small = [key for key, v in table.items() if len(v) == len(lanes) and max(v.values()) < SMALL_RSS_KIB]
    small = small if len(small) > 1 else []
    lines = [f'| {name(key)} | ' + ' | '.join(row_cells(v, mib, lanes)) + ' |' for key, v in table.items()
             if key not in small]
    if small:
        cells = []
        for lane in lanes:
            values = [table[key][lane] for key in small]
            ratios = [table[key][lane] / table[key]['native'] for key in small]
            cells.append(f'{sig(min(values) / 1024)}–{mib(max(values))}<br>('
                         + ('1×' if lane == 'native' else span(min(ratios), max(ratios))) + ')')
        lines.append(f'| {", ".join(name(key) for key in small)} | ' + ' | '.join(cells) + ' |')
    return '\n'.join([head(lanes), *lines, '| Geometric mean | ' + ' | '.join(mean_cells(table, lanes)) + ' |']), small


def between_rounds(data):
    """Per row and lane, the range of other / Kova over the rounds with its verdict; then each lane's figure, with
    the rows it missed."""
    comps = {lane: comparison(data, lane) for lane in receipt_lanes(data)[1:]}
    lines = ['| Workload | ' + ' | '.join(f'{NAMES[lane]} / Kova' for lane in comps) + ' |',
             '| --- |' + ' --- |' * len(comps)]
    for key in data['prepare']['rows']:
        rounds = [next((r['rounds'] for r in c['rows'] if r['key'] == key), None) for c in comps.values()]
        lines.append(f'| {name(key)} | ' + ' | '.join('—' if r is None else f'{span(min(r), max(r))}<br>'
                                                      f'{verdict(min(r), max(r))}' for r in rounds) + ' |')
    return ['## Between rounds',
            'Each language\'s wall time relative to Kova\'s, computed from each round alone: the lowest and highest of the '
            f'{data["config"]["reps"]} rounds, rounded outwards, and what they say. Where they span 1.0×, the '
            'difference is too close to call.', '\n'.join(lines)]


def ratios(data):
    """The lead section: each language's geometric mean wall time ratio to Kova's, with its range over the rounds and
    its wins and losses."""
    comps = {lane: comparison(data, lane) for lane in receipt_lanes(data)[1:]}
    notes = [figure(c, NAMES[lane]) for lane, c in comps.items()]
    notes += [f'Not in the {NAMES[lane]} figure (a lane failed or was not comparable): {rows_text(c["missing"], None)}.'
              for lane, c in comps.items() if c['missing']]
    return ['## Ratios',
            'The figures to compare between machines are these: each language\'s wall time relative to Kova\'s, all '
            f'{WORDS[len(comps) + 1]} '
            'measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each '
            'figure is the geometric mean of the workloads\' ratios, the last row of [Wall time](#wall-time), so a '
            'workload at 2× Kova\'s time and one at 0.5× cancel out. Its range is the same mean of their lowest and of '
            'their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is '
            'faster or slower in every round.',
            '\n'.join(f'- {n}' for n in notes)]


def figure(c, other):
    """A lane's geometric mean against Kova with its range over the rounds, too close to call where that range
    straddles 1.0×; then the rows where Kova is faster, slower and too close to call."""
    if 'mean' not in c:
        return f'{other}: no figure, no workload has complete Kova and {other} measurements.'
    low, high = c['spread']
    n = len(c['rows'])
    text = (f'{other}: {x(c["mean"])} Kova\'s wall time, the geometric mean of {n} workload{"s" * (n != 1)} '
            f'(rounds {span(low, high)})')
    if verdict(low, high) == 'too close to call':
        text += ', too close to call'
    counts = {v: sum(verdict(min(r['rounds']), max(r['rounds'])) == v for r in c['rows'])
              for v in ('Kova faster', 'Kova slower', 'too close to call')}
    return text + (f'; Kova is faster on {counts["Kova faster"]} of {n}, slower on {counts["Kova slower"]} and too '
                   f'close to call on {counts["too close to call"]}.')


def builds(prep, lanes):
    """How each lane was built, grouped by command, with the rows each command built."""
    out = {}
    for key, row in prep['rows'].items():
        built = prep['packages'][row['package']]['lanes']
        for lane in lanes:
            b = built.get(lane)
            if not b:
                continue
            env = b.get('build_env', {})
            if lane == 'native':
                text = '`kova build --release`'
            elif lane in ('c-handwritten', 'cpp'):
                text = f'`{b["build"][0]} ' + ' '.join(b['build'][4:]) + '`'
            elif lane == 'blood':
                text = f'`BLOOD_CPU={env["BLOOD_CPU"]} BLOOD_CC={env["BLOOD_CC"]} blood build --release`'
            elif lane == 'zig-port':
                text = '`' + ' '.join(b['build'][:4]) + '`'
            elif lane == 'rust':
                text = '`cargo build --release`' + (f' with `RUSTFLAGS={env["RUSTFLAGS"]}`' if 'RUSTFLAGS' in env else '')
            elif lane == 'go':
                text = '`go build -trimpath`' + (f' with `GOAMD64={env["GOAMD64"]}`' if 'GOAMD64' in env else '')
            out.setdefault(lane, {}).setdefault(text, []).append(key)
    return out


def linking(lanes):
    """How the programs are linked, which sets their memory baseline."""
    static = [NAMES[lane] for lane in lanes if lane in ('native', 'zig-port', 'go')]
    dynamic = [NAMES[lane] for lane in lanes if lane in ('c-handwritten', 'cpp', 'rust', 'blood')]
    return (f'{listed(static)} programs are linked statically; {listed(dynamic)} programs load the C library '
            '(and C++ its standard library) at startup, which adds to their baseline. ')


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
        for lane in receipt_lanes(data):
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
    """HEADLINE.md for a headline receipt: wall time, CPU time and peak memory per workload and lane, how it was built and run,
    the spread between rounds."""
    if data.get('schema') != 3 or not data['config'].get('headline'):
        raise ValueError('not a --headline receipt')
    conf, prep = data['config'], data['prepare']
    tools, smoke, lanes = prep['tools'], conf['smoke'], receipt_lanes(data)
    others = [NAMES[lane] for lane in lanes[1:]]
    defaults = [lane for lane in lanes[1:] if lane in TARGET]
    every = list(prep['rows'])
    kernel = tools['kernel'].split()
    stamp = prep.get('kova_revision')
    compiler = f'`{stamp[0][:9]}` ({stamp[1]})' if stamp else 'unstamped build'
    plain = conf.get('machine') == 'plain'
    machine = 'plain machine' if plain else 'shared host'
    parts = ['# Kova runtime headline',
             f'**Date:** {data["date"][:10]} · **Benchmark checkout:** `{prep["git"]}` · **Compiler:** {compiler} · '
             f'**Host:** {cpu_model(tools)} ({kernel[0]} {kernel[1]}), {machine}.',
             f'Wall time, CPU time (user plus system) and peak memory of the same programs in Kova and in '
             f'hand-written {listed(others)}, on all {len(every)} single-input workloads with a hand-written C port: '
             f'{rows_text(every, None)}. Every table uses this set, chosen by which ports exist, not by any result. '
             'The full results (`bench/RESULTS.md`) '
             'also compare Kova with Rust and Go on workloads that have no C port.',
             'Every program was built '
             + ('and its output checked once in this session, without timing.' if smoke else
                'in this session and timed on one CPU. Each workload ran one untimed output check per program, then '
                f'{conf["reps"]} rounds back to back; a round runs the {WORDS[len(lanes)]} programs once, in an order '
                'that rotates from round to round, and checks each output.')]
    if peers := data.get('peers'):
        parts[-1] = (f'Kova and C were checked and timed in this session, alternating for {conf["reps"]} rounds. '
                     f'{listed(others[1:])} use the samples from {peers["date"][:10]} (`{peers["git"]}`). '
                     'Each C median stayed within 1% of that session. Comparisons across sessions are not paired; '
                     'treat differences of a few percent as ties.')
    host = data.get('host') or {}
    chunks = [c for r in data['results'].values() for c in r.get('series', [])]
    fragmented = sum(bool((s := stalls(c)) and s['fragmented']) for c in chunks)
    warnings = [w for w in (memory_warning(host), busy_warning(data)) if w]
    if fragmented and not smoke:
        warnings.append(f'{fragmented} of {len(chunks)} rows ran while the kernel was stalling in memory compaction: '
                        'read their Kova CPU time as inflated and rerun.')
    system, flagged = system_table(data)
    if flagged:
        warnings.append(f'System time above the full run\'s highest round on {", ".join(flagged)}.')
    parts += [f'**Warning:** {w}' for w in warnings]
    if smoke:
        lines = [head(lanes)]
        for key in every:
            result = data['results'].get(key, dict(checks={}))
            pkg = prep['packages'][prep['rows'][key]['package']]
            lines.append(f'| `{key}` | ' + ' | '.join(
                'pass' if lane in result['checks'] else 'failed' if lane in {**pkg['errors'], **result.get('errors', {})}
                else 'not comparable' if lane in {**pkg['excluded'], **result.get('excluded', {})} else '—'
                for lane in lanes) + ' |')
        parts += ['**Untimed check (`--smoke`): no figures.** Output checks per lane:', '\n'.join(lines)]
    else:
        memory, small = memory_table(data)
        parts += [*([] if data.get('peers') else ratios(data) + inputs.port_summary(data)), '## Wall time',
                  f'Each program\'s elapsed time, the median of the {conf["reps"]} rounds; in brackets, that time relative '
                  'to Kova\'s. Lower is better; the lowest in each row is bold. The last row is the geometric mean of '
                  'each language\'s ratios over the workloads.', time_table(data, 'wall_ns', 1_000_000),
                  'See the session dates above.' if data.get('peers') else 'Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).',
                  '## CPU time',
                  'Median user plus system time, including all threads. Ratios here use Kova’s CPU time.',
                  time_table(data, 'cpu_us', 1000),
                  '## Peak memory',
                  f'Each program\'s peak resident memory (max RSS), the median of the {conf["reps"]} rounds; in '
                  'brackets, relative to Kova\'s. Lower is better; the lowest in each row is bold. '
                  + (f'Where every program of a workload stays under {SMALL_RSS_KIB // 1024} MiB, it holds almost no '
                     'data and its peak is the process\'s own baseline (loader, C library, stack): those workloads '
                     'share one row, with each language\'s lowest and highest value and ratio. ' if small else '')
                  + (linking(lanes) if small and {'cpp', 'zig-port'} & set(lanes) else '')
                  + 'The geometric mean counts every workload.', memory]
    lines = []
    for lane, commands in builds(prep, lanes).items():
        lines += [f'- {NAMES[lane]}: {command}' + ('' if keys == every else f' ({rows_text(keys, every)})')
                  for command, keys in commands.items()]
    names = dict(tools, zig=f'zig {tools.get("zig")}' + (f' (LLVM {tools["zig_llvm"]})' if 'zig_llvm' in tools else ''))
    toolchain = ', '.join(names[k] for k in ('clang', 'libstdc++', 'rustc', 'cargo', 'go', 'zig', 'blood', 'ldd') if k in tools)
    isolation = ('plain machine: pinned to that CPU, other work not kept off it' if plain else
                 'shared host, bench mode (isolated CPU, cache and memory bandwidth)' if host.get('isolated') else
                 'shared host, CPU affinity only, no bench mode') if host else '—'
    policy = tools.get('cpu_policy', {})
    limits = [int(policy[k]) / 1e6 for k in ('scaling_min_freq', 'scaling_max_freq') if policy.get(k, '').isdecimal()]
    start = host.get('load', '—')
    end = chunks[-1].get('load_end', '—') if chunks else '—'
    peak = peak_load(data)
    free = [free_2m(host), free_2m(dict(memory=chunks[-1].get('memory_end'))) if chunks else None]
    parts += ['## How it was built and run',
              'Kova programs are optimised release builds with runtime safety checks on: each package manifest leaves '
              'the release settings at their defaults (`checks = true`, `optimize = "speed"`, `min_cpu` the '
              'baseline). Every program does the same task and prints the same output. Each is written the ordinary way '
              'in its language, with its standard library only and nothing tuned; where a workload names an '
              'algorithm, every program uses it. So `sort` uses each language\'s standard sort (`qsort` in C), and '
              '`map` and `lru` its standard hash map and containers; C has no hash map, so its programs use a plain '
              'open-addressing table.',
              '\n'.join([*lines,
              '- What each language checks at run time: ' + ' '.join(CHECKS[lane] for lane in CHECKS if lane in lanes),
              '- Target CPU: every lane builds for the baseline x86-64 instruction set (SSE2, no AVX): Kova by its '
              f'release default; {listed([NAMES[lane] for lane in defaults])} by their toolchains\' defaults '
              f'({", ".join(dict.fromkeys(TARGET[lane] for lane in defaults))}), which some of the commands above '
              'also state' + ('; Zig, which targets the building machine\'s CPU by default, by `-Dcpu=baseline`.'
                              if 'zig-port' in lanes else '.')
              + (' Blood uses `BLOOD_CPU=generic` instead of its x86-64-v3 default and the same Clang as C.'
                 if 'blood' in lanes else ''),
              '- Go runs with `GOMAXPROCS=1`, what Go itself picks on the one CPU the programs run on; its garbage '
              'collector\'s work still counts, as CPU time includes every thread.',
              f'- Toolchains: {toolchain}.',
              f'- Host: {cpu_model(tools)}; {tools["kernel"].split(" #")[0]}; timing CPU {tools.get("measurement_cpu", "—")}'
              + (f', governor {policy["scaling_governor"]}' if 'scaling_governor' in policy else '')
              + (f', {limits[0]:.2f}–{limits[1]:.2f} GHz' if len(limits) == 2 else '')
              + f'; {isolation}' + ('; test jobs held' if conf.get('hold_tests') else '') + '.',
              f'- Load at the start of timing: {start}; at the end: {load(end)}'
              + (f'; highest 1-minute load during timing {peak:.2f}' if peak is not None and not smoke else '')
              + (f' on {host["cpus"]} CPUs' if host.get('cpus') and not smoke else '') + '.',
              '- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing'
              + (', after bench mode compacted memory: ' if host.get('isolated') else ': ')
              + '; at the end: '.join('—' if n is None else f'{n:,}' for n in free)
              + f'. Fewer than {LOW_FREE_2M:,} reads as fragmented.']),
              *([] if smoke or data.get('peers') else between_rounds(data)),
              *system]
    return '\n\n'.join(parts) + '\n'
