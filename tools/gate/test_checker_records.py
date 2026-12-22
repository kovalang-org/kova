"""A listed difference passes only as reviewed; new and vanished ones fail."""

from contextlib import redirect_stdout
import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from checker_compare import edited
from checker_records import Allowed

TAIL = '3\t2\t1\t0\tnames\n'
HEADER = 'case\tmode\tpath:span\told codes\tnew codes\treason\n'


class AllowedRows(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.log = self.root / 'example'

    def run_log(self, *differences, later='', union='', wording=''):
        lines = [f'a.kova:1:9\tbody\trefuse\t{TAIL}']
        lines += [f'a.kova:1:9\t{kind}\t{detail}\t{TAIL}' for kind, detail in differences]
        self.log.write_text(''.join(lines))
        (self.root / 'example.reports').write_text('=== a.kova:1:9 later\nold and new\n\n')
        for name, text in (('later', later), ('union', union), ('wording', wording)):
            (self.root / name).write_text(HEADER + text)
        allowed = Allowed(self.root / 'later', self.root / 'union', self.root / 'wording')
        left = [r for r in allowed.filter('example', 'check', self.log) if r.kind != 'body']
        with redirect_stdout(io.StringIO()):
            return len(left), allowed.finish(self.root, True)

    def test_exact_row_passes_and_shows_both_reports(self):
        row = 'example\tcheck\ta.kova:1:9\tx,y\tx\tfirst only\n'
        self.assertEqual((0, 0), self.run_log(('later', 'x,y -> x'), later=row))
        text = (self.root / 'reviewed.txt').read_text()
        self.assertIn('listed: first only', text)
        self.assertIn('old and new', text)

    def test_unlisted_and_changed_rows_fail(self):
        row = 'example\tcheck\ta.kova:1:9\tx,y\tx\tfirst only\n'
        self.assertEqual((1, 0), self.run_log(('later', 'x,y -> x')))
        self.assertEqual((1, 1), self.run_log(('later', 'x,z -> x'), later=row))
        self.assertEqual((0, 1), self.run_log(later=row))

    def test_other_kinds_are_never_allowed(self):
        row = 'example\tcheck\ta.kova:1:9\tx,y\tx\tfirst only\n'
        self.assertEqual((1, 1), self.run_log(('diagnostic', 'ordered reports'), later=row))

    def test_wording_needs_its_own_list(self):
        row = 'example\tcheck\ta.kova:1:9\tx\tx\tplain form\n'
        self.assertEqual((1, 1), self.run_log(('wording', 'x -> x'), later=row))
        self.assertEqual((0, 0), self.run_log(('wording', 'x -> x'), wording=row))
        self.assertEqual((0, 1), self.run_log(wording=row))

    def test_listed_only_codes_stay_a_diagnostic_unless_listed(self):
        detail = 'type-mismatch,moved -> maybe-null'
        row = 'example\tcheck\ta.kova:1:9\ttype-mismatch,moved\tmaybe-null\tapproved\n'
        self.assertEqual((0, 0), self.run_log(('diagnostic', detail), wording=row))
        self.assertEqual((1, 0), self.run_log(('diagnostic', detail)))
        self.assertEqual('', (self.root / 'unlisted.tsv').read_text())
        other = 'example\tcheck\ta.kova:1:9\tmoved\tmaybe-null\tapproved\n'
        self.assertEqual((1, 1), self.run_log(('diagnostic', 'moved -> maybe-null'), wording=other))

    def test_edit_applies_from_the_end_and_refuses_overlap(self):
        (self.root / 'a.kova').write_bytes(b'one two')
        edited(self.root, {'a.kova': {(0, 3, '1\n'), (4, 7, '2')}})
        self.assertEqual(b'1\n 2', (self.root / 'a.kova').read_bytes())
        with self.assertRaises(ValueError):
            edited(self.root, {'a.kova': {(0, 3, 'x'), (2, 4, 'y')}})

    def test_union_allows_only_a_listed_refusal_for_overlap(self):
        row = 'example\tcheck\ta.kova:1:9\taccept\tborrowed\tlive view\n'
        self.assertEqual((0, 0), self.run_log(('verdict', 'reference accepted: borrowed'), union=row))
        self.assertEqual((1, 0), self.run_log(('verdict', 'reference accepted: borrowed')))
        other = row.replace('borrowed', 'maybe-null')
        self.assertEqual((1, 1), self.run_log(('verdict', 'reference accepted: maybe-null'), union=other))

    def test_union_output_row_is_pinned_to_its_bytes(self):
        detail = 'wire byte 40: 3 vs 4, lengths 90 vs 91'
        row = f'example\tcheck\ta.kova:1:9\taccept\t{detail}\tnumber copied at its turn\n'
        self.assertEqual((0, 0), self.run_log(('output', detail), union=row))
        self.assertEqual((1, 0), self.run_log(('output', detail)))
        self.assertEqual((1, 1), self.run_log(('output', detail.replace('40', '41')), union=row))
        self.assertEqual((0, 1), self.run_log(union=row))
        self.assertEqual((1, 0), self.run_log(('output', 'type creation order')))


if __name__ == '__main__':
    unittest.main()
