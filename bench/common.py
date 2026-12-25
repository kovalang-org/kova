"""Shared measurement helpers: sample selection, tables, perf counters, host memory."""

import os
from pathlib import Path
import shutil
from statistics import median
import subprocess as sp
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
import kova_at  # noqa: E402


def executable(name):
    path = shutil.which(name)
    if not path:
        raise ValueError(f'executable not found: {name}')
    # Preserve argv[0]'s basename (e.g. clang vs clang++).
    return Path(path).absolute()


def measured(name):
    """A kova whose own speed or memory is to be measured: not a commit's first compiler, which another commit's code
    generator made (tools/kova_at.py)."""
    path = Path(name).absolute()
    stamp = path.resolve().parent.parent / 'REVISION'
    if stamp.is_file() and stamp.read_text().split('\n')[1:2] == [kova_at.FIRST]:
        raise SystemExit(f"{name} was compiled by another commit's code generator; to measure the compiler, get "
                         f'tools/kova_at.py --release-exact {stamp.read_text()[:9]}')
    return path


def capture(*args):
    return sp.check_output(args, text=True, env=dict(os.environ, LC_ALL='C')).strip()


def uptime():
    return capture('uptime')


PROC = Path('/proc')
HUGE_ORDER = 9  # one 2 MiB transparent huge page in 4 KiB pages
VMSTAT = ('compact_stall', 'compact_fail', 'thp_fault_alloc', 'thp_fault_fallback')
# A timing chunk is fragmented above one compaction stall or huge page fallback per second, and five in all. With free
# 2 MiB blocks, huge page faults don't stall; a fragmented host showed about five per second from other work, and over
# a hundred per second inside a Kova run, whose system time grew up to thirty times.
STALL_RATE, STALL_FLOOR = 1, 5


def memory():
    """Host memory now: free order-9+ blocks per zone in 2 MiB units, the kernel's compaction and transparent huge
    page counters, and a monotonic time; None without Linux's /proc files."""
    try:
        zones = {}
        for line in (PROC / 'buddyinfo').read_text().splitlines():
            words = line.split()  # Node 0, zone Normal, then free block counts by order
            zones[words[3]] = zones.get(words[3], 0) + sum(
                int(n) << (order - HUGE_ORDER) for order, n in enumerate(words[4:]) if order >= HUGE_ORDER)
        stats = dict(line.split() for line in (PROC / 'vmstat').read_text().splitlines())
        return dict(time=time.monotonic(), free_2m=zones, **{k: int(stats.get(k, 0)) for k in VMSTAT})
    except (OSError, ValueError, IndexError):
        return None


def stalls(chunk):
    """A timing chunk's counter deltas between its memory_start and memory_end, its seconds, and whether it was
    fragmented; None if either snapshot is missing. The counters are host-wide: other processes' stalls count too."""
    start, end = chunk.get('memory_start'), chunk.get('memory_end')
    if not (start and end):
        return None
    delta = {k: end[k] - start[k] for k in VMSTAT}
    seconds = end['time'] - start['time']
    events = delta['compact_stall'] + delta['thp_fault_fallback']
    return dict(delta, seconds=seconds, fragmented=events > max(STALL_FLOOR, STALL_RATE * seconds))


def isolation_required(mode):
    return mode in ('1', 'tight')


def refusal(label, chunk, mode):
    """Why timing stops after this chunk: it was fragmented and the bench mode setting requires isolation."""
    s = stalls(chunk)
    if not (isolation_required(mode) and s and s['fragmented']):
        return None
    return (f'{label}: host memory is fragmented ({s["compact_stall"]:,} compaction stalls and '
            f'{s["thp_fault_fallback"]:,} huge page fallbacks in {s["seconds"]:.0f} s); timing stopped because '
            f'KOVA_BENCH_MODE={mode} requires isolation. Retime with more memory free, or with KOVA_BENCH_MODE=auto '
            'to time anyway and flag the chunks.')


def memory_report(chunks, mode):
    """REPORT.md lines on host memory for [(label, chunk)] in timing order."""
    measured = [(label, s) for label, chunk in chunks if (s := stalls(chunk))]
    if not measured:
        return []
    first = next(c['memory_start'] for _, c in chunks if c.get('memory_start'))
    last = next(c['memory_end'] for _, c in reversed(chunks) if c.get('memory_end'))
    total = {k: sum(s[k] for _, s in measured) for k in VMSTAT}
    flagged = [(label, f'{s["seconds"]:.1f}', *(f'{s[k]:,}' for k in VMSTAT)) for label, s in measured if s['fragmented']]

    def free(snapshot):
        return ', '.join(f'{zone} {n:,}' for zone, n in snapshot['free_2m'].items())

    lines = ['## Host memory',
             f'Free 2 MiB blocks (order 9 and up) per zone at the start: {free(first)}; at the end: {free(last)}. '
             f'Host-wide during {len(measured)} timing chunks: {total["compact_stall"]:,} compaction stalls '
             f'({total["compact_fail"]:,} failed), {total["thp_fault_fallback"]:,} huge page fallbacks, '
             f'{total["thp_fault_alloc"]:,} huge page faults granted.']
    if flagged:
        stopped = ' Timing stopped after the first: bench mode was required.' if isolation_required(mode) else ''
        lines += [f'**Fragmented host: {len(flagged)} of {len(measured)} chunks** had more than {STALL_RATE} compaction '
                  f'stall or huge page fallback per second, and more than {STALL_FLOOR} in all. Kova\'s heap asks for '
                  'transparent huge pages, so its lanes there paid direct compaction as system time: read their CPU '
                  f'as inflated and retime them.{stopped}',
                  table('Chunk,Seconds,Compaction stalls,Failed,Huge pages granted,Huge page fallbacks', flagged)]
    return lines


def spread(values):
    mid = median(values)
    return (max(values) - min(values)) / mid if mid else 0


def values(samples, metric):
    """Per-operation values for variable-work rows (zoo batch), except peak RSS."""
    return [s[metric] / s['work'] if metric != 'max_rss_kib' and s.get('variable_work') else s[metric]
            for s in samples]


def chosen(result, lane, reps):
    """The last series' samples of a lane, or none if the lane failed or a round is missing. A row that records its
    own rounds (`reps`: --full times its long rows fewer) is read by those, else by the run's."""
    reps = result.get('reps', reps)
    series = len(result.get('spread', [])) - 1
    samples = [s for s in result['samples'] if s['lane'] == lane and s['series'] == series]
    if (lane in result.get('excluded', {}) or {lane, 'harness'} & result['errors'].keys()
            or sorted(s['round'] for s in samples) != list(range(reps))):
        return []
    return sorted(samples, key=lambda s: s['round'])


def pair(lanes, rep):
    split = rep % len(lanes)
    return lanes[split:] + lanes[:split]


def table(header, rows):
    def line(items):
        return '| ' + ' | '.join(str(x).replace('|', r'\|').replace('\n', ' ') for x in items) + ' |'
    columns = header.split(',')
    return '\n'.join([line(columns), line(['---'] * len(columns)), *(line(row) for row in rows)])


def ratio(a, b):
    return f'{a / b:.3f}×' if a is not None and b else '—'


def cell(numbers, unit=1):
    def fmt(value):
        x = value / unit
        return f'{x:.3g}' if 0 < x < .001 else f'{x:,.3f}'
    return f'{fmt(median(numbers))} [{fmt(min(numbers))}, {fmt(max(numbers))}]' if numbers else '—'


def counts(path, events, *, user_fallback=False):
    """Require 100% running as printed by perf, preserving any :u fallback."""
    result, missing = {}, set(events)
    for line in path.read_text().splitlines():
        cols = line.split(';')
        if len(cols) < 3:
            continue
        event = cols[2]
        requested = event.removesuffix(':u') if user_fallback and event not in events else event
        if requested not in events:
            continue
        if (requested not in missing or len(cols) < 5 or not cols[0].isdecimal()
                or float(cols[4]) != 100
                or (not event.removesuffix(':u').endswith('-misses') and int(cols[0]) == 0)):
            raise ValueError(f'invalid perf count in {path}: {line}')
        missing.remove(requested)
        result[event] = int(cols[0])
    if missing:
        raise ValueError(f'missing {missing} in {path}')
    return result


def perf(path, events, command):
    group = '{' + ','.join(events) + '}' if len(events) > 1 else events[0]
    return ['perf', 'stat', '--no-big-num', '-x;', '-o', path, '-e', group, '--', *command]
