"""The worktree swarm's headline run: the cells its preset plans, the full matrix's plan and admission unchanged, the
headline's admission that records instead of waiting, the page rendered from a small receipt, and the receipt stored
without machine-local paths."""

import argparse
import contextlib
import copy
import gzip
import io
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
import ape  # noqa: E402
import swarm  # noqa: E402
from swarm import DEFAULT_LANES, FULL, LANES, WIDTHS, options, plan  # noqa: E402
import swarm_report  # noqa: E402
from swarm_report import MIB, S, page, sig, strip, times  # noqa: E402
from results_summary import read_receipt  # noqa: E402

REAL = ape.NAME
BENCH = Path(__file__).resolve().parent


def parsed(**given):
    """What main() parses: every flag it leaves to the preset as None."""
    args = argparse.Namespace(smoke=False, headline=False, loop=None, lanes=None, sizes=None, widths=None,
                              rounds=None, tests_per_unit=None, shared_k=False)
    for name, value in given.items():
        setattr(args, name, value)
    return options(args)


def old_plan(args):
    """The cells the full matrix ran before the headline existed, in its order: its loops, verbatim."""
    out = []
    for rep in range(1 if args.smoke else args.rounds):
        order = args.lanes[rep % len(args.lanes):] + args.lanes[:rep % len(args.lanes)]
        cells = []
        for size in args.sizes:
            for k in args.widths:
                for lane in order:
                    if size == 'hello' and lane != 'kova':
                        continue
                    if lane == 'rust-shared' and k > 1 and not args.shared_k:
                        continue
                    cells.append((size, k, lane))
        out.append(cells)
    return out


class PlanTest(unittest.TestCase):
    def test_headline_preset(self):
        """The cells the README quotes, three rounds, lanes rotated per round; Kova's floor at each smaller size."""
        args = parsed(headline=True)
        self.assertEqual((args.loop, args.tests_per_unit, args.rounds), ('test', 10, 3))

        def cells(order):
            return [('hello', 1, 'kova'), ('1k', 1, 'kova'), ('10k', 1, 'kova'),
                    *(('50k', 1, lane) for lane in order), *(('50k', 16, lane) for lane in order)]

        self.assertEqual(DEFAULT_LANES, ('kova', 'cpp', 'rust', 'zig', 'go', 'blood'))
        self.assertEqual(plan(args), [cells(['kova', 'cpp', 'rust', 'zig', 'go', 'blood']),
                                      cells(['cpp', 'rust', 'zig', 'go', 'blood', 'kova']),
                                      cells(['rust', 'zig', 'go', 'blood', 'kova', 'cpp'])])
        self.assertEqual(plan(parsed(headline=True, smoke=True)), plan(args)[:1])
        # Shared Cargo build directories at K > 1 only when asked for, as in the full run.
        lanes = ['kova', 'rust-shared']
        self.assertNotIn(('50k', 16, 'rust-shared'), plan(parsed(headline=True, lanes=lanes))[0])
        self.assertIn(('50k', 16, 'rust-shared'), plan(parsed(headline=True, lanes=lanes, shared_k=True))[0])

    def test_flags_override_the_headline_preset(self):
        """The largest size given is the quoted one; tuned lanes there at the widest only; ape at the widest."""
        args = parsed(headline=True, smoke=True, sizes=['hello', '1k', REAL], widths=[1, 2],
                      lanes=['kova', 'go', 'rust', 'go-trimpath'])
        self.assertEqual(plan(args), [[('hello', 1, 'kova'), ('1k', 1, 'kova'), ('1k', 1, 'go'), ('1k', 1, 'rust'),
                                       ('1k', 2, 'kova'), ('1k', 2, 'go'), ('1k', 2, 'rust'), ('1k', 2, 'go-trimpath'),
                                       (REAL, 2, 'kova'), (REAL, 2, 'go'), (REAL, 2, 'rust')]])
        args = parsed(headline=True, lanes=['kova', 'go-trimpath'], loop='build', rounds=2, widths=[4, 1])
        self.assertEqual((args.loop, args.rounds, args.tests_per_unit), ('build', 2, 10))
        floor = [('hello', 1, 'kova'), ('1k', 1, 'kova'), ('10k', 1, 'kova')]
        self.assertEqual(plan(args), [[*floor, ('50k', 4, 'kova'), ('50k', 4, 'go-trimpath'), ('50k', 1, 'kova')],
                                      [*floor, ('50k', 4, 'go-trimpath'), ('50k', 4, 'kova'), ('50k', 1, 'kova')]])
        self.assertEqual(plan(parsed(headline=True, sizes=['10k', '1k'], widths=[16], lanes=['go', 'kova']))[0],
                         [('10k', 16, 'go'), ('10k', 16, 'kova'), ('1k', 16, 'kova')])

    def test_full_preset_runs_the_new_lanes_on_every_generated_size(self):
        args = parsed()
        self.assertEqual((args.loop, args.tests_per_unit, args.rounds, args.sizes, args.widths, args.lanes),
                         ('build', 1, 3, ['hello', '1k', '10k', '50k'], list(WIDTHS), list(LANES)))
        for cells in plan(args):
            self.assertEqual({(size, k, lane) for size, k, lane in cells if lane in ('zig', 'cpp', 'blood')},
                             {(size, k, lane) for size in FULL['sizes'] for k in WIDTHS
                              for lane in ('zig', 'cpp', 'blood')})

    def test_existing_lanes_keep_their_full_matrix_order(self):
        for given in ({}, dict(smoke=True), dict(shared_k=True), dict(loop='test', sizes=[REAL], widths=[1, 8, 16]),
                      dict(sizes=['10k'], widths=[1, 8], rounds=5)):
            with self.subTest(given=given):
                args = parsed(lanes=['kova', 'go', 'rust', 'go-trimpath', 'rust-shared'], **given)
                self.assertEqual(plan(args), old_plan(args))

    def test_real_program_refuses_the_generated_only_lanes_with_the_supported_sizes(self):
        for given in ({}, dict(lanes=['go', 'zig']), dict(lanes=['cpp']), dict(lanes=['blood'])):
            with self.subTest(given=given), self.assertRaisesRegex(ValueError, 'generated sizes \\(hello, 1k, 10k, 50k\\)'):
                parsed(sizes=[REAL], **given)


class FakeWatch:
    """heavy.sh's admission watch: `holders()` answers from a script of replies, then from `after`."""

    def __init__(self, replies, after=()):
        self.replies, self.after = list(replies), list(after)

    def holders(self):
        return self.replies.pop(0) if self.replies else list(self.after)

    def events(self):
        return []

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        pass


class AdmissionTest(unittest.TestCase):
    def matrix(self, watch, loads, usable=12, host=12, env=(), **given):
        """Run a 1k, K=1 matrix of Kova alone with every measured step replaced, the process allowed `usable` of the
        host's `host` CPUs; the cells run and the sleeps."""
        args = parsed(sizes=['1k'], widths=[1], lanes=['kova'], **given)
        ran, slept = [], []

        def cell(root, lane, size, k, seed, *rest):
            ran.append((size, k, lane, seed))
            return dict(lane=lane, size=size, k=k, seed=seed, failures=[])

        env = {**{name: value for name, value in os.environ.items() if not name.startswith('KOVA_HEAVY_')},
               **dict(env)}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(swarm, 'AdmissionWatch', lambda gate: watch), \
                mock.patch.object(swarm, 'capture', lambda *argv: 'btrfs' if argv[0] == 'stat' else '0' * 40), \
                mock.patch.object(swarm, 'cell', cell), mock.patch.object(swarm.run, 'warm'), \
                mock.patch.object(swarm, 'on_disk_here', lambda out, fs: False), \
                mock.patch.object(swarm.os, 'sched_getaffinity', lambda pid: set(range(usable))), \
                mock.patch.object(swarm.os, 'cpu_count', lambda: host), \
                mock.patch.object(swarm.os, 'getloadavg', lambda: (loads.pop(0) if loads else 0.5, 0, 0)), \
                mock.patch.object(swarm.time, 'sleep', slept.append), contextlib.redirect_stderr(io.StringIO()):
            args.out, args.kova, args.gate = Path(tmp) / 'out', '/nonexistent/kova', None
            swarm.run_matrix(args)
            receipt = json.loads((args.out / 'receipt.json').read_text())
        return ran, slept, receipt

    def test_the_full_run_waits_for_an_idle_host_and_reruns_a_cell_a_holder_saw(self):
        # Round 1: busy, then a holder, then idle; its cell sees a holder after it, so it reruns with a new seed.
        watch = FakeWatch([['holding cases pid=1'], [], [], ['holding cases pid=2'], [], []])
        ran, slept, receipt = self.matrix(watch, [2.0], rounds=1)
        self.assertEqual(len(slept), 2)
        self.assertEqual([seed for *_, seed in ran], [1 + 8 * 16 * 1 + 0, 1 + 8 * 16 * 1 + 1])
        self.assertEqual((len(receipt['cells']), len(receipt['discarded'])), (1, 1))

    def test_the_headline_refuses_to_start_beside_a_holder(self):
        with self.assertRaisesRegex(ValueError, 'holding build pid=9'):
            self.matrix(FakeWatch([['holding build pid=9']]), [], headline=True)

    def test_the_headline_runs_on_every_cpu_of_any_host(self):
        # 8 or 32 CPUs: a result, with the count in the receipt; fewer CPUs than the host has, or a heavy.sh job: a
        # reason. The full run still wants exactly 12.
        for n in 8, 32:
            _, _, receipt = self.matrix(FakeWatch([]), [], usable=n, host=n, headline=True)
            self.assertEqual(len(receipt['machine']['cpus']), n)
        with self.assertRaisesRegex(ValueError, 'every logical CPU of the host: this process may use 10 of 12'):
            self.matrix(FakeWatch([]), [], usable=10, headline=True)
        with self.assertRaisesRegex(ValueError, 'not as a tools/heavy.sh job'):
            self.matrix(FakeWatch([]), [], env=dict(KOVA_HEAVY_TOKEN='1'), headline=True)
        with self.assertRaisesRegex(ValueError, 'all 12 logical CPUs'):
            self.matrix(FakeWatch([]), [], usable=32, host=32, rounds=1)

    def test_the_headline_records_instead_of_waiting(self):
        # No holder at the start; one appears during the cell and the load is high: the cell is kept, once.
        watch = FakeWatch([[], [], ['holding cases pid=3']])
        ran, slept, receipt = self.matrix(watch, [40.0, 40.0], headline=True, rounds=1)
        self.assertEqual((len(ran), slept, receipt['discarded']), (1, [], []))
        [kept] = receipt['cells']
        self.assertEqual((kept['load_before'][0], kept['holders_after']), (40.0, ['holding cases pid=3']))
        self.assertTrue(receipt['headline'])


def ops(scale, kinds, loop='test'):
    """A task's development loop: the test loop's test command takes 3 s, the build loop's build 2 s and its check
    none; CPU half the wall, all times `scale`."""
    def op(name, edit, kind, wall):
        return dict(op=name, edit=edit, kind=kind, wall_ns=int(wall * scale * S), user_us=int(wall * scale * 5e5),
                    sys_us=0, max_rss_kib=1, retries=0)
    out = [op('worktree', None, None, 1)]
    for edit, kind in enumerate(['first', *kinds]):
        out += ([op('test', edit, kind, 3)] if loop == 'test' else
                [op('build', edit, kind, 2), op('check', edit, kind, 0)])
    return out


KINDS = ['leaf'] * 12 + ['core'] * 4 + ['signature'] * 4
SCALE = {'kova': 1, 'go': 2, 'rust': 3, 'zig': 4, 'cpp': 5, 'blood': 6, 'go-trimpath': 1.5}


def usage(blocks, here=None):
    """Allocated bytes, and with `here` what compsize read for the same files."""
    out = dict(bytes=blocks, blocks=blocks)
    if here is not None:
        out['on_disk'] = dict(disk=int(here), uncompressed=blocks, referenced=blocks)
    return out


def fixture_cell(lane, size, k, other=0, holders=(), tests=None, loop='test', here=False):
    """A worktree holds 1 MiB of sources and, after the development loop, half the lane's scale in MiB of output, at
    the task's end the scale. With `here`, what compsize read too: half the scale in MiB per worktree after the
    development loop, the scale at the end, twice it of the cache's growth from 4 MiB, and as much for the K
    worktrees with the cache read together at the end: they share nothing."""
    scale = SCALE[lane]
    task = ops(scale, KINDS, loop)
    if tests:
        for o in task:
            if o['op'] == 'test':
                o.update(tests_run=tests, tests=100)
    wall = sum(o['wall_ns'] for o in task)
    no_cache = lane in ('rust', 'cpp')
    machine = None if no_cache else usage(10 * MIB, 4 * MIB if here else None)
    grown = None if no_cache else usage(int((10 + 10 * scale) * MIB), (4 + 2 * scale) * MIB if here else None)
    def worktree(output):
        return dict(sources=usage(MIB), tool=usage(int(output * MIB)), **(dict(on_disk=dict(
            disk=int(output * MIB), uncompressed=MIB, referenced=MIB)) if here else {}))

    disk = dict(repo=dict(sources=usage(MIB), tool=usage(MIB)),
                machine=dict(start=machine, setup=machine, dev=grown, release=grown),
                worktrees=[dict(dev=worktree(scale / 2), release=worktree(scale))] * k)
    if here:
        together = k * scale + (0 if no_cache else 4 + 2 * scale)
        disk['on_disk'] = dict(disk=int(together * MIB), uncompressed=MIB, referenced=MIB)
    return dict(
        lane=lane, size=size, k=k, seed=1, loop=loop, round=0, failures=[], setup={},
        dev=dict(tasks=[dict(end_ns=wall, ops=task)] * k, wall_ns=wall, peak_bytes=int(100 * scale * MIB),
                 process_peak_bytes=int(50 * scale * MIB), other_cpu_us=int(other * wall / 1000 * 12),
                 host_cpus=12),
        release=dict(tasks=[dict(end_ns=S, ops=[dict(op='release', edit=None, kind=None, wall_ns=int(4 * scale * S),
                                                     user_us=int(2e6 * scale), sys_us=0, max_rss_kib=1, retries=0)])] * k,
                     wall_ns=int(4 * scale * S), peak_bytes=MIB, process_peak_bytes=MIB, other_cpu_us=0,
                     host_cpus=12),
        disk=disk, load_before=[1.25, 1, 1], load_after=[3.5, 1, 1], holders_before=[], holders_after=list(holders),
        holding_events=[], cell_s=60)


def fixture(real=False, loop='test', here=False):
    """A headline receipt of the loop at 50k: the default lanes at K=1, 4 and 16, Go `-trimpath` at 16 with a ticket
    holder after it, Kova at K=4 beside other work, Go at K=4 failed, Rust's shared build directory absent; with
    `real`, ape at K=16 too; with `here`, what compsize read on a btrfs disk compressing with zstd:1."""
    cells = [fixture_cell(lane, '50k', k, other=.25 if (lane, k) == ('kova', 4) else 0, loop=loop, here=here)
             for k in (1, 4, 16) for lane in ('kova', 'go', 'rust')]
    cells.append(fixture_cell('go-trimpath', '50k', 16, holders=['holding cases pid=7'], loop=loop, here=here))
    step = dict(failed="['go', 'test', './...'] exited 1 in /run/r0-50k-k4-go-0/wt02; see log", task=2,
                step=dict(op='test', edit=7, kind='leaf'), log='dev/task02.log')
    failed = dict(failed='failed steps: 1', failures=[step])
    go4 = next(c for c in cells if (c['lane'], c['k']) == ('go', 4))
    go4.update(dev=failed, release=failed, failures=[dict(step, phase='dev')], logs='failed/r0-50k-k4-go-0')
    del go4['disk']
    data = dict(smoke=False, headline=True, date='2026-12-10T02:42:07+08:00', duration_s=1860, loop=loop, tests_per_unit=10,
                lines={'50k': dict(kova=51000, go=52000, rust=52500)}, tests={'50k': 501},
                lanes=['kova', 'go', 'rust', 'go-trimpath', 'rust-shared'],
                sizes=['50k'], widths=[1, 4, 16], cells=cells, discarded=[],
                machine=dict(cpu='Example CPU', cpus=list(range(12)), kernel='7.0.0', filesystem='btrfs',
                             mem_total='MemTotal:       31904428 kB'),
                tools=dict(zig='0.17.1', go='go version go1.26.10 linux/amd64', rustc='rustc 1.98.0 (abc)\nmore',
                           cargo='cargo 1.98.0 (def)', git='git version 2.56.0', kova='/opt/k/bin/kova',
                           kova_sha256='f' * 64, kova_revision=['1234567890abcdef', 'ReleaseFast'],
                           repo_head='abcdef1234567890'))
    if here:
        data['machine']['compression'] = 'zstd:1'
    if real:
        data['sizes'].append(REAL)
        data['cells'] += [fixture_cell(lane, REAL, 16, tests=70 + i) for i, lane in enumerate(('kova', 'go', 'rust'))]
        data[REAL] = dict(lines={lang: dict(program=3000, tests=4000) for lang in ('go', 'rust', 'kova')},
                          tests=dict(go=101, rust=102, kova=102),
                          oracle={lane: dict(dev='pass', release='pass') for lane in ('kova', 'go', 'rust')})
    return data


class PageTest(unittest.TestCase):
    def test_numbers_carry_three_significant_figures_and_ratios_two(self):
        self.assertEqual([sig(x) for x in (1218, 148.4, .06789, 0, 12)], ['1,220', '148', '0.0679', '0', '12.0'])
        self.assertEqual([times(2, 1), times(1.28, 1), times(65.4, 1), times(1, 0)], ['2.0×', '1.3×', '65×', '—'])

    def test_page_from_a_receipt_with_a_failed_cell_a_marked_cell_an_absent_lane_and_no_real_program(self):
        text = page(fixture())
        # The headline: wall to last task is 1 s + 21 × 3 s times the lane's scale; CPU half of it, 16 tasks.
        self.assertIn('| Kova | 64.0 | 900 | 512 | 100 | 50.0 | 2.00 | 10.0 |', text)
        self.assertIn('| Go `-trimpath` (tuned) † | 96.0 · 1.5× | 600 · 0.67× | 768 · 1.5× |', text)
        self.assertIn('Not run in this cell: Rust shared build dir: worktrees sharing one Cargo build directory', text)
        self.assertIn('**Date:** 2026-12-10 · **Benchmark checkout:** `abcdef123456` · **Compiler:** `123456789` '
                      '(ReleaseFast) · **Host:** Example CPU, 12 logical CPUs · **Run time:** 31 minutes.', text)
        # The widths: the failed cell's row says so and has no numbers; the cell beside other work is marked.
        self.assertIn('## 1, 4 and 16 tasks at once', text)
        self.assertIn('| 4 | Go (a command failed in 1 of 1 rounds) | — | — | — |', text)
        self.assertIn('| 4 | Kova † | 64.0 | 128 | 50.0 |', text)
        self.assertIn('| 16 | Rust | 192 · 3.0× | 1,540 · 3.0× | 150 · 3.0× |', text)
        # Steps at K=16, wall / CPU: the test command alone after each edit, tasks summed from their own steps.
        self.assertIn('| Step | Kova | Rust | Go | Go `-trimpath` (tuned) |', text)
        self.assertIn('| Add the worktree (`git worktree add`) | 1.00 / 0.500 | 3.00 / 1.50 | 2.00 / 1.00 |', text)
        self.assertIn('| First test run in the new worktree | 3.00 / 1.50 |', text)
        self.assertIn('| Core-signature edit: tests | 3.00 / 1.50 | 9.00 / 4.50 | 6.00 / 3.00 | 4.50 / 2.25 |', text)
        self.assertNotIn(': build |', text)
        self.assertIn('| Release build at the end | 4.00 / 2.00 |', text)
        self.assertIn('| Task of 5 edits | 19.0 / 9.50 |', text)
        self.assertIn('| Task of 20 edits | 64.0 / 32.0 |', text)
        self.assertIn('each followed by the tests alone, with no build', text)
        # Disk: 16 worktrees of 2 MiB and 10 MiB of cache growth; default Cargo keeps no machine-level state.
        self.assertIn('| Kova | 2.00 | 10.0 | 42.0 |', text)
        self.assertIn('| Rust | 4.00 · 2.0× | none | 64.0 · 1.5× |', text)
        self.assertIn('This run, 1 round: the 50k program: Kova, Rust and Go with 1, 4 and 16 tasks at once and Go '
                      '`-trimpath` with 16 tasks at once.', text)
        self.assertNotIn('## A real program', text)
        self.assertNotIn('earlier run', text)
        self.assertIn('The load peaked at 3.5, after Kova 50k at K=1;', text)
        self.assertIn('at 16 tasks the lanes ran in this order: Kova, Go, Rust, Go `-trimpath`.', text)
        self.assertIn('Marked: Kova 50k at K=4: other processes used 25.0% of the host\'s CPU time during its '
                      'development loop; Go `-trimpath` 50k at K=16: a job held a `heavy.sh` ticket (holding cases '
                      'pid=7).', text)
        self.assertIn('**Note:** 2 of 10 cells ran beside other work', text)
        self.assertIn('## Failed steps', text)
        self.assertIn('| Go | 50k | 4 | 1 | dev | 2 | test, edit 7 (leaf) |', text)
        self.assertIn('Toolchains: go version go1.26.10 linux/amd64; rustc 1.98.0 (abc); cargo 1.98.0 (def); '
                      'Zig 0.17.1; git version 2.56.0.', text)
        self.assertNotIn('Untimed check', text)
        # One round: no ranges, no long decimals.
        self.assertIsNone(re.search(r'\[\d|\d\.\d{4}', text))

    def test_rounds_give_a_spread_and_the_page_names_its_cells_and_an_earlier_runs(self):
        """The preset's receipt: three rounds of the default lanes at K=1 and 16 on 50k, Kova alone at K=1 on the
        smaller sizes; an earlier receipt with K=4, Go `-trimpath` and ape."""
        cells = []
        for r, f in enumerate((1, 1.25, .75)):
            for size, k, lane in [('hello', 1, 'kova'), ('1k', 1, 'kova'), ('10k', 1, 'kova'),
                                  *(('50k', k, lane) for k in (1, 16) for lane in ('kova', 'go', 'rust'))]:
                c = fixture_cell(lane, size, k, here=True)
                c['round'] = r
                c['dev']['wall_ns'] = int(c['dev']['wall_ns'] * f)
                c['disk']['on_disk']['disk'] = int(c['disk']['on_disk']['disk'] * f)
                cells.append(c)
        data = dict(fixture(here=True), cells=cells, sizes=['hello', '1k', '10k', '50k'], widths=[1, 16],
                    lanes=['kova', 'go', 'rust'])
        earlier = fixture(real=True)
        earlier['date'] = '2026-12-09T02:42:07+08:00'
        earlier['tools']['kova_revision'] = ['fedcba987654', 'ReleaseFast']
        text = page(data, (earlier, 'SWARM-EARLIER.md'))
        self.assertIn('This run, 3 rounds (the 3 values\' median [lowest, highest] in the tables): the 50k program: '
                      'Kova, Rust and Go with 1 and 16 tasks at once; the hello, 1k and 10k programs: Kova alone with '
                      '1 task at once. Kova\'s cells on smaller programs give its fixed cost per task', text)
        # Wall 64 s at the first round, × 1.25 and × 0.75 after; CPU the same each round; a ratio of the medians.
        self.assertIn('| Kova | 64.0 [48.0, 80.0] | 900 [720, 1,200] | 512 [512, 512] | 100 [100, 100] | 50.0 [50.0, '
                      '50.0] | 2.00 | 10.0 [10.0, 10.0] |', text)
        self.assertIn('| Go | 128 [96.0, 160] · 2.0× |', text)
        self.assertIn('| 1 | Rust | 192 [144, 240] · 3.0× |', text)
        self.assertIn('## 1 and 16 tasks at once', text)
        # Disk: a worktree pooled over the rounds' worktrees, the totals per round.
        self.assertIn('| Kova | 2.00 | 1.00 | 10.0 [10.0, 10.0] | 2.00 [2.00, 2.00] | 42.0 [42.0, 42.0] | 18.0 [12.5, '
                      '23.5] |', text)
        self.assertIn('over the 16 tasks of each of the 3 rounds', text)
        self.assertIn('3 rounds: each cell ran 3 times.', text)
        self.assertIn('at 16 tasks the lanes ran in this order in the first round, each later round starting one lane '
                      'further on: Kova, Go, Rust.', text)
        self.assertNotIn('Rows marked tuned', text)
        self.assertIn('so it runs at K=1 only. Neither is in this run: see the [earlier run]', text)
        self.assertIn('An earlier run has more cells: [below](#cells-from-an-earlier-run).', text)
        earlier_section = text.split('## Cells from an earlier run')[1].split('## How it was measured')[0]
        self.assertIn('An earlier headline run measured cells this one doesn\'t: the 50k program: Kova, Rust and Go with '
                      '4 tasks at once and Go `-trimpath` with 16 tasks at once; ape: Kova, Rust and Go with 16 tasks '
                      'at once. It ran on 2026-12-09 with compiler `fedcba987` (ReleaseFast), 1 round', earlier_section)
        self.assertIn('[its page](SWARM-EARLIER.md)', earlier_section)
        self.assertNotIn('## A real program', text)
        # Without the earlier receipt: no such section; the full tables give Kova's floor per size.
        self.assertNotIn('earlier run', page(data).lower())
        floor = swarm_report.tables(data).split('### Kova floor per task')[1]
        self.assertIn('| 50k | 1 |', floor)

    def test_bytes_on_this_disk_beside_allocated_bytes_where_the_receipt_has_them(self):
        here = 'On disk here (btrfs zstd:1) MiB'
        text = page(fixture(here=True))
        self.assertIn(f'| Lane | Per worktree MiB | {here} | Added outside the worktrees by 16 tasks MiB | {here} | '
                      f'Total for 16 tasks MiB | {here} |', text)
        # Kova: 1 MiB a worktree, the cache grew from 4 to 6 MiB; the total reads 16 + 6 less 4.
        self.assertIn('| Kova | 2.00 | 1.00 | 10.0 | 2.00 | 42.0 | 18.0 |', text)
        self.assertIn('| Rust | 4.00 · 2.0× | 3.00 · 3.0× | none | none | 64.0 · 1.5× | 48.0 · 2.7× |', text)
        self.assertIn('Allocated bytes are uncompressed: what a filesystem that doesn\'t compress', text)
        self.assertIn('worktrees on btrfs (compress=zstd:1).', text)
        self.assertIn('was read alone, and the total on disk is their sum; when the tasks end', text)
        # A receipt that read them together after the loops too: 10 MiB with the cache, less its 4 before the tasks.
        data = fixture(here=True)
        for c in data['cells']:
            if c['lane'] == 'kova' and c['disk']:
                c['disk']['dev_on_disk'] = dict(disk=10 * MIB, uncompressed=MIB, referenced=MIB)
        text = page(data)
        self.assertIn('| Kova | 1.50 | 0.500 | 10.0 | 2.00 | 34.0 | 6.00 |', text)
        self.assertIn('their sum (except Kova, read together); when the tasks end', text)
        tables = swarm_report.tables(fixture(here=True))
        self.assertIn('### 50k: disk at the end of the tasks (allocated MiB, and on disk here)\n\nAllocated bytes', tables)
        self.assertIn('| Lane | K | Sources per worktree MiB | Tool output per worktree MiB | Worktree MiB | Worktree on '
                      'disk here (btrfs zstd:1) MiB | Machine-level growth MiB | Machine-level growth on disk here '
                      '(btrfs zstd:1) MiB | Main checkout output MiB |', tables)
        self.assertIn('| Go | 16 | 1.000 | 2.000 | 3.000 · 1.500× | 2.000 · 2.000× | 20.000 · 2.000× | 4.000 · 2.000× |',
                      tables)
        # A receipt without them (an older one, or a host where compsize can't run): no such column, no note.
        for text in page(fixture()), swarm_report.tables(fixture()):
            self.assertNotIn('on disk here', text.lower())
            self.assertNotIn('uncompressed', text)

    def test_each_column_is_defined_under_the_first_table_and_the_objections_are_on_the_page(self):
        text = page(fixture())
        first = text.split('## 16 tasks at once')[1].split('## 1, 4 and 16 tasks at once')[0]
        for column in 'Wall to last task', 'Tasks/hour', 'Total CPU', 'Group peak', 'Group peak process memory', \
                'Disk per worktree', 'Machine-level disk':
            self.assertIn(f'**{column}**', first)
        self.assertIn('Ratios are lane / Kova', first)
        for said in ('The Rust program is one crate', 'which favours Rust', 'sccache can\'t cache', '`go vet`',
                     'a new worktree\'s first test run replays what the main checkout passed', 'determinism only',
                     'not matched optimisation', 'The authors of Kova wrote this benchmark'):
            self.assertIn(said, first)
        build = page(fixture(loop='build'))
        self.assertNotIn('determinism only', build)
        self.assertNotIn('First test run', build)
        # Wall to last task: 1 s + 21 × 2 s, a build with its check after each edit.
        self.assertIn('| Kova | 43.0 | 1,340 | 344 |', build)
        self.assertIn('| Leaf-body edit: build | 2.00 / 1.00 |', build)

    def test_zig_and_cpp_in_all_headline_and_lifecycle_tables(self):
        data = fixture(here=True)
        data['lanes'] = list(LANES)
        data['lines']['50k'].update(zig=60000, cpp=61000)
        data['tools'].update(cpp='c++ (GCC) 15.3.1', cmake='cmake version 3.31.11', ninja='1.13.1')
        data['cells'] += [fixture_cell(lane, '50k', k, tests=100, here=True)
                          for k in (1, 4, 16) for lane in ('zig', 'cpp')]
        text = page(data)
        self.assertIn('# Many agents on one repository: Kova, C++, Rust, Zig and Go', text)
        self.assertIn('(61,000 of C++, 52,500 of Rust, 60,000 of Zig, 52,000 of Go)', text)
        self.assertIn('c++ (GCC) 15.3.1; cmake version 3.31.11; Ninja 1.13.1', text)
        self.assertNotIn('builds an executable before', text)
        self.assertNotIn('first build of an executable', text)
        self.assertIn('without a separate program build', text)
        self.assertIn('one more test calls all modules', text)
        self.assertIn('builds its own `build.zig` configurer', text)
        self.assertIn('keeps the resulting Debug executables in its local cache', text)
        self.assertIn('`-fincremental` is not used', text)
        self.assertIn('there is no ccache', text)
        self.assertIn('| Zig | 256 · 4.0× |', text)
        self.assertIn('| C++ | 320 · 5.0× |', text)
        self.assertIn('| 1 | Zig | 256 · 4.0× |', text)
        self.assertIn('| 1 | C++ | 320 · 5.0× |', text)
        self.assertIn('| Step | Kova | C++ | Rust | Zig | Go |', text)
        self.assertIn('| C++ | 6.00 · 3.0× | 5.00 · 5.0× | none | none |', text)
        self.assertIn('| | Kova | C++ | Rust | Zig | Go |', swarm_report.readme(data))
        tables = swarm_report.tables(data)
        for name in ('Zig', 'C++'):
            self.assertIn(f'| {name} | 1 | 100 [100, 100] of 100 |', tables)
            self.assertEqual(tables.count(f'| {name} | 1 |'), 4)  # dev, release, disk and test counts
            self.assertIn(f'| {name} | 50k |', tables)  # edits

    def test_blood_in_the_headline_and_lifecycle_tables(self):
        data = fixture(here=True)
        data['lanes'].append('blood')
        data['lines']['50k'].update(blood=51000)
        data['tools'].update(blood='blood 0.0.19 (#5e13f0cd, store vintage #c0ae8ad1)', clang='clang version 21.1.8')
        data['cells'] += [fixture_cell('blood', '50k', k, tests=11, here=True) for k in (1, 4, 16)]
        text = page(data)
        self.assertIn('# Many agents on one repository: Kova, Rust, Go and Blood', text)
        self.assertIn('51,000 of Blood', text)
        self.assertIn('Blood 0.0.19 with clang version 21.1.8', text)
        self.assertIn("Blood's user cache, `~/.cache/blood` by default", text)
        self.assertIn('reruns only the tests that reach an edited function', text)
        self.assertIn('the background daemon is off', text)
        self.assertIn('| Blood | 384 · 6.0× |', text)
        self.assertIn('Blood 0.0.19', swarm_report.headline(data, '50k', 16))
        tables = swarm_report.tables(data)
        self.assertIn('| Blood | 1 | 11 [11, 11] of 100 |', tables)
        self.assertIn('`blood test` replays a test whose reachable code is unchanged', tables)
        self.assertNotIn('Blood', page(fixture()))

    def test_one_cell_of_any_receipt_lists_kova_first(self):
        data = fixture()
        data['lanes'] = ['rust', 'go-trimpath', 'go', 'kova', 'rust-shared']
        text = swarm_report.headline(data, '50k', 16)
        lanes = [line.split(' |')[0] for line in text.splitlines() if line.startswith('| ') and '---' not in line]
        self.assertEqual(lanes[1:], ['| Kova', '| Rust', '| Go', '| Go `-trimpath` (tuned)'])

    def test_page_with_the_real_program(self):
        text = page(fixture(real=True))
        section = text.split('## A real program: ape, at K=16')[1].split('## How it was measured')[0]
        self.assertIn('most of the test time is git, the same work in every language', section)
        self.assertIn('| Kova | 64.0 | 900 | 512 |', section)
        self.assertIn('| Go | 16 | 71 [71, 71] of 100 |', section)
        self.assertNotIn('Not in this receipt', text)

    def test_the_step_table_counts_the_tests_each_test_command_ran_where_the_receipt_does(self):
        data = fixture()
        self.assertNotIn('Tests run:', page(data))
        self.assertNotIn('tests run per test command', swarm_report.tables(data))
        for c in data['cells']:
            if c['lane'] == 'kova' and 'failed' not in c['dev']:
                for o in c['dev']['tasks'][0]['ops']:
                    if o['op'] == 'test':
                        o.update(tests_run={'first': 0, 'leaf': 11}.get(o['kind'], 100), tests=501)
            elif c['lane'] != 'kova' and 'failed' not in c['dev']:
                for o in c['dev']['tasks'][0]['ops']:
                    if o['op'] == 'test':
                        o.update(tests_run=501, tests=501)
        text = page(data)
        steps = text.split('## What one task costs, step by step, at K=16')[1].split('## Disk at K=16')[0]
        self.assertIn('The last rows count the tests each test command ran', steps)
        self.assertIn('| Tests run: first test run | 0 [0, 0] of 501 | 501 [501, 501] of 501 | 501 [501, 501] of 501 '
                      '| 501 [501, 501] of 501 |', steps)
        self.assertIn('| Tests run: after a leaf-body edit | 11 [11, 11] of 501 |', steps)
        self.assertIn('| Tests run: after a core-signature edit | 100 [100, 100] of 501 |', steps)
        self.assertIn('The step table below counts the tests each test command ran.', text)
        tables = swarm_report.tables(data)
        self.assertIn('### 50k: tests run per test command (median [min, max] of all)', tables)
        self.assertIn('| Kova | 4 | 0 [0, 0] of 501 | 11 [11, 11] of 501 |', tables)
        self.assertNotIn('| Go | 4 |', tables.split('### 50k: tests run per test command')[1])  # its cell failed

    def test_a_smoke_says_so_and_only_a_headline_receipt_renders(self):
        data = fixture()
        data['smoke'] = True
        self.assertIn('**Untimed check (`--smoke`):**', page(data))
        self.assertIn('Admission: none, an untimed check.', page(data))
        data['headline'] = False
        with self.assertRaisesRegex(SystemExit, 'not a --headline receipt'):
            page(data)

    def test_command_line_forms(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'receipt.json'
            path.write_text(json.dumps(fixture()))
            for argv in (['--headline', str(path)], [str(path), '--headline']):
                out = io.StringIO()
                with mock.patch.object(sys, 'argv', ['swarm_report.py', *argv]), contextlib.redirect_stdout(out):
                    swarm_report.main()
                self.assertEqual(out.getvalue(), page(fixture()))
            out = io.StringIO()
            with mock.patch.object(sys, 'argv', ['swarm_report.py', str(path), '--headline', '50k', '1']), \
                    contextlib.redirect_stdout(out):
                swarm_report.main()
            self.assertIn('1 tasks at once on one repository of 51,000 lines of Kova', out.getvalue())

    def test_the_full_tables_of_a_headline_receipt_say_how_it_ran_and_leave_out_empty_tables(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'receipt.json'
            path.write_text(json.dumps(fixture(real=True)))
            out = io.StringIO()
            with mock.patch.object(sys, 'argv', ['swarm_report.py', str(path)]), contextlib.redirect_stdout(out):
                swarm_report.main()
        text = out.getvalue()
        # The local date the run started, as the page gives it.
        self.assertTrue(text.startswith('Run started 2026-12-10, 31 minutes; a headline run (`--headline`). Test run '
                                        'after each edit; 1 round per cell, so values are single readings'), text[:200])
        self.assertIn('Kova compiler `123456789` (ReleaseFast), built with Zig 0.17.1, at benchmark checkout '
                      '`abcdef123456`.', text)
        self.assertIn('Host: Example CPU, every one of its 12 logical CPUs available to the tasks;', text)
        self.assertIn('worktrees on btrfs.', text)
        self.assertIn('Ran beside other work: Kova 50k at K=4: other processes used 25.0%', text)
        # One round: no spread in the lane tables; no table for what the run didn't measure.
        dev = text.split('### 50k: development loop')[1].split('### 50k: release')[0]
        self.assertNotIn(' [', dev)
        self.assertIn('### Test runs by edit kind at K=1', text)
        self.assertNotIn('Kova floor per task', text)  # no hello cell
        self.assertNotIn('ape: test runs by edit kind', text)  # ape at K=16 only
        quiet = fixture()
        quiet['cells'] = [c for c in quiet['cells'] if not (c['lane'], c['k']) in (('kova', 4), ('go-trimpath', 16))]
        self.assertIn('No cell ran beside other work: no `tools/heavy.sh` ticket holder before, during or after any '
                      'cell, and the host\'s other processes used at most 0.0% of its CPU time',
                      swarm_report.conditions(quiet))
        # An older receipt: its UTC date alone, no filesystem, no other processes' CPU time.
        old = fixture()
        old['date'] = '2026-12-09'
        del old['machine']['filesystem']
        for c in old['cells']:
            for phase in c['dev'], c['release']:
                phase.pop('other_cpu_us', None)
        self.assertIn('Run started 2026-12-09,', swarm_report.tables(old))
        self.assertIn('Linux 7.0.0. Cells ran one at a time.', swarm_report.tables(old))


class StoreTest(unittest.TestCase):
    def test_stored_receipt_has_no_machine_local_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp) / 'headline'
            run.mkdir()
            data = fixture()
            data['tools']['kova'] = kova = f'{Path.home()}/kova-base/abc/bin/kova'
            checkout = str(Path(__file__).resolve().parents[1])
            data['cells'][0].update(logs='failed/r0', failures=[dict(
                failed=f"['{kova}', 'test', '.'] exited 1 in {run}/r0/wt01; see {run}/r0/dev/task01.log "
                f'({checkout}/x, {Path.home()}/y)', task=1, step=dict(op='test', edit=3, kind='core'),
                log='dev/task01.log', phase='dev')])
            (run / 'receipt.json').write_text(json.dumps(data))
            dest = Path(tmp) / 'swarm-headline.json.gz'
            with mock.patch.object(sys, 'argv', ['swarm_report.py', str(run / 'receipt.json'), '--store', str(dest)]):
                swarm_report.main()
            stored = read_receipt(dest)
            first = dest.read_bytes()
            with mock.patch.object(sys, 'argv', ['swarm_report.py', str(run / 'receipt.json'), '--store', str(dest)]):
                swarm_report.main()
            self.assertEqual(dest.read_bytes(), first)  # the same receipt stores the same bytes
        self.assertEqual(stored['cells'][0]['failures'][0]['failed'],
                         "['kova', 'test', '.'] exited 1 in <run>/r0/wt01; see <run>/r0/dev/task01.log "
                         '(<checkout>/x, ~/y)')
        self.assertEqual(stored['tools']['kova'], 'kova')
        self.assertNotIn(str(Path.home()), json.dumps(stored))
        self.assertEqual(page(stored), page(strip(data, run)))

    def test_published_pages_match_their_receipts(self):
        """The current headline, its runs joined, has a page that points to the earlier run's for the cells only it
        has; REPORT.md's lifecycle results are both headlines' tables; the README quotes the current one's build
        table."""
        results = BENCH / 'results'
        earlier = 'SWARM-HEADLINE-2f58852fa.md'
        old = read_receipt(results / 'swarm-headline-2f58852fa.json.gz')
        current = swarm_report.published()
        report = (BENCH / 'build_compare/REPORT.md').read_text()
        for data, rendered, before in ((old, results / earlier, None),
                                       (current, results / 'SWARM-HEADLINE.md', (old, earlier))):
            with self.subTest(page=rendered.name):
                self.assertEqual(page(data, before), rendered.read_text())
                self.assertTrue('\n\n' + swarm_report.tables(data) in report,
                                'rerender REPORT.md\'s lifecycle results: swarm_report.py RECEIPT --with RECEIPT --later RECEIPT --later RECEIPT')
        for path in (results / 'swarm-headline-2f58852fa.json.gz', *swarm_report.PUBLISHED, *swarm_report.PUBLISHED_LATER):
            with self.subTest(receipt=path.name):
                data = read_receipt(path)
                self.assertNotIn(str(Path.home()), json.dumps(data))
                self.assertEqual(data, strip(data, Path(tempfile.gettempdir()) / 'nonexistent'))
        readme = (BENCH.parent / 'README.md').read_text()
        table = swarm_report.readme(current)
        self.assertTrue(table + '\n' in readme, 'rerender the README\'s build table: swarm_report.py --readme\n' + table)

    def test_readme_table(self):
        """The widest K, every row the development loop's: disk at its end, the compressed row only where the
        receipt read it, in MiB; peak memory in GiB, the processes' or, by choice, the group's."""
        self.assertEqual(swarm_report.readme(fixture(here=True), 'group'),
                         '| | Kova | Rust | Go |\n| --- | --- | --- | --- |\n'
                         '| Wall time | **64.0 s**<br>(1×) | 192 s<br>(3.00×) | 128 s<br>(2.00×) |\n'
                         '| CPU time | **512 s**<br>(1×) | 1,540 s<br>(3.00×) | 1,020 s<br>(2.00×) |\n'
                         '| Peak memory (page cache included) | **0.0977 GiB**<br>(1×) | 0.293 GiB<br>(3.00×) | 0.195 GiB<br>'
                         '(2.00×) |\n'
                         '| Disk (uncompressed) | **34.0 MiB**<br>(1×) | 40.0 MiB<br>(1.18×) | 52.0 MiB<br>(1.53×) |\n'
                         '| Disk (btrfs, zstd) | **10.0 MiB**<br>(1×) | 24.0 MiB<br>(2.40×) | 20.0 MiB<br>(2.00×) |')
        table = swarm_report.readme(fixture(), 'process')
        self.assertIn('| Peak memory | **0.0488 GiB**<br>(1×) | 0.146 GiB<br>(3.00×) | 0.0977 GiB<br>'
                      '(2.00×) |', table)
        self.assertNotIn('btrfs', table)

    def test_joined_runs(self):
        """Two runs of other lanes with one compiler and checkout on one host read as one receipt, a lane whose
        release builds ran out of memory with its development loop and disk after it; others refuse to join."""
        first = fixture(here=True)
        first['cells'] = [c for c in first['cells'] if c['lane'] in ('kova', 'go', 'rust')]
        first['lanes'] = ['kova', 'go', 'rust']
        second = dict(fixture(here=True), date='2026-12-10T03:30:00+08:00', duration_s=2820, lanes=['zig', 'cpp'],
                      cells=[fixture_cell(lane, '50k', k, here=True) for k in (1, 4, 16) for lane in ('zig', 'cpp')])
        second['lines'] = {'50k': dict(second['lines']['50k'], zig=60000, cpp=61000)}
        second['tools'] = dict(second['tools'], cpp='c++ (GCC) 15.3.1', cmake='cmake version 3.31.11', ninja='1.13.1')
        zig = next(c for c in second['cells'] if (c['lane'], c['k']) == ('zig', 16))
        zig['release'] = dict(failed='out of memory: 10 processes killed', cgroup='x')
        del zig['disk']['on_disk']
        data = swarm_report.joined(first, second)
        self.assertEqual(data['lanes'], ['kova', 'cpp', 'rust', 'zig', 'go'])
        self.assertEqual(swarm_report.joined(first), first)
        self.assertTrue(swarm_report.readme(data).endswith(
            '\n\nReading worktrees one at a time counts data they share more than once. Zig\'s couldn\'t be checked, '
            'so its total there may be too high.'))
        # Zig's disk after its development loop: 16 worktrees of 1 + 2 MiB, its cache 10 + 40 MiB from 10.
        self.assertIn('| | Kova | C++ | Rust | Zig | Go |', swarm_report.readme(data))
        self.assertIn('| 88.0 MiB<br>(2.59×) |', swarm_report.readme(data))
        text = page(data)
        self.assertIn('**Run time:** 31 and 47 minutes, in 2 runs.', text)
        self.assertIn('These 2 runs, 1 round: the 50k program: Kova, C++, Rust, Zig and Go with 1, 4 and 16 tasks at '
                      'once. The lanes ran in 2 runs on the same host with the same compiler and checkout: run 1, Kova, '
                      'Go and Rust, started 2026-12-10 02:42, 31 minutes; run 2, Zig and C++, started 2026-12-10 03:30, '
                      '47 minutes.', text)
        self.assertIn('at 16 tasks the lanes ran in this order: Kova, Go, Rust; in run 2, Zig, C++.', text)
        self.assertIn('Zig\'s sum is unverified: its release builds didn\'t finish', text)
        self.assertIn('| Zig (release builds: killed, out of memory, in 1 of 1 rounds) |', text)
        dev, end = text.split('### After the development loops')[1].split('### When the tasks end')
        self.assertIn('| Zig | 3.00 · 2.0× |', dev)
        self.assertNotIn('| Zig |', end.split('##')[0])
        self.assertIn('a Zig worktree holds more on disk here than its allocated bytes', text)
        self.assertIn('The lanes ran in 2 runs', swarm_report.tables(data))
        for change in (dict(tools=dict(second['tools'], repo_head='0' * 16)), dict(loop='build'),
                       dict(lanes=['kova', 'zig'])):
            with self.subTest(change=change), self.assertRaises(SystemExit):
                swarm_report.joined(first, dict(second, **change))

    def test_kova_remeasured(self):
        """A later run of Kova alone replaces Kova's cells and no other lane's, and the page gives both dates,
        checkouts and compilers; a receipt of other cells, programs or another host is refused."""
        first = fixture(here=True)
        later = copy.deepcopy(first)
        later.update(date='2026-12-24T15:32:00+08:00', duration_s=78, lanes=['kova'],
                     cells=[c for c in later['cells'] if c['lane'] == 'kova'])
        later['tools'].update(repo_head='f' * 40, kova_revision=['b' * 40, 'release'])
        memory = int(first['machine']['mem_total'].split()[1])
        later['machine']['mem_total'] = f'MemTotal: {memory + 8} kB'  # as after a reboot
        for c in later['cells']:
            c['dev']['wall_ns'] //= 2
        data = swarm_report.with_later(first, later)
        table = swarm_report.readme(data)
        self.assertIn('| Wall time | **32.0 s**<br>(1×) | 192 s<br>(6.00×) | 128 s<br>(4.00×) |', table)
        text = page(data)
        self.assertIn(f'**Date:** 2026-12-24 (Kova), {first["date"][:10]} (Rust, Rust shared build dir, Go and Go `-trimpath`)', text)
        self.assertIn(f'`{"f" * 12}` (Kova), `{first["tools"]["repo_head"][:12]}` (Rust, '
                      'Rust shared build dir, Go and Go `-trimpath`)', text)
        self.assertIn(f'run 2, Kova, started 2026-12-24 15:32 at checkout `{"f" * 12}`, 1.3 minutes', text)
        self.assertIn("run 2's cells replace those", swarm_report.tables(data))
        for change in (dict(lanes=['kova', 'go']), dict(cells=later['cells'][1:]), dict(loop='build'),
                       dict(machine=dict(later['machine'], cpu='another'))):
            with self.subTest(change=list(change)), self.assertRaises(SystemExit):
                swarm_report.with_later(first, dict(later, **change))


    def test_a_lane_measured_later_joins(self):
        """A later run of a lane the others lack joins them from another checkout, the page giving its date and commit;
        other cells, edits, programs, settings, hosts and lanes are refused, and the other lanes' rows don't change."""
        first = fixture(here=True)
        first['lanes'] = ['kova', 'go', 'rust']
        first['cells'] = [c for c in first['cells'] if c['lane'] != 'go-trimpath']
        later = dict(copy.deepcopy(first), date='2026-12-24T16:59:42+08:00', duration_s=405, lanes=['blood'],
                     cells=[fixture_cell('blood', '50k', k, here=True) for k in (1, 4, 16)])
        later['lines']['50k']['blood'] = 51267
        later['tools'].update(repo_head='c' * 40, kova_sha256='e' * 64, kova_revision=['b' * 40, 'release'],
                              blood='blood 0.0.19 (#5e13f0cd, store vintage #c0ae8ad1)', clang='clang version 21.1.8')
        data = swarm_report.with_later(first, later)
        self.assertEqual(data['tools']['kova_revision'], first['tools']['kova_revision'])
        text = page(data)
        self.assertIn('**Date:** 2026-12-10 (Kova, Rust and Go), 2026-12-24 (Blood) · **Benchmark checkout:** '
                      f'`abcdef123456` (Kova, Rust and Go), `{"c" * 12}` (Blood)', text)
        self.assertIn(f'run 2, Blood, started 2026-12-24 16:59 at checkout `{"c" * 12}`, 6.8 minutes', text)
        self.assertIn('51,267 of Blood', text)
        self.assertNotIn('cells replace those', text)
        rows = [line for line in swarm_report.tables(first).splitlines() if line.startswith(('| Kova', '| Rust', '| Go'))]
        joined = swarm_report.tables(data).splitlines()
        self.assertEqual([line for line in joined if line.startswith(('| Kova', '| Rust', '| Go'))], rows)
        fewer = [c for c in later['cells'] if c['k'] != 4]
        for name, change in (('lane already there', dict(lanes=['go'], cells=[dict(c, lane='go') for c in later['cells']])),
                             ('two lanes', dict(lanes=['blood', 'zig'])), ('other cells', dict(cells=fewer)),
                             ('other edits', dict(cells=[dict(c, seed=2) for c in later['cells']])),
                             ('another loop', dict(loop='build')), ('a smoke', dict(smoke=True)),
                             ('other programs', dict(lines={'50k': dict(later['lines']['50k'], go=1)})),
                             ('fewer edits', dict(cells=[dict(c, dev=dict(c['dev'], tasks=[
                                 dict(t, ops=t['ops'][:-1]) for t in c['dev']['tasks']])) for c in later['cells']])),
                             ('another git', dict(tools=dict(later['tools'], git='git version 3.0.0'))),
                             ('another host', dict(machine=dict(later['machine'], cpu='another')))):
            with self.subTest(name), self.assertRaises(SystemExit):
                swarm_report.with_later(first, dict(later, **change))

    def test_shared_extents_leave_no_sum_for_a_total(self):
        """A lane whose worktrees share extents, as its readings at the tasks' end show, has no compressed total where
        only single readings were taken: `not read` with the reason, while the row and its other cells stay."""
        data = fixture(here=True)
        rust = next(c for c in data['cells'] if (c['lane'], c['k']) == ('rust', 16))
        rust['disk']['on_disk']['disk'] -= 1  # any difference shows a shared extent
        table = swarm_report.readme(data)
        self.assertIn('| Disk (btrfs, zstd) | **10.0 MiB**<br>(1×) | not read | 20.0 MiB<br>(2.00×) |\n\n'
                      'Reading worktrees one at a time counts data they share more than once. Rust\'s do share data, so its '
                      'total in the last row is not read.', table)
        text = page(data)
        dev, end = text.split('### After the development loops')[1].split('### When the tasks end')
        self.assertRegex(dev, r'\| Rust \|.* not read \|')
        self.assertNotIn('not read', end.split('##')[0])
        self.assertNotIn('unverified', text)
        self.assertIn('Rust has no total after the development loops (not read)', text)
        # Read together there too, the total is known.
        rust['disk']['dev_on_disk'] = dict(disk=12 * MIB, uncompressed=MIB, referenced=MIB)
        self.assertNotIn('ot read', swarm_report.readme(data))
        self.assertIn('| 12.0 MiB<br>(1.20×) |', swarm_report.readme(data))

    def test_published_blood_has_no_compressed_total_after_the_edits(self):
        data = swarm_report.published()
        s = swarm_report.stats(swarm_report.group(data['cells'])['blood', '50k', 16])
        self.assertEqual((s['dev_total_here'], len(s['total_here'])), ([], 3))


class OthersTest(unittest.TestCase):
    def test_other_processes_are_the_top_level_groups_less_the_scope(self):
        """Every process's CPU time is the top-level control groups' sum, read from the counters the scope's comes
        from; the root's own counters (where the kernel's threads are charged) are left out."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'cpu.stat').write_text('usage_usec 999999\n')
            for name, usec in ('system.slice', 1000), ('user.slice', 2500), ('init.scope', 7):
                (root / name).mkdir()
                (root / name / 'cpu.stat').write_text(f'usage_usec {usec}\nuser_usec 1\nsystem_usec 2\n')
            (root / 'cgroup.procs').write_text('')
            with mock.patch.object(swarm, 'CGROUP', root):
                self.assertEqual(swarm.processes_us(), 3507)
            self.assertEqual(swarm.scope_us(root / 'user.slice'), 2500)
        self.assertGreater(swarm.processes_us(), 0)  # this host's own groups
        self.assertEqual(swarm_report.others(dict(other_cpu_us=6 * 10**6, wall_ns=10 * S, host_cpus=12)), .05)
        self.assertIsNone(swarm_report.others(dict(wall_ns=S)))

    def test_the_page_states_the_mark_on_the_hosts_cpus(self):
        data = fixture()
        for c in data['cells']:
            for phase in 'dev', 'release':
                c[phase]['host_cpus'] = 32
        data['machine']['cpus'] = list(range(32))
        text = page(data)
        self.assertIn('the run starts only with all 32 logical CPUs of the host', text)
        self.assertIn('more than 5% of the host\'s CPU time (1.6 of a CPU on average, on 32)', text)
        self.assertIn('A mark says that the cell shared the host, not how much its numbers moved', text)


if __name__ == '__main__':
    unittest.main()
