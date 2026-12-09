#!/usr/bin/env python3
"""Render a lifecycle receipt (swarm.py) as Markdown tables, or with `--headline SIZE K` one cell's small table. The
real program (ape) gets a section of its own after the generated program's."""

import argparse
import json
import math
from pathlib import Path
from statistics import median
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from common import cell, ratio, table  # noqa: E402
from ape import NAME  # noqa: E402
from swarm import SAMPLE_PERIOD  # noqa: E402

LANG_NAMES = {'go': 'Go', 'rust': 'Rust', 'kova': 'Kova'}
NAMES = {'kova': 'Kova', 'go': 'Go', 'rust': 'Rust', 'go-trimpath': 'Go `-trimpath`',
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
    k = rounds[0]['k']
    dev = [c for c in rounds if 'failed' not in c['dev']]
    done = [c for c in rounds if 'failed' not in c['release']]
    measured = [c for c in done if 'disk' in c]
    return dict(
        killed=tuple(sum(lost(c[phase]) == 'killed' for c in rounds) for phase in ('dev', 'release')),
        failed=tuple(sum(lost(c[phase]) == 'failed' for c in rounds) for phase in ('dev', 'release')),
        task=[t['end_ns'] for c in dev for t in c['dev']['tasks']], wall=[c['dev']['wall_ns'] for c in dev],
        cpu=[cpu([o for t in c['dev']['tasks'] for o in t['ops']]) for c in dev],
        peak=[c['dev']['peak_bytes'] for c in dev],
        # Receipts from before process memory was sampled have none.
        proc=[c['dev']['process_peak_bytes'] for c in dev if 'process_peak_bytes' in c['dev']],
        rate=[k * 3600 * S / c['dev']['wall_ns'] for c in dev],
        first=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', False)],
        edit=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'build', True)],
        test=[o['wall_ns'] for c in dev for o in ops(c, 'dev', 'test')],
        rwall=[c['release']['wall_ns'] for c in done],
        rcpu=[cpu([o for t in c['release']['tasks'] for o in t['ops'] if o['op'] == 'release']) for c in done],
        rpeak=[c['release']['peak_bytes'] for c in done],
        rproc=[c['release']['process_peak_bytes'] for c in done if 'process_peak_bytes' in c['release']],
        rbuild=[o['wall_ns'] for c in done for o in ops(c, 'release', 'release')],
        # Disk, allocated bytes: each worktree at the task's end (after its release build), split into sources and
        # what the tool wrote; the machine-level state's growth over the K tasks; the built main checkout's output.
        # Receipts from before disk was measured have none.
        sources=[w['release']['sources']['blocks'] for c in measured for w in c['disk']['worktrees']],
        output=[w['release']['tool']['blocks'] for c in measured for w in c['disk']['worktrees']],
        worktree=[w['release']['sources']['blocks'] + w['release']['tool']['blocks']
                  for c in measured for w in c['disk']['worktrees']],
        machine=[c['disk']['machine']['release']['blocks'] - c['disk']['machine']['setup']['blocks']
                 for c in measured if c['disk']['machine']['setup']],
        repo=[c['disk']['repo']['tool']['blocks'] for c in measured],
        # Retries per worktree add; receipts from before adds were retried have none.
        adds=[o.get('retries', 0) for c in dev for o in ops(c, 'dev', 'worktree')])


def retried(name, s, k=None):
    """A line naming the cell's worktree adds that took more than one try, or '' when none did."""
    n, tries = sum(1 for r in s['adds'] if r), sum(s['adds'])
    at = f' at K={k}' if k is not None else ''
    return (f'\n\n{name}{at}: {n} of {len(s["adds"])} worktree adds retried ({tries} retr{"y" if tries == 1 else "ies"}), '
            f'on the task\'s clock.' if n else '')


def num(values, unit, f=median):
    return f'{f(values) / unit:,.3f}' if values else '—'


def lost(phase):
    """Why a phase didn't finish: 'failed' (a command failed or printed the wrong output), 'killed' (out of
    memory), or None: it finished."""
    return None if 'failed' not in phase else 'failed' if 'failures' in phase else 'killed'


def unfinished(s, rounds, phase=None):
    """What a row's label says of the rounds whose phase (both, by default) didn't finish."""
    killed, failed = ((s[key][phase] if phase is not None else max(s[key])) for key in ('killed', 'failed'))
    return (f' (killed, out of memory, in {killed} of {rounds} rounds)' if killed else '') + (
        f' (a command failed in {failed} of {rounds} rounds)' if failed else '')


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


def lifecycle(data, size):
    cells = group(data['cells'])
    test = data['loop'] == 'test'
    rows, release, notes = [], [], ''
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in data['lanes']:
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
                         num(s['edit'], S), *([num(s['test'], S)] if test else [])])
            release.append([NAMES[lane] + unfinished(s, n, 1), k, cell(s['rwall'], S),
                            cell(s['rcpu'], S) + vs('rcpu'), cell(s['rpeak'], MIB) + vs('rpeak'),
                            cell(s['rproc'], MIB) + vs('rproc'), num(s['rbuild'], S)])
    head = ('Lane,K,Task wall s (median),Task wall s (p95),Wall to last s,Total CPU s,Group peak MiB,'
            'Group peak process memory MiB,Tasks/hour,First build s (median),Edit build s (median)'
            + (',Test s (median)' if test else ''))
    return (table(head, rows) + notes,
            table('Lane,K,Wall to last s,Total CPU s,Group peak MiB,Group peak process memory MiB,'
                  'Build wall s (median)', release))


def disk(data, size):
    cells = group(data['cells'])
    rows = []
    for k in data['widths']:
        base = stats(cells[('kova', size, k)]) if ('kova', size, k) in cells else None
        for lane in data['lanes']:
            if (lane, size, k) not in cells:
                continue
            s = stats(cells[(lane, size, k)])
            rows.append([NAMES[lane], k, num(s['sources'], MIB), num(s['output'], MIB), num(s['worktree'], MIB)
                         + versus(lane, s, base, 'worktree'), num(s['machine'], MIB) + versus(lane, s, base, 'machine'),
                         num(s['repo'], MIB)])
    return table('Lane,K,Sources per worktree MiB,Tool output per worktree MiB,Worktree MiB,'
                 'Machine-level growth MiB,Main checkout output MiB', rows)


def versus(lane, s, base, key, f=median):
    if lane == 'kova' or base is None or not s[key] or not base[key]:
        return ''
    return ' · ' + ratio(f(s[key]), f(base[key]))


def headline(data, size, k):
    """One cell, a row per lane: the numbers a one-line summary quotes, with ratios against Kova."""
    if size == NAME:
        raise SystemExit('the headline is a cell of the generated program; ape has its own section')
    cells = group(data['cells'])
    if ('kova', size, k) not in cells:
        raise SystemExit(f'no Kova cell at {size}, K={k}')
    base = stats(cells[('kova', size, k)])
    rows, absent, notes = [], [], ''
    for lane in data['lanes']:
        if (lane, size, k) not in cells:
            if size != 'hello':
                absent.append(NAMES[lane] + (': worktrees sharing one Cargo build directory get each other\'s '
                                             'binaries, so it runs at K=1 only' if lane == 'rust-shared' else ''))
            continue
        s, n = stats(cells[(lane, size, k)]), len(cells[(lane, size, k)])
        # Default Cargo keeps a project's compiled code in its worktree only: no machine-level state to grow.
        none = lane == 'rust' and s['worktree']
        notes += retried(NAMES[lane] + TUNED.get(lane, ''), s)
        rows.append([NAMES[lane] + TUNED.get(lane, '') + unfinished(s, n),
                     num(s['wall'], S) + versus(lane, s, base, 'wall'),
                     (f'{median(s["rate"]):,.0f}' if s['rate'] else '—') + versus(lane, s, base, 'rate'),
                     num(s['cpu'], S) + versus(lane, s, base, 'cpu'), num(s['peak'], MIB) + versus(lane, s, base, 'peak'),
                     num(s['proc'], MIB) + versus(lane, s, base, 'proc'),
                     num(s['worktree'], MIB) + versus(lane, s, base, 'worktree'),
                     num(s['machine'], MIB) + versus(lane, s, base, 'machine') if not none else 'none'])
    lines = data['lines'][size]
    rounds = len(cells[('kova', size, k)])
    test = data['loop'] == 'test'
    tests = f' and {data["tests"][size]:,} tests' if test and 'tests' in data else ''
    machine, tools = data['machine'], data['tools']
    caption = (
        f'{k} tasks at once on one repository of {lines["kova"]:,} lines of Kova ({lines["go"]:,} of Go, '
        f'{lines["rust"]:,} of Rust){tests}, standard library only. A task adds a git worktree, builds, then makes '
        f'20 edits, each followed by {"a build and the tests" if test else "a build"}, and ends with a release '
        f'build. Go and Rust run with their defaults; rows marked tuned change one setting a Go or Rust user might. '
        f'Wall, tasks per hour (K × 3,600 / wall), CPU and the two group peaks of memory (all K together) cover the '
        f'development loop, not the release builds. Group peak is the most memory charged to the tasks at once: '
        f'their processes\' memory, the kernel\'s on their behalf and the page cache of the files they read and '
        f'write, which the kernel could drop under pressure. Group peak process memory is the part the processes '
        f'hold themselves: their heaps and stacks, their in-memory files and shared memory (Kova sends each program '
        f'or test it runs to a helper in an in-memory file) and the kernel\'s stacks and page tables for them, '
        f'without the page cache of files on disk or the kernel\'s other memory; it is read every '
        f'{SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound: a spike between two reads is missed. Disk is '
        f'allocated bytes when the tasks end: one worktree with its sources and every build\'s output (both profiles for Rust, both '
        f'tiers for Kova; Go\'s release build replaces its binary), and what the K tasks added to the cache each tool '
        f'keeps outside the worktree (Go keeps its compiled packages there; default Cargo keeps none). Median of '
        f'{rounds} round{"s" if rounds > 1 else ""}. Ratios are lane / Kova: above 1× costs more than Kova, except '
        f'tasks per hour, where below 1× finishes fewer. '
        f'{machine["cpu"]}, {len(machine["cpus"])} logical CPUs; {tools["go"]}; '
        f'{tools["rustc"].splitlines()[0]}; Kova repository at {tools["repo_head"][:12]}. Full tables and fairness notes: '
        f'[build comparison](bench/build_compare/REPORT.md).')
    note = ''.join(f'\n\nNot run in this cell: {a}.' for a in absent)
    return caption + '\n\n' + table('Lane,Wall to last task s,Tasks/hour,Total CPU s,Group peak MiB,'
                                     'Group peak process memory MiB,Disk per worktree MiB,Machine-level disk MiB', rows) + notes + note


def edits(data, sizes, k=1):
    """First build and edit medians by kind, wall and CPU, at width k."""
    cells = group(data['cells'])
    rows = []
    for size in sizes:
        for lane in data['lanes']:
            rounds = [c for c in cells.get((lane, size, k), []) if 'failed' not in c['dev']]
            if not rounds:
                continue
            row = [NAMES[lane], size]
            for edited, kind in ((False, None), (True, 'leaf'), (True, 'core'), (True, 'signature')):
                found = [o for c in rounds for o in ops(c, 'dev', 'build', edited, kind)]
                row.append(f'{median(o["wall_ns"] for o in found) / S:.3f} / '
                           f'{median((o["user_us"] + o["sys_us"]) for o in found) / 1e6:.3f}' if found else '—')
            rows.append(row)
    return table('Lane,Size,First build,Leaf body edit,Core body edit,Core signature edit', rows)


def floor(data):
    """Kova: a hello task's CPU (the fixed floor of the same builds) against each size's task CPU, per K."""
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
    return table('Size,K,Hello task CPU s,Task CPU s,Floor share,Grows with the program s', rows)


KINDS = ('first', 'leaf', 'core', 'signature')


def ran(data):
    """Tests that ran per test command of the development loop, by what came before it, per lane and K: `go test`
    replays a package's passing result when its inputs are unchanged, `kova test` a passing test that takes no real
    `Io` and whose code is unchanged, `cargo test` nothing."""
    cells = group(data['cells'])
    rows = []
    for k in data['widths']:
        for lane in data['lanes']:
            rounds = [c for c in cells.get((lane, NAME, k), []) if 'failed' not in c['dev']]
            if not rounds:
                continue
            row = [NAMES[lane], k]
            for kind in KINDS:
                found = [o for c in rounds for o in ops(c, 'dev', 'test', kind=kind) if 'tests_run' in o]
                counts = [o['tests_run'] for o in found]
                row.append(f'{median(counts):.0f} [{min(counts)}, {max(counts)}] of {found[0]["tests"]}'
                           if found else '—')
            rows.append(row)
    return table('Lane,K,After the first build,After a leaf edit,After a core edit,After a signature edit', rows)


def split(data):
    """The separate step after each cell: per edit, the build, the command that builds the tests without running
    any, then the test command. Medians over the cell's three edits and its rounds; wall s / CPU s."""
    cells = group(data['cells'])
    rows = []

    def pair(records):
        return (f'{median(r["wall_ns"] for r in records) / S:.3f} / '
                f'{median(r["user_us"] + r["sys_us"] for r in records) / 1e6:.3f}') if records else '—'

    for k in data['widths']:
        for lane in data['lanes']:
            steps = [s for c in cells.get((lane, NAME, k), []) for s in c.get('split', ())]
            if not steps:
                continue
            tests = [s['test'] for s in steps]
            built = [s['tests_build'] for s in steps if 'tests_build' in s]
            rows.append([NAMES[lane], k, pair([s['build'] for s in steps]),
                         pair(built) if built else 'none: one command builds and runs', pair(tests),
                         f'{median(t["tests_run"] for t in tests):.0f} of {tests[0]["tests"]}'])
    return table('Lane,K,Build,Build the tests only,Then the test command,Tests run', rows)


def real(data):
    """The section for ape: what it is, its size, the end-to-end check, then the generated program's tables."""
    info = data[NAME]
    lines = ', '.join(f'{LANG_NAMES[lang]} {n["program"]:,} and {n["tests"]:,} ({info["tests"][lang]} tests)'
                      for lang, n in info['lines'].items())
    oracle = '; '.join(f'{NAMES[lane]}: development {result["dev"]}, release {result["release"]}'
                       for lane, result in info['oracle'].items())
    red = [NAMES[lane] for lane, result in info['oracle'].items() if 'fail' in result.values()]
    dev, release = lifecycle(data, NAME)
    return (
        f'## The real program: ape\n\n'
        f'ape, a command-line task board kept as Markdown files in a git repository (github.com/AaronCQL/ape, MIT): '
        f'the Go original and its Rust and Kova ports, standard library only. Lines of program and of unit tests '
        f'(nonblank, noncomment): {lines}. Each task makes 20 edits, the same in every language: 12 to messages '
        f'of the board module\'s `Build`, which only the commands use, 4 to messages of the `task` module, which the '
        f'board and the commands use, and 4 that add or remove a parameter of `task`\'s ID list function with every '
        f'caller; each edit updates the unit test that checks it. The original\'s end-to-end suite against each '
        f'lane\'s unedited builds: {oracle}.'
        + (f' Not timed, failing it: {", ".join(red)}.' if red else '') + '\n\n'
        f'### ape: development loop\n\n{dev}\n\n### ape: release build at the end\n\n{release}\n\n'
        f'### ape: disk at the end of the tasks (allocated MiB)\n\n{disk(data, NAME)}\n\n'
        f'### ape: builds by edit kind at K=1 (median wall s / CPU s)\n\n{edits(data, [NAME])}\n\n'
        f'### ape: tests run per test command (median [min, max] of all)\n\n'
        f'Each tool\'s default replays passing tests its own way, so the lanes\' test commands run different numbers '
        f'of tests: `go test` replays a package whose test binary and inputs are unchanged, `kova test` a test that '
        f'takes no real `Io` and whose code is unchanged, `cargo test` none. Kova\'s replays and those of Go with '
        f'`-trimpath` are machine-wide, so a new worktree replays what the main checkout passed.\n\n{ran(data)}\n\n'
        f'### ape: the test command, its tests built apart (median wall s / CPU s)\n\n'
        f'Measured after the tasks, off the clock, in one worktree per cell: three more edits, each followed by the '
        f'build, the command that builds the tests without running them (`go test -run=^$ ./...`, '
        f'`cargo test --offline --no-run`; `kova test` has none) and then the test command, whose cost is then '
        f'mostly running the tests. For Kova it is the whole command.\n\n{split(data)}\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('receipt', type=Path)
    parser.add_argument('--headline', nargs=2, metavar=('SIZE', 'K'))
    args = parser.parse_args()
    data = json.loads(args.receipt.read_text())
    if args.headline:
        print(headline(data, args.headline[0], int(args.headline[1])))
        return
    print(f'Loop: {data["loop"]}; rounds per cell: {len(data["cells"]) and max(c["round"] for c in data["cells"]) + 1}. '
          f'Group peak process memory is read every {SAMPLE_PERIOD * 1000:g} ms, so it is a lower bound; what each '
          f'memory column counts: the fairness notes.\n')
    if failed := failures(data):
        print(f'### Failed steps\n\n{failed}\n')
    generated = [size for size in data['sizes'] if size != NAME]
    for size in generated:
        if size == 'hello':
            continue
        dev, release = lifecycle(data, size)
        print(f'### {size}: development loop\n\n{dev}\n\n### {size}: release build at the end\n\n{release}\n\n'
              f'### {size}: disk at the end of the tasks (allocated MiB)\n\n{disk(data, size)}\n')
    if generated:
        print(f'### Builds by edit kind at K=1 (median wall s / CPU s)\n\n{edits(data, generated)}\n')
        print(f'### Kova floor per task\n\n{floor(data)}\n')
    if NAME in data['sizes']:
        print(real(data))


if __name__ == '__main__':
    main()
