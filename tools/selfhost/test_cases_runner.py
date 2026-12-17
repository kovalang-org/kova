import csv
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from cases_runner import Action, actions, classify, compare_cases, ratchet_failures, write_reports
from routing import command_ratchet


class CasesRunner(unittest.TestCase):
    def test_classifies_first_difference_but_preserves_named_refusals(self):
        argv = ['<kova>', 'check', '.']
        ok = Action(argv, {'exit': b'0', 'stdout': b'formatted a\n', 'stderr': b''})
        bad = Action(argv, ok.fields | {'exit': b'1', 'stdout': b'no'})
        self.assertEqual(classify(ok, ok, None), ('equal', '', ''))
        self.assertEqual(classify(ok, bad, None)[0:2], ('differs', 'exit'))
        self.assertEqual(classify(ok, Action(argv, {}, 'candidate lacks command'), None),
                         ('unported', '', 'candidate lacks command'))
        named = Action(argv, bad.fields | {'stdout': b'a:1:5: error[unported]: map literal\n1 error\n'})
        self.assertEqual(classify(ok, named, None), ('unported', '', 'map literal'))
        thin = Action(argv, {'exit': b'3', 'stdout': b'', 'stderr': b'unported: map literal at a:1:5\n'})
        self.assertEqual(classify(ok, thin, None), ('unported', '', 'map literal'))
        for stderr in (b'', b'unported: \n', b'unported: map literal\n',
                       b'error: earlier diagnostic\nunported: map at a:1:5\n'):
            self.assertEqual(classify(ok, Action(argv, thin.fields | {'stderr': stderr}), None),
                             ('differs', 'stderr', f'expected a single refusal with exit 3, got {stderr!r}'))
        partial = Action(argv, thin.fields | {'stdout': b'error: earlier diagnostic\n'})
        self.assertEqual(classify(ok, partial, None)[0:2], ('differs', 'stdout'))
        self.assertEqual(classify(ok, Action(argv, thin.fields | {'exit': b'1'}), None)[0], 'differs')
        self.assertEqual(classify(named, named, None)[0], 'equal')
        for other in (b'error[unported]:\n', b'printed error[unported]: map\n',
                      b'error[wrong]: bad\nerror[unported]: map\n'):
            self.assertEqual(classify(ok, Action(argv, bad.fields | {'stdout': other}), None)[0], 'differs')
        self.assertEqual(classify(ok, Action(argv, {}, 'missing input from a prior action'), None)[0], 'differs')
        self.assertEqual(classify(ok, None, None)[0], 'differs')
        skipped = Action(['<kova>', 'run'], {}, 'host lacks /dev/full')
        self.assertEqual(classify(skipped, skipped, None)[0], 'reference-only skip')
        self.assertEqual(classify(skipped, None, None)[0], 'differs')

    def test_compares_rewrites_and_products_and_rejects_missing_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = [Path(tmp) / side / 'case' for side in ('left', 'right')]
            for root in roots:
                for i, command in enumerate(('check', 'build')):
                    action = root / str(i)
                    (action / 'workspace').mkdir(parents=True)
                    (action / 'scratch').mkdir()
                    records = {'argv': json.dumps(['<kova>', command, '.']), 'exit': '0', 'stdout': '',
                               'stderr': '', 'workspace/main.kova': 'fn main() {}\n', 'label': 'fixture'}
                    if command == 'build':
                        (action / 'files').mkdir()
                        records['files/main'] = 'executable'
                    for name, text in records.items():
                        (action / name).write_text(text)
                (root / 'complete').write_text('2')
            def compare(command):
                return classify(*(actions(p)[command, 'fixture', 1] for p in roots), None)
            self.assertEqual(compare('build')[0], 'equal')
            (roots[1] / '1/files/main').write_text('excitable')
            self.assertEqual(compare('build')[:2], ('differs', 'files/main'))
            self.assertIn('byte 2', compare('build')[2])
            for file in ('stdout', 'stderr', 'scratch/result.txt', 'workspace/result.txt'):
                changed = roots[1] / '0' / file
                previous = changed.read_bytes() if changed.exists() else None
                changed.write_bytes(b'new')
                self.assertEqual(compare('check')[:2], ('differs', file))
                if previous is None:
                    changed.unlink()
                else:
                    changed.write_bytes(previous)
            (roots[1] / '0/workspace/main.kova').unlink()
            self.assertEqual(compare('check')[:2], ('differs', 'workspace/main.kova'))
            (roots[1] / '0/workspace').rmdir()
            with self.assertRaisesRegex(ValueError, 'missing workspace inventory'):
                actions(roots[1])
            (roots[0] / 'complete').write_text('3')
            with self.assertRaisesRegex(ValueError, 'incomplete'):
                actions(roots[0])

    def test_reports_skip_only_for_named_reference_prerequisite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            left, right = root / 'ref', root / 'cand'
            path = root / 'fixtures/dir/case'
            for receipt in (left, right):
                receipt.mkdir()
                (receipt / 'summary.json').write_text(json.dumps([{'case': 'not-run'}, {'case': 'needs a tool'}, [0, 1]]))
            with patch('cases_runner.oracle.CASES', root / 'fixtures'):
                rows = list(compare_cases([path], [left, right], 'absent'))
                (left / 'case').mkdir()
                bad = list(compare_cases([path], [left, right], 'absent'))
            self.assertEqual(rows[0][5:], ('reference-only skip', '', 'needs a tool'))
            self.assertEqual(bad[0][5:7], ('differs', 'trace'))
            output = root / 'score.md'
            write_reports(output, rows, 1)
            self.assertIn('0/1 cases', output.read_text())
            with output.with_suffix('.tsv').open(newline='') as f:
                self.assertEqual(next(iter(csv.DictReader(f, delimiter='\t')))['detail'], 'needs a tool')

    def test_ratchet_rejects_unported_and_vanished_actions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file = root / 'tools/selfhost/cases-ratchet.tsv'
            file.parent.mkdir(parents=True)
            file.write_text('# heading\nsubject/name\tcheck\tformat check\t2\n')
            keys = command_ratchet(root)
            key, = keys
            self.assertFalse(list(ratchet_failures(keys, [('absent', *key, 'equal', '', '')])))
            self.assertIn('missing', next(ratchet_failures(keys, [])))
            self.assertIn('unported', next(ratchet_failures(keys, [('absent', *key, 'unported', '', 'reason')])))
            self.assertIn('differs: stderr', next(ratchet_failures(keys, [('absent', *key, 'differs', 'stderr', '')])))
            file.write_text(file.read_text() + file.read_text())
            with self.assertRaisesRegex(ValueError, 'duplicate'):
                command_ratchet(root)


if __name__ == '__main__':
    unittest.main()
