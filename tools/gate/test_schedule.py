"""Full prioritises measured lane durations without changing admission limits."""

import os
import threading
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from batch import Gate, Slots, green_full_receipts, lane_rank, needs, route_checks, timed_lane_order


class Schedule(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(dir='/var/tmp')))
        # A Gate's slots come from the machine (a command per CPU); the tests hold up to two commands at once, so they
        # fix the machine rather than wait forever on one CPU.
        self.enterContext(patch('batch.host_slots', return_value=(4, 2)))

    def receipt(self, name, stamp, rows, verdict='pass'):
        path = self.root / 'full' / name
        path.mkdir(parents=True)
        result = path / 'result'
        result.write_text(verdict + '\n')
        os.utime(result, (stamp, stamp))
        (path / 'REPORT.md').write_text('\n'.join(
            f'| {lane} | {state} | 0 | 10 | {wall} | 42 | 41 |' for lane, state, wall in rows))
        return path

    def test_uses_latest_successful_whole_measurements_not_span_or_cpu(self):
        old = self.receipt('a' * 40, 1, [('matrix', 'pass', '1'), ('facts-matrix', 'pass', '1723')])
        new = self.receipt('b' * 40 + '-branch', 2, [('matrix', 'pass', '2000'), ('core-lox', 'pass', '900'),
                                                   ('facts-matrix', 'pass (reused from full)', '—')])
        self.receipt('c' * 40, 3, [('core-lox', 'pass', '5000')], verdict='FAIL')
        self.receipt('d' * 40 + '-core-lox', 4, [('core-lox', 'pass', '6000')])
        receipts = green_full_receipts(self.root)
        self.assertEqual(receipts, [new, old])
        order = timed_lane_order(receipts)
        self.assertEqual([lane for lane in order if lane in {'matrix', 'facts-matrix', 'core-lox'}],
                         ['matrix', 'facts-matrix', 'core-lox'])
        self.assertLess(order.index('release-build'), order.index('matrix'))
        self.assertLess(order.index('core-lox'), order.index('difftest'))

    def test_missing_measurements_and_case_round_robin(self):
        fallback = lane_rank({})
        self.assertLess(fallback('matrix'), fallback('core-lox'))
        path = self.receipt('a' * 40, 1, [('cases', 'pass', '2'), ('cases-diagnostics', 'pass', '200'),
                                          ('matrix', 'pass', '30'), ('core-lox', 'pass', 'nan')])
        rank = lane_rank({'lane_order': timed_lane_order([path])})
        self.assertEqual(rank('case lanes'), rank('sanitized-runtime'))
        self.assertLess(rank('cases'), rank('matrix'))
        self.assertLess(rank('matrix'), rank('core-lox'))

    def test_gate_uses_the_plan_rank_at_both_admission_limits(self):
        path = self.receipt('a' * 40, 1, [('matrix', 'pass', '30'), ('release-units', 'pass', '90')])
        gate = Gate(path, {'lane_order': timed_lane_order([path])}, 'a' * 40)
        self.assertLess(gate.rank('release-units'), gate.rank('matrix'))
        commands, builds = gate.slots.free, gate.builds.free
        with gate.admitted('release-units', 'build'):
            self.assertEqual(gate.slots.free, commands - 1)
            self.assertEqual(gate.builds.free, builds - 1)
            with gate.admitted('matrix', 'cases'):
                self.assertEqual(gate.slots.free, commands - 2)
                self.assertEqual(gate.builds.free, builds - 1)

    def test_core_reserves_a_slot_per_concurrent_section(self):
        gate = Gate(self.root, {'development_groups': ['core']}, 'a' * 40)
        gate.tools = {'clang': Path('clang')}
        checks = {}
        route_checks(gate, 'kova', checks, {'core'})
        with patch.object(gate, 'run') as run, patch('batch.verdicts.core', return_value=[]) as validate:
            run.return_value.errors.return_value = []
            self.assertTrue(checks['core']())
        validate.assert_called_once_with(run.return_value.summary, gate.candidate, 'kova', gate.tools['clang'])
        lint, check = run.call_args_list
        self.assertEqual(check.args[2][3:7], [gate.candidate, gate.tmp / 'core', '--llvm-oracle', 'kova'])
        self.assertEqual(lint.kwargs.get('cpus', 1), 1)
        self.assertEqual(check.args[2][-2:], ['--jobs', '3'])
        self.assertEqual(check.kwargs['cpus'], 3)

    def test_a_command_holds_a_slot_per_cpu_it_keeps_busy(self):
        gate = Gate(self.root, {}, 'a' * 40)
        commands = gate.slots.free
        with gate.admitted('native-probes', 'test', 3):
            self.assertEqual(gate.slots.free, max(0, commands - 3))
        self.assertEqual(gate.slots.free, commands)
        # More than the machine has takes all of it, rather than waiting forever.
        with gate.admitted('native-probes', 'test', commands + 1):
            self.assertEqual(gate.slots.free, 0)
        slots, inside, leave = Slots(4), threading.Event(), threading.Event()

        def two():
            with slots.hold(1, n=2):
                inside.set()
                leave.wait(5)

        waiter = threading.Thread(target=two)
        with slots.hold(0, n=3):
            waiter.start()
            # One slot is free, and the waiter needs two.
            self.assertFalse(inside.wait(0.3))
            self.assertEqual(slots.free, 1)
        self.assertTrue(inside.wait(5))
        self.assertEqual(slots.free, 2)
        leave.set()
        waiter.join(5)
        self.assertEqual(slots.free, 4)

    def test_one_build_slot_builds_the_compiler_lanes_need_first(self):
        # Whichever build asked first took the one slot; threaded-fixture first left every lane waiting.
        self.assertEqual(needs('threaded-fixture', cfg={}, release=True, builds=1), {'release-build'})
        self.assertEqual(needs('threaded-fixture', cfg={}, release=True, builds=2), set())
        self.assertEqual(needs('release-build', cfg={}, release=True, builds=1), set())
