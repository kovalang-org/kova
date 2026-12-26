"""The same smoke inputs in the guest and on the host."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import windows


class Windows(unittest.TestCase):
    def test_build_once_warm_then_check_the_measured_output(self):
        action = dict(argv=['data'], kind='quiet', graph='sort-main', checksum=1)
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            (folder / 'rows.json').write_text(json.dumps({'sort': {'sort-main': action}}))
            readings = [(1, b'')] * 3 + [(2, b'out/sort/sort.exe\n'), (3, b'1\n'), (4, b'1\n')]
            with patch.object(windows, 'sample', side_effect=readings) as sample:
                result = windows.measure(folder, folder / 'kova.exe')
            self.assertEqual(sample.call_args.args[0], [folder / 'out/sort/sort.exe', 'data'])
            self.assertEqual(result['results']['sort-main']['first_ns'], 3)
            other = json.loads(json.dumps(result))
            other['results']['sort-main']['ns'] = 10
            self.assertEqual(windows.report(folder, 'a' * 40, {'sort-main': action}, result, other, []), 0)
            self.assertIn('2.50×', (folder / 'REPORT.md').read_text())
            self.assertNotIn('output', (folder / 'receipt.json').read_text())

    def test_a_wrong_warm_up_or_reading_leaves_a_gap(self):
        actions = {'sort-main': dict(kind='quiet', graph='sort-main', checksum=1)}
        def system(outputs):
            rows = {verb: dict(ns=1) for verb in ('check', 'build', 'test')}
            rows['sort-main'] = dict(ns=2, outputs=outputs)
            return dict(system='test', results=rows)

        with tempfile.TemporaryDirectory() as work, patch('sys.stderr'):
            folder = Path(work)
            a, b = system(['', 'MQo=']), system(['MQo=', ''])
            self.assertEqual(windows.report(folder, 'a' * 40, actions, a, b, []), 1)
            self.assertIn('| sort-main | — | — | — |', (folder / 'REPORT.md').read_text())

    def test_build_failure_does_not_lose_other_rows_or_publish_paths(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            rows = {'a': {}, 'b': {}}
            (folder / 'rows.json').write_text(json.dumps({'example': rows}))
            with patch.object(windows, 'sample', side_effect=[(1, b'')] * 3 + [ValueError(work)]):
                result = windows.measure(folder, folder / 'kova')
            with patch('sys.stderr'):
                self.assertEqual(windows.report(folder, 'b' * 40, rows, result, json.loads(json.dumps(result)), []), 1)
            self.assertNotIn(work, (folder / 'receipt.json').read_text())
            self.assertIn('| b | — | — | — |', (folder / 'REPORT.md').read_text())
