"""Test the recording policy without building an instrumented compiler."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent / 'profile'))
import judge  # noqa: E402
import record  # noqa: E402


class Profile(unittest.TestCase):
    def test_runs(self):
        self.assertEqual(record.runs([31, 31, 31, 5, 0, 0, 7, 7, 0]), '0-2:31,3:5,6-7:7')

    def test_counter_order(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'map'
        text = 'a\taa\t0\t3\nb\tbb\t3\t2\n'
        path.write_text(text)
        self.assertEqual(record.read_map(path), ({'a': ('aa', 0, 3), 'b': ('bb', 3, 2)}, 5))
        for line in ['a\taa\t5\t1\n', 'c\tcc\t4\t1\n']:
            path.write_text(text + line)
            with self.assertRaisesRegex(ValueError, 'counter map'):
                record.read_map(path)

    def test_plan_prefers_density_excludes_copies_and_charges_baseline(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'map'
        path.write_text('a\taa\t10\t10\nb\tbb\t30\t30\n'
                        '+\tcopy\n=\troot\t4000\n?\tcopy\t0\t1\ta\t50\n'
                        '?\troot\t0\t2\tb\t50\n?\troot\t1\t3\ta\t50\n')
        _, sites = record.choose(path, {'root': [20, 10], 'copy': [30]})
        self.assertEqual(sites, {'root': [(3, 'a')]})

    def test_verdict(self):
        self.assertEqual([judge.verdict(*x) for x in ((3, 1), (3, 2), (0.4, 0.1), (-5, 0.5))], ['SLOWER', 'same', 'same', 'faster'])


if __name__ == '__main__':
    unittest.main()
