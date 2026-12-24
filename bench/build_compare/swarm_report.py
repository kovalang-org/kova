#!/usr/bin/env python3
"""Render a lifecycle receipt (swarm.py) as Markdown tables, with `--headline SIZE K` one cell's small table, or with
`--readme` the project README's build tables. The real program (ape) gets a section of its own after the generated
program's."""

import argparse
import gzip
import json
import math
from functools import reduce
from pathlib import Path
from statistics import median
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from common import cell as spread, ratio, table  # noqa: E402
from ape import NAME  # noqa: E402
from swarm import DEFAULT_LANES, GENERATED_ONLY, LANES, MACHINE, SAMPLE_PERIOD, quoted  # noqa: E402
from results_summary import read_receipt  # noqa: E402
from headline_summary import row_cells  # noqa: E402

LANG_NAMES = {'go': 'Go', 'rust': 'Rust', 'kova': 'Kova'}
NAMES = {**LANG_NAMES, 'zig': 'Zig', 'cpp': 'C++', 'blood': 'Blood', 'go-trimpath': 'Go `-trimpath`',
         'rust-shared': 'Rust shared build dir'}
TUNED = {'go-trimpath': ' (tuned)', 'rust-shared': ' (tuned)'}
S, MIB = 10**9, 1024**2


def cpu(ops):
    return sum(o['user_us'] + o['sys_us'] for o in ops) * 1000  # ns, so `cell` divides by S


def p95(values):
    values = sorted(values)
    return values[math.ceil(.95 * len(values)) - 1]


def group(cells):
    """lane, size, k -> the cell's rounds."""
    out = {}
    for c in cells:
        out.setdefault((c['lane'], c['size'], c['k']), []).append(c)
    return out


def ops(c, phase, op, edits=None, kind=None):
    return [o for t in c[phase]['tasks'] for o in t['ops'] if o['op'] == op
            and (edits is None or (o['edit'] > 0) == edits) and (kind is None or o['kind'] == kind)]


def stats(rounds):
    """Pooled task samples and per-round group values over the rounds whose phase finished; empty lists for a
    phase that didn't finish in any round. `killed` counts the rounds per phase killed for memory, `failed` those in
    which a command failed."""
    k, step = rounds[0]['k'], rounds[0]['loop']  # the loop's step is a build or the test command
    dev = [c for c in rounds if 'failed' not in c['dev']]
    done = [c for c in rounds if 'failed' not in c['release']]
    measured = [c for c in done if 'disk' in c]
    looped = [c for c in dev if 'disk' in c]
    return dict(
        **disk_at(looped, 'dev', 'dev_'), **disk_at(measured, 'release', ''),
        killed=tuple(sum(lost(c[phase]) == 'killed' for c in rounds) for phase in ('dev', 'release')),
        failed=tuple(sum(lost(c[phase]) == 'failed' for c in rounds) for phase in ('dev', 'release')),
        task=[t['end_ns'] for c in dev for t in c['dev']['tasks']], wall=[c['dev']['wall_ns'] for c in dev],
        cpu=[cpu([o for t in c['dev']['tasks'] for o in t['ops']]) for c in dev],
        peak=[c['dev']['peak_bytes'] for c in dev],
        # Receipts from before process memory was sampled have none.
        proc=[c['dev']['process_peak_bytes'] for c in dev if 'process_peak_bytes' in c['dev']],
        rate=[k * 3600 * S / c['dev']['wall_ns'] for c in dev],
        first=[o['wall_ns'] for c in dev for o in ops(c, 'dev', step, False)],
        edit=[o['wall_ns'] for c in dev for o in ops(c, 'dev', step, True)],
        rwall=[c['release']['wall_ns'] for c in done],
        rcpu=[cpu([o for t in c['release']['tasks'] for o in t['ops'] if o['op'] == 'release']) for c in done],
        rpeak=[c['release']['peak_bytes'] for c in done],
        rproc=[c['release']['process_peak_bytes'] for c in done if 'process_peak_bytes' in c['release']],
        rbuild=[o['wall_ns'] for c in done for o in ops(c, 'release', 'release')],
        # At the task's end, each worktree's allocated bytes split into sources and what the tool wrote, and the built
        # main checkout's output. Receipts from before disk was measured have none.
        sources=[w['release']['sources']['blocks'] for c in measured for w in c['disk']['worktrees']],
        output=[w['release']['tool']['blocks'] for c in measured for w in c['disk']['worktrees']],
        repo=[c['disk']['repo']['tool']['blocks'] for c in measured],
        # Retries per worktree add; receipts from before adds were retried have none.
        adds=[o.get('retries', 0) for c in dev for o in ops(c, 'dev', 'worktree')])


# Where a cell keeps the reading of its worktrees and machine-level state together, after each phase.
TOGETHER = dict(dev='dev_on_disk', release='on_disk')


def shares(c):
    """Whether a cell's worktrees and machine-level state share extents, so that their single readings don't add up to
    what the disk holds: at the task's end, the single ones don't come to exactly the one taken together. None where the
    cell has no such reading, as when its release builds failed."""
    if TOGETHER['release'] not in c['disk']:
        return None
    alone = [*(w['release'] for w in c['disk']['worktrees']), c['disk']['machine']['release']]
    return sum(u['on_disk']['disk'] for u in alone if u) != c['disk'][TOGETHER['release']]['disk']


def unread(s, prefix=''):
    """Whether a cell's worktrees were read on disk but their total wasn't: their single readings don't add up."""
    return bool(s[prefix + 'worktree_here'] and not s[prefix + 'total_here'])


def disk_at(rounds, phase, prefix):
    """Disk at the end of a phase ('dev': the development loop, before the release builds; 'release': the task's
    end), its keys prefixed. Allocated bytes: each worktree (its sources and what the tool wrote), the machine-level
    state's growth over the K tasks, and per round the K worktrees with that growth. With `_here`, what the disk holds
    for the same files after compression, where the run could read it (`compsize`): the K worktrees and the
    state were also read together, so an extent they share counts once in the total. Older receipts have that reading
    at the task's end only: their total after the development loop is the sum of the single ones, or none where the
    worktrees share extents in any round (`shares`), which that sum counts once each. `unchecked` holds the rounds of
    such a sum where no round could tell. Receipts from before disk was measured, or from a host that can't read it compressed, have
    none."""
    def worktrees(c):
        return [w[phase] for w in c['disk']['worktrees']]

    def setup(c):
        return c['disk']['machine']['setup'] or {}  # empty: the lane keeps no machine-level state

    def grown(c, unit='blocks'):
        state = c['disk']['machine']
        if not state['setup']:
            return 0
        return (state[phase]['on_disk']['disk'] - state['setup']['on_disk']['disk'] if unit == 'here' else
                state[phase]['blocks'] - state['setup']['blocks'])

    def allocated(w):
        return w['sources']['blocks'] + w['tool']['blocks']

    together = TOGETHER[phase]
    shared = {shares(c) for c in rounds}
    totalled = [c for c in rounds if together in c['disk'] or phase == 'dev'
                and all('on_disk' in w for w in worktrees(c)) and (not setup(c) or 'on_disk' in setup(c))
                and True not in shared]
    total_here = [c['disk'][together]['disk'] - setup(c).get('on_disk', {}).get('disk', 0) if together in c['disk'] else
                  sum(w['on_disk']['disk'] for w in worktrees(c)) + grown(c, 'here') for c in totalled]
    return {prefix + key: values for key, values in dict(
        worktree=[allocated(w) for c in rounds for w in worktrees(c)],
        machine=[grown(c) for c in rounds if setup(c)],
        total=[sum(map(allocated, worktrees(c))) + grown(c) for c in rounds],
        worktree_here=[w['on_disk']['disk'] for c in rounds for w in worktrees(c) if 'on_disk' in w],
        machine_here=[grown(c, 'here') for c in rounds if 'on_disk' in setup(c)],
        total_here=total_here,
        unchecked=[c['round'] for c in totalled if together not in c['disk'] and shared == {None}]).items()}


def retried(name, s, k=None):
    """A line naming the cell's worktree adds that took more than one try, or '' when none did."""
    n, tries = sum(1 for r in s['adds'] if r), sum(s['adds'])
    at = f' at K={k}' if k is not None else ''
    return (f'\n\n{name}{at}: {n} of {len(s["adds"])} worktree adds retried ({tries} retr{"y" if tries == 1 else "ies"}), '
            f'on the task\'s clock.' if n else '')


def num(values, unit, f=median):
    return f'{f(values) / unit:,.3f}' if values else '—'


def cell(values, unit=1):
    """Median [min, max] of the rounds' values; one round's value alone."""
    return spread(values, unit) if len(values) > 1 else num(values, unit)


def lost(phase):
    """Why a phase didn't finish: 'failed' (a command failed or printed the wrong output), 'killed' (out of
    memory), or None: it finished."""
    return None if 'failed' not in phase else 'failed' if 'failures' in phase else 'killed'


def unfinished(s, rounds, phase=None):
    """What a row's label says of the rounds whose phase didn't finish. By default, of either: a development loop
    that didn't finish ends its cell; where only the release builds didn't, the label names them."""
    what = ''
    if phase is None:
        phase = 0 if s['killed'][0] or s['failed'][0] else 1
        what = 'release builds: ' if phase else ''
    killed, failed = s['killed'][phase], s['failed'][phase]
    return (f' ({what}killed, out of memory, in {killed} of {rounds} rounds)' if killed else '') + (
        f' ({what}a command failed in {failed} of {rounds} rounds)' if failed else '')


def failures(data):
    """Every failed step in the receipt's cells, or '' when none failed. A failed development loop or release build
    leaves that phase of its cell out of the tables; a failed split step leaves out only that step."""
    rows = []
    for c in data['cells']:
        for f in c.get('failures', ()):
            step = f['step']
            what = step['op'] + (f', edit {step["edit"]} ({step["kind"]})' if step['edit'] else
                                 f' ({step["kind"]})' if step['kind'] else '')
            error = f['failed'].replace('\n', ' ').replace('|', '\\|')
            rows.append([NAMES[c['lane']], c['size'], c['k'], c['round'] + 1, f['phase'],
                         '—' if f['task'] is None else f['task'], what, error[:300], f'{c["logs"]}/{f["log"]}' if f['log'] else c['logs']])
    return table('Lane,Program,K,Round,Phase,Task,Step,Error,Log', rows) if rows else ''


STEP = {'build': 'build', 'test': 'test run'}  # what follows each edit, per loop
STEPS = {'build': 'builds', 'test': 'test runs'}


def lifecycle(data, size):
    cells = group(data['cells'])
    rows, release, notes = [], [], ''
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in ordered(data):
            if (lane, size, k) not in cells:
                continue
            s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])
            notes += retried(NAMES[lane], s, k)

            def vs(key):
                return versus(lane, s, base, key)

            rows.append([NAMES[lane] + unfinished(s, n, 0), k, num(s['task'], S) + vs('task'),
                         num(s['task'], S, p95), cell(s['wall'], S), cell(s['cpu'], S) + vs('cpu'),
                         cell(s['peak'], MIB) + vs('peak'), cell(s['proc'], MIB) + vs('proc'),
                         f'{median(s["rate"]):,.0f}' if s['rate'] else '—', num(s['first'], S),
                         num(s['edit'], S)])
            release.append([NAMES[lane] + unfinished(s, n, 1), k, cell(s['rwall'], S),
                            cell(s['rcpu'], S) + vs('rcpu'), cell(s['rpeak'], MIB) + vs('rpeak'),
                            cell(s['rproc'], MIB) + vs('rproc'), num(s['rbuild'], S)])
    step = STEP[data['loop']]
    head = ('Lane,K,Task wall s (median),Task wall s (p95),Wall to last s,Total CPU s,Group peak MiB,'
            f'Group peak process memory MiB,Tasks/hour,First {step} s (median),Edit {step} s (median)')
    return (table(head, rows) + notes,
            table('Lane,K,Wall to last s,Total CPU s,Group peak MiB,Group peak process memory MiB,'
                  'Build wall s (median)', release))


def here(data):
    """The on-disk columns' label, naming the filesystem and its compression; None when no cell has them."""
    if not any('on_disk' in c.get('disk', {}) for c in data['cells']):
        return None
    machine = data['machine']
    compression = machine['compression']
    return f'on disk here ({machine["filesystem"]} {compression if compression != "none" else "uncompressed"})'


def disk(data, size):
    cells = group(data['cells'])
    label = here(data)
    rows = []
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in ordered(data):
            if (lane, size, k) not in cells:
                continue
            s = stats(cells[(lane, size, k)])

            def vs(key):
                return num(s[key], MIB) + versus(lane, s, base, key)

            rows.append([NAMES[lane], k, num(s['sources'], MIB), num(s['output'], MIB), vs('worktree'),
                         *([vs('worktree_here')] if label else []), vs('machine'),
                         *([vs('machine_here')] if label else []), num(s['repo'], MIB)])
    return table('Lane,K,Sources per worktree MiB,Tool output per worktree MiB,Worktree MiB,'
                 + (f'Worktree {label} MiB,' if label else '') + 'Machine-level growth MiB,'
                 + (f'Machine-level growth {label} MiB,' if label else '') + 'Main checkout output MiB', rows)


def versus(lane, s, base, key, f=median, how=ratio):
    if lane == 'kova' or base is None or not s[key] or not base[key]:
        return ''
    return ' · ' + how(f(s[key]), f(base[key]))


def ordered(data):
    """The receipt's lanes in the order every table shows them (LANES), whatever order they ran in."""
    return [lane for lane in LANES if lane in data['lanes']]


def figures(data, size, k, fmt=num, rate=lambda v: f'{median(v):,.0f}' if v else '—', how=ratio,
            mark=lambda lane: '', each=None):
    """One cell, a row per lane that ran in it, with ratios against Kova: the numbers a summary quotes. Also the
    lanes that didn't run in it, and a line per lane whose worktree adds were retried. `fmt` renders a value per
    round, `each` (by default `fmt`) one per worktree, pooled over the rounds."""
    each = each or fmt
    cells = group(data['cells'])
    base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
    rows, absent, notes = [], [], ''
    for lane in ordered(data):
        if (lane, size, k) not in cells:
            absent.append(lane)
            continue
        s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])

        def vs(key):
            return versus(lane, s, base, key, how=how)

        # These lanes keep their compiled code in the worktree only: no machine-level state to grow.
        none = MACHINE[lane] is None and s['worktree']
        notes += retried(NAMES[lane] + TUNED.get(lane, ''), s)
        rows.append([NAMES[lane] + TUNED.get(lane, '') + mark(lane) + unfinished(s, n),
                     fmt(s['wall'], S) + vs('wall'), rate(s['rate']) + vs('rate'), fmt(s['cpu'], S) + vs('cpu'),
                     fmt(s['peak'], MIB) + vs('peak'), fmt(s['proc'], MIB) + vs('proc'),
                     each(s['worktree'], MIB) + vs('worktree'), fmt(s['machine'], MIB) + vs('machine') if not none
                     else 'none'])
    return rows, absent, notes


def written(test, extra=()):
    """What a worktree holds besides its sources when its task ends, per loop."""
    if extra:
        return ('what the test commands and the release build wrote' if test else 'what both build modes wrote')
    if test:
        return ('what the test commands and the release build wrote (Rust\'s test builds and its release profile; '
                'Kova\'s and Go\'s release executable: `kova test` and `go test` write nothing there)')
    return ('every build\'s output (both profiles for Rust, both tiers for Kova; Go\'s release build replaces its '
            'binary)')


def machine_caches(extra):
    return ('Go keeps its compiled packages there; default Cargo keeps none'
            + ('; Zig keeps its global cache there' if 'zig' in extra else '')
            + ('; C++ keeps none' if 'cpp' in extra else '')
            + ('; Blood keeps compiled objects there' if 'blood' in extra else ''))


def columns(test, extra=()):
    return (
        'Wall, tasks per hour (K × 3,600 / wall), CPU and the two group peaks of memory (all K together) cover the '
        'development loop, not the release builds. Group peak is the most memory charged to the tasks at once: '
        'their processes\' memory, the kernel\'s on their behalf and the page cache of the files they read and '
        'write, which the kernel could drop under pressure. Group peak process memory is the part the processes '
        'hold themselves: their heaps and stacks, their in-memory files and shared memory (Kova sends each program '
        'or test it runs to a helper in an in-memory file) and the kernel\'s stacks and page tables for them, '
        'without the page cache of files on disk or the kernel\'s other memory; it is read every '
        f'{SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound: a spike between two reads is missed. Disk is '
        f'allocated bytes when the tasks end: one worktree with its sources and {written(test, extra)}, and what '
        f'the K tasks added to the cache each tool keeps outside the worktree ({machine_caches(extra)}).')


RATIOS = ('Ratios are lane / Kova: above 1× costs more than Kova, except tasks per hour, where below 1× finishes '
          'fewer.')
FIGURES = ('Lane,Wall to last task s,Tasks/hour,Total CPU s,Group peak MiB,Group peak process memory MiB,'
           'Disk per worktree MiB,Machine-level disk MiB')
SHARED = 'worktrees sharing one Cargo build directory get each other\'s binaries, so it runs at K=1 only'


def native_lanes(data, size):
    return {c['lane'] for c in data['cells'] if c['size'] == size and c['lane'] in GENERATED_ONLY}


def program_lines(lines, extra):
    return (f'{lines["kova"]:,} lines of Kova ('
            + ', '.join(f'{lines[lang]:,} of {NAMES[lang]}' for lang in languages(extra) if lang != 'kova') + ')')


def languages(extra):
    """The default lanes a program was written for: Zig, C++ and Blood only where they ran on it."""
    return [lang for lang in DEFAULT_LANES if lang not in GENERATED_ONLY or lang in extra]


def test_step(extra):
    return 'the test command alone, without a separate program build' if extra else 'the tests alone, with no build'


def headline(data, size, k):
    """One cell, a row per lane: the numbers a one-line summary quotes, with ratios against Kova."""
    if size == NAME:
        raise SystemExit('the headline is a cell of the generated program; ape has its own section')
    cells = group(data['cells'])
    if ('kova', size, k) not in cells:
        raise SystemExit(f'no Kova cell at {size}, K={k}')
    rows, missing, notes = figures(data, size, k)
    absent = [NAMES[lane] + (f': {SHARED}' if lane == 'rust-shared' else '') for lane in missing
              if size != 'hello' or lane in GENERATED_ONLY]
    extra = native_lanes(data, size)
    rounds = len(cells[('kova', size, k)])
    test = data['loop'] == 'test'
    tests = f' and {data["tests"][size]:,} tests' if test and 'tests' in data else ''
    machine, tools = data['machine'], data['tools']
    caption = (
        f'{k} tasks at once on one repository of {program_lines(data["lines"][size], extra)}{tests}, '
        'standard library only. A task adds a git worktree, '
        f'{"runs the tests" if test else "builds"}, then makes 20 edits, each followed by '
        f'{test_step(extra) if test else "a build"}, and ends with a release build. '
        + ('The lanes run' if extra else 'Go and Rust run')
        + ' with their defaults; rows marked tuned change one setting a Go or Rust user might. '
        f'{columns(test, extra)} Median of {rounds} round{"s" if rounds > 1 else ""}. {RATIOS} '
        f'{machine["cpu"]}, {len(machine["cpus"])} logical CPUs; {tools["go"]}; {tools["rustc"].splitlines()[0]}; '
        + (f'Zig {tools["zig"]}; ' if 'zig' in extra else '')
        + ('; '.join(cpp_tools(tools)) + '; ' if 'cpp' in extra else '')
        + (blood_tool(tools)[0] + '; ' if 'blood' in extra else '')
        + f'Kova repository at {tools["repo_head"][:12]}. Full tables and fairness notes: '
        f'[build comparison](bench/build_compare/REPORT.md).')
    note = ''.join(f'\n\nNot run in this cell: {a}.' for a in absent)
    return caption + '\n\n' + table(FIGURES, rows) + notes + note


# The project README's build table: the default lanes, and which memory its peak row shows. 'group' is the
# development loop's group peak, the page cache of the files the tasks read and write included; 'process' is what the
# processes hold alone. Each choice: its key and its row's label.
README_LANES = DEFAULT_LANES
README_MEMORY = 'process'
MEMORY = {'group': ('peak', 'Peak memory (page cache included)'), 'process': ('proc', 'Peak memory')}
GIB = 1024 * MIB


def seconds(ns):
    return f'{sig(ns / S)} s'


def gib(n):
    return f'{sig(n / GIB)} GiB'


def mib(n):
    return f'{sig(n / MIB)} MiB'


def readme(data, memory=README_MEMORY):
    """The project README's build table: the widest K at once on the quoted size, every row the development loop's,
    disk at its end. Each value is the median of the rounds with its ratio to Kova's in brackets, the lowest bold. A line
    under the table says why a lane's compressed disk is `not read`, and whose is a sum that couldn't be checked."""
    size, k = quoted(data['sizes']), max(data['widths'])
    cells = group(data['cells'])
    lanes = [lane for lane in README_LANES if (lane, size, k) in cells]
    s = {lane: stats(cells[(lane, size, k)]) for lane in lanes}
    peak, label = MEMORY[memory]
    machine = data['machine']
    rows = [('Wall time', 'wall', seconds), ('CPU time', 'cpu', seconds), (label, peak, gib),
            ('Disk (uncompressed)', 'dev_total', mib)]
    # What this host's compressing disk holds for the same files, where every lane read it: `zstd:1` is named zstd.
    gaps = [lane for lane in lanes if unread(s[lane], 'dev_')]
    if machine.get('compression', 'none') != 'none' and all(s[lane]['dev_worktree_here'] for lane in lanes):
        rows.append((f'Disk ({machine["filesystem"]}, {machine["compression"].split(":")[0]})', 'dev_total_here', mib))
    lines = ['| | ' + ' | '.join(NAMES[lane] for lane in lanes) + ' |',
             '| --- |' + ' --- |' * len(lanes)]
    for name, key, fmt in rows:
        without = gaps if key == 'dev_total_here' else []
        if missing := [NAMES[lane] for lane in lanes if not s[lane][key] and lane not in without]:
            raise SystemExit(f'{", ".join(missing)}: no {name.lower()} at {size}, K={k}')
        shown = row_cells({lane: median(s[lane][key]) for lane in lanes if lane not in without}, fmt, lanes, 'kova')
        lines.append(f'| {name} | ' + ' | '.join('not read' if lane in without else value
                                                 for lane, value in zip(lanes, shown)) + ' |')
    if len(rows) > 4 and (notes := [
            *(f'{NAMES[lane]}\'s do share data, so its total in the last row is not read' for lane in gaps),
            *(f'{NAMES[lane]}\'s couldn\'t be checked, so its total there may be too high'
              for lane in lanes if s[lane]['dev_unchecked'])]):
        lines += ['', f'Reading worktrees one at a time counts data they share more than once. {"; ".join(notes)}.']
    return '\n'.join(lines)


def edits(data, sizes, k=1):
    """The loop's step (a build, or the test command) medians by kind, first and after each kind of edit, wall and
    CPU, at width k."""
    cells = group(data['cells'])
    rows = []
    for size in sizes:
        for lane in ordered(data):
            rounds = [c for c in cells.get((lane, size, k), []) if 'failed' not in c['dev']]
            if not rounds:
                continue
            row = [NAMES[lane], size]
            for edited, kind in ((False, None), (True, 'leaf'), (True, 'core'), (True, 'signature')):
                found = [o for c in rounds for o in ops(c, 'dev', data['loop'], edited, kind)]
                row.append(f'{median(o["wall_ns"] for o in found) / S:.3f} / '
                           f'{median((o["user_us"] + o["sys_us"]) for o in found) / 1e6:.3f}' if found else '—')
            rows.append(row)
    return table(f'Lane,Size,First {STEP[data["loop"]]},Leaf body edit,Core body edit,Core signature edit',
                 rows) if rows else ''  # no cell at width k


def floor(data):
    """Kova: a hello task's CPU (the fixed floor of the same commands) against each size's task CPU, per K."""
    cells = group(data['cells'])
    rows = []
    for k in data['widths']:
        hello = cells.get(('kova', 'hello', k))
        if not hello:
            continue
        h = median(stats(hello)['cpu']) / k
        for size in data['sizes']:
            if size in ('hello', NAME) or ('kova', size, k) not in cells or not (cpus := stats(cells[('kova', size, k)])['cpu']):
                continue
            t = median(cpus) / k
            rows.append([size, k, f'{h / S:.3f}', f'{t / S:.3f}', f'{100 * h / t:.0f}%', f'{(t - h) / S:.3f}'])
    return table('Size,K,Hello task CPU s,Task CPU s,Floor share,Grows with the program s',
                 rows) if rows else ''  # no hello cell


KINDS = ('first', 'leaf', 'core', 'signature')


def tests_ran(rounds, kind):
    """How many tests the development loop's test commands after one kind of edit ran: median [min, max] of all the
    program's tests, over the rounds whose loop finished; None where none recorded it (a receipt from before the
    count, or the build loop)."""
    found = [o for c in rounds if 'failed' not in c['dev'] for o in ops(c, 'dev', 'test', kind=kind)
             if 'tests_run' in o]
    counts = [o['tests_run'] for o in found]
    return f'{median(counts):.0f} [{min(counts)}, {max(counts)}] of {found[0]["tests"]}' if found else None


def ran(data, size=NAME, widths=None):
    """Tests that ran per test command of the development loop, by what came before it, per lane and K: `go test`
    replays a package's passing result when its inputs are unchanged, `kova test` a passing test that takes no real
    `Io` and whose code is unchanged, `cargo test` nothing. Empty when no cell of the size recorded a count."""
    cells = group(data['cells'])
    rows = []
    for k in widths or data['widths']:
        for lane in ordered(data):
            row = [tests_ran(cells.get((lane, size, k), []), kind) for kind in KINDS]
            if any(row):
                rows.append([NAMES[lane], k, *(c or '—' for c in row)])
    return table('Lane,K,First run in the worktree,After a leaf edit,After a core edit,After a signature edit',
                 rows) if rows else ''


def split(data):
    """The separate step after each cell: per edit, the build, the command that builds the tests without running
    any, then the test command. Medians over the cell's three edits and its rounds; wall s / CPU s."""
    cells = group(data['cells'])
    rows = []

    def pair(records):
        return (f'{median(r["wall_ns"] for r in records) / S:.3f} / '
                f'{median(r["user_us"] + r["sys_us"] for r in records) / 1e6:.3f}') if records else '—'

    for k in data['widths']:
        for lane in ordered(data):
            steps = [s for c in cells.get((lane, NAME, k), []) for s in c.get('split', ())]
            if not steps:
                continue
            tests = [s['test'] for s in steps]
            built = [s['tests_build'] for s in steps if 'tests_build' in s]
            rows.append([NAMES[lane], k, pair([s['build'] for s in steps]),
                         pair(built) if built else 'none: one command builds and runs', pair(tests),
                         f'{median(t["tests_run"] for t in tests):.0f} of {tests[0]["tests"]}'])
    return table('Lane,K,Build,Build the tests only,Then the test command,Tests run', rows)


def about_real(data):
    """What ape is, its size, its edits and the end-to-end check, in one paragraph."""
    info = data[NAME]
    lines = ', '.join(f'{LANG_NAMES[lang]} {n["program"]:,} and {n["tests"]:,} ({info["tests"][lang]} tests)'
                      for lang, n in info['lines'].items())
    oracle = '; '.join(f'{NAMES[lane]}: development {result["dev"]}, release {result["release"]}'
                       for lane, result in info['oracle'].items())
    red = [NAMES[lane] for lane, result in info['oracle'].items() if 'fail' in result.values()]
    return (
        f'ape, a command-line task board kept as Markdown files in a git repository (github.com/AaronCQL/ape, MIT): '
        f'the Go original and its Rust and Kova ports, standard library only. Lines of program and of unit tests '
        f'(nonblank, noncomment): {lines}. Each task makes 20 edits, the same in every language: 12 to messages '
        f'of the board module\'s `Build`, which only the commands use, 4 to messages of the `task` module, which the '
        f'board and the commands use, and 4 that add or remove a parameter of `task`\'s ID list function with every '
        f'caller; each edit updates the unit test that checks it. The original\'s end-to-end suite against each '
        f'lane\'s unedited builds: {oracle}.' + (f' Not timed, failing it: {", ".join(red)}.' if red else ''))


REPLAYS = ('Each tool\'s default replays passing tests its own way, so the lanes\' test commands run different numbers '
           'of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that '
           'takes no real `Io` and whose code is unchanged, `cargo test` none. Kova\'s replays and those of Go with '
           '`-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.')


def real(data):
    """The section for ape: what it is, its size, the end-to-end check, then the generated program's tables."""
    dev, release = lifecycle(data, NAME)
    return (
        f'## The real program: ape\n\n{about_real(data)}\n\n'
        f'### ape: development loop\n\n{dev}\n\n### ape: release build at the end\n\n{release}\n\n'
        f'{disk_section(data, NAME, NAME)}\n\n'
        + (f'### ape: {STEPS[data["loop"]]} by edit kind at K=1 (median wall s / CPU s)\n\n{kinds}\n\n'
           if (kinds := edits(data, [NAME])) else '') +
        f'### ape: tests run per test command (median [min, max] of all)\n\n{REPLAYS}\n\n{ran(data)}\n\n'
        f'### ape: the test command, its tests built apart (median wall s / CPU s)\n\n'
        f'Measured after the tasks, off the clock, in one worktree per cell: three more edits, each followed by the '
        f'build, the command that builds the tests without running them (`go test -run=^$ ./...`, '
        f'`cargo test --offline --no-run`; `kova test` has none) and then the test command, whose cost is then '
        f'mostly running the tests. For Kova it is the whole command.\n\n{split(data)}\n')


# The page for a headline receipt (swarm.py --headline): one round, so no ranges, and no more digits than one
# reading carries.
# A cell is marked when the host's other processes used more than this share of its CPU time meanwhile. On the
# 12-CPU host it was written on, a desktop session's own processes and services read 1–2% over 10 s windows; one
# process that keeps one CPU busy reads 8%.
OTHERS = .05
RESULTS = Path(__file__).resolve().parent.parent / 'results'
# The published headline: Kova, Go and Rust in one run, Zig and C++ in a second of the same compiler and checkout; then
# Kova alone with a later compiler, whose cells replace the first run's, and Blood alone.
PUBLISHED = (RESULTS / 'swarm-headline.json.gz', RESULTS / 'swarm-headline-zig-cpp.json.gz')
PUBLISHED_LATER = (RESULTS / 'swarm-headline-kova.json.gz', RESULTS / 'swarm-headline-blood.json.gz')


def sig(x, n=3):
    """x to n significant figures, with thousands separators."""
    if not x:
        return '0'
    digits = n - 1 - math.floor(math.log10(abs(x)))
    return f'{round(x, digits):,.{max(digits, 0)}f}'


def three(values, unit=1):
    return sig(median(values) / unit) if values else '—'


def rounds3(values, unit=1):
    """The rounds' median [lowest, highest] to three significant figures; one round's value alone."""
    if len(values) < 2:
        return three(values, unit)
    return f'{sig(median(values) / unit)} [{sig(min(values) / unit)}, {sig(max(values) / unit)}]'


def listed(words):
    words = list(words)
    return ' and '.join([', '.join(words[:-1]), words[-1]] if len(words) > 1 else words)


def covered(data, cells=None):
    """The cells of a receipt (or the given ones), in words: per program, which lanes ran with how many tasks at once;
    programs measured alike share a clause, the quoted size first."""
    cells = group(data['cells'] if cells is None else cells)
    top = quoted(data['sizes'])
    clauses = {}
    for size in sorted(data['sizes'], key=lambda size: size != top):
        by_widths = {}
        for lane in ordered(data):
            ks = tuple(sorted(k for k in data['widths'] if (lane, size, k) in cells))
            if ks:
                by_widths.setdefault(ks, []).append(NAMES[lane])
        if by_widths:
            what = listed(f'{listed(lanes)}{" alone" if len(by_widths) == 1 and len(lanes) == 1 else ""} with '
                          f'{listed(map(str, ks))} task{"s" if ks != (1,) else ""} at once'
                          for ks, lanes in by_widths.items())
            clauses.setdefault(what, []).append(size)

    def programs(sizes):
        generated = [size for size in sizes if size != NAME]
        return listed([*([f'the {listed(generated)} program{"s" if len(generated) > 1 else ""}'] if generated else []),
                       *([NAME] if NAME in sizes else [])])

    return '; '.join(f'{programs(sizes)}: {what}' for what, sizes in clauses.items())


def times(a, b):
    return f'{sig(a / b, 2)}×' if a is not None and b else '—'


def pair(walls, cpus):
    """Median wall s / median CPU s of some steps."""
    return f'{sig(median(walls) / S)} / {sig(median(cpus) / S)}' if walls else '—'


def others(phase):
    """The share of the host's CPU time that processes outside the cell used while the phase ran, or None."""
    if 'other_cpu_us' not in phase:
        return None
    return phase['other_cpu_us'] * 1000 / (phase['wall_ns'] * phase['host_cpus'])


def marks(data):
    """lane, size, k -> why the cell ran beside other work: a heavy.sh ticket holder before, during or after it, or
    processes outside it using more than OTHERS of the host's CPU time during its development loop or release builds."""
    out = {}
    for c in data['cells']:
        why = []
        holders = sorted({*c.get('holders_before', ()), *c.get('holders_after', ())})
        if holders or c.get('holding_events'):
            why.append('a job held a `heavy.sh` ticket' + (f' ({"; ".join(holders)})' if holders else ''))
        for phase, name in ('dev', 'development loop'), ('release', 'release builds'):
            share = others(c[phase])
            if share is not None and share > OTHERS:
                why.append(f'other processes used {share:.1%} of the host\'s CPU time during its {name}')
        if why:
            out.setdefault((c['lane'], c['size'], c['k']), []).extend(why)
    return out


def widths(data, size, marked):
    """Wall, CPU and process memory of the default lanes at each width, ratios against Kova at the same width."""
    cells = group(data['cells'])
    rows = []
    for k in sorted(data['widths']):
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in DEFAULT_LANES:
            if (lane, size, k) not in cells:
                continue
            s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])
            rows.append([k, NAMES[lane] + (' †' if (lane, size, k) in marked else '') + unfinished(s, n),
                         *(rounds3(s[key], unit) + versus(lane, s, base, key, how=times)
                           for key, unit in (('wall', S), ('cpu', S), ('proc', MIB)))])
    return table('Tasks at once,Lane,Wall to last task s,Total CPU s,Group peak process memory MiB', rows)


EDITS = (5, 10, 20)


def phases(data, size, k):
    """Median wall s / CPU s of each step of a task at width k, per lane, and of tasks of 5, 10 and 20 edits summed
    from each task's own steps. The step after each edit is the loop's (data['loop']): a build, which counts with the
    run of its binary that checks it, or the test command. Then, where the receipt counts them, the tests each test
    command ran (median [min, max] of all)."""
    cells = group(data['cells'])
    lanes = [lane for lane in ordered(data) if (lane, size, k) in cells]
    step = data['loop']
    rows, counted = {}, {}
    for lane in lanes:
        steps, tasks, release = {}, [], []
        for c in cells[(lane, size, k)]:
            if 'failed' not in c['dev']:
                for t in c['dev']['tasks']:
                    total = {}
                    for o in t['ops']:
                        role = {'check': 'build'}.get(o['op'], o['op'])
                        cost = total.setdefault((o['edit'], o['kind'], role), [0, 0])
                        cost[0] += o['wall_ns']
                        cost[1] += (o['user_us'] + o['sys_us']) * 1000
                    tasks.append(total)
                    for key, cost in total.items():
                        steps.setdefault(key[1:], []).append(cost)
            if 'failed' not in c['release']:
                release += [[sum(o['wall_ns'] for o in t['ops']), sum(o['user_us'] + o['sys_us'] for o in t['ops'])
                             * 1000] for t in c['release']['tasks']]

        def cell(costs):
            return pair([w for w, _ in costs], [c for _, c in costs])

        out = [cell(steps.get((None, 'worktree'), []))] + [cell(steps.get((kind, step), [])) for kind in KINDS]
        out.append(cell(release))
        for n in EDITS:
            out.append(cell([[sum(v[i] for (edit, _, _), v in t.items() if edit is None or edit <= n)
                              for i in (0, 1)] for t in tasks]))
        rows[lane] = out
        counted[lane] = [tests_ran(cells[(lane, size, k)], kind) for kind in KINDS]
    labels = ['Add the worktree (`git worktree add`)', f'First {STEP[step]} in the new worktree',
              *(f'{what}: {"tests" if step == "test" else "build"}'
                for what in ('Leaf-body edit', 'Core-body edit', 'Core-signature edit')),
              'Release build at the end', *(f'Task of {n} edits' for n in EDITS)]
    if any(any(counts) for counts in counted.values()):  # the test loop, in a receipt that counts the tests
        labels += [f'Tests run: {what}' for what in ('first test run', 'after a leaf-body edit',
                                                     'after a core-body edit', 'after a core-signature edit')]
        for lane in lanes:
            rows[lane] += [count or '—' for count in counted[lane]]
    return table('Step,' + ','.join(NAMES[lane] + TUNED.get(lane, '') for lane in lanes),
                 [[label, *(rows[lane][i] for lane in lanes)] for i, label in enumerate(labels)])


def disk_totals(data, size, k, phase):
    """At the end of a phase ('dev_': the development loop; '': the task, after its release build): per worktree,
    what the K tasks added outside the worktrees, and the two together."""
    cells = group(data['cells'])
    label = here(data)
    rows, base = [], None
    for lane in ordered(data):
        if (lane, size, k) not in cells or not (s := stats(cells[(lane, size, k)]))[phase + 'total']:
            continue
        base = s if lane == 'kova' else base

        def vs(key):  # a worktree's bytes pooled over the rounds' worktrees; the rest per round
            key = phase + key
            if key == phase + 'total_here' and unread(s, phase):
                return 'not read'
            return (three if 'worktree' in key else rounds3)(s[key], MIB) + versus(lane, s, base, key, how=times)

        def both(key):  # allocated bytes, then what this disk holds where the receipt has it
            return [vs(key), vs(key + '_here')] if label else [vs(key)]

        rows.append([NAMES[lane] + TUNED.get(lane, ''), *both('worktree'),
                     *(both('machine') if s[phase + 'machine'] else ['none'] * len(both('machine'))), *both('total')])

    def heads(head):
        return [head, label.capitalize() + ' MiB'] if label else [head]

    return table(','.join(['Lane', *heads('Per worktree MiB'), *heads(f'Added outside the worktrees by {k} tasks MiB'),
                           *heads(f'Total for {k} tasks MiB')]), rows)


def on_disk(data):
    """What the on-disk columns count, or '' when the receipt has none."""
    label = here(data)
    if not label:
        return ''
    zig = 'zig' in data['lanes']
    return ('Allocated bytes are uncompressed: what a filesystem that doesn\'t compress (ext4; APFS and NTFS by '
            f'default) holds for these files. {label.capitalize()}: what this host\'s disk holds for the same files '
            'after its filesystem compressed them, an extent shared between files (a copy the filesystem cloned) '
            f'counted once, read with `compsize`. {"Three" if zig else "Two"} things weigh on it beside the files\' '
            'contents. Go\'s linker reserves its executable\'s space before writing it, and btrfs doesn\'t compress '
            'data written into reserved space; each cell keeps its temporary files on the same disk, so `go build` '
            'moves the executable into the worktree as the linker wrote it, uncompressed (with temporary files on '
            'another filesystem, such as a `/tmp` in memory, `go build` copies it and the copy compresses). '
            + ('Zig\'s linker rewrites its executables in place, a few blocks at a time; btrfs marks such a file not '
               'to compress and keeps an extent whole while any of its blocks is in use, so a Zig worktree holds more '
               'on disk here than its allocated bytes. ' if zig else '')
            + 'And the generated program\'s modules are near-copies of one another, so Kova\'s executable of it, much '
            'of whose machine code repeats, compresses far more than a real program\'s would.')


def totals_read(data, size, k):
    """How the totals on disk were read: after the development loops, older receipts have only each reading alone,
    which is no total for a lane whose worktrees share extents, and an unchecked one for a lane never read together."""
    looped = [c for c in data['cells'] if 'worktrees' in c.get('disk', {})]
    lanes = {c['lane'] for c in looped if TOGETHER['dev'] in c['disk']}
    if lanes >= {c['lane'] for c in looped}:
        return f'The total on disk reads the {k} worktrees and the cache together, less the cache before the tasks.'
    cells = group(looped)
    s = {lane: stats(cells[lane, size, k]) for lane in ordered(data) if (lane, size, k) in cells}
    gaps, unchecked = ([NAMES[lane] for lane in s if test(s[lane])]
                       for test in (lambda x: unread(x, 'dev_'), lambda x: x['dev_unchecked']))
    return ('After the development loops each worktree and the cache was read alone, and the total on disk is their sum'
            + (f' (except {listed([NAMES[lane] for lane in LANES if lane in lanes])}, read together)' if lanes else '')
            + f'; when the tasks end the total on disk reads the {k} worktrees and the cache together, less the cache '
            'before the tasks. A sum counts an extent that worktrees share once for each of them, so it is given only '
            'where the single readings at the tasks\' end add up to exactly the one taken together, or where there is '
            'none to check against.'
            + ''.join(f' {name} has no total after the development loops (not read): its worktrees share extents.'
                      for name in gaps)
            + ''.join(f' {name}\'s sum is unverified: its release builds didn\'t finish, so its worktrees were never '
                      'read together, and it is too high if they share extents.' for name in unchecked))


def disk_section(data, size, name):
    """A full table of disk use at the tasks' end, headed by what its columns count, the on-disk ones explained."""
    note = on_disk(data)
    unit = 'allocated MiB, and on disk here' if note else 'allocated MiB'
    return f'### {name}: disk at the end of the tasks ({unit})\n\n' + (note + '\n\n' if note else '') + disk(data, size)


def filesystem(machine):
    """The worktrees' filesystem with its compression, where the receipt has it; older receipts lack both."""
    if 'filesystem' not in machine:
        return ''
    compression = machine.get('compression', 'none')
    return machine['filesystem'] + (f' (compress={compression})' if compression != 'none' else '')


def day(data):
    """The local date the run started: receipts keep its time with the UTC offset, as the runtime benchmarks do."""
    return data.get('date', '—')[:10]


def by_run(data, fact):
    """A fact of the page's head, `fact` of a run (`run_of`): one value, or each with the lanes it holds for where the
    joined runs differ, in the tables' order of the lanes."""
    lanes = {}
    for lane in ordered(data):
        for run in data.get('runs') or [run_of(data)]:
            if lane in run['lanes']:
                lanes.setdefault(fact(run), []).append(NAMES[lane])
    return next(iter(lanes)) if len(lanes) == 1 else ', '.join(f'{value} ({listed(of)})' for value, of in lanes.items())


def checkout(run):
    return f'`{run["repo_head"][:12]}`'


def kova(tools):
    stamp = tools.get('kova_revision')
    return f'`{stamp[0][:9]}` ({stamp[1]})' if stamp else f'unstamped build (SHA-256 `{tools["kova_sha256"][:12]}`)'


def builder(tools):
    """What built the compiler: Zig for a stamp of its build modes and for no stamp, as the receipts before kova built
    itself have; else its own release build."""
    stamp = tools.get('kova_revision')
    return 'built from its bootstrap seed,' if stamp and stamp[1] == 'release' else f'built with Zig {tools["zig"]},'


def host_cpus(data):
    """The host's logical CPUs, all of them, as the cells recorded it; the tasks' own count in older receipts."""
    return next((c[phase]['host_cpus'] for c in data['cells'] for phase in ('dev', 'release')
                 if 'host_cpus' in c[phase]), len(data['machine']['cpus']))


def conditions(data):
    """The run behind a receipt's tables, in one paragraph: when, which compiler and toolchains, on what host, and
    whether any cell shared the host."""
    machine, tools = data['machine'], data['tools']
    cpus, host = len(machine['cpus']), host_cpus(data)
    rounds = max((c['round'] for c in data['cells']), default=0) + 1
    shares = [s for c in data['cells'] for phase in ('dev', 'release') if (s := others(c[phase])) is not None]
    marked = marks(data)
    if marked:
        shared = 'Ran beside other work: ' + '; '.join(f'{NAMES[lane]} {size} at K={k}: {", ".join(why)}'
                                                      for (lane, size, k), why in marked.items()) + '.'
    else:
        shared = ('No cell ran beside other work: no `tools/heavy.sh` ticket holder before, during or after any cell'
                  + (f', and the host\'s other processes used at most {max(shares):.1%} of its CPU time during any '
                     f'cell\'s development loop or release builds (a cell is marked above {OTHERS:.0%})'
                     if shares else '') + '.')
    return ' '.join([
        (runs(data) + ('; headline runs (`--headline`)' if data.get('headline') else '') if 'runs' in data else
         f'Run started {day(data)}' + (f', {sig(data["duration_s"] / 60, 2)} minutes' if 'duration_s' in data else '')
         + ('; a headline run (`--headline`)' if data.get('headline') else ''))
        + ('; an untimed check (`--smoke`): these numbers are not results' if data['smoke'] else '') + '.',
        f'{STEP[data["loop"]].capitalize()} after each edit; {rounds} round{"s" if rounds > 1 else ""} per cell'
        + (', so values are single readings without a spread' if rounds == 1 else '') + '.',
        f'Kova compiler {kova(tools)}, {builder(tools)} at benchmark checkout '
        f'`{tools["repo_head"][:12]}`. Toolchains: {toolchains(tools)}.',
        f'Host: {machine["cpu"]}, '
        + (f'every one of its {host} logical CPUs' if cpus == host else f'{cpus} of its {host} logical CPUs')
        + f' available to the tasks; {int(machine["mem_total"].split()[1]) / 1024**2:.1f} GiB of memory; Linux '
        f'{machine["kernel"]}'
        + (f'; worktrees on {filesystem(machine)}' if 'filesystem' in machine else '')
        + '. Cells ran one at a time.',
        shared])


def run_of(data):
    """What `runs` keeps of the run behind a receipt."""
    return dict(date=data['date'], lanes=data['lanes'], repo_head=data['tools']['repo_head'],
                **({'duration_s': data['duration_s']} if 'duration_s' in data else {}))


def runs(data):
    """The runs a joined receipt comes from (`joined`, `with_later`): each one's lanes in the order it ran them, its
    start and duration, and its checkout where they differ."""
    old, apart = data.get('replaced'), len({run['repo_head'] for run in data['runs']}) > 1
    again = next(i for i, run in enumerate(data['runs'], 1) if 'kova' in run['lanes']) if old else None
    return (f'The lanes ran in {len(data["runs"])} runs on the same host'
            + (', not all on the same day or from the same checkout of this repository: ' if apart else
               ' with the same compiler and checkout: ')
            + '; '.join(f'run {i}, {listed(NAMES[lane] for lane in run["lanes"])}'
                        + (f' (and Kova with the earlier compiler {kova(old["tools"])}: run {again}\'s cells replace '
                           'those)' if old and i - 1 == old['run'] else '')
                        + f', started {run["date"][:10]} {run["date"][11:16]}'
                        + (f' at checkout {checkout(run)}' if apart else '')
                        + (f', {sig(run["duration_s"] / 60, 2)} minutes' if 'duration_s' in run else '')
                        for i, run in enumerate(data['runs'], 1)))


def joined(first, *more):
    """Receipts of runs of different lanes with one compiler and checkout on one host, as one receipt: every run's
    cells, each marked with its run's index, and `runs`, each run's start, duration and lanes. One receipt alone is
    returned as it is."""
    if not more:
        return first
    receipts = (first, *more)
    same = ('machine', 'loop', 'tests_per_unit', 'headline', 'smoke', 'tests')
    for other in more:
        if ([other[key] for key in same] != [first[key] for key in same]
                or [other['tools'][key] for key in ('repo_head', 'kova_sha256')]
                != [first['tools'][key] for key in ('repo_head', 'kova_sha256')]):
            raise SystemExit(f'receipts of {first["date"]} and {other["date"]} differ in host, compiler, checkout or '
                             'settings; they can\'t be shown as one')
    lanes = [lane for data in receipts for lane in data['lanes']]
    if len(set(lanes)) < len(lanes):
        raise SystemExit('receipts to be joined share a lane')
    return dict(
        first, lanes=[lane for lane in LANES if lane in lanes],
        sizes=list(dict.fromkeys(size for data in receipts for size in data['sizes'])), widths=sorted({k for data in receipts for k in data['widths']}),
        cells=[dict(c, run=i) for i, data in enumerate(receipts) for c in data['cells']],
        discarded=[d for data in receipts for d in data['discarded']],
        tools={key: value for data in receipts for key, value in data['tools'].items()},
        lines={size: {lang: n for data in receipts for lang, n in data['lines'].get(size, {}).items()}
               for data in receipts for size in data['lines']},
        duration_s=sum(data.get('duration_s', 0) for data in receipts),
        runs=[run_of(data) for data in receipts])


KOVA_TOOLS = ('kova', 'kova_sha256', 'kova_revision', 'repo_head')


def with_later(data, later):
    """`data` with the cells of `later`, a receipt of one lane measured alone, later, on the same host with the same
    programs, tasks, settings and other tools; its checkout and Kova compiler may differ. A new lane joins the others.
    Kova's cells replace its earlier ones, and `replaced` then holds the run those came from and its tools. The other
    lanes keep theirs."""
    def host(receipt):  # the kernel's MemTotal moves by a few kB from one boot to the next
        machine = receipt['machine']
        return dict(machine, mem_total=round(int(machine['mem_total'].split()[1]) / 1024**2, 1))

    def shape(receipt, lane, sizes):  # the seed picks the program's constants and the tasks' edits
        return sorted((c['size'], c['k'], c['round'], c['seed']) for c in receipt['cells']
                      if c['lane'] == lane and c['size'] in sizes)

    def steps(receipt):  # what each task ran, in order, in the cells whose development loop finished
        return {(c['size'], c['k'], c['round']): [[(o['op'], o['edit'], o['kind']) for o in t['ops']]
                                                  for t in c['dev']['tasks']]
                for c in receipt['cells'] if c['lane'] in ('kova', *later['lanes']) and 'failed' not in c['dev']}

    again = later['lanes'] == ['kova']
    # Only Kova runs on the sizes below the quoted one.
    sizes = data['sizes'] if again else [quoted(data['sizes'])]
    same = ('loop', 'tests_per_unit', 'headline', 'smoke', 'tests', 'sizes')
    if (len(later['lanes']) != 1 or not again and later['lanes'][0] in data['lanes'] or host(later) != host(data)
            or shape(later, later['lanes'][0], later['sizes']) != shape(data, 'kova', sizes)
            or [later[key] for key in same] != [data[key] for key in same]
            or any(ran != steps(data).get(cell, ran) for cell, ran in steps(later).items())
            or any(version != data['tools'].get(tool, version) for tool, version in later['tools'].items()
                   if tool not in KOVA_TOOLS)
            or any(n != data['lines'][size].get(lang, n) for size in later['sizes']
                   for lang, n in later['lines'][size].items())):
        raise SystemExit(f'the receipt of {later["date"]} is not the same cells on the same host, of Kova alone or of '
                         'one lane the others don\'t have: it can\'t be shown with them')
    runs = data.get('runs') or [run_of(data)]
    out = dict(
        data, lanes=[lane for lane in LANES if lane in {*data['lanes'], *later['lanes']}],
        cells=[*(dict(c, run=c.get('run', 0)) for c in data['cells'] if c['lane'] not in later['lanes']),
               *(dict(c, run=len(runs)) for c in later['cells'])],
        lines={size: {**later['lines'][size], **lines} for size, lines in data['lines'].items()},
        tools={**later['tools'], **data['tools'], **({key: later['tools'][key] for key in KOVA_TOOLS} if again else {})},
        discarded=data['discarded'] + later['discarded'],
        duration_s=data['duration_s'] + later['duration_s'],
        runs=[*(dict(run, lanes=[lane for lane in run['lanes'] if lane not in later['lanes']]) for run in runs),
              run_of(later)])
    if again:
        out['replaced'] = dict(tools=data['tools'], run=next(i for i, run in enumerate(runs) if 'kova' in run['lanes']))
    return out


def published():
    """The published headline's receipts as one."""
    return reduce(with_later, map(read_receipt, PUBLISHED_LATER), joined(*map(read_receipt, PUBLISHED)))


def cpp_tools(tools):
    return [tools['cpp'], tools['cmake'], f'Ninja {tools["ninja"]}'] if 'cpp' in tools else []


def blood_tool(tools):
    """Blood's release and the system's Clang, which compiles its code."""
    return [' '.join(tools['blood'].split()[:2]).capitalize() + f' with {tools["clang"]}'] if 'blood' in tools else []


def toolchains(tools):
    return '; '.join([tools['go'], tools['rustc'].splitlines()[0], tools['cargo'], f'Zig {tools["zig"]}',
                      *cpp_tools(tools), *blood_tool(tools), tools['git']])


def page_columns(test, extra=()):
    """What each column of the page's lane tables counts, said under the first of them."""
    step = 'the tests' if test else 'the build'
    return '\n'.join([
        f'- **Wall to last task**: seconds from the moment the K tasks start together until the last of them has run '
        f'{step} after its 20th edit. **Tasks/hour**: K × 3,600 / that wall.',
        '- **Total CPU**: user and system seconds of every command of the K tasks together, with their child '
        'processes: each `git worktree add` and '
        + ('test command.' if test else 'build, and each run of the new binary to check its output.'),
        '- **Group peak**: the most memory charged to the K tasks at once: their processes\' memory, the kernel\'s on '
        'their behalf and the page cache of the files they read and write, which the kernel could drop under '
        'pressure. **Group peak process memory**: the part the processes hold themselves (heaps and stacks, '
        'in-memory files and shared memory, the kernel\'s stacks and page tables for them; Kova sends each program '
        'or test it runs to a helper in an in-memory file), without the page cache of files on disk; read every '
        f'{SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound: a spike between two reads is missed.',
        '- **Disk per worktree**: allocated bytes of one worktree when its task ends, after the release build: its '
        f'sources and {written(test, extra)}. **Machine-level disk**: what the K tasks added to the cache each tool keeps '
        'outside the worktrees (Kova\'s cache directory, Go\'s `GOCACHE`, where Go keeps its compiled packages; '
        'default Cargo keeps none' + ('; Zig\'s `ZIG_GLOBAL_CACHE_DIR`' if 'zig' in extra else '')
        + ('; C++ keeps none' if 'cpp' in extra else '')
        + ('; Blood\'s user cache, `~/.cache/blood` by default' if 'blood' in extra else '') + ').',
        '- Wall, tasks per hour, CPU and memory cover the development loop; the release build at each task\'s end is '
        'timed apart, in the step table below.',
        '- Ratios are lane / Kova: above 1× costs more than Kova, except tasks per hour, where below 1× finishes '
        'fewer.'])


def caveats(test, counted=False, tuned=' Rows marked tuned use one of them.', extra=()):
    """What the comparison leaves out or chooses that a reader would object to, each with whom it favours.
    `tuned` ends the line on the tuned settings: where the page has them."""
    return '\n'.join([
        '- **One crate, no dependencies.** The Rust program is one crate: every edit recompiles it (incrementally) '
        + ('as its test harness for `cargo test`' if test else 'for `cargo build`') + '. A 50k-line '
        'Rust project is often a workspace of crates, which rebuilds and relinks less per edit, so this layout can '
        'favour Kova. The Go program has one package per module, each compiled, cached and tested on its own. No '
        'version has dependencies, only its standard library: a real Rust project compiles its crates again in every '
        f'worktree that has its own `target/`, so the Rust lane\'s first {"test run" if test else "build"} and disk '
        'here are a lower bound, which favours Rust.',
        '- **Each tool as installed.** '
        + ('After each edit every lane runs its test command alone, with no build before it, as an agent checking its '
           'work does: `go test ./...`, `cargo test --offline` (Cargo\'s dev profile: unoptimised, with debug info, '
           'incremental) and `kova test .`, each compiling what its tests reach. No lane builds '
           + ('the program executable' if extra else 'an executable') + ' before the release build at the task\'s '
           'end: `go build` (Go has one optimised build mode), `cargo build --offline '
           '--release` and `kova build --release`. ' if test else
           '`cargo build --offline` uses Cargo\'s dev profile (unoptimised, with debug info, incremental) and the '
           'release build `cargo build --offline --release`; Go has one optimised build mode, used for both; Kova runs '
           '`kova build` and `kova build --release`. ')
        + 'Nothing else is changed outside the rows marked '
        'tuned: no other linker, no build-cache wrapper. sccache can\'t cache a crate that links an executable, or an '
        'incremental build, so it would save nothing ' + ('in the Rust lane. ' if extra else 'here. ')
        + ('`go test` runs part of `go vet` before the tests, and the release `go build` stamps version-control '
           'information, running git; these count.' if test else
           '`go build` stamps version-control information, running git; this counts.'),
        *(['- **Each tool replays passing tests its own way, by default.** `go test` replays a package whose test '
           'binary and inputs are unchanged, keyed by its directory, so a new worktree runs every test again. `kova '
           'test` replays a test that takes no `Io` while the code it reaches compiles to the same bytes, across the '
           'machine: a new worktree\'s first test run replays what the main checkout passed, and an edit reruns only '
           'the tests that reach the code it changed. These tests take no `Io`, so that holds for all of them. '
           '`cargo test` replays nothing. Go with `-trimpath` (tuned) shares its replays across worktrees.'
           + (' The step table below counts the tests each test command ran.' if counted else ''),
           '- **The tests check determinism only.** '
           + ('A module\'s tests call its function twice and compare; with more than one test per module, '
              'one more test calls all modules in sequence twice. The time includes building and running '
              'the tests or replaying their results.' if extra else
              'Each calls one module\'s function twice on its own input and compares; running one takes '
              'microseconds, so the test loop prices building and starting the tests (or replaying them), '
              'not running them.')] if test else []),
        '- **Tuned settings.** Go `-trimpath` drops the package directory from Go\'s cache keys, so worktrees share '
        'compiled packages. Rust with a shared build directory points every worktree at one Cargo build directory; '
        'with more than one task at once, worktrees then get each other\'s binaries, so it runs at K=1 only.' + tuned,
        '- **Release builds are each tool\'s default, not matched optimisation.** Rust\'s runs LLVM\'s optimiser, '
        'Kova\'s its own back end, and Go\'s one mode is its development build. How fast the programs they produce run '
        'is not compared here.',
        *(['- **Zig uses one compilation unit.** Each new worktree builds its own `build.zig` configurer even '
           'after building the main checkout. The warmed global cache is shared (including the build driver and '
           'compiler runtime). On x86-64 Linux, Debug uses Zig\'s own backend. After each edit, '
           + ('`zig build test` rebuilds the test executable, compiling the test runner and the standard-library '
              'code it uses even for small programs. An unchanged executable\'s run can be cached as a whole, '
              'not per module. ' if test else
              '`zig build` rebuilds the program executable and the standard-library code it uses. ')
           + 'Zig keeps the resulting Debug executables in its local cache, not just the latest one. '
           '`-fincremental` is not used; the final build uses `ReleaseFast`.'] if 'zig' in extra else []),
        *(['- **C++ uses the system `c++` as installed.** CMake and Ninja build Debug for development and Release '
           'for the final build. Module bodies live in `.cpp` files: a body edit recompiles one file, while a '
           'signature edit also recompiles the files that include its header. The first command in each '
           'worktree configures it on the clock, then builds only the test target in the test loop. Later commands '
           'reuse the build tree. CTest reruns every test, with one process per test, and there is no ccache.']
          if 'cpp' in extra else []),
        *(['- **Blood runs as installed, with its store in the worktree.** The program is one package, a file and a '
           'namespace per module, with each module\'s tests in a `_tests.blood` file beside it, as Blood\'s guide lays a project out. '
           'Blood checks and compiles by definition, so an edit costs the definitions it affects, not the module. '
           + ('`blood test` (its default unoptimised build) reruns only the tests that reach an edited function and '
              'replays the rest. It checks only what the tests reach, which here is all but the few lines of `main`. '
              if test else 'The build loop runs `blood build --dev`, its unoptimised build. ')
           + 'Results are kept in `.blood` in each worktree, so a new worktree checks the whole program'
           + (' and runs every test' if test else '') + ' once; compiled objects are also shared '
           'through the user cache. `.blood` also holds copies of the installed standard library\'s data, 42 MiB each: one for the tests, one for '
           'the build. They count as each worktree\'s disk; where the filesystem can clone files (btrfs) they share '
           'their extents, which a total read together counts once. The release build is `blood build --release`: the system\'s Clang at `-O3`, '
           'for x86-64-v3, with overflow checks on. Settings left at their defaults: the background daemon is off (it '
           'serves `blood check` and `blood build`, not `blood test`), and so are LTO and profile-guided optimisation.']
          if 'blood' in extra else []),
        '- **The authors of Kova wrote this benchmark**: the generator of the '
        + ('programs' if extra else 'three programs') + ', the harness and this '
        'page, all in the repository with the commands to rerun it.'])


def page(data, earlier=None):
    """The headline page: everything a reader with no other context needs, from one headline receipt. `earlier`, a
    stored headline receipt and the link to its page, names the cells it has that this one hasn't."""
    if not data.get('headline'):
        raise SystemExit('not a --headline receipt; give SIZE K for one cell of any receipt')
    size = quoted(data['sizes'])
    if size is None:
        raise SystemExit('a headline page quotes the generated program; this receipt has none')
    cells = group(data['cells'])
    k = max(data['widths'])
    if ('kova', size, k) not in cells:
        raise SystemExit(f'no Kova cell at {size}, K={k}')
    marked = marks(data)
    rounds = max(c['round'] for c in data['cells']) + 1
    test = data['loop'] == 'test'
    machine, tools = data['machine'], data['tools']
    extra = native_lanes(data, size)
    executable = 'the program executable' if extra else 'an executable'
    compiler = kova(tools)
    if 'runs' in data:
        minutes = (f' · **Run time:** {listed(sig(run["duration_s"] / 60, 2) for run in data["runs"])} minutes, in '
                   f'{len(data["runs"])} runs')
    else:
        minutes = f' · **Run time:** {sig(data["duration_s"] / 60, 2)} minutes' if 'duration_s' in data else ''
    tuned = [lane for lane in ordered(data) if lane in TUNED and any(c['lane'] == lane for c in data['cells'])]
    # The cells an earlier run has and this one hasn't: where the page sends a reader for them.
    before = earlier and [c for c in earlier[0]['cells'] if (c['lane'], c['size'], c['k']) not in cells]
    rounds_said = f'{rounds} round{"s" if rounds > 1 else ""}' + (f' (the {rounds} values\' median [lowest, highest] in '
                                                                 'the tables)' if rounds > 1 else '')
    parts = [
        '# Many agents on one repository: ' + listed(NAMES[lang] for lang in languages(extra)),
        f'**Date:** {by_run(data, day)} · **Benchmark checkout:** {by_run(data, checkout)} · **Compiler:** '
        f'{compiler} · **Host:** {machine["cpu"]}, {len(machine["cpus"])} logical CPUs{minutes}.',
        f'K agents work on one git repository at once, each on its own task in its own worktree. A task adds a git '
        f'worktree of the repository, whose main checkout is already built; '
        + (f'runs the program\'s tests; makes 20 edits, each followed by {test_step(extra)}; and ends with '
           f'one release build, its only build of {executable}.' if test else
           'builds the program; makes 20 edits, each followed by a build; and ends with one release build.')
        + f' The program is generated, the same '
        f'in each language: {program_lines(data["lines"][size], extra)}'
        + (f' and {data["tests"][size]:,} tests' if test else '') + ', standard library only. Each task\'s 20 edits '
        'are 12 to bodies of leaf modules, 4 to bodies of the core module every module imports and 4 that change a '
        'core function\'s signature with its callers, shuffled per task; every lane gets the same tasks. Go and Rust '
        'run their default commands ('
        + ('`go test ./...`, `cargo test`, then `go build`, `cargo build --release`' if test else
           '`go build`, `cargo build`, `cargo build --release`')
        + ')' + ('; a row marked tuned changes one setting a Go or Rust user might' if tuned else '') + '.',
        (f'These {len(data["runs"])} runs' if 'runs' in data else 'This run') + f', {rounds_said}: {covered(data)}.'
        + (f' {runs(data)}.' if 'runs' in data else '')
        + (f' Kova\'s cells on smaller programs give its fixed cost per task: [the full tables]'
           '(../build_compare/REPORT.md#worktree-swarm-lifecycle-results).'
           if any(c['size'] not in (size, NAME) for c in data['cells']) else '')
        + (f' An earlier run has more cells: [below](#cells-from-an-earlier-run).' if before else '')]
    if data['smoke']:
        parts.append('**Untimed check (`--smoke`):** the tasks ran beside other work, without the timed run\'s '
                     'checks; these numbers are not results.')
    if marked:
        parts.append(f'**Note:** {len(marked)} of {len(cells)} cells ran beside other work, marked † below; see '
                     '[How it was measured](#how-it-was-measured).')
    if failed := failures(data):
        parts.append('**Note:** a command failed in some cells; their rows say so, the phase is left out of the '
                     'numbers, and the failed steps are listed at the end.')

    def mark(lane, at=size):
        return ' †' if (lane, at, k) in marked else ''

    rows, missing, notes = figures(data, size, k, rounds3, rounds3, times, mark, three)
    counted = ran(data, size, [k])
    absent = ''.join(f'\n\nNot run in this cell: {NAMES[lane]}: {SHARED}.' for lane in missing if lane == 'rust-shared')
    ks = [str(w) for w in sorted(data['widths'])]
    parts += [f'## {k} tasks at once', f'Every lane, {k} tasks at once on the generated program; ratios against Kova.',
              table(FIGURES, rows) + notes + absent, page_columns(test, extra),
              '## What users of the other toolchains would point out' if extra else '## What a Go or Rust user would point out',
              caveats(test, bool(counted), ' Rows marked tuned use one of them.' if tuned else
                      ' Neither is in this run' + (': see the [earlier run](#cells-from-an-earlier-run).' if before
                                                   else '.'), extra),
              f'## {listed(ks)} tasks at once',
              'The default lanes at each width; ratios against Kova at the same width.',
              widths(data, size, marked),
              f'## What one task costs, step by step, at K={k}',
              f'Median wall seconds / CPU seconds of each step, over the {k} tasks'
              + (f' of each of the {rounds} rounds' if rounds > 1 else '') + f', with {k} tasks running at once. '
              + ('After each edit a task runs the test command only. The release build includes running the new '
                 'binary once to check the last edit\'s output; it is timed apart, ' if test else
                 'A build includes running the new binary once to check its output. The release build is timed apart, ')
              + f'after the {k} development loops. A task of 5, 10 or 20 edits sums each task\'s own recorded steps, '
              f'from adding its worktree through its first {STEP[data["loop"]]} to its 5th, '
              '10th or 20th edit, then takes the median over the tasks; the kinds of edit are shuffled '
              'per task, so its first edits mix them differently. It leaves out the release build: add that row for '
              'one. ' + (f'The release build is each task\'s first build of {executable}.' if test else
                         'Go builds one way, so its release build finds the development binary up to date.')
              + (f' The last rows count the tests each test command ran, median [min, max] over those tasks, of all '
                 'the program\'s tests.' if counted else ''),
              phases(data, size, k),
              f'## Disk at K={k}',
              f'Allocated MiB, first after the {k} development loops, before the release builds, then when the tasks '
              f'end. Per worktree: its sources and what the {"test commands" if test else "development builds"} wrote, '
              f'then {written(test, extra)}. Outside the worktrees: what the {k} tasks added to the cache each tool '
              f'keeps across projects ({machine_caches(extra)}). The total is {k} worktrees and that.'
              + (f' Per worktree is the median over the worktrees of every round; the rest per round, as above.'
                 if rounds > 1 else '')
              + (on_disk(data) and f' {on_disk(data)} {totals_read(data, size, k)}'),
              '### After the development loops', disk_totals(data, size, k, 'dev_'),
              '### When the tasks end', disk_totals(data, size, k, '')]
    if (NAME in data['sizes']) and ('kova', NAME, k) in cells:
        rows, missing, notes = figures(data, NAME, k, rounds3, rounds3, times, lambda lane: mark(lane, NAME), three)
        red = [NAMES[lane] for lane in missing if lane in data[NAME]['oracle']]
        parts += [f'## A real program: ape, at K={k}',
                  about_real(data) + ' Most of its unit tests create git repositories and run git, as the program '
                  'does for every write: most of the test time is git, the same work in every language.',
                  table(FIGURES, rows) + notes
                  + (f'\n\nNot run in this cell: {", ".join(red)}, failing the end-to-end suite.' if red else ''),
                  f'Tests each test command ran, median [min, max] over the {k} tasks. {REPLAYS}',
                  ran(data, NAME, [k])]
    if before:
        old, link = earlier
        old_rounds = max(c['round'] for c in old['cells']) + 1
        parts += ['## Cells from an earlier run',
                  f'An earlier headline run measured cells this one doesn\'t: {covered(old, before)}. It ran on '
                  f'{day(old)} with compiler {kova(old["tools"])}, {old_rounds} round{"s" if old_rounds > 1 else ""}, '
                  f'on the same kind of task; its numbers are on [its page]({link}), and its full tables in the '
                  '[build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-results).']
    loads = [(c['load_before'][0], 'before', c) for c in data['cells']] + [(c['load_after'][0], 'after', c)
                                                                         for c in data['cells']]
    top, when, at = max(loads, key=lambda x: x[0])
    cpus = len(machine['cpus'])
    # The share is of every CPU of the host; a timed headline runs on all of them.
    host = host_cpus(data)
    parts += ['## How it was measured', '\n'.join([
        '- ' + ('1 round: each cell ran once, so the page has no spread to show, and a gap of a few percent between '
                'two lanes, or between this run and another, may not survive a rerun. ' if rounds == 1 else
                f'{rounds} rounds: each cell ran {rounds} times. A value per cell (wall, tasks per hour, CPU, memory, '
                'disk outside the worktrees and in total) is the median of its rounds, with the lowest and highest in '
                'brackets; a value per task or worktree (each step, disk per worktree) is the median over the tasks '
                'of every round, and a ratio is of the medians. ')
        + 'Values are rounded to three significant figures and ratios to two. Cells ran one at a time; at '
        f'{k} tasks the lanes ran in this order'
        + (' in the first round, each later round starting one lane further on' if rounds > 1 else '') + ': '
        + '; '.join(('' if run == 0 else f'in run {run + 1}, ')
                    + ', '.join(NAMES[c['lane']] for c in data['cells']
                                if (c['size'], c['k'], c['round'], c.get('run', 0)) == (size, k, 0, run))
                    for run in range(len(data.get('runs', [0])))) + '.',
        f'- Host: {machine["cpu"]}, {len(machine["cpus"])} logical CPUs available to the tasks; '
        f'{int(machine["mem_total"].split()[1]) / 1024**2:.1f} GiB of memory; Linux {machine["kernel"]}; worktrees '
        f'on {filesystem(machine)}. Each cell\'s tasks run in a fresh systemd scope that may not swap.',
        f'- Toolchains: {toolchains(tools)}. Kova: compiler {compiler}, {builder(tools)} at benchmark '
        f'checkout `{tools["repo_head"][:12]}`.',
        '- Admission: ' + ('none, an untimed check. ' if data['smoke'] else
                           f'the run starts only with all {cpus} logical CPUs of the host, the worktrees on a '
                           'disk-backed filesystem and no job of the repository\'s `tools/heavy.sh` queue holding a '
                           'ticket; then it runs each cell once and keeps it, without waiting for an idle host. ')
        + 'It records the 1-minute load average and the ticket holders before and after each cell, and how much CPU '
        f'time the host\'s other processes used while the cell ran. The load peaked at {top:.1f}, {when} '
        f'{NAMES[at["lane"]]} {at["size"]} at K={at["k"]}; the benchmark\'s own tasks count in it, so it reads high '
        'for minutes after a wide cell, and it marks nothing.',
        '- † marks a cell that ran beside other work: a job held a `heavy.sh` ticket before, during or after it, or '
        f'processes outside the cell used more than {OTHERS:.0%} of the host\'s CPU time ({OTHERS * host:.2g} of a CPU '
        f'on average, on {host}) during its development loop or its release builds. That share is every process\'s '
        'CPU time less the cell\'s, both from the counters of the control groups systemd keeps; the kernel\'s own '
        'threads are left out, since much of their work then (writing back and compressing the files the tasks '
        'write) is the cell\'s. On a 12-CPU desktop host, the desktop session\'s own processes and services used '
        '1–2% in 10 s readings. A mark says that the cell '
        'shared the host, not how much its numbers moved; a cell without one can still have shared memory bandwidth, '
        'caches or the disk with work that used little CPU. '
        + ('Marked: ' + '; '.join(f'{NAMES[lane]} {sz} at K={kk}: {", ".join(why)}'
                                  for (lane, sz, kk), why in marked.items()) + '.' if marked else 'No cell is marked.'),
        '- Fairness notes and the method in full: [build comparison](../build_compare/REPORT.md#worktree-swarm-lifecycle-'
        'fairness-notes); how to rerun: [README](../build_compare/README.md#headline-run).'])]
    if failed:
        parts += ['## Failed steps', 'Logs are kept in the run\'s output directory.', failed]
    return '\n\n'.join(parts) + '\n'


def strip(data, out):
    """The receipt with machine-local paths replaced: the run's output directory by `<run>`, the compiler by `kova`,
    this checkout by `<checkout>` and the home directory by `~`. Refuses one that still names a path in the home or a
    temporary directory."""
    root = Path(__file__).resolve().parents[2]
    text = json.dumps(data)
    for before, after in ((str(out), '<run>'), (data['tools'].get('kova', ''), 'kova'), (str(root), '<checkout>'),
                          (str(Path.home()), '~')):
        if before:
            text = text.replace(json.dumps(before)[1:-1], after)
    for local in str(Path.home()), '/var' + '/tmp', tempfile.gettempdir():
        if local + '/' in text:
            raise SystemExit(f'a path under {local} is left in the receipt')
    return json.loads(text)


def tables(data):
    """Every table of a receipt, after a paragraph on how the run ran: what REPORT.md shows."""
    out = [f'{conditions(data)} Group peak process memory is read every {SAMPLE_PERIOD * 1000:g} ms, so it is a '
           'lower bound; what each memory column counts: the fairness notes.\n']
    if failed := failures(data):
        out.append(f'### Failed steps\n\n{failed}\n')
    generated = [size for size in data['sizes'] if size != NAME]
    for size in generated:
        extra = native_lanes(data, size)
        if size == 'hello' and not extra:
            continue  # the published Kova-only cells are covered by the floor table
        dev, release = lifecycle(data, size)
        out.append(f'### {size}: development loop\n\n{dev}\n\n### {size}: release build at the end\n\n{release}\n\n'
                   f'{disk_section(data, size, size)}\n')
        if counts := ran(data, size):
            replays = (REPLAYS + (' Zig can replay the whole test executable\'s run, not individual modules.'
                                  if 'zig' in extra else '') + (' CTest reruns every test.' if 'cpp' in extra else '')
                       + (' `blood test` replays a test whose reachable code is unchanged, from the worktree\'s own '
                          'store, so a new worktree runs every test once.' if 'blood' in extra else ''))
            out.append(f'### {size}: tests run per test command (median [min, max] of all)\n\n{replays}\n\n{counts}\n')
    if kinds := edits(data, generated):
        out.append(f'### {STEPS[data["loop"]].capitalize()} by edit kind at K=1 (median wall s / CPU s)\n\n{kinds}\n')
    if kova_floor := floor(data):
        out.append(f'### Kova floor per task\n\n{kova_floor}\n')
    if NAME in data['sizes']:
        out.append(real(data))
    return '\n'.join(out) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('receipt', type=Path, nargs='?')
    parser.add_argument('--headline', nargs='*', metavar='SIZE K',
                        help='alone: the page for a --headline receipt; SIZE K: one cell of any receipt')
    parser.add_argument('--earlier', nargs=2, metavar=('RECEIPT', 'PAGE'),
                        help='with --headline alone: an earlier headline receipt and its page\'s link, for the cells '
                        'it has that this receipt hasn\'t')
    parser.add_argument('--with', dest='more', type=Path, action='append', default=[], metavar='RECEIPT',
                        help='another run\'s receipt of the same compiler and checkout on the same host, other lanes: '
                        'its cells join the first receipt\'s')
    parser.add_argument('--later', type=Path, action='append', default=[], metavar='RECEIPT',
                        help='a later run\'s receipt of one lane alone on the same host, the same cells, from any '
                        'checkout: Kova\'s cells replace those in the other receipts, a lane they lack joins them')
    parser.add_argument('--readme', action='store_true',
                        help='the project README\'s build table, from the receipts (by default the published ones)')
    parser.add_argument('--store', type=Path, metavar='DEST',
                        help=f'write the receipt, machine-local paths replaced, to DEST (gzipped), such as '
                        f'{PUBLISHED[0].relative_to(RESULTS.parents[1])}')
    args = parser.parse_args()
    if args.readme:
        if args.receipt:
            print(readme(reduce(with_later, map(read_receipt, args.later),
                                joined(*map(read_receipt, [args.receipt, *args.more])))))
        else:
            print(readme(published()))
        return
    if args.receipt is None and args.headline:  # `--headline RECEIPT`
        args.receipt = Path(args.headline.pop(0))
    if args.receipt is None or args.headline is not None and len(args.headline) not in (0, 2):
        parser.error('give a receipt, and --headline alone or with SIZE K')
    data = read_receipt(args.receipt)
    if args.store:
        if args.more or args.later:
            parser.error('--store stores one receipt')
        with args.store.open('wb') as raw, gzip.GzipFile(fileobj=raw, mode='wb', mtime=0) as f:
            f.write((json.dumps(strip(data, args.receipt.resolve().parent), indent=1) + '\n').encode())
        return
    data = reduce(with_later, map(read_receipt, args.later), joined(data, *map(read_receipt, args.more)))
    if args.headline:
        print(headline(data, args.headline[0], int(args.headline[1])))
        return
    if args.headline is not None:
        print(page(data, args.earlier and (read_receipt(Path(args.earlier[0])), args.earlier[1])), end='')
        return
    print(tables(data), end='')


if __name__ == '__main__':
    main()
