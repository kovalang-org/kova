"""Paired timing plans keep generated hash-table inputs paired."""
from tempfile import TemporaryDirectory
from pathlib import Path
import unittest
from unittest.mock import patch

import paired_runs


class PairedRunsTest(unittest.TestCase):
    def test_scale_pins_runtime_hash_entropy(self):
        with TemporaryDirectory() as folder, \
             patch.object(paired_runs.inputs, 'build_launcher', return_value={'exe': 'launcher'}):
            actions, launcher = paired_runs.plan_actions(Path(folder), list(paired_runs.SCALE))
            self.assertEqual((set(actions), launcher), (set(paired_runs.SCALE), 'launcher'))
            for action in actions.values():
                self.assertEqual(action['seed'], {'entropy': 'getrandom8', 'seed': 'c403000000000000'})

    def test_runtime_verdict_launches_directly_and_reads_wait4_usage(self):
        order = []

        def run(argv, cwd, env, **kwargs):
            order.append(Path(argv[-1]).parent.name)
            self.assertEqual(argv[:3], ['launcher', 'none', '0' * 16])
            self.assertEqual(cwd, Path(argv[-1]).parent)
            Path(env['SCORE_USAGE_LOG']).write_text('10000 10 1 20\n')
            return paired_runs.sp.CompletedProcess(argv, 0, b'42\n', b'')

        with TemporaryDirectory() as folder, patch.object(paired_runs.sp, 'run', side_effect=run):
            item = dict(action={'kind': 'scale', 'argv': []}, seed={},
                        exes=[str(Path(folder, lane, 'exe')) for lane in ('base', 'new')])
            for exe in item['exes']:
                Path(exe).parent.mkdir()
            pairs = paired_runs.run_pairs('100k', item, 'launcher', 2, ('base', 'new'))
        self.assertEqual(order, ['base', 'new', 'new', 'base'])
        self.assertEqual(pairs, [[{'cpu_us': 11, 'rss_kib': 20}] * 2] * 2)
