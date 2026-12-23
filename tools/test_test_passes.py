"""The lane incremental/test_passes.py: what it takes for a wrong pass."""
from pathlib import Path
import sys
import unittest

sys.path[:0] = [str(Path(__file__).parent / 'incremental')]
import test_passes  # noqa: E402


class TestPasses(unittest.TestCase):
    def test_a_kept_pass_for_a_failing_test_is_a_fault(self):
        clean = (1, {'a': 'FAIL', 'b': 'pass'}, '')
        self.assertEqual(test_passes.judge('x', clean, (1, {'a': 'FAIL', 'b': 'cached'}, '')), [])
        for warm in ((0, {'a': 'cached', 'b': 'cached'}, ''), (1, {'a': 'cached', 'b': 'pass'}, ''),
                     (0, {'a': 'FAIL', 'b': 'cached'}, ''), (1, {'a': 'FAIL'}, '')):
            self.assertTrue(test_passes.judge('x', clean, warm), warm)

    def test_a_run_that_shows_no_test_is_a_fault(self):
        self.assertTrue(test_passes.judge('x', (0, {}, ''), (0, {}, '')))


if __name__ == '__main__':
    unittest.main()
