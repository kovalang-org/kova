from base64 import b64encode
from collections import Counter
import csv
from pathlib import Path
import tempfile
import unittest

from check_inventory import MARKER, refusal_records, write_reports


def record(kind, site, text):
    return MARKER + kind.encode() + b'\t' + b64encode(site.encode()) + b'\t' + b64encode(text.encode()) + b'\n'


class CheckInventory(unittest.TestCase):
    def test_refusals_keep_location_separate_and_require_completion(self):
        site = 'a\tb.kova:1:2'
        reason = 'a name with a\nnewline'
        payload = record('gap', site, reason) + record('unreached', site, 'rest of body')
        fields = {'exit': b'3', 'stderr': payload + record('end', '', '3')}
        rows, ended, reached = refusal_records(fields)
        self.assertTrue(ended)
        self.assertIsNone(reached)
        self.assertEqual(rows, [('gap', site, reason), ('unreached', site, 'rest of body')])
        partial, ended, _ = refusal_records(fields | {'stderr': payload})
        self.assertFalse(ended)
        self.assertEqual(partial[:2], rows)
        self.assertEqual(partial[-1], ('unreached', 'check action', 'inventory did not finish'))
        with self.assertRaisesRegex(ValueError, 'invalid inventory record'):
            refusal_records(fields | {'exit': b'1'})

    def test_body_entries_are_not_refusal_records(self):
        end = record('end', '', '0')
        for count in ('0', '24'):
            self.assertEqual(refusal_records({'exit': b'0', 'stderr': record('bodies', '', count) + end}),
                             ([], True, int(count)))
        bodies = record('bodies', '', '24')
        with self.assertRaisesRegex(ValueError, 'invalid inventory record'):
            refusal_records({'exit': b'0', 'stderr': bodies + bodies + end})

    def test_observed_single_is_not_sole_when_another_pass_was_unreached(self):
        cases = {'both': {'generic function admission', 'C header checking'},
                 'partial': {'C header checking'}, 'sole': {'C header checking'}, 'clean': set()}
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / 'inventory.md'
            write_reports(output, cases, {'partial'}, Counter({'rest of check action': 2}), 7, {}, 0)
            self.assertIn('1 / 2 / 1 / 0', output.read_text())
            with output.with_suffix('.tsv').open(newline='') as table:
                c, generic = list(csv.DictReader(table, delimiter='\t'))
            self.assertEqual((c['Suggested lane'], c['Cases blocked'], c['Sole blocker'], c['Only observed reason']),
                             ('c', '3', '1', '2'))
            self.assertEqual(generic['Sole blocker'], '0')

    def test_reason_lists_match_tsv_and_keep_similar_reasons_separate(self):
        reasons = ('C header checking', '../../C header checking!')
        cases = {'tooling/z': set(reasons), 'native/b': {reasons[0]}, 'native/a': set()}
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / 'inventory.md'
            cases_dir = Path(root) / 'lists'
            write_reports(output, cases, {'tooling/z'}, Counter(), 3, {}, 0, cases_dir=cases_dir)
            with output.with_suffix('.tsv').open(newline='') as table:
                first, second = list(csv.DictReader(table, delimiter='\t'))
            self.assertEqual([row['Reason'] for row in (first, second)], list(reasons))
            for row in (first, second):
                self.assertRegex(row['Slug'], r'^c-header-checking-[a-f0-9]{12}$')
            self.assertNotEqual(first['Slug'], second['Slug'])
            self.assertEqual({p.name: p.read_text() for p in cases_dir.iterdir()}, {
                first['Slug'] + '.txt': 'native/b\ntooling/z\n',
                second['Slug'] + '.txt': 'tooling/z\n',
            })
