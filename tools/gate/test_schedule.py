"""Full prioritises measured lane durations without changing admission limits."""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from batch import Gate, green_full_receipts, lane_rank, timed_lane_order


class Schedule(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(dir='/var/tmp')))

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
