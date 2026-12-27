"""Test the recording policy without building an instrumented compiler."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent / 'profile'))
import judge  # noqa: E402
import record  # noqa: E402
import workloads  # noqa: E402


class Profile(unittest.TestCase):
    def test_build_products(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        bench = workloads.Bench(workloads.RECORD[0], None, root / 'work', root)
        product = bench.at / 'kova-out/dev/hello'
        product.parent.mkdir(parents=True)
        product.write_bytes(b'first')
        product.chmod(0o755)
        first = judge.products(bench, 'dev')
        product.write_bytes(b'second')
        self.assertNotEqual(first, judge.products(bench, 'dev'))
        with self.assertRaisesRegex(SystemExit, 'no build product'):
            judge.products(bench, 'release')
        bench.clear()
        self.assertFalse(product.exists())
        with self.assertRaisesRegex(SystemExit, 'no build product'):
            judge.products(bench, 'dev')
        judge.products(bench, 'check')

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

    def test_plan_prefers_density_includes_copies_and_charges_baseline(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'map'
        path.write_text('a\taa\t10\t10\nb\tbb\t30\t30\nroot\tcc\t3\t60\ncopy\tdd\t2\t10\n'
                        'v\ta\t50\nv\tb\t50\n=\troot\t4000\nf\tcopy\t0\t1\ta\n'
                        'f\troot\t0\t2\tb\nf\troot\t1\t3\ta\nf\tmissing\t1\t2\ta\n')
        _, sites = record.choose(path, {'root': [20, 10], 'copy': [30]})
        self.assertEqual(sites, {'root': [(3, 'a')], 'copy': [(1, 'a')]})

    def test_hot_call_in_a_check_continuation_needs_a_count(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'plan'
        path.write_text('put\taa\t10\t10\nadd\tbb\t6\t10\nv\tput\t168\nf\tadd\t5\t25\tput\n')
        for counts in [{}, {'add': [170]}]:
            with self.assertRaisesRegex(ValueError, 'no counter for add block 5'):
                record.choose(path, counts)
        _, sites = record.choose(path, {'add': [170, 0, 0, 0, 0, 150]})
        self.assertEqual(sites, {'add': [(25, 'put')]})

    def test_verdict(self):
        self.assertEqual([judge.verdict(*x) for x in ((3, 1), (3, 2), (0.4, 0.1), (-5, 0.5))], ['SLOWER', 'same', 'same', 'faster'])


if __name__ == '__main__':
    unittest.main()
