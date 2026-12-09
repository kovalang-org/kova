"""Shared benchmark helpers."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

import common
from common import memory, memory_report, pair, refusal, stalls, table


def snapshot(t, stalls=0, fallbacks=0, normal=6):
    return dict(time=t, free_2m={'DMA': 5, 'DMA32': 217, 'Normal': normal}, compact_stall=stalls,
                compact_fail=stalls, thp_fault_alloc=7, thp_fault_fallback=fallbacks)


def chunk(seconds, stalls=0, fallbacks=0):
    return dict(memory_start=snapshot(100), memory_end=snapshot(100 + seconds, stalls, fallbacks))


class HarnessTest(unittest.TestCase):
    def test_rotation_and_table(self):
        self.assertEqual([pair(list('ab'), i) for i in range(3)], [list('ab'), list('ba'), list('ab')])
        self.assertEqual(table('Lane,Note', [('C', 'x|y\nz')]), '| Lane | Note |\n| --- | --- |\n| C | x\\|y z |')


class MemoryTest(unittest.TestCase):
    def test_reads_free_huge_blocks_per_zone_and_counters(self):
        with TemporaryDirectory() as d, mock.patch.object(common, 'PROC', Path(d)):
            self.assertIsNone(memory())
            Path(d, 'buddyinfo').write_text(
                'Node 0, zone      DMA      0      0      0      0      0      0      0      0      1      1      2 \n'
                'Node 0, zone    DMA32   3569   3941   3877   3938   2865   1999   1316    696    217      0      0 \n'
                'Node 0, zone   Normal  74607  32682  26954  26487  16904   9083   4073   1105      6      0      0 \n'
                'Node 1, zone   Normal      0      0      0      0      0      0      0      0      0      1      0 \n')
            Path(d, 'vmstat').write_text('nr_free_pages 1\ncompact_stall 1050833\ncompact_fail 810545\n'
                                         'thp_fault_alloc 9263912\nthp_fault_fallback 645607\n')
            now = memory()
            self.assertEqual(now.pop('free_2m'), {'DMA': 1 + 2 * 2, 'DMA32': 0, 'Normal': 0 + 1})
            self.assertIsInstance(now.pop('time'), float)
            self.assertEqual(now, dict(compact_stall=1050833, compact_fail=810545, thp_fault_alloc=9263912,
                                       thp_fault_fallback=645607))

    def test_a_chunk_is_fragmented_over_one_event_per_second_and_five_in_all(self):
        for seconds, events, fragmented in [(2, 5, False), (2, 6, True), (60, 60, False), (60, 61, True)]:
            with self.subTest(seconds=seconds, events=events):
                s = stalls(chunk(seconds, events - 1, 1))
                self.assertEqual((s['seconds'], s['fragmented']), (seconds, fragmented))
        self.assertIsNone(stalls(dict(memory_start=snapshot(0), memory_end=None)))

    def test_required_bench_mode_refuses_a_fragmented_chunk(self):
        bad, good = chunk(1, 60, 60), chunk(1, 1, 0)
        self.assertIsNone(refusal('run/dev/json', bad, 'auto'))
        self.assertIsNone(refusal('run/dev/json', bad, '0'))
        self.assertIsNone(refusal('run/dev/json', good, '1'))
        message = refusal('run/dev/json', bad, 'tight')
        self.assertIn('run/dev/json: host memory is fragmented (60 compaction stalls and 60 huge page fallbacks', message)
        self.assertIn('KOVA_BENCH_MODE=tight', message)

    def test_report_gives_free_blocks_totals_and_flagged_chunks(self):
        self.assertEqual(memory_report([('a', {}), ('b', dict(memory_start=None))], 'auto'), [])
        first = dict(memory_start=snapshot(0, normal=2048), memory_end=snapshot(10, 2, 0))
        last = dict(memory_start=snapshot(10, 2, 0), memory_end=snapshot(11, 62, 60, normal=6))
        text = '\n\n'.join(memory_report([('quiet', first), ('json', last)], 'auto'))
        self.assertIn('at the start: DMA 5, DMA32 217, Normal 2,048; at the end: DMA 5, DMA32 217, Normal 6.', text)
        self.assertIn('during 2 timing chunks: 62 compaction stalls (62 failed), 60 huge page fallbacks', text)
        self.assertIn('**Fragmented host: 1 of 2 chunks**', text)
        self.assertIn('| json | 1.0 | 60 | 60 | 0 | 60 |', text)
        self.assertNotIn('quiet |', text)
        self.assertNotIn('Timing stopped', text)
        self.assertIn('Timing stopped after the first', '\n'.join(memory_report([('json', last)], '1')))
        self.assertNotIn('Fragmented', '\n'.join(memory_report([('quiet', first)], '1')))
